--- A callback a repeating timer can go on calling. Hammerspoon stops such a
--- timer for good the first time its callback raises, and says so nowhere but
--- the console, which forgets. For this clock that is a tick that never comes
--- again: nothing notices that somebody has walked away, and nothing says why.
local M = {}

--- `body` wrapped so that an error goes to `report` instead of being raised.
--- The wrapper answers true when `body` finished and false when it raised.
---
--- The traceback comes along, because "attempt to index a nil value" without a
--- line number explains nothing. A `report` that raises in turn is swallowed:
--- the caller is a timer, and the whole point is that it keeps running.
function M.guarded(body, report)
  return function(...)
    -- `tostring` before the traceback: given a table, `debug.traceback` hands
    -- it back unchanged, and the line it was raised on is lost.
    local ok, err = xpcall(body, function(raised)
      return debug.traceback(tostring(raised), 2)
    end, ...)
    if not ok then
      pcall(report, err)
    end
    return ok
  end
end

return M
