--- Tests for tplink.aes: the RSA handshake, the securePassthrough wrapper and
--- login_device, and tplink.smart over an AES session.
---
--- Run with: ./run_test.sh test_aes.lua
---
--- The tests run against an in-process stand-in device written from the
--- python-kasa reference (kasa/transports/aestransport.py), not from
--- tplink/aes.lua. Most use a stand-in RSA key whose "encryption" reverses the
--- bytes; one section runs lua-crypto's real key end to end.

local T = require("testlib")
local deferred = require("deferred")
local crypto = require("crypto")

require("lib.utils")
require("drivers-common-public.global.lib")

local Aes = require("tplink.aes")
local Smart = require("tplink.smart")

if not C4.SHIM_HAS_CRYPTO then
  print("SKIP: no crypto backend in shim (run under LuaJIT with CommonCrypto/libcrypto)")
  os.exit(0)
end

local USERNAME = "user@example.com"
local PASSWORD = "secretpassword"

-- python: base64(sha1(x).hexdigest()) and base64(x)
local USERNAME_V2 = "NjNhNzEwNTY5MjYxYTI0YjM3NjYyNzViNzAwMGNlOGQ3YjMyZTJmNw=="
local PASSWORD_V2 = "ZWRiZDE4ODdlNzcyZTEzYzI1MWY2ODhhNWYxMGMxZmZiYjY3OTYwZA=="
local PASSWORD_V1 = "c2VjcmV0cGFzc3dvcmQ="

local CIPHER = {
  return_encoding = "NONE",
  key_encoding = "NONE",
  iv_encoding = "NONE",
  data_encoding = "NONE",
  padding = true,
}

local STAND_IN_PEM = "-----BEGIN PUBLIC KEY-----\nU1RBTkRJTg==\n-----END PUBLIC KEY-----\n"

local realKeyPair = Aes.newKeyPair
local keyPairs = 0
local function standInKeyPair()
  keyPairs = keyPairs + 1
  return deferred.new():resolve({
    publicPem = STAND_IN_PEM,
    decrypt = function(data)
      return data:reverse()
    end,
  })
end
Aes.newKeyPair = standInKeyPair

local now = 1000000
function C4:GetTime()
  return now
end

--- Collects a deferred's outcome, firing timers until it settles (the real
--- key is made a slice per timer tick; the stand-in answers synchronously).
local function settle(d)
  local outcome = {}
  d:next(function(value)
    outcome.resolved = value
  end, function(err)
    outcome.rejected = err
  end)
  for _ = 1, 5000 do
    if outcome.resolved ~= nil or outcome.rejected ~= nil then
      break
    end
    ShimFireTimers()
  end
  return outcome
end

--- One DER element of `s` at `pos`: its body and the position after it.
local function derRead(s, pos)
  local length, start = s:byte(pos + 1), pos + 2
  if length >= 0x80 then
    local count = length - 0x80
    length = 0
    for i = 1, count do
      length = length * 256 + s:byte(pos + 1 + i)
    end
    start = start + count
  end
  return s:sub(start, start + length - 1), start + length
end

--- RSAES-PKCS1-v1_5 encryption to a "BEGIN PUBLIC KEY" PEM, as the device does it.
local function rsaEncrypt(pem, message)
  local bignum = crypto.bignum
  local der = C4:Base64Decode(pem:match("KEY%-%-%-%-%-\n(.-)\n%-%-%-%-%-END"))
  local spki = derRead(der, 1)
  local _, after = derRead(spki, 1)
  local bits = derRead(spki, after)
  local public = derRead(bits, 2)
  local n, nextPos = derRead(public, 1)
  local e = derRead(public, nextPos)
  local modulus = bignum.from_bytes(n)
  local k = bignum.byte_length(modulus)
  local padding = {}
  for i = 1, k - 3 - #message do
    padding[i] = string.char(1 + (i * 37) % 255)
  end
  local block = "\0\2" .. table.concat(padding) .. "\0" .. message
  return bignum.to_bytes(bignum.mod_exp(bignum.from_bytes(block), bignum.from_bytes(e), modulus), k)
end

--- A stand-in AES device.
--- @param opts table? lv (login version it takes, default 2), handshakeError,
---   timeoutCookie, info (get_device_info result), encrypt (to the handshake's
---   key, default the stand-in key's reversal).
local function standIn(opts)
  opts = opts or {}
  local device = {
    lv = opts.lv or 2,
    sessions = {},
    posts = 0,
    logins = {},
    urls = {},
    info = opts.info or {
      device_id = "abc",
      model = "HS220",
      type = "SMART.KASASWITCH",
      hw_ver = "4.6",
      fw_ver = "1.1.1 Build 240802",
      mac = "AA-BB-CC-DD-EE-FF",
      nickname = "S2l0Y2hlbg==",
      device_on = true,
      brightness = 51,
    },
    state = {},
  }
  local counter = 0

  local function reply(code, body, headers)
    return code, JSON:encode(body), headers or {}
  end

  function device:serve(url, data, headers)
    self.posts = self.posts + 1
    table.insert(self.urls, url)
    local request = JSON:decode(data)
    if request.method == "handshake" then
      self.handshakeKey = Select(request, "params", "key")
      if opts.handshakeError then
        return reply(200, { error_code = opts.handshakeError })
      end
      counter = counter + 1
      local id = "SESSION" .. counter
      local material = string.rep(string.char(counter), 16) .. string.rep(string.char(counter + 100), 16)
      self.sessions[id] = { key = material:sub(1, 16), iv = material:sub(17, 32) }
      local cookies = { "TP_SESSIONID=" .. id .. ";TIMEOUT=" .. tostring(opts.timeoutCookie or 1440) }
      return reply(200, {
        error_code = 0,
        result = {
          key = C4:Base64Encode(opts.encrypt and opts.encrypt(self.handshakeKey, material) or material:reverse()),
        },
      }, { ["Set-Cookie"] = cookies })
    end
    if request.method ~= "securePassthrough" then
      return reply(200, { error_code = -1 })
    end
    local id = string.match(headers.Cookie or "", "TP_SESSIONID=([^;]+)")
    local session = self.sessions[id or ""]
    if session == nil or session.expired then
      return reply(200, { error_code = 9999 })
    end
    local inner =
      JSON:decode(C4:Decrypt("AES-128-CBC", session.key, session.iv, C4:Base64Decode(request.params.request), CIPHER))
    local answer
    if inner.method == "login_device" then
      table.insert(self.logins, inner)
      local field = self.lv == 2 and "password2" or "password"
      local want = self.lv == 2 and PASSWORD_V2 or PASSWORD_V1
      if inner.params.username == USERNAME_V2 and inner.params[field] == want and inner.request_time_milis then
        session.token = "TOKEN" .. id
        answer = { error_code = 0, result = { token = session.token } }
      else
        answer = { error_code = -1501 }
      end
    elseif session.token == nil or not string.find(url, "token=" .. session.token, 1, true) then
      answer = { error_code = 9999 }
    elseif inner.method == "get_device_info" then
      answer = { error_code = 0, result = self.info }
    elseif inner.method == "set_device_info" then
      for k, v in pairs(inner.params) do
        self.info[k] = v
      end
      answer = { error_code = 0 }
    else
      answer = { error_code = -1, method = inner.method }
    end
    local wrapped = C4:Base64Encode(C4:Encrypt("AES-128-CBC", session.key, session.iv, JSON:encode(answer), CIPHER))
    return reply(200, { error_code = 0, result = { response = wrapped } })
  end

  function urlDo(_, url, data, headers, callback)
    local code, body, responseHeaders = device:serve(url, data or "", headers or {})
    local ok, decoded = pcall(JSON.decode, JSON, body)
    callback(nil, code, responseHeaders, ok and decoded or body, nil, url)
  end
  return device
end

local function transport()
  local aes = Aes:new()
  aes:configure({ ip = "10.0.0.5", username = USERNAME, password = PASSWORD })
  return aes
end

---------------------------------------------------------------------------
T.section("handshake, login and a request")
---------------------------------------------------------------------------

do
  local device = standIn()
  local aes = transport()
  local outcome = settle(aes:request({ method = "get_device_info", params = {} }))
  T.eq("the device's answer", Select(outcome, "resolved", "result", "model"), "HS220")
  T.truthy("connected", aes:isConnected())
  T.eq("the public key went as one PEM line", device.handshakeKey, STAND_IN_PEM)
  T.eq("one login", #device.logins, 1)
  T.eq("its username hash", device.logins[1].params.username, USERNAME_V2)
  T.eq("its v2 password hash", device.logins[1].params.password2, PASSWORD_V2)
  T.eq("handshake and login go to /app", device.urls[1], "http://10.0.0.5/app")
  T.eq("the request goes with the token", device.urls[3], "http://10.0.0.5/app?token=TOKENSESSION1")

  local again = settle(aes:request({ method = "get_device_info", params = {} }))
  T.eq("a second request reuses the session", Select(again, "resolved", "error_code"), 0)
  T.eq("with no new handshake", device.posts, 4)
end

---------------------------------------------------------------------------
T.section("a device on login version 1")
---------------------------------------------------------------------------

do
  local device = standIn({ lv = 1 })
  local aes = transport()
  local outcome = settle(aes:connect())
  T.truthy("connects", outcome.resolved)
  T.eq("after one refused v2 login", #device.logins, 2)
  T.eq("the v1 password", device.logins[2].params.password, PASSWORD_V1)
  T.eq("on a new handshake", keyPairs >= 2, true)

  aes:reset()
  local before = #device.logins
  settle(aes:connect())
  T.eq("the next session logs in at v1 straight away", #device.logins, before + 1)
end

---------------------------------------------------------------------------
T.section("a refused account is not tried again until it changes")
---------------------------------------------------------------------------

do
  local device = standIn()
  local aes = Aes:new()
  aes:configure({ ip = "10.0.0.5", username = USERNAME, password = "wrong" })
  local outcome = settle(aes:connect())
  T.truthy("refused", Select(outcome, "rejected", "refused"))
  T.contains("says to check the account", Select(outcome, "rejected", "error"), "check TP-Link Username and Password")
  T.eq("both login versions tried", #device.logins, 2)

  local posts = device.posts
  settle(aes:connect())
  T.eq("no login while the account is unchanged", device.posts, posts)

  aes:configure({ password = PASSWORD })
  T.truthy("a changed password connects", settle(aes:connect()).resolved)
end

---------------------------------------------------------------------------
T.section("a session the device ends is started again")
---------------------------------------------------------------------------

do
  local device = standIn()
  local aes = transport()
  settle(aes:connect())
  device.sessions.SESSION1.expired = true
  local outcome = settle(aes:request({ method = "get_device_info", params = {} }))
  T.eq("the request still answers", Select(outcome, "resolved", "result", "model"), "HS220")
  T.eq("on a new session", aes._cookie, "TP_SESSIONID=SESSION2")
end

do
  local device = standIn({ timeoutCookie = 1500 })
  local aes = transport()
  settle(aes:connect())
  now = now + (1500 - 1200) * 1000
  settle(aes:request({ method = "get_device_info", params = {} }))
  T.eq("a session near its TIMEOUT is renewed before the request", aes._cookie, "TP_SESSIONID=SESSION2")
  T.eq("without a refused request first", device.posts, 5)
end

---------------------------------------------------------------------------
T.section("a refused handshake keeps the device's error code")
---------------------------------------------------------------------------

do
  standIn({ handshakeError = 1003 })
  local outcome = settle(transport():connect())
  T.eq("its code", Select(outcome, "rejected", "errorCode"), 1003)
  T.falsy("not an account refusal", Select(outcome, "rejected", "refused"))
end

---------------------------------------------------------------------------
T.section("lua-crypto's RSA key, made once and shared")
---------------------------------------------------------------------------

do
  Aes.newKeyPair = realKeyPair
  local device = standIn({ encrypt = rsaEncrypt })
  local outcome = settle(transport():request({ method = "get_device_info", params = {} }))
  T.eq("the device's answer", Select(outcome, "resolved", "result", "model"), "HS220")
  T.truthy(
    "a one-line PEM",
    device.handshakeKey:match("^%-%-%-%-%-BEGIN PUBLIC KEY%-%-%-%-%-\n[%w+/=]+\n%-%-%-%-%-END PUBLIC KEY%-%-%-%-%-\n$")
  )
  local first = device.handshakeKey
  settle(transport():connect())
  T.eq("a second transport hands over the same key", device.handshakeKey, first)
  Aes.newKeyPair = standInKeyPair
end

---------------------------------------------------------------------------
T.section("the SMART schema over AES: an HS220 dimmer")
---------------------------------------------------------------------------

do
  local device = standIn()
  local smart = Smart:new(transport())
  local outcome = settle(smart:request({ system = { get_sysinfo = {} } }))
  T.eq("read as on", Select(outcome, "resolved", "system", "get_sysinfo", "relay_state"), 1)
  settle(smart:request({ system = { set_relay_state = { state = 0 } } }))
  T.eq("switched off through set_device_info", device.info.device_on, false)
end

T.finish()
