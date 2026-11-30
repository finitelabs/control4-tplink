--- A Kasa bulb reached on the legacy port with no TP-Link credentials, as it goes offline: each poll it misses
--- has the next one queued behind it, and the miss that reads it offline asks nothing over KLAP and leaves no
--- unhandled rejection.
---
--- Run from the driver root:
---   make test
--- or:
---   ./test/run_test.sh test_tplink_light_offline.lua

local T = require("testlib")

require("c4_shim")
require("lib.utils")

local F = require("c4_fixtures")
local D = require("light_drivers")
local deferred = require("deferred")

---------------------------------------------------------------------------
-- The legacy port holds every request until the test settles it. KLAP is the
-- real transport, with its requests counted.
---------------------------------------------------------------------------

--- @type {payload: table, d: Deferred}[]
local held = {}

local Legacy = {}
Legacy.__index = Legacy

function Legacy:configure() end

function Legacy:reset() end

function Legacy:request(payload)
  local request = { payload = payload, d = deferred.new() }
  held[#held + 1] = request
  return request.d
end

package.loaded["tplink.legacy"] = {
  new = function()
    return setmetatable({}, Legacy)
  end,
}
package.loaded["tplink.light_adapter"] = nil
package.loaded["tplink.light_probe"] = nil

local Klap = require("tplink.klap")
local klapRequests = 0
local klapRequest = Klap.request
Klap.request = function(...)
  klapRequests = klapRequests + 1
  return klapRequest(...)
end

local TplinkLightAdapter = require("tplink.light_adapter")

local clock = F.virtualClock()
D.seedProperties(D.xml(D.root(), "tplink_light") or "")
Properties["IP Address"] = "192.0.2.10"
Properties["Protocol"] = "Auto"
Properties["TP-Link Username"] = ""
Properties["TP-Link Password"] = ""
Properties["Poll Rate (Seconds)"] = "5"

local function newHost()
  local host = { losts = 0 }
  function host:declare() end
  function host:report() end
  function host:lost()
    self.losts = self.losts + 1
  end
  function host:restart() end
  return host
end

local SYSINFO = {
  system = {
    get_sysinfo = {
      err_code = 0,
      model = "KL130(US)",
      is_dimmable = 1,
      is_color = 1,
      is_variable_color_temp = 1,
      light_state = { on_off = 1, mode = "normal", brightness = 60, hue = 0, saturation = 100, color_temp = 2700 },
    },
  },
}

--- Settle the oldest held request.
--- @param response table|nil nil times it out.
local function settle(response)
  local request = table.remove(held, 1)
  if response then
    request.d:resolve(response)
  else
    request.d:reject({ error = "Legacy: request timed out" })
  end
end

T.section("A light with no credentials that stops answering")

local host = newHost()
local adapter = TplinkLightAdapter.new(host, 1)
adapter:start()
clock.run(100)
T.eq("the probe asks the legacy port", #held, 1)
settle(SYSINFO)
clock.run(100)
T.eq("the light is found over the legacy port", adapter.schema, "iot")

-- A poll in flight when the timer fires again.
clock.run(5000)
T.eq("the timer polls the light", #held, 1)
for round = 1, 3 do
  clock.run(5000)
  T.eq("round " .. round .. ": the next poll waits behind the one in flight", adapter.queue, { "poll" })
  settle(nil)
  clock.run(100)
end

T.eq("three misses read the light offline", adapter.schema, nil)
T.eq("nothing is asked over KLAP", klapRequests, 0)
T.eq("no poll is left in flight", #held, 0)
T.eq("no rejection goes unhandled", clock.errors, {})
T.eq("the host is told the light is lost", host.losts, 1)

clock.restore()
T.finish()
