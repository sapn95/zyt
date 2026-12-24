local guard = require("zyt.guard")

describe("guard.guarded", function()
  it("runs the body with its arguments and says it finished", function()
    local seen
    local run = guard.guarded(function(a, b)
      seen = a + b
    end, function()
      error("not reached")
    end)
    assert.is_true(run(2, 3))
    assert.equal(5, seen)
  end)

  it("reports an error instead of raising it", function()
    -- The case this exists for: Hammerspoon stops a repeating timer for good
    -- the first time its callback raises.
    local reported
    local run = guard.guarded(function()
      error("boom")
    end, function(err)
      reported = err
    end)
    assert.is_false(run())
    assert.matches("boom", reported)
  end)

  it("can be called again after it reported", function()
    local calls, reports = 0, 0
    local run = guard.guarded(function()
      calls = calls + 1
      if calls == 1 then
        error("only the first time")
      end
    end, function()
      reports = reports + 1
    end)
    assert.is_false(run())
    assert.is_true(run())
    assert.equal(2, calls)
    assert.equal(1, reports)
  end)

  it("hands over a traceback that names where it went wrong", function()
    local reported
    guard.guarded(function()
      local missing = nil
      return missing.field
    end, function(err)
      reported = err
    end)()
    assert.matches("stack traceback", reported)
    assert.matches("guard_spec%.lua", reported)
  end)

  it("swallows a report that raises in turn", function()
    local run = guard.guarded(function()
      error("first")
    end, function()
      error("second")
    end)
    assert.is_false(run())
  end)

  it("reports an error that is not a string with where it was raised", function()
    local reported
    guard.guarded(function()
      error({ code = 7 })
    end, function(err)
      reported = err
    end)()
    assert.equal("string", type(reported))
    assert.matches("stack traceback", reported)
    assert.matches("guard_spec%.lua", reported)
  end)
end)
