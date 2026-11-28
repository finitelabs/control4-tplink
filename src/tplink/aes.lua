--- AES transport for TP-Link devices on firmware that takes neither KLAP nor
--- the legacy port, such as the Kasa HS220 dimmer from hardware 3.
---
--- Like KLAP it is schema-agnostic: callers send the JSON the device speaks
--- (SMART or IOT) and get its decoded answer.
---
--- Protocol summary:
---   1. POST /app {"method":"handshake","params":{"key":<RSA-1024 public key, PEM>}}.
---      The device answers with an AES-128 key and IV, RSA-encrypted (PKCS#1
---      v1.5) to that key, and a session cookie.
---   2. Every request after is wrapped:
---      {"method":"securePassthrough","params":{"request":base64(AES-CBC(json))}},
---      and its answer's result.response is unwrapped the same way.
---   3. login_device over the wrapper, with the account email and password
---      hashed as the device's login version asks, gives a token; requests
---      after it go to /app?token=<token>.

local deferred = require("deferred")
local JSON = require("JSON")

local log = require("lib.logging")
local http = require("lib.http")

require("drivers-common-public.global.lib")
require("lib.utils")

--- An RSA key pair for one handshake.
--- @class AesKeyPair
--- @field publicPem string The public key, PEM, as the handshake sends it.
--- @field decrypt fun(data: string): string?, string? PKCS#1 v1.5 decryption with the private key.

--- @class Aes
--- @field _ip string? Device IP address.
--- @field _username string? TP-Link account email.
--- @field _password string? TP-Link account password.
--- @field _loginVersion integer The login version tried first (2, then 1).
--- @field _connected boolean Whether a session is established.
--- @field _connecting Deferred? Handshake and login in flight, if any.
--- @field _cookie string? Session cookie from the handshake.
--- @field _key string? AES-128 session key.
--- @field _iv string? AES-CBC IV for the session.
--- @field _token string? Login token.
--- @field _expiresAt number? Controller time (ms) to start a new session by.
--- @field _refused string? Why the device refused the account, kept until the credentials change.
local Aes = {}
Aes.__index = Aes

--- HTTP timeout for device requests, in seconds.
local REQUEST_TIMEOUT_S = 10

--- A session the device does not time is renewed after a day, as the device's
--- default, less the margin.
local DEFAULT_TIMEOUT_S = 86400

--- A new session starts this long before the device's ends.
local RENEW_EARLY_S = 1200

--- Error codes the device answers with.
local LOGIN_ERROR = -1501
local SESSION_TIMEOUT = 9999
local UNKNOWN_CREDENTIALS = 1003
local LOGIN_FAILED = 1111

local RAW = { return_encoding = "NONE", data_encoding = "NONE" }

--- Cipher options for raw-binary key/iv/data with PKCS7 padding.
local CIPHER_OPTIONS = {
  return_encoding = "NONE",
  key_encoding = "NONE",
  iv_encoding = "NONE",
  data_encoding = "NONE",
  padding = true,
}

local HEADERS = {
  ["Content-Type"] = "application/json",
  ["Accept"] = "application/json",
  ["requestByApp"] = "true",
}

--- @param body any
--- @return table? decoded
local function decodeJson(body)
  if type(body) == "table" then
    return body
  end
  if IsEmpty(body) then
    return nil
  end
  local ok, decoded = pcall(JSON.decode, JSON, body)
  if ok and type(decoded) == "table" then
    return decoded
  end
  return nil
end

--- A named cookie's value from the response headers.
--- @param headers table<string, string|string[]>?
--- @param name string
--- @return string?
local function cookieValue(headers, name)
  for header, value in pairs(headers or {}) do
    if string.lower(header) == "set-cookie" then
      local cookies = type(value) == "table" and value or { value }
      for _, cookie in ipairs(cookies) do
        for pair in string.gmatch(cookie, "[^;,]+") do
          local key, val = string.match(pair, "^%s*([^=%s]+)=(.*)$")
          if key == name then
            return val
          end
        end
      end
    end
  end
  return nil
end

--- The public key as the device takes it: the base64 body on one line between
--- the PEM header and footer.
--- @param pem string
--- @return string
local function onePem(pem)
  local body = string.match(pem, "%-%-%-%-%-BEGIN PUBLIC KEY%-%-%-%-%-(.-)%-%-%-%-%-END PUBLIC KEY%-%-%-%-%-")
  body = string.gsub(body or "", "%s", "")
  return "-----BEGIN PUBLIC KEY-----\n" .. body .. "\n-----END PUBLIC KEY-----\n"
end

--- A new RSA-1024 key pair from lua-openssl, which DriverWorks has from OS 3.4.1.
--- @return AesKeyPair? pair
--- @return string? reason
function Aes.newKeyPair()
  local ok, openssl = pcall(require, "openssl")
  if not ok or type(openssl) ~= "table" or type(openssl.pkey) ~= "table" then
    return nil, "the lua-openssl binding is not available"
  end
  local created, key = pcall(openssl.pkey.new, "rsa", 1024)
  if not created or key == nil then
    return nil, "creating an RSA key failed: " .. tostring(key)
  end
  local exported, pem = pcall(function()
    return key:get_public():export("pem")
  end)
  if not exported or type(pem) ~= "string" then
    return nil, "exporting the RSA public key failed: " .. tostring(pem)
  end
  return {
    publicPem = onePem(pem),
    decrypt = function(data)
      local decrypted, plain = pcall(key.decrypt, key, data, "pkcs1")
      if not decrypted or type(plain) ~= "string" then
        return nil, tostring(plain)
      end
      return plain
    end,
  }
end

--- Whether this controller can make the handshake's RSA key.
--- @return boolean available
--- @return string? reason
function Aes.available()
  local ok, openssl = pcall(require, "openssl")
  if not ok or type(openssl) ~= "table" or type(openssl.pkey) ~= "table" then
    return false, "the lua-openssl binding is not available"
  end
  return true
end

--- Creates a new Aes transport.
--- @return Aes
function Aes:new()
  log:trace("Aes:new()")
  local instance = setmetatable({}, self)
  instance._connected = false
  instance._loginVersion = 2
  return instance
end

--- Configures the transport. A change of device or account ends the session,
--- and a change of account lets a refused one be tried again.
--- @param config { ip: string?, username: string?, password: string? }
function Aes:configure(config)
  log:trace("Aes:configure(<ip=%s>)", config.ip)
  local account = (config.username ~= nil and config.username ~= self._username)
    or (config.password ~= nil and config.password ~= self._password)
  local changed = account or (config.ip ~= nil and config.ip ~= self._ip)
  if config.ip ~= nil then
    self._ip = config.ip
  end
  if config.username ~= nil then
    self._username = config.username
  end
  if config.password ~= nil then
    self._password = config.password
  end
  if account then
    self._refused = nil
    self._loginVersion = 2
  end
  local dropped = self._connecting
  if changed and dropped then
    self._connecting = nil
    dropped:reject({ error = "AES: connection reset" })
  end
  self:reset()
end

--- Whether the transport currently has an established session.
--- @return boolean
function Aes:isConnected()
  return self._connected == true
end

--- Discards the current session (a new handshake happens on the next request).
function Aes:reset()
  log:trace("Aes:reset()")
  self._connected = false
  self._cookie = nil
  self._key = nil
  self._iv = nil
  self._token = nil
  self._expiresAt = nil
end

--- @private
--- @param token string?
--- @return string
function Aes:_url(token)
  return string.format("http://%s/app", self._ip) .. (token and ("?token=" .. token) or "")
end

--- POSTs one JSON body to /app and decodes the answer.
--- @private
--- @param body table
--- @param cookie string?
--- @param token string?
--- @return Deferred<{ answer: table, headers: table }, { error: string, code: integer? }>
function Aes:_post(body, cookie, token)
  local headers = {}
  for name, value in pairs(HEADERS) do
    headers[name] = value
  end
  if cookie then
    headers.Cookie = cookie
  end
  return http
    :post(self:_url(token), JSON:encode(body), headers, {
      timeout = REQUEST_TIMEOUT_S,
      cookies_enable = false,
    })
    :next(function(response)
      local answer = decodeJson(response.body)
      if answer == nil then
        return deferred.new():reject({ error = "AES: the device's answer is not JSON" })
      end
      return { answer = answer, headers = response.headers }
    end, function(err)
      return deferred
        .new()
        :reject({ error = Select(err, "error") or "AES: request failed", code = Select(err, "code") })
    end)
end

--- Wraps a request in securePassthrough, sends it, and unwraps the answer.
--- @private
--- @param payload table
--- @param session { key: string, iv: string, cookie: string?, token: string? }
--- @return Deferred<table, { error: string, code: integer?, errorCode: integer? }>
function Aes:_passthrough(payload, session)
  local ciphertext, encryptErr =
    C4:Encrypt("AES-128-CBC", session.key, session.iv, JSON:encode(payload), CIPHER_OPTIONS)
  if not ciphertext then
    return deferred.new():reject({ error = "AES: encryption failed: " .. tostring(encryptErr) })
  end
  local body = { method = "securePassthrough", params = { request = C4:Base64Encode(ciphertext) } }
  return self:_post(body, session.cookie, session.token):next(function(sent)
    local outer = tointeger(Select(sent.answer, "error_code")) or 0
    if outer ~= 0 then
      return deferred.new():reject({ error = "AES: the device answered error " .. outer, errorCode = outer })
    end
    local wrapped = Select(sent.answer, "result", "response")
    if type(wrapped) ~= "string" then
      return deferred.new():reject({ error = "AES: the device's answer has no response" })
    end
    local plain, decryptErr =
      C4:Decrypt("AES-128-CBC", session.key, session.iv, C4:Base64Decode(wrapped), CIPHER_OPTIONS)
    local answer = decodeJson(plain)
    if answer == nil then
      return deferred.new():reject({ error = "AES: the device's answer could not be read: " .. tostring(decryptErr) })
    end
    return answer
  end)
end

--- The login_device params for a login version: the email as base64 of its
--- SHA-1 hex, and the password the same way (v2) or as plain base64 (v1).
--- @private
--- @param version integer
--- @return table
function Aes:_loginParams(version)
  local username = C4:Base64Encode(C4:Hash("SHA1", self._username or "", { data_encoding = "NONE" }))
  if version == 2 then
    return {
      username = username,
      password2 = C4:Base64Encode(C4:Hash("SHA1", self._password or "", { data_encoding = "NONE" })),
    }
  end
  return { username = username, password = C4:Base64Encode(self._password or "") }
end

--- One handshake: a fresh key pair, the device's AES key and IV, and its cookie.
--- @private
--- @return Deferred<{ key: string, iv: string, cookie: string?, timeout: integer }, { error: string, code: integer?, errorCode: integer? }>
function Aes:_handshake()
  local pair, why = Aes.newKeyPair()
  if pair == nil then
    return deferred.new():reject({
      error = "AES needs Control4 OS 3.4.1 or later (" .. tostring(why) .. ")",
      unavailable = true,
    })
  end
  return self:_post({ method = "handshake", params = { key = pair.publicPem } }):next(function(sent)
    local code = tointeger(Select(sent.answer, "error_code")) or 0
    if code ~= 0 then
      return deferred
        .new()
        :reject({ error = "AES: the device refused the handshake (error " .. code .. ")", errorCode = code })
    end
    local encrypted = Select(sent.answer, "result", "key")
    if type(encrypted) ~= "string" then
      return deferred.new():reject({ error = "AES: the handshake answer has no key" })
    end
    local plain, err = pair.decrypt(C4:Base64Decode(encrypted))
    if plain == nil or #plain < 32 then
      return deferred.new():reject({ error = "AES: the handshake key could not be read: " .. tostring(err) })
    end
    local id = cookieValue(sent.headers, "TP_SESSIONID")
    local cookie = id and ("TP_SESSIONID=" .. id)
    if cookie == nil then
      id = cookieValue(sent.headers, "SESSIONID")
      cookie = id and ("SESSIONID=" .. id)
    end
    return {
      key = string.sub(plain, 1, 16),
      iv = string.sub(plain, 17, 32),
      cookie = cookie,
      timeout = tointeger(cookieValue(sent.headers, "TIMEOUT")) or DEFAULT_TIMEOUT_S,
    }
  end)
end

--- Whether a login error means the account was refused.
--- @param code integer?
--- @return boolean
local function refusedLogin(code)
  return code == LOGIN_ERROR or code == LOGIN_FAILED or code == UNKNOWN_CREDENTIALS
end

--- Handshakes and logs in. Concurrent callers share the attempt. A refused
--- login at version 2 is tried once at version 1 on a new handshake; refused
--- at both, the account is not tried again until the credentials change.
--- Rejects with `unavailable` set when this controller cannot make the RSA key.
--- @return Deferred<Aes, { error: string, code: integer?, errorCode: integer?, refused: boolean?, unavailable: boolean? }>
function Aes:connect()
  log:trace("Aes:connect()")
  if self._connecting then
    return self._connecting
  end
  local d = deferred.new()
  if IsEmpty(self._ip) then
    return d:reject({ error = "AES: no IP address configured" })
  end
  if IsEmpty(self._username) or IsEmpty(self._password) then
    return d:reject({ error = "AES: no TP-Link credentials configured" })
  end
  if self._refused then
    return d:reject({ error = self._refused, refused = true })
  end

  self._connecting = d
  self:reset()
  local superseded = { error = "AES: connection reset" }

  local function attempt(version, fallback)
    return self:_handshake():next(function(session)
      if self._connecting ~= d then
        return deferred.new():reject(superseded)
      end
      local login = {
        method = "login_device",
        params = self:_loginParams(version),
        request_time_milis = math.floor(C4:GetTime()),
      }
      return self:_passthrough(login, session):next(function(answer)
        if self._connecting ~= d then
          return deferred.new():reject(superseded)
        end
        local code = tointeger(answer.error_code) or 0
        local token = Select(answer, "result", "token")
        if code == 0 and type(token) == "string" then
          session.token = token
          self._loginVersion = version
          return session
        end
        if refusedLogin(code) and fallback then
          log:info("AES: login v%d refused (error %d); trying v%d", version, code, fallback)
          return attempt(fallback, nil)
        end
        if refusedLogin(code) then
          self._refused = "AES: the device refused the TP-Link account (error "
            .. code
            .. "); check TP-Link Username and Password"
          return deferred.new():reject({ error = self._refused, errorCode = code, refused = true })
        end
        return deferred.new():reject({ error = "AES: login failed (error " .. code .. ")", errorCode = code })
      end)
    end)
  end

  local other = self._loginVersion == 2 and 1 or 2
  attempt(self._loginVersion, other):next(function(session)
    if self._connecting ~= d then
      return
    end
    self._connecting = nil
    self._cookie, self._key, self._iv, self._token = session.cookie, session.key, session.iv, session.token
    self._expiresAt = C4:GetTime() + math.max(60, session.timeout - RENEW_EARLY_S) * 1000
    self._connected = true
    log:info("AES: session established with %s (login v%d)", self._ip, self._loginVersion)
    d:resolve(self)
  end, function(err)
    if self._connecting ~= d then
      return
    end
    self._connecting = nil
    self:reset()
    log:warn("AES: connecting to %s failed: %s", self._ip, Select(err, "error") or err)
    d:reject(err)
  end)
  return d
end

--- Sends a request, establishing (or re-establishing) the session as needed.
--- A session the device has ended is started again once and the request retried.
--- @param payload table The JSON-encodable request (device schema).
--- @return Deferred<table, { error: string, code: integer?, errorCode: integer? }>
function Aes:request(payload)
  log:trace("Aes:request(%s)", payload)
  if self._connected and self._expiresAt and C4:GetTime() >= self._expiresAt then
    self:reset()
  end

  local function send()
    return self:_passthrough(payload, { key = self._key, iv = self._iv, cookie = self._cookie, token = self._token })
  end

  local d = deferred.new()
  local first = self._connected
  local start = first and send() or self:connect():next(send)
  start:next(function(answer)
    local code = tointeger(Select(answer, "error_code"))
    if first and (code == SESSION_TIMEOUT or refusedLogin(code)) then
      log:debug("AES: session ended by the device (error %d); starting a new one", code)
      self:reset()
      self:connect():next(send):next(function(retried)
        d:resolve(retried)
      end, function(err)
        d:reject(err)
      end)
      return
    end
    d:resolve(answer)
  end, function(err)
    local code = Select(err, "errorCode")
    if first and (code == SESSION_TIMEOUT or refusedLogin(code) or Select(err, "code") == 403) then
      log:debug("AES: session refused (%s); starting a new one", Select(err, "error"))
      self:reset()
      self:connect():next(send):next(function(retried)
        d:resolve(retried)
      end, function(retryErr)
        d:reject(retryErr)
      end)
      return
    end
    d:reject(err)
  end)
  return d
end

return Aes
