-- The TP-Link Outlet driver reaching its device: connect attempts and their protocol fallbacks, and following
-- the device across a protocol change or a DHCP move.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_outlet_connect.lua

local T = require("testlib")

require("c4_shim")

--- The TP-Link Outlet driver's connect attempts: one replaced by another, or a
--- poll or a write from before it, does nothing when its answer comes in, the
--- poll timer starts no second attempt while one is probing, and a KLAP login
--- the device refuses goes on to TPAP.
---
--- The transports are stand-ins that hold every request until the test
--- answers it, as a device that takes its time does.
do
  local deferred = require("deferred")
  local persist = require("lib.persist")

  -- From this file: make test runs at the repo root, run_test.sh in test/.
  local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

  --- Every request made and not yet answered, oldest first.
  local held = {}

  --- Handshakes begun, by transport kind.
  local connects = { klap = 0, legacy = 0, tpap = 0, aes = 0 }

  --- Times a transport was configured, as each connect attempt does.
  local configures = 0

  local Transport = {}
  Transport.__index = Transport

  function Transport:configure(config)
    configures = configures + 1
    self.ip = config.ip
  end

  function Transport:reset() end

  --- Holds a request until the test answers it.
  --- @return table d
  function Transport:_hold(request)
    local d = deferred.new()
    held[#held + 1] = { kind = self.kind, ip = self.ip, request = request, d = d }
    return d
  end

  function Transport:connect()
    connects[self.kind] = connects[self.kind] + 1
    return self:_hold({ handshake = true })
  end

  function Transport:request(request)
    return self:_hold(request)
  end

  package.loaded["tplink.klap"] = {
    new = function()
      return setmetatable({ kind = "klap" }, Transport)
    end,
  }
  package.loaded["tplink.legacy"] = {
    new = function()
      return setmetatable({ kind = "legacy" }, Transport)
    end,
  }
  package.loaded["tplink.tpap"] = {
    new = function()
      return setmetatable({ kind = "tpap" }, Transport)
    end,
    discover = function(ip)
      local d = deferred.new()
      held[#held + 1] = { kind = "tpap", ip = ip, request = { discover = true }, d = d }
      return d
    end,
    supports = function(info)
      return info.tls == 0 and info.pake[1] == 2
    end,
  }
  package.loaded["tplink.aes"] = {
    new = function()
      return setmetatable({ kind = "aes" }, Transport)
    end,
  }
  -- Loaded unprocessed, OnDriverInit runs both sides of --#ifdef DRIVERCENTRAL.
  package.loaded["cloud-client-byte"] = true

  --- The oldest held request of this kind, taken off the list.
  --- @param kind string "klap", "legacy", "tpap" or "aes"
  --- @param what? string "handshake", "discover", "smart", "sysinfo" or "write"
  local function take(kind, what)
    for i, h in ipairs(held) do
      local is = (what == "handshake" and h.request.handshake)
        or (what == "discover" and h.request.discover)
        or (what == "write" and Select(h.request, "system", "set_relay_state") ~= nil)
        or (what == "smart" and h.request.method ~= nil)
        or (what == "sysinfo" and Select(h.request, "system", "get_sysinfo") ~= nil)
        or what == nil
      if h.kind == kind and is then
        table.remove(held, i)
        return h
      end
    end
    error("nothing held for " .. kind .. " " .. tostring(what), 2)
  end

  --- A get_sysinfo answer from the device with this MAC.
  local function sysinfo(mac, relay)
    return {
      system = {
        get_sysinfo = { err_code = 0, model = "ZX100(US)", alias = "Lamp", mac = mac, relay_state = relay or 0 },
      },
    }
  end

  --- The events fired, by name.
  local EVENTS =
    { [1] = "Output 1 Turned On", [51] = "Output 1 Turned Off", [100] = "Connected", [101] = "Disconnected" }
  local fired = {}
  function C4:FireEventByID(id)
    fired[#fired + 1] = EVENTS[id] or id
  end

  -- Not an OS that can search for a lost device: this suite is about attempts.
  function C4:GetVersionInfo()
    return { version = "3.3.0.0-res" }
  end

  local config = C4.GetDriverConfigInfo
  function C4:GetDriverConfigInfo(section)
    if section == "minimum_os_version" then
      return "3.3.0"
    end
    return config(self, section)
  end

  function C4:UpdateProperty(name, value)
    Properties[name] = value
  end

  Properties = {
    ["Driver Status"] = "",
    ["Driver Version"] = "",
    ["IP Address"] = "192.0.2.10",
    ["Protocol"] = "Auto",
    ["TP-Link Username"] = "",
    ["TP-Link Password"] = "",
    ["Poll Rate (Seconds)"] = "5",
    ["Energy Poll Rate (Seconds)"] = "0",
    ["Model"] = "",
    ["Device Name"] = "",
    ["MAC Address"] = "",
    ["Firmware"] = "",
    ["WiFi RSSI"] = "",
  }

  dofile(HERE .. "/../drivers/tplink_outlet/driver.lua")
  ShimLateInit()

  --- Set a property as Composer does.
  local function set(name, value)
    Properties[name] = value
    OnPropertyChanged(name)
  end

  --- Drop every held request, answered or not.
  local function clear()
    for i = #held, 1, -1 do
      held[i] = nil
    end
  end

  --- Refuse the KLAP login held, as a device with Third-Party Compatibility off.
  --- @param code? integer The HTTP status, 403 unless given.
  local function refuseKlap(code)
    code = code or 403
    take("klap", "handshake").d:reject({
      error = "Klap: device refused the handshake (HTTP " .. code .. ")",
      code = code,
    })
  end

  local OFFERED = { port = 80, tls = 0, pake = { 2 } }
  local REFUSED = "TPAP: the TP-Link account password was refused; change TP-Link Password to try again"

  T.section("the poll timer starts no second attempt while one is probing")
  do
    T.eq("the first attempt probes the legacy port", Properties["Driver Status"], "Connecting (Legacy)...")
    ShimFireTimers()
    ShimFireTimers()
    T.eq("its probe is the only one", #held, 1)
    take("legacy", "sysinfo").d:reject({ error = "no answer" })
    T.eq(
      "it fails",
      Properties["Driver Status"],
      "Disconnected: no answer (set TP-Link credentials if this device is on KLAP firmware)"
    )
    ShimFireTimers()
    T.eq("the next tick tries again", #held, 1)
    T.eq(
      "keeping the reason the last attempt failed for",
      Properties["Driver Status"],
      "Disconnected: no answer (set TP-Link credentials if this device is on KLAP firmware)"
    )
    take("legacy", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0A"))
    T.eq("and connects", Properties["Driver Status"], "Connected (Legacy)")
    T.eq("firing Connected", fired[#fired], "Connected")
  end

  T.section("an attempt replaced by another does nothing when it fails")
  do
    fired = {}
    set("TP-Link Username", "user@example.com")
    local first = take("legacy", "sysinfo")
    set("TP-Link Password", "not-a-password")
    T.eq("the account in full is tried over KLAP", Properties["Driver Status"], "Connecting (KLAP)...")
    take("klap", "handshake").d:resolve()
    take("klap", "smart").d:resolve({ error_code = -1 })
    take("klap", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0A"))
    T.eq("which connects", Properties["Driver Status"], "Connected (KLAP)")
    first.d:reject({ error = "Legacy: request timed out (no response on UDP 9999)" })
    T.eq("the replaced attempt's probe failing leaves it connected", Properties["Driver Status"], "Connected (KLAP)")
    T.eq("and fires nothing", fired, {})
  end

  T.section("a poll from before an IP Address edit does nothing when it is answered")
  do
    fired = {}
    set("Protocol", "Legacy")
    take("legacy", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0A"))
    EC.RefreshNow()
    local poll = take("legacy", "sysinfo")
    set("IP Address", "192.0.2.20")
    poll.d:resolve(sysinfo("02:00:00:00:00:0A", 1))
    T.eq("the old device's answer is not taken", persist:get("discovery_mac"), nil)
    T.eq("nor its output's state", fired, {})
    local probe = take("legacy", "sysinfo")
    T.eq("the new address is probed", probe.ip, "192.0.2.20")
    probe.d:resolve(sysinfo("02:00:00:00:00:0B"))
    T.eq("and its device followed", persist:get("discovery_mac"), "02:00:00:00:00:0B")
    T.eq("connected there", Properties["Driver Status"], "Connected (Legacy)")
    T.eq("with IP Address as it was set", Properties["IP Address"], "192.0.2.20")
  end

  T.section("a write from before a reconnect does nothing when it fails")
  do
    fired = {}
    EC.Turn_Output_On({ Output = "1" })
    local write = take("legacy")
    EC.Reconnect()
    take("legacy", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0B"))
    write.d:reject({ error = "Legacy: connection reset" })
    T.eq("the device stays connected", Properties["Driver Status"], "Connected (Legacy)")
    T.eq("with no event", fired, {})
  end

  T.section("a poll sent before a write does not undo it")
  do
    clear()
    fired = {}
    EC.RefreshNow()
    local poll = take("legacy", "sysinfo")
    EC.Turn_Output_On({ Output = "1" })
    take("legacy", "write").d:resolve({ system = { set_relay_state = { err_code = 0 } } })
    T.eq("the write's answer turns the output on", fired, { "Output 1 Turned On" })
    poll.d:resolve(sysinfo("02:00:00:00:00:0B", 0))
    T.eq("the older poll's off is not taken", fired, { "Output 1 Turned On" })
    EC.RefreshNow()
    take("legacy", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0B", 1))
    T.eq("and the next poll agrees", fired, { "Output 1 Turned On" })
  end

  T.section("with no IP Address the poll timer does not try to connect")
  do
    clear()
    set("IP Address", "")
    T.eq("it says what to set", Properties["Driver Status"], "Set the IP Address property")
    local before = configures
    ShimFireTimers()
    ShimFireTimers()
    T.eq("and tries nothing on each poll", configures, before)
    T.eq("nor sends anything", #held, 0)
    set("IP Address", "192.0.2.20")
    take("legacy", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0B"))
    T.eq("an address set connects", Properties["Driver Status"], "Connected (Legacy)")
  end

  T.section("a KLAP login refused with 403 or 500 goes on to TPAP, and connects over it")
  do
    set("Protocol", "Auto")
    for _, code in ipairs({ 403, 500 }) do
      if code ~= 403 then
        EC.Reconnect()
      end
      refuseKlap(code)
      T.eq("HTTP " .. code .. ": TPAP is tried", Properties["Driver Status"], "Connecting (TPAP)...")
      take("tpap", "discover").d:resolve(OFFERED)
      take("tpap", "handshake").d:resolve()
      take("tpap", "smart").d:resolve({ error_code = -1 })
      take("tpap", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0B"))
      T.eq("HTTP " .. code .. ": connected over it", Properties["Driver Status"], "Connected (TPAP)")
    end
  end

  T.section("a device that uses neither TPAP nor AES is tried on the legacy protocol")
  do
    EC.Reconnect()
    refuseKlap()
    take("tpap", "discover").d:resolve(nil)
    T.eq("AES is tried", Properties["Driver Status"], "Connecting (AES)...")
    take("aes", "handshake").d:reject({ error = "AES: request failed" })
    T.eq("the legacy protocol is tried", Properties["Driver Status"], "Connecting (Legacy)...")
    take("legacy", "sysinfo").d:resolve(sysinfo("02:00:00:00:00:0B"))
    T.eq("and connects", Properties["Driver Status"], "Connected (Legacy)")
  end

  T.section("a device that does not answer KLAP is tried over AES, and connects over it")
  do
    clear()
    EC.Reconnect()
    take("klap", "handshake").d:reject({ error = "Klap: request failed" })
    T.eq("AES is tried", Properties["Driver Status"], "Connecting (AES)...")
    take("aes", "handshake").d:resolve()
    take("aes", "smart").d:resolve({ error_code = 0, result = { device_on = true, mac = "02:00:00:00:00:0B" } })
    take("aes", "smart").d:resolve({ error_code = -1 })
    T.eq("connected over it", Properties["Driver Status"], "Connected (AES)")
  end

  T.section("an account refused over AES ends the attempt with its reason")
  do
    clear()
    EC.Reconnect()
    take("klap", "handshake").d:reject({ error = "Klap: request failed" })
    take("aes", "handshake").d:reject({ error = "AES: the device refused the TP-Link account", refused = true })
    T.eq(
      "its reason is shown",
      Properties["Driver Status"],
      "Disconnected: AES: the device refused the TP-Link account"
    )
    T.eq("and nothing else goes out", #held, 0)
  end

  T.section("a device that answers AES with 1003 is tried over TPAP, then legacy")
  do
    clear()
    EC.Reconnect()
    take("klap", "handshake").d:reject({ error = "Klap: request failed" })
    take("aes", "handshake").d:reject({ error = "AES: the device refused the handshake (error 1003)", errorCode = 1003 })
    T.eq("TPAP is tried", Properties["Driver Status"], "Connecting (TPAP)...")
    take("tpap", "discover").d:resolve(nil)
    T.eq("then legacy", Properties["Driver Status"], "Connecting (Legacy)...")
    take("legacy", "sysinfo").d:reject({ error = "no response" })
    T.eq(
      "each reason is shown",
      Properties["Driver Status"],
      "Disconnected: KLAP: Klap: request failed / AES: AES: the device refused the handshake (error 1003) / Legacy: no response"
    )
  end

  T.section("a login TPAP cannot make, a refused password or a lock ends the attempt with TPAP's reason")
  do
    local cases = {
      {
        "a login it does not support",
        function()
          take("tpap", "discover").d:resolve({ port = 443, tls = 1, pake = { 2 } })
        end,
        "Disconnected: the device asks for a login this driver does not support yet;"
          .. " turn on Third-Party Compatibility in the Tapo or Kasa app",
      },
      {
        "a refused password",
        function()
          take("tpap", "discover").d:resolve(OFFERED)
          take("tpap", "handshake").d:reject({ error = REFUSED, refused = true })
        end,
        "Disconnected: " .. REFUSED,
      },
      {
        "a lock",
        function()
          take("tpap", "discover").d:reject({ error = "TPAP: the device is locked after failed logins", locked = 30 })
        end,
        "Disconnected: TPAP: the device is locked after failed logins",
      },
    }
    for _, case in ipairs(cases) do
      clear()
      EC.Reconnect()
      refuseKlap()
      case[2]()
      T.eq(case[1] .. ": its reason is shown", Properties["Driver Status"], case[3])
      T.eq(case[1] .. ": and no legacy probe goes out", #held, 0)
    end
  end

  T.section("TPAP without the account says so")
  do
    clear()
    set("Protocol", "TPAP")
    take("tpap", "discover")
    set("TP-Link Password", "")
    T.eq(
      "it says what to set",
      Properties["Driver Status"],
      "Set the TP-Link Username and Password properties (required for TPAP)"
    )
    T.eq("and asks nothing", #held, 0)
    set("TP-Link Password", "not-a-password")
    set("Protocol", "Auto")
  end

  T.section("a TPAP probe replaced by another does nothing when it is answered")
  do
    clear()
    EC.Reconnect()
    refuseKlap()
    local discover = take("tpap", "discover")
    EC.Reconnect()
    local logins = connects.tpap
    discover.d:resolve(OFFERED)
    T.eq("no login follows", connects.tpap, logins)
    T.eq("the new attempt is the one shown", Properties["Driver Status"], "Connecting (KLAP)...")
  end

  T.section("a probe answered after the driver is removed does nothing")
  do
    clear()
    EC.Reconnect()
    local probe = take("klap", "handshake")
    OnDriverDestroyed()
    probe.d:reject({ error = "Klap: connection reset" })
    T.eq("its status is left as it was", Properties["Driver Status"], "Connecting (KLAP)...")
  end
end

--- The TP-Link Outlet driver follows its device: to a new protocol when a
--- firmware update, a rollback or a reset changes it, and to a new address
--- when DHCP moves it. It controls nothing that answers at the address with
--- another MAC, and a hand edit of IP Address follows whatever answers there.
---
--- The network is a stand-in: each device has an address, a MAC and the
--- protocol it speaks, and a transport reaches the device at the address it
--- is configured with. The controller's server and broadcast calls are
--- stand-ins too; a test hands the listener what the devices send back.
do
  -- The driver, modules, timers, store and variables the part above left, cleared: this part starts as a
  -- fresh install, as its own process did.
  OnDriverDestroyed()
  T.unload("^lib%.", "^tplink%.")
  ShimRestartDirector()
  for _, key in ipairs({ "ButtonColorsSeeded", "ConnectionBindings", "Values", "discovery_mac" }) do
    C4:PersistDeleteValue(key)
  end
  local deferred = require("deferred")
  local cipher = require("tplink.kasa-cipher")

  -- From this file: make test runs at the repo root, run_test.sh in test/.
  local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

  local PLUG = { mac = "02-00-00-00-00-0A", protocol = "legacy", relay = 0 }
  local OTHER = { mac = "02-00-00-00-00-0B", protocol = "legacy", relay = 1 }

  --- Devices by address, and each relay state set, as { address, state }.
  local network = { ["192.0.2.10"] = PLUG }
  local switched = {}

  local Transport = {}
  Transport.__index = Transport

  function Transport:configure(config)
    if config.ip ~= self.ip then
      self.ip = config.ip
      self.session = false
    end
  end

  function Transport:reset()
    self.session = false
  end

  function Transport:connect()
    local device = network[self.ip]
    if self.kind == "klap" and device ~= nil and device.protocol == "klap" then
      self.session = true
      return deferred.new():resolve()
    end
    return deferred.new():reject({ error = self.kind == "aes" and "AES: no answer" or "KLAP: no answer" })
  end

  function Transport:request(request)
    local device = network[self.ip]
    local reached = device ~= nil
      and ((self.kind == "legacy" and device.protocol == "legacy") or (self.session and device.protocol == "klap"))
    if not reached then
      return deferred.new():reject({ error = "no answer" })
    end
    if request.method == "get_device_info" then
      -- Not a SMART device: the driver goes on to the Kasa command set.
      return deferred.new():resolve({ error_code = -1 })
    end
    local set = Select(request, "system", "set_relay_state")
    if set then
      device.relay = set.state
      switched[#switched + 1] = { self.ip, set.state }
      return deferred.new():resolve({ system = { set_relay_state = { err_code = 0 } } })
    end
    if Select(request, "system", "get_sysinfo") then
      return deferred.new():resolve({
        system = {
          get_sysinfo = {
            err_code = 0,
            model = "ZX100(US)",
            alias = "Lamp",
            mac = device.mac,
            relay_state = device.relay,
          },
        },
      })
    end
    return deferred.new():resolve({})
  end

  package.loaded["tplink.klap"] = {
    new = function()
      return setmetatable({ kind = "klap" }, Transport)
    end,
  }
  package.loaded["tplink.aes"] = {
    new = function()
      return setmetatable({ kind = "aes" }, Transport)
    end,
  }
  package.loaded["tplink.legacy"] = {
    new = function()
      return setmetatable({ kind = "legacy" }, Transport)
    end,
  }
  -- Loaded unprocessed, OnDriverInit runs both sides of --#ifdef DRIVERCENTRAL.
  package.loaded["cloud-client-byte"] = true

  --- Listeners open, by port, and the broadcasts sent.
  local servers, broadcasts = {}, 0

  function C4:CreateServer(port, _, _, identifier)
    servers[port] = identifier
    return true
  end

  function C4:DestroyServer(port)
    servers[port] = nil
  end

  function C4:SendBroadcast()
    broadcasts = broadcasts + 1
  end

  function C4:GetVersionInfo()
    return { version = "4.3.0.766029-res" }
  end

  local config = C4.GetDriverConfigInfo
  function C4:GetDriverConfigInfo(section)
    if section == "minimum_os_version" then
      return "3.3.0"
    end
    return config(self, section)
  end

  function C4:UpdateProperty(name, value)
    Properties[name] = value
  end

  Properties = {
    ["Driver Status"] = "",
    ["Driver Version"] = "",
    ["IP Address"] = "192.0.2.10",
    ["Protocol"] = "Auto",
    ["TP-Link Username"] = "user@example.com",
    ["TP-Link Password"] = "not-a-password",
    ["Poll Rate (Seconds)"] = "5",
    ["Energy Poll Rate (Seconds)"] = "0",
    ["Model"] = "",
    ["Device Name"] = "",
    ["MAC Address"] = "",
    ["Firmware"] = "",
    ["WiFi RSSI"] = "",
  }

  dofile(HERE .. "/../drivers/tplink_outlet/driver.lua")
  ShimLateInit()

  --- Every device on the network answers the open listener, each on the port of
  --- the protocol it speaks.
  local function devicesAnswer()
    local _, identifier = next(servers)
    for address, device in pairs(network) do
      if device.protocol == "legacy" then
        local sysinfo = { system = { get_sysinfo = { mac = device.mac } } }
        OnServerDataIn(1, cipher.scramble(JSON:encode(sysinfo)), address, "9999", identifier)
      else
        local json = JSON:encode({ error_code = 0, result = { mac = device.mac } })
        OnServerDataIn(1, string.rep("\0", 16) .. json, address, "20002", identifier)
      end
    end
  end

  --- Polls the device n times, as its poll timer does.
  local function poll(n)
    for _ = 1, n do
      EC.RefreshNow()
    end
  end

  T.section("the driver learns the device's MAC when it connects")
  do
    T.eq("connected", Properties["Driver Status"], "Connected (Legacy)")
    T.eq("its MAC kept", require("lib.persist"):get("discovery_mac"), "02:00:00:00:00:0A")
  end

  T.section("a restart keeps the device's MAC")
  do
    ShimRestartDirector()
    dofile(HERE .. "/../drivers/tplink_outlet/driver.lua")
    ShimLateInit()
    T.eq("kept", require("lib.persist"):get("discovery_mac"), "02:00:00:00:00:0A")
    T.eq("and the device connects", Properties["Driver Status"], "Connected (Legacy)")
  end

  T.section("a firmware update that moves the device to KLAP is followed")
  do
    PLUG.protocol = "klap"
    poll(2)
    T.eq("two missed polls keep it connected", Properties["Driver Status"], "Connected (Legacy)")
    poll(1)
    T.eq("the third marks it disconnected", Properties["Driver Status"], "Disconnected: no answer")
    ShimFireTimers()
    T.eq("and detects its protocol again", Properties["Driver Status"], "Connected (KLAP)")
    T.eq("with no search for its address", broadcasts, 0)
  end

  T.section("a rollback to the legacy protocol is followed")
  do
    PLUG.protocol = "legacy"
    poll(3)
    ShimFireTimers()
    T.eq("connected again", Properties["Driver Status"], "Connected (Legacy)")
  end

  T.section("a device DHCP moves to a new address is found there by its MAC")
  do
    network["192.0.2.10"], network["192.0.2.20"] = nil, PLUG
    poll(3)
    ShimFireTimers()
    T.truthy("detection at the old address fails and a search starts", next(servers))
    devicesAnswer()
    T.eq("IP Address follows the device", Properties["IP Address"], "192.0.2.20")
    T.eq("and it connects there", Properties["Driver Status"], "Connected (Legacy)")
    EC.Turn_Output_On({ Output = "1" })
    T.eq("commands go to the new address", switched, { { "192.0.2.20", 1 } })
    switched = {}
  end

  T.section("another device at the address is not controlled, and the device is looked for")
  do
    network["192.0.2.20"] = OTHER
    poll(1)
    T.eq("Driver Status says so", Properties["Driver Status"], "Looking for the device on the network...")
    EC.Turn_Output_Off({ Output = "1" })
    T.eq("a command reaches neither device", switched, {})
    devicesAnswer()
    T.eq("its answer is not taken for the device's", Properties["IP Address"], "192.0.2.20")
    for _ = 1, 4 do
      ShimFireTimers()
    end
    T.eq(
      "with the search over, the reason shows",
      Properties["Driver Status"],
      "Disconnected: a different device is at 192.0.2.20; looking for this one"
    )
    network["192.0.2.30"] = PLUG
    ShimFireTimers()
    devicesAnswer()
    T.eq("the device found again later", Properties["IP Address"], "192.0.2.30")
    T.eq("connected", Properties["Driver Status"], "Connected (Legacy)")
  end

  T.section("a hand edit of IP Address follows whatever device answers there")
  do
    Properties["IP Address"] = "192.0.2.20"
    OnPropertyChanged("IP Address")
    T.eq("the other device is taken", Properties["Driver Status"], "Connected (Legacy)")
    T.eq("and its MAC kept", require("lib.persist"):get("discovery_mac"), "02:00:00:00:00:0B")
    EC.Turn_Output_Off({ Output = "1" })
    T.eq("and controlled", switched, { { "192.0.2.20", 0 } })
  end
end

T.finish()
