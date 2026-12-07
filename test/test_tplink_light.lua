-- The TP-Link Light on the light library, over the rigs of test/light_rigs.lua: another hand's color and level,
-- the Kasa rig's offs and Dim-To-Warm, and an update from v20261110's store.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_tplink_light.lua

local T = require("testlib")

require("c4_shim")

--- The TP-Link light on the light library, over the rigs of test/light_rigs.lua: a color another hand sets
--- while the light is off shows, and the next On keeps it; and a level another hand sets after a walk, at
--- a level the walk passed, shows.
do
  local F = require("c4_fixtures")
  local P = require("light_proxy_fake")
  local D = require("light_drivers")

  local rigs = require("light_rigs").rigs.tplink_light
  local WAIT = 17000

  --- Load a rig's driver afresh, settled online.
  --- @param rig LightRig
  --- @return LightRigHarness
  local function fresh(rig)
    rig.folder = "tplink_light"
    local clock = F.virtualClock()
    local proxy = P.install(clock, {})
    local xml = D.xml(D.root(), rig.folder) or ""
    D.seedProperties(xml)
    local restoreConfig = D.answerConfig(xml)
    --- @type LightRigHarness
    local h = { clock = clock, proxy = proxy, lo = 1, hi = 100 }
    function h.done()
      restoreConfig()
      proxy:restore()
      clock.restore()
    end
    h.device = rig.load(h, nil)
    clock.run(WAIT)
    return h
  end

  --- @param a {x: number, y: number}|nil
  --- @param b {x: number, y: number}|nil
  --- @return boolean
  local function sameXY(a, b)
    return a ~= nil and b ~= nil and math.abs(a.x - b.x) <= 0.01 and math.abs(a.y - b.y) <= 0.01
  end

  --- @param color LightColor|nil
  --- @return {x: number, y: number}|nil
  local function xyOf(color)
    if type(color) ~= "table" then
      return nil
    end
    if color.x then
      return { x = color.x, y = color.y }
    end
    local x, y = C4:ColorCCTtoXY(color.kelvin)
    return { x = x, y = y }
  end

  local BLUE = { x = 0.167, y = 0.04 }

  for _, rig in ipairs({ rigs[1], rigs[2], rigs[3] }) do
    T.section(rig.name .. ": a color set in the TP-Link app while the light is off shows, and the next On keeps it")
    do
      local h = fresh(rig)
      local p = h.proxy
      p:send("UPDATE_COLOR_ON_MODE", {
        COLOR_PRESET_ID = 0,
        COLOR_PRESET_ORIGIN = 0,
        COLOR_FADE_PRESET_ID = 0,
        COLOR_FADE_PRESET_ORIGIN = 0,
      })
      p:send("SET_LEVEL", { LEVEL = 60 })
      h.clock.run(WAIT)
      p:send(
        "SET_COLOR_TARGET",
        { LIGHT_COLOR_TARGET_X = 0.6, LIGHT_COLOR_TARGET_Y = 0.3, LIGHT_COLOR_TARGET_MODE = 0 }
      )
      h.clock.run(WAIT)
      p:send("OFF")
      h.clock.run(WAIT)
      p:mark()
      h.device.set({ on = false, color = BLUE })
      -- The blue as the light holds it, in its own hue and saturation.
      local app = xyOf(h.device.state().color)
      h.clock.run(WAIT)
      T.check(
        "the proxy shows the app's color",
        sameXY({ x = tonumber(p.color.x), y = tonumber(p.color.y) }, app),
        T.show(p.color)
      )
      T.eq("and the light stays off", { h.device.state().on, p.level }, { false, 0 })
      p:send("ON")
      h.clock.run(WAIT)
      local color = xyOf(h.device.state().color)
      T.check("the next On comes on in the app's color", sameXY(color, app), T.show(color))
      T.check("as the proxy shows", sameXY({ x = tonumber(p.color.x), y = tonumber(p.color.y) }, app), T.show(p.color))
      T.eq("no callback raised", h.clock.errors, {})
      h.done()
    end
  end

  T.section("a walk: another hand's level after it, at a level the walk passed, shows")
  do
    local h = fresh(rigs[2])
    local p = h.proxy
    p:send("SET_LEVEL", { LEVEL = 20 })
    h.clock.run(WAIT)
    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 80, RATE = 3000 })
    h.clock.run(3000)
    T.eq("the walk ends at 80", math.floor(h.device.state().level * 100 + 0.5), 80)
    -- Inside the walk's window, and well after it.
    for _, after in ipairs({ 200, 2500, WAIT }) do
      h.device.set({ on = true, level = 0.8 })
      h.clock.run(WAIT)
      p:send("SET_LEVEL", { LEVEL = 80 })
      p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 20, RATE = 0 })
      h.clock.run(WAIT)
      p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 80, RATE = 3000 })
      h.clock.run(3000 + after)
      h.device.set({ on = true, level = 0.5 })
      h.clock.run(WAIT)
      T.eq(string.format("50, set %d ms after the walk, shows", after), p.level, 50)
    end
    T.eq("no callback raised", h.clock.errors, {})
    h.done()
  end
end

-- The TP-Link Light on the Kasa rig, which behaves as dev's KL135 did: every request takes the controller 2 ms, and
-- a set that turns the bulb off drops the color it carries. An off right after an on is told falling from 100 and
-- the proxy keeps 100 as Previous On. Under Dim-To-Warm an off from 25 % is sent with no color, the proxy is told the
-- Dim color once and a poll tells it nothing more, and the next on carries its color to the bulb.
do
  T.section("the TP-Link Light on the Kasa rig, which behaves as dev's KL135 did")
  local F = require("c4_fixtures")
  local P = require("light_proxy_fake")
  local D = require("light_drivers")
  local Light = require("lib.light")

  local KASA = "Kasa bulb on the legacy port"

  local rig
  for _, r in ipairs(require("light_rigs").rigs.tplink_light) do
    if r.name == KASA then
      rig = r
    end
  end
  rig.folder = "tplink_light"

  --- The Kasa rig's driver loaded afresh behind a new fake proxy, the bulb off at 50 %, and settled online.
  --- @return LightRigHarness
  local function fresh()
    local clock = F.virtualClock()
    local p = P.install(clock, {})
    local xml = D.xml(D.root(), rig.folder) or ""
    D.seedProperties(xml)
    local restoreConfig = D.answerConfig(xml)
    local h = { clock = clock, proxy = p, errors = {}, lo = 1, hi = 100 }
    local before = #Light.made
    h.device = rig.load(h, { on = false, level = 0.5 })
    h.light = Light.made[#Light.made]
    T.check("the rig makes a light", #Light.made > before)
    function h.done()
      T.eq("no callback raised", clock.errors, {})
      restoreConfig()
      p:restore()
      clock.restore()
    end
    clock.run(17000)
    return h
  end

  --- Each LIGHT_BRIGHTNESS_CHANGING since the mark, as its CURRENT.
  --- @param p FakeProxy
  --- @return integer[]
  local function changing(p)
    local out = {}
    for _, params in ipairs(p:told("LIGHT_BRIGHTNESS_CHANGING")) do
      out[#out + 1] = tonumber(params.LIGHT_BRIGHTNESS_CURRENT)
    end
    return out
  end

  do
    local h = fresh()
    local p, clock = h.proxy, h.clock

    T.section("An off over 0.3 s, 1.2 s after an on to 100 over 0.3 s")

    p:mark()
    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 100, RATE = 300 })
    clock.run(1200)
    T.eq("the on is told rising from the lowest level", changing(p), { 1 })

    p:mark()
    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 0, RATE = 300 })
    clock.run(3000)
    T.eq("the off is told falling from 100", changing(p), { 100 })
    T.eq("the proxy keeps 100 as Previous On", p.previousOn, 100)

    T.section("The same off over 4 s")

    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 100, RATE = 300 })
    clock.run(1200)
    p:mark()
    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 0, RATE = 4000 })
    clock.run(6000)
    T.eq("the off is told falling from 100", changing(p), { 100 })
    T.eq("the proxy keeps 100 as Previous On", p.previousOn, 100)

    h.done()
  end

  do
    local h = fresh()
    local p, clock = h.proxy, h.clock

    -- What the driver sends the bulb, as the adapter is handed it.
    local A = package.loaded["tplink.light_adapter"]
    local sendNow, sent = A.sendNow, {}
    A.sendNow = function(self, opts)
      sent[#sent + 1] = opts
      return sendNow(self, opts)
    end

    local onX, onY = C4:ColorCCTtoXY(5000)
    local dimX, dimY = C4:ColorCCTtoXY(2200)
    p:send("UPDATE_COLOR_ON_MODE", {
      COLOR_PRESET_ID = 1,
      COLOR_PRESET_ORIGIN = 1,
      COLOR_PRESET_COLOR_X = onX,
      COLOR_PRESET_COLOR_Y = onY,
      COLOR_PRESET_COLOR_MODE = 1,
      COLOR_FADE_PRESET_ID = 2,
      COLOR_FADE_PRESET_ORIGIN = 1,
      COLOR_FADE_PRESET_COLOR_X = dimX,
      COLOR_FADE_PRESET_COLOR_Y = dimY,
      COLOR_FADE_PRESET_COLOR_MODE = 1,
    })
    clock.run(1000)

    T.section("An off under Dim-To-Warm from 25 %")

    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 25, RATE = 0 })
    clock.run(3000)
    local lit = h.device.state()
    T.check(
      "the bulb is lit at 25 % in a white between the Dim and On colors",
      lit.on and lit.color.kelvin ~= nil and lit.color.kelvin > 2200 and lit.color.kelvin < 5000,
      lit.color.kelvin
    )

    p:mark()
    sent = {}
    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 0, RATE = 750 })
    clock.run(20000)
    T.eq(
      "the off is sent alone, with no color",
      { #sent, sent[1].state, sent[1].has_color_temperature or sent[1].has_rgb or false },
      { 1, false, false }
    )
    local off = h.device.state()
    T.eq("the bulb is off in the white it was lit in", { off.on, off.color.kelvin }, { false, lit.color.kelvin })
    local told = p:told("LIGHT_COLOR_CHANGED")
    T.eq("the proxy is told one color, and the poll after the off tells it nothing", #told, 1)
    T.eq(
      "the Dim color, as warm as the bulb goes",
      C4:ColorXYtoCCT(told[1].LIGHT_COLOR_CURRENT_X, told[1].LIGHT_COLOR_CURRENT_Y),
      2500
    )

    T.section("The next on, to 60 %")

    sent = {}
    p:send("SET_BRIGHTNESS_TARGET", { LIGHT_BRIGHTNESS_TARGET = 60, RATE = 0 })
    clock.run(3000)
    T.check("carries its color to the bulb", sent[1].state and sent[1].has_color_temperature)
    local on = h.device.state()
    T.check(
      "which comes on in the Dim-To-Warm white for 60 %, not the white it kept",
      on.on and on.color.kelvin > lit.color.kelvin and on.color.kelvin < 5000,
      on.color.kelvin
    )

    A.sendNow = sendNow
    h.done()
  end
end

--- An update from v20261110: the light library's driver loads over the store and proxy state v20261110 left
--- (test/light_upgrade_v20261110.lua), comes up as the light was, and each saved setting works as it did.
--- The probes run in the order v20261110 saw them, each from where the last left the light.
do
  -- The light library, store and variables the parts above left, cleared: this part starts as a fresh
  -- install over v20261110's rows, as its own process did.
  T.unload("^lib%.persist$", "^lib%.light")
  ShimRestartDirector()
  C4:PersistDeleteValue("Values")
  C4:PersistDeleteValue("color_presets")
  local Rows = require("light_rows")
  local ROWS = Rows.ROWS

  local F = require("c4_fixtures")
  local P = require("light_proxy_fake")
  local D = require("light_drivers")
  local Caps = require("lib.light.caps")
  local Old = require("light_upgrade_v20261110")

  -- The rig v20261110 was captured on.
  local rig = require("light_rigs").rigs.tplink_light[2]
  rig.folder = "tplink_light"

  local WAIT = 17000

  --- What one probe saw.
  --- @class TplinkUpgradeProbe
  --- @field name string
  --- @field on boolean
  --- @field level integer|nil The device's level, percent.
  --- @field shown integer|nil The proxy's level.
  --- @field kelvin integer|nil
  --- @field x integer|nil Thousandths.
  --- @field y integer|nil
  --- @field rates integer[] The rates LIGHT_BRIGHTNESS_CHANGING told.
  --- @field leds string[] What the links and the proxy were told of the buttons.

  --- @param h LightRigHarness
  --- @param name string
  --- @param fn fun()
  --- @return TplinkUpgradeProbe
  local function probe(h, name, fn)
    local p = h.proxy
    p:mark()
    fn()
    h.clock.run(WAIT)
    local s = h.device.state()
    local rates, leds = {}, {}
    for _, n in ipairs(p.notes) do
      if n.cmd == "LIGHT_BRIGHTNESS_CHANGING" then
        rates[#rates + 1] = tonumber(n.params.RATE)
      elseif n.cmd == "BUTTON_COLORS" or n.cmd == "MATCH_LED_STATE" then
        leds[#leds + 1] = string.format(
          "%s:%s:%s/%s",
          n.cmd,
          tostring(n.binding),
          tostring(n.params.ON_COLOR or n.params.STATE),
          tostring(n.params.OFF_COLOR)
        )
      end
    end
    return {
      name = name,
      on = s.on,
      level = s.level and math.floor(s.level * 100 + 0.5),
      shown = p.level,
      kelvin = s.color and s.color.kelvin,
      x = s.color and s.color.x and math.floor(s.color.x * 1000 + 0.5),
      y = s.color and s.color.y and math.floor(s.color.y * 1000 + 0.5),
      rates = rates,
      leds = leds,
    }
  end

  --- The probes, as v20261110 ran them.
  --- @param h LightRigHarness
  --- @return TplinkUpgradeProbe[]
  local function probes(h)
    local p = h.proxy
    return {
      probe(h, "ON: the on mode's preset, on the Min and Max line, in the held color", function()
        p:send("ON")
      end),
      probe(h, "SET_LEVEL 100: Max On", function()
        p:send("SET_LEVEL", { LEVEL = 100 })
      end),
      probe(h, "SET_LEVEL 1: Min On", function()
        p:send("SET_LEVEL", { LEVEL = 1 })
      end),
      probe(h, "OFF", function()
        p:send("OFF")
      end),
      probe(h, "a Top click from off: the click rate up", function()
        p:send("BUTTON_ACTION", { BUTTON_ID = 0, ACTION = 2 })
      end),
      probe(h, "a Bottom click: the click rate down", function()
        p:send("BUTTON_ACTION", { BUTTON_ID = 1, ACTION = 2 })
      end),
      probe(h, "REQUEST_BUTTON_COLORS: the Top's saved colors", function()
        p:send("REQUEST_BUTTON_COLORS")
      end),
      probe(h, "ACTIVATE_SCENE 7: the saved scene runs to its last step", function()
        p:send("ACTIVATE_SCENE", { SCENE_ID = 7 })
      end),
      probe(h, "RAMP_TO_LEVEL 20 with no time: the default rate", function()
        p:send("RAMP_TO_LEVEL", { LEVEL = 20 })
      end),
    }
  end

  for key, row in pairs(Old.persist) do
    C4:PersistSetValue(key, row)
  end
  ShimPersistLand()
  local clock = F.virtualClock()
  local proxy = P.install(clock, { variables = Old.variables, capabilities = Old.held })
  local xml = D.xml(D.root(), rig.folder) or ""
  D.seedProperties(xml)
  local restoreConfig = D.answerConfig(xml)
  --- @type LightRigHarness
  local h = { clock = clock, proxy = proxy, lo = 1, hi = 100 }
  h.device = rig.load(h, Old.device)
  clock.run(WAIT)

  T.section("over v20261110's store and proxy, the light comes up online as it was left")
  T.eq("online", proxy.online, true)
  -- The light tells its capabilities at every start, so the proxy holds what it declares.
  local light = h.light or require("lib.light").made[#require("lib.light").made]
  local held = {}
  for key, value in pairs(Caps.dynamic(light.device, light.profile)) do
    if proxy.held[key] ~= nil then
      held[key] = type(value) == "boolean" and (value and "True" or "False") or tostring(value)
    end
  end
  local shown = {}
  for key in pairs(held) do
    shown[key] = proxy.held[key]
  end
  T.eq("the proxy holds the capabilities the light declares", shown, held)
  T.differs("no Brightness Changed: the light is off, as the proxy shows", ROWS.START_TELL)
  T.eq("no Color Changed: the proxy shows the color it holds", proxy:count("LIGHT_COLOR_CHANGED"), 0)
  T.eq("the light is left off", h.device.state().on, false)
  T.eq("no callback raised", clock.errors, {})

  -- What a probe sees that differs from v20261110 by a design row: the row, by probe and field.
  --- @type table<string, table<string, string>>
  local DIFFERS = {
    ["a Bottom click: the click rate down"] = { level = ROWS.WALK_MIN_MAX },
    ["REQUEST_BUTTON_COLORS: the Top's saved colors"] = { leds = ROWS.LEDS, level = ROWS.WALK_MIN_MAX },
  }
  local FIELDS = { "on", "level", "shown", "kelvin", "x", "y", "rates", "leds" }

  T.section("each setting v20261110 saved works as it did")
  local seen = probes(h)
  for i, want in ipairs(Old.probes) do
    local got = seen[i]
    local rows = DIFFERS[want.name] or {}
    local gotFields, wantFields = {}, {}
    for _, field in ipairs(FIELDS) do
      if rows[field] then
        T.differs(want.name .. ": " .. field, rows[field])
      else
        gotFields[field], wantFields[field] = got[field], want[field]
      end
    end
    T.eq(want.name, gotFields, wantFields)
  end
  T.eq("no callback raised", clock.errors, {})

  restoreConfig()
  proxy:restore()
  clock.restore()
end

T.finish()
