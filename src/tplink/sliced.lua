--- Runs heavy crypto in a coroutine, one slice per timer tick, so other drivers
--- keep running: the function yields between its expensive steps.

local deferred = require("deferred")

require("drivers-common-public.global.timer")
require("lib.utils")

--- @param label string Prefixes a failure's error.
--- @param fn fun(): any, string? Returns its result, or nil and why.
--- @return Deferred<any, { error: string }>
local function sliced(label, fn)
  local d = deferred.new()
  local co = coroutine.create(fn)
  local function resume()
    local ok, result, reason = coroutine.resume(co)
    if not ok then
      d:reject({ error = label .. ": " .. tostring(result) })
    elseif coroutine.status(co) ~= "dead" then
      delay(1):next(resume)
    elseif result == nil then
      d:reject({ error = label .. ": " .. tostring(reason) })
    else
      d:resolve(result)
    end
  end
  resume()
  return d
end

return sliced
