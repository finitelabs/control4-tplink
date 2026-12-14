-- The TP-Link Outlet driver's side of the drivers bound to its outputs: what a TP-Link Light and a relay
-- driver are told on a bind, on a request for state, on a change at the plug and when the plug goes offline,
-- and what their commands do.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_outlet_connections.lua

local T = require("testlib")

require("c4_shim")

--- The TP-Link Outlet driver's side of its connection to a TP-Link Light: what
--- the light is told on a bind, on REFRESH_STATE, on a change at the plug and
--- when the plug goes offline, and what an ENTITY_COMMAND does.
---
--- The plug is a stand-in on the legacy port that keeps its own relay state
--- and answers at once when it is reachable.
do
  local deferred = require("deferred")
  local bindings = require("lib.bindings")
  local constants = require("constants")

  -- From this file: make test runs at the repo root, run_test.sh in test/.
  local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

  --- The plug: its relay (0 or 1), whether it answers, and each state it is set to.
  local plug = { relay = 0, reachable = true, set = {} }

  local Transport = {}
  Transport.__index = Transport

  function Transport:configure() end

  function Transport:reset() end

  function Transport:connect()
    return deferred.new()
  end

  function Transport:request(request)
    if not plug.reachable then
      return deferred.new():reject({ error = "no answer" })
    end
    local set = Select(request, "system", "set_relay_state")
    if set then
      plug.relay = set.state
      plug.set[#plug.set + 1] = set.state
      return deferred.new():resolve({ system = { set_relay_state = { err_code = 0 } } })
    end
    if Select(request, "system", "get_sysinfo") then
      return deferred.new():resolve({
        system = { get_sysinfo = { err_code = 0, model = "HS103", alias = "Lamp", relay_state = plug.relay } },
      })
    end
    -- No energy meter.
    return deferred.new():resolve({})
  end

  local function newTransport()
    return setmetatable({}, Transport)
  end

  package.loaded["tplink.klap"] = { new = newTransport }
  package.loaded["tplink.legacy"] = { new = newTransport }
  -- Loaded unprocessed, OnDriverInit runs both sides of --#ifdef DRIVERCENTRAL.
  package.loaded["cloud-client-byte"] = true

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
    ["IP Address"] = "192.0.2.24",
    ["Protocol"] = "Legacy",
    ["Poll Rate (Seconds)"] = "5",
    ["Model"] = "",
    ["Device Name"] = "",
    ["MAC Address"] = "",
    ["Firmware"] = "",
    ["WiFi RSSI"] = "",
  }

  dofile(HERE .. "/../drivers/tplink_outlet/driver.lua")

  --- Every message sent to the light connection, decoded as the light driver
  --- reads it: { command, entity, state }.
  local LIGHT
  local told = {}
  function SendToProxy(idBinding, strCommand, tParams)
    if idBinding == LIGHT then
      told[#told + 1] = {
        strCommand,
        DeserializeSafe(Select(tParams, "entity")),
        DeserializeSafe(Select(tParams, "state")),
      }
    end
  end

  --- The relay states set on the plug and the light messages since the last call.
  local function drain()
    local set, messages = plug.set, told
    plug.set, told = {}, {}
    return set, messages
  end

  --- What the light is told of the plug's output, on or off.
  local function update(on)
    return { "UPDATE_STATE", { supported_color_modes = { constants.LightColorMode.COLOR_MODE_ON_OFF } }, { state = on } }
  end

  --- Send a command to the light connection as the bound light driver would.
  local function command(strCommand, body)
    ReceivedFromProxy(LIGHT, strCommand, { body = body and SerializeSafe(body) or nil })
  end

  ShimLateInit()
  LIGHT = bindings:getDynamicBinding("light", "output_1").bindingId
  drain()

  T.section("a bind tells the light the output's state, as an on/off light")
  do
    OnBindingChanged(LIGHT, "TPLINK_LIGHT", true, 900, 1)
    T.eq("off", select(2, drain()), { update(false) })
  end

  T.section("REFRESH_STATE tells it again")
  do
    command("REFRESH_STATE")
    local set, messages = drain()
    T.eq("nothing is set on the plug", set, {})
    T.eq("the state", messages, { update(false) })
  end

  T.section("a change at the plug reaches the light")
  do
    plug.relay = 1
    EC.RefreshNow()
    T.eq("on", select(2, drain()), { update(true) })
  end

  T.section("ENTITY_COMMAND with a state switches the output")
  do
    command("ENTITY_COMMAND", { has_state = true, state = false })
    local set, messages = drain()
    T.eq("the plug is switched off", set, { 0 })
    T.eq("and the light told", messages, { update(false) })
    command("ENTITY_COMMAND", { has_state = true, state = true })
    set, messages = drain()
    T.eq("and on", set, { 1 })
    T.eq("and the light told", messages, { update(true) })
    command("ENTITY_COMMAND", { brightness = 0.5 })
    set, messages = drain()
    T.eq("a command with no state sets nothing", set, {})
    T.eq("and tells nothing", messages, {})
  end

  T.section("a switch the plug does not answer is left to the poll")
  do
    plug.reachable = false
    command("ENTITY_COMMAND", { has_state = true, state = false })
    T.eq("the light is told nothing", select(2, drain()), {})
    T.eq("and the plug reads connected", Properties["Driver Status"], "Connected (Legacy)")
    plug.reachable = true
    EC.RefreshNow()
    drain()
  end

  T.section("the plug going offline disconnects the light at its third missed poll in a row")
  do
    plug.reachable = false
    EC.RefreshNow()
    EC.RefreshNow()
    T.eq("two missed polls tell the light nothing", select(2, drain()), {})
    EC.RefreshNow()
    T.eq("the third: UPDATE_DISCONNECT", select(2, drain()), { { "UPDATE_DISCONNECT" } })
    plug.reachable = true
    ShimFireTimers()
    T.eq("and its next answer tells the state", select(2, drain()), { update(true) })
  end

  T.section("while the plug is offline a bind or REFRESH_STATE tells the light nothing")
  do
    plug.reachable = false
    for _ = 1, 3 do
      EC.RefreshNow()
    end
    drain()
    command("REFRESH_STATE")
    T.eq("REFRESH_STATE", select(2, drain()), {})
    OnBindingChanged(LIGHT, "TPLINK_LIGHT", true, 900, 1)
    T.eq("a bind", select(2, drain()), {})
    plug.reachable = true
    ShimFireTimers()
    T.eq("the next answer still tells the state", select(2, drain()), { update(true) })
  end
end

--- The TP-Link Outlet driver's relay connection: what a bound relay driver is
--- told, and when.
---
--- CLOSED and OPENED fire the bound driver's programming, so they go out only
--- when an output changes. A bind, GET_STATE and the first poll after a start
--- get STATE_CLOSED or STATE_OPENED, which set the same state without firing
--- it, and nothing while the state is unknown.
---
--- The plug is a stand-in on the legacy port that keeps its own relay state
--- and answers at once when it is reachable.
do
  -- The driver, modules, timers and store the part above left, cleared.
  OnDriverDestroyed()
  T.unload("^lib%.", "^tplink%.")
  ShimRestartDirector()
  for _, key in ipairs({ "ButtonLinkColorsSeeded", "ConnectionBindings", "Values", "discovery_mac" }) do
    C4:PersistDeleteValue(key)
  end

  local deferred = require("deferred")
  local bindings = require("lib.bindings")
  local values = require("lib.values")

  -- From this file: make test runs at the repo root, run_test.sh in test/.
  local HERE = debug.getinfo(1, "S").source:match("^@(.*)/") or "."

  --- The plug: its relay (0 or 1), whether it answers, and each state it is set to.
  local plug = { relay = 0, reachable = false, set = {} }

  local Transport = {}
  Transport.__index = Transport

  function Transport:configure() end

  function Transport:reset() end

  function Transport:connect()
    return deferred.new()
  end

  function Transport:request(request)
    if not plug.reachable then
      return deferred.new()
    end
    local set = Select(request, "system", "set_relay_state")
    if set then
      plug.relay = set.state
      plug.set[#plug.set + 1] = set.state
      return deferred.new():resolve({ system = { set_relay_state = { err_code = 0 } } })
    end
    if Select(request, "system", "get_sysinfo") then
      return deferred.new():resolve({
        system = { get_sysinfo = { err_code = 0, model = "HS103", alias = "Lamp", relay_state = plug.relay } },
      })
    end
    -- No energy meter.
    return deferred.new():resolve({})
  end

  local function newTransport()
    return setmetatable({}, Transport)
  end

  package.loaded["tplink.klap"] = { new = newTransport }
  package.loaded["tplink.legacy"] = { new = newTransport }
  -- Loaded unprocessed, OnDriverInit runs both sides of --#ifdef DRIVERCENTRAL.
  package.loaded["cloud-client-byte"] = true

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
    ["IP Address"] = "192.0.2.24",
    ["Protocol"] = "Legacy",
    ["Poll Rate (Seconds)"] = "5",
    ["Model"] = "",
    ["Device Name"] = "",
    ["MAC Address"] = "",
    ["Firmware"] = "",
    ["WiFi RSSI"] = "",
  }

  -- As an earlier run left them: the relay connection, and the output off.
  local RELAY =
    bindings:getOrAddDynamicBinding("relay", "output_1", "CONTROL", true, "Output 1 Relay", "RELAY").bindingId
  values:update("Output 1 State", false, "BOOL")

  dofile(HERE .. "/../drivers/tplink_outlet/driver.lua")

  --- Every message sent to the relay connection, as { binding, command, type }.
  local told = {}
  function SendToProxy(idBinding, strCommand, _, strMessage)
    if idBinding == RELAY then
      told[#told + 1] = { idBinding, strCommand, strMessage }
    end
  end

  --- The relay states set on the plug and the relay messages since the last call.
  local function drain()
    local set, messages = plug.set, told
    plug.set, told = {}, {}
    return set, messages
  end

  --- Send a command to the relay connection as its bound driver would.
  local function command(strCommand, tParams)
    ReceivedFromProxy(RELAY, strCommand, tParams or {})
  end

  local function bind()
    OnBindingChanged(RELAY, "RELAY", true, 900, 1)
  end

  local function unbind()
    OnBindingChanged(RELAY, "RELAY", false, 900, 1)
  end

  --- The plug's own relay changes, and the driver polls it.
  local function switchAtPlug(relay)
    plug.relay = relay
    EC.RefreshNow()
  end

  T.section("before the plug first answers, the relay connection is told nothing")
  do
    OnDriverInit()
    bind()
    T.eq("a bind", select(2, drain()), {})
    command("GET_STATE")
    local set, messages = drain()
    T.eq("GET_STATE sets nothing on the plug", set, {})
    T.eq("GET_STATE", messages, {})
  end

  plug.reachable = true
  ShimLateInit()

  T.section("the first poll after a start tells a bound relay its state without firing programming")
  do
    T.eq("the first poll, matching the stored state", select(2, drain()), { { RELAY, "STATE_OPENED", "NOTIFY" } })
    EC.RefreshNow()
    T.eq("the next poll tells nothing", select(2, drain()), {})
  end

  T.section("a bind and GET_STATE tell the known state without firing programming")
  do
    bind()
    T.eq("bind while off", select(2, drain()), { { RELAY, "STATE_OPENED", "NOTIFY" } })
    command("GET_STATE")
    local set, messages = drain()
    T.eq("GET_STATE while off sets nothing on the plug", set, {})
    T.eq("GET_STATE while off", messages, { { RELAY, "STATE_OPENED", "NOTIFY" } })

    switchAtPlug(1)
    drain()
    bind()
    T.eq("bind while on", select(2, drain()), { { RELAY, "STATE_CLOSED", "NOTIFY" } })
    command("GET_STATE")
    set, messages = drain()
    T.eq("GET_STATE while on sets nothing on the plug", set, {})
    T.eq("GET_STATE while on", messages, { { RELAY, "STATE_CLOSED", "NOTIFY" } })

    unbind()
    T.eq("an unbind", select(2, drain()), {})
  end

  T.section("a change at the plug fires programming, a poll with no change does not")
  do
    switchAtPlug(0)
    T.eq("switched off at the plug", select(2, drain()), { { RELAY, "OPENED", "NOTIFY" } })
    switchAtPlug(0)
    T.eq("polled, still off", select(2, drain()), {})
    switchAtPlug(1)
    T.eq("switched on at the plug", select(2, drain()), { { RELAY, "CLOSED", "NOTIFY" } })
    switchAtPlug(1)
    T.eq("polled, still on", select(2, drain()), {})
  end

  T.section("other commands are ignored")
  do
    for _, unknown in ipairs({ "GET_RELAY_STATE", "QUERY", "FOO" }) do
      command(unknown)
    end
    local set, messages = drain()
    T.eq("nothing set on the plug", set, {})
    T.eq("nothing told", messages, {})
  end

  T.section("the switching commands switch the plug and fire programming on a change")
  do
    switchAtPlug(0)
    drain()
    for _, case in ipairs({
      { "ON", { 1 }, { { RELAY, "CLOSED", "NOTIFY" } } },
      { "ON", { 1 }, {} },
      { "OFF", { 0 }, { { RELAY, "OPENED", "NOTIFY" } } },
      { "OFF", { 0 }, {} },
      { "CLOSE", { 1 }, { { RELAY, "CLOSED", "NOTIFY" } } },
      { "OPEN", { 0 }, { { RELAY, "OPENED", "NOTIFY" } } },
      { "TOGGLE", { 1 }, { { RELAY, "CLOSED", "NOTIFY" } } },
      { "TOGGLE", { 0 }, { { RELAY, "OPENED", "NOTIFY" } } },
    }) do
      command(case[1])
      local set, messages = drain()
      T.eq(case[1] .. " sets the plug", set, case[2])
      T.eq(case[1] .. " tells", messages, case[3])
    end
  end

  T.section("TRIGGER closes the relay, and opens it again after TIME")
  do
    command("TRIGGER", { TIME = "500" })
    local set, messages = drain()
    T.eq("closes", set, { 1 })
    T.eq("tells CLOSED", messages, { { RELAY, "CLOSED", "NOTIFY" } })
    ShimFireTimers()
    set, messages = drain()
    T.eq("opens when the time is up", set, { 0 })
    T.eq("tells OPENED", messages, { { RELAY, "OPENED", "NOTIFY" } })

    command("TRIGGER")
    set, messages = drain()
    T.eq("with no TIME, closes", set, { 1 })
    T.eq("and tells CLOSED", messages, { { RELAY, "CLOSED", "NOTIFY" } })
    ShimFireTimers()
    set, messages = drain()
    T.eq("and stays closed", set, {})
    T.eq("telling nothing more", messages, {})
  end
end

T.finish()
