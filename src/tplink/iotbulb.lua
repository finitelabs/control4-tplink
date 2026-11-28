--- IOT-schema adapter for legacy TP-Link Kasa bulbs and light strips (KL/LB
--- series), and Kasa wall dimmers.
---
--- Kasa's original bulbs speak the legacy IOT JSON schema: capabilities and
--- the current `light_state` come from `system.get_sysinfo`, and light changes
--- go through `smartlife.iot.smartbulb.lightingservice.transition_light_state`.
--- Light strips (KL400/KL420/KL430) take the same parameters through
--- `smartlife.iot.lightStrip.set_light_state`; a `length` field in sysinfo
--- marks a strip. Wall dimmers report no `light_state`: their sysinfo carries
--- `relay_state` and `brightness`, on/off goes through
--- `system.set_relay_state` and the level through
--- `smartlife.iot.dimmer.set_brightness`. The schema is transport-agnostic
--- (devices on original firmware answer over the legacy port 9999 transport,
--- devices on post-2024 firmware answer over KLAP), so this adapter takes any
--- transport exposing `request(payload)` and maps the schema to the entity/
--- state/command shapes the light driver's direct mode uses:
---
---   poll()       -> { entity, state }  (applyUpdate shapes)
---   execute(opts)-> transition_light_state / set_light_state
---                   (light_command shape in)

local deferred = require("deferred")
local Hsv = require("tplink.hsv")

local log = require("lib.logging")
local constants = require("constants")

require("drivers-common-public.global.lib")
require("lib.utils")

local ColorMode = constants.LightColorMode

--- The IOT module and method that set bulb light state.
local BULB_SERVICE = "smartlife.iot.smartbulb.lightingservice"
local BULB_SET_METHOD = "transition_light_state"

--- The IOT module and method that set light strip state.
local STRIP_SERVICE = "smartlife.iot.lightStrip"
local STRIP_SET_METHOD = "set_light_state"

--- The IOT module and method that set a wall dimmer's level.
local DIMMER_SERVICE = "smartlife.iot.dimmer"
local DIMMER_SET_METHOD = "set_brightness"

--- Firmware caps device-side transitions at 60 seconds.
local MAX_TRANSITION_MS = 60000

--- Kelvin ranges by model (sysinfo does not report them), with 2700-5000 for
--- unlisted models.
local KELVIN_RANGES = {
  { pattern = "LB130", min = 2500, max = 9000 },
  { pattern = "LB230", min = 2500, max = 9000 },
  { pattern = "KB130", min = 2500, max = 9000 },
  { pattern = "KL130", min = 2500, max = 9000 },
  { pattern = "KL135", min = 2500, max = 9000 },
  { pattern = "KL430", min = 2500, max = 9000 },
  { pattern = "LB120", min = 2700, max = 6500 },
  { pattern = "KL125", min = 2500, max = 6500 },
  { pattern = "KL120%(EU%)", min = 2700, max = 6500 },
  { pattern = "KL120%(US%)", min = 2700, max = 5000 },
}

--- @class IotBulb
--- @field _transport Legacy|Klap The transport to the device (owned by the driver).
--- @field _kelvinMin number Lower bound of the color temperature range.
--- @field _kelvinMax number Upper bound of the color temperature range.
--- @field _isStrip boolean Whether the device is a light strip (set by poll).
--- @field _isDimmer boolean Whether the device is a wall dimmer (set by poll).
local IotBulb = {}
IotBulb.__index = IotBulb

--- Creates a new IOT bulb adapter over an existing transport.
--- The transport's configuration and lifecycle stay with its owner.
--- @param transport Legacy|Klap
--- @return IotBulb
function IotBulb:new(transport)
  log:trace("IotBulb:new()")
  local instance = setmetatable({}, self)
  instance._transport = transport
  instance._kelvinMin = 2700
  instance._kelvinMax = 5000
  instance._isStrip = false
  instance._isDimmer = false
  return instance
end

--- Whether the last poll found a wall dimmer.
--- @return boolean
function IotBulb:isDimmer()
  return self._isDimmer
end

--- Looks up the kelvin range for a model string (e.g. "KL130(US)").
--- @param model any
--- @return number kelvinMin
--- @return number kelvinMax
local function kelvinRangeForModel(model)
  if type(model) == "string" then
    for _, range in ipairs(KELVIN_RANGES) do
      if string.find(model, range.pattern) then
        return range.min, range.max
      end
    end
  end
  return 2700, 5000
end

--- Maps sysinfo capability flags to the entity shape applyUpdate expects.
--- @param sysinfo table
--- @param kelvinMin number
--- @param kelvinMax number
--- @return table entity
local function synthesizeEntity(sysinfo, kelvinMin, kelvinMax)
  local hasColor = tointeger(sysinfo.is_color) == 1
  local hasCCT = tointeger(sysinfo.is_variable_color_temp) == 1
  local hasBrightness = tointeger(sysinfo.is_dimmable) == 1

  local modes = {}
  if hasColor and hasCCT then
    table.insert(modes, ColorMode.COLOR_MODE_RGB_COLOR_TEMPERATURE)
  elseif hasColor then
    table.insert(modes, ColorMode.COLOR_MODE_RGB)
  elseif hasCCT then
    table.insert(modes, ColorMode.COLOR_MODE_COLOR_TEMPERATURE)
  elseif hasBrightness then
    table.insert(modes, ColorMode.COLOR_MODE_BRIGHTNESS)
  else
    table.insert(modes, ColorMode.COLOR_MODE_ON_OFF)
  end

  local entity = { supported_color_modes = modes }
  if hasCCT then
    -- Kelvin range inverts when converted to mireds.
    entity.min_mireds = 1e6 / kelvinMax
    entity.max_mireds = 1e6 / kelvinMin
  end
  return entity
end

--- Maps a light_state to the state shape applyUpdate expects. When the bulb
--- is off, the values live under dft_on_state (the state it turns back on to).
--- While a light strip runs a lighting effect, brightness is controlled by the
--- effect state rather than the light state.
--- @param lightState table
--- @param effectState table? The sysinfo lighting_effect_state, if present.
--- @return table state
local function synthesizeState(lightState, effectState)
  local on = tointeger(lightState.on_off) == 1
  local values = on and lightState or (lightState.dft_on_state or {})

  local state = { state = on }
  if values.brightness ~= nil then
    state.brightness = (tofinite(values.brightness) or 100) / 100
  end
  if type(effectState) == "table" and tointeger(effectState.enable) == 1 and effectState.brightness ~= nil then
    state.brightness = (tofinite(effectState.brightness) or 100) / 100
  end
  local colorTemp = tonumber(values.color_temp) or 0
  if colorTemp > 0 then
    state.color_mode = ColorMode.COLOR_MODE_COLOR_TEMPERATURE
    state.color_temperature = 1e6 / colorTemp
  elseif values.hue ~= nil then
    state.color_mode = ColorMode.COLOR_MODE_RGB
    local r, g, b = Hsv.toRGB(tonumber(values.hue) or 0, tonumber(values.saturation) or 0, 100)
    state.red, state.green, state.blue = r, g, b
  end
  return state
end

--- Whether sysinfo is a wall dimmer's: a relay with a brightness and no
--- light_state. Plugs and switches report a relay without a brightness.
--- @param sysinfo table
--- @return boolean
local function isDimmer(sysinfo)
  return type(sysinfo.light_state) ~= "table" and sysinfo.relay_state ~= nil and sysinfo.brightness ~= nil
end

--- Maps a wall dimmer's sysinfo to the state shape applyUpdate expects. The
--- dimmer keeps its level while off.
--- @param sysinfo table
--- @return table state
local function synthesizeDimmerState(sysinfo)
  return {
    state = tointeger(sysinfo.relay_state) == 1,
    brightness = (tofinite(sysinfo.brightness) or 100) / 100,
  }
end

--- An IOT light's answer to a poll.
--- @class TplinkIotPoll
--- @field entity TplinkLightEntity
--- @field state TplinkLightState
--- @field mac string? The MAC address the light reported.

--- Polls the bulb and maps the result for applyUpdate.
--- Rejects when the device is unreachable or is not an IOT-schema light
--- (no light_state in sysinfo and not a wall dimmer), so probes can fall through.
--- @return Deferred<TplinkIotPoll, TplinkLinkError>
function IotBulb:poll()
  log:trace("IotBulb:poll()")
  return self._transport:request({ system = { get_sysinfo = {} } }):next(function(response)
    local sysinfo = Select(response, "system", "get_sysinfo")
    if type(sysinfo) ~= "table" or tointeger(sysinfo.err_code) ~= 0 then
      return deferred.new():reject({ error = "IotBulb: device rejected get_sysinfo" })
    end
    if isDimmer(sysinfo) then
      self._isDimmer = true
      return {
        entity = { supported_color_modes = { ColorMode.COLOR_MODE_BRIGHTNESS } },
        state = synthesizeDimmerState(sysinfo),
        mac = sysinfo.mac or sysinfo.mic_mac,
      }
    end
    if type(sysinfo.light_state) ~= "table" then
      return deferred.new():reject({ error = "IotBulb: device is not an IOT-schema light" })
    end
    self._kelvinMin, self._kelvinMax = kelvinRangeForModel(sysinfo.model)
    -- A length field marks a light strip, which takes commands through a
    -- different module.
    self._isStrip = sysinfo.length ~= nil
    return {
      entity = synthesizeEntity(sysinfo, self._kelvinMin, self._kelvinMax),
      state = synthesizeState(sysinfo.light_state, sysinfo.lighting_effect_state),
      -- Bulbs name it mic_mac, without separators.
      mac = sysinfo.mac or sysinfo.mic_mac,
    }
  end)
end

--- Translates an internal light command to a transition_light_state (bulb) or
--- set_light_state (strip) request. A ramp rate is forwarded as the device-side
--- transition_period so the device fades the change itself. A bare on/off
--- leaves ignore_default unset so the device restores its previous light state.
--- On a strip, any command takes over from a lighting effect started in the
--- Kasa app.
--- @param opts TplinkLightOpts
--- @return Deferred<table, TplinkLinkError>
function IotBulb:execute(opts)
  log:trace("IotBulb:execute(%s)", opts)
  if self._isDimmer then
    return self:executeDimmer(opts)
  end

  local params = {}
  if opts.has_state then
    params.on_off = opts.state and 1 or 0
  end
  -- A level that rounds to 0 goes as 1 %: an on with no brightness lights at the last one.
  local brightness = tonumber(opts.brightness) or 0
  if opts.has_brightness and opts.state ~= false and brightness > 0 then
    params.brightness = math.max(1, math.min(100, math.floor(brightness * 100 + 0.5)))
    params.ignore_default = 1
  end
  if opts.has_color_temperature and (tonumber(opts.color_temperature) or 0) > 0 then
    local kelvin = math.floor(1e6 / opts.color_temperature + 0.5)
    params.color_temp = math.max(self._kelvinMin, math.min(self._kelvinMax, kelvin))
    params.ignore_default = 1
  elseif opts.has_rgb then
    local h, sat = Hsv.fromRGB(tonumber(opts.red) or 0, tonumber(opts.green) or 0, tonumber(opts.blue) or 0)
    params.hue = math.floor((h or 0) + 0.5) % 360
    params.saturation = math.max(0, math.min(100, math.floor((sat or 0) + 0.5)))
    params.color_temp = 0
    params.ignore_default = 1
  end
  if IsEmpty(params) then
    return deferred.new():resolve({})
  end
  if opts.has_transition_length then
    local ms = tointeger(opts.transition_length) or 0
    if ms > 0 then
      params.transition_period = math.min(ms, MAX_TRANSITION_MS)
    end
  end

  local service = self._isStrip and STRIP_SERVICE or BULB_SERVICE
  local method = self._isStrip and STRIP_SET_METHOD or BULB_SET_METHOD
  return self._transport:request({ [service] = { [method] = params } }):next(function(response)
    local result = Select(response, service, method)
    if type(result) ~= "table" or tointeger(result.err_code) ~= 0 then
      return deferred.new():reject({ error = "IotBulb: device rejected " .. method })
    end
    return result
  end)
end

--- Checks every module's answer in a reply to a multi-module request.
--- @param response table?
--- @param payload table The request sent.
--- @return string? method The first method the device rejected.
local function rejectedMethod(response, payload)
  for service, methods in pairs(payload) do
    for method in pairs(methods) do
      if tointeger(Select(response, service, method, "err_code")) ~= 0 then
        return method
      end
    end
  end
  return nil
end

--- Translates an internal light command to a wall dimmer's relay and level
--- requests, sent together. A level turns the dimmer on. It takes no fade
--- time, so the driver walks a ramp's levels.
--- @param opts TplinkLightOpts
--- @return Deferred<table, TplinkLinkError>
function IotBulb:executeDimmer(opts)
  local payload = {}
  local brightness = tonumber(opts.brightness) or 0
  if opts.has_brightness and opts.state ~= false and brightness > 0 then
    local level = math.max(1, math.min(100, math.floor(brightness * 100 + 0.5)))
    payload[DIMMER_SERVICE] = { [DIMMER_SET_METHOD] = { brightness = level } }
    payload.system = { set_relay_state = { state = 1 } }
  elseif opts.has_state then
    payload.system = { set_relay_state = { state = opts.state and 1 or 0 } }
  end
  if IsEmpty(payload) then
    return deferred.new():resolve({})
  end
  return self._transport:request(payload):next(function(response)
    local method = rejectedMethod(response, payload)
    if method then
      return deferred.new():reject({ error = "IotBulb: device rejected " .. method })
    end
    return response
  end)
end

return IotBulb
