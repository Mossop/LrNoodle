local lr = require("lr_stubs")
local catalog = require("lr_catalog")
local Provider = require("Provider")

describe("VerifyRemote", function()
  local verifyService = Provider.verifyService
  -- The result or error message verifying each service gives, in order.
  local outcomes
  local verified

  before_each(function()
    lr.reset()
    outcomes = {}
    verified = {}

    Provider.verifyService = function(service, scope)
      table.insert(verified, service)
      scope:advance()
      local outcome = table.remove(outcomes, 1)
      if outcome == lr.CANCELED or type(outcome) ~= "table" then
        error(outcome, 0)
      end
      return outcome
    end
  end)

  after_each(function()
    Provider.verifyService = verifyService
  end)

  local function run()
    dofile("LrNoodle.lrdevplugin/VerifyRemote.lua")
  end

  it("verifies every publish service and reports nothing to do", function()
    lr.catalog.publishServices = { catalog.newService({}), catalog.newService({}) }
    outcomes = { { trashed = 0, republish = 0 }, { trashed = 0, republish = 0 } }

    run()

    assert.are.same(lr.catalog.publishServices, verified)
    assert.are.same({ { message = "The gallery matches Lightroom.", style = "info" } }, lr.dialogs)
  end)

  it("reports how many assets were trashed and photos need republishing", function()
    lr.catalog.publishServices = { catalog.newService({}), catalog.newService({}) }
    outcomes = { { trashed = 2, republish = 0 }, { trashed = 1, republish = 4 } }

    run()

    assert.are.same({
      {
        message = "The gallery has been updated to match Lightroom.",
        info = "3 unused assets were moved to the trash. 4 photos need to be republished.",
        style = "info",
      },
    }, lr.dialogs)
  end)

  it("reports a failure and stops", function()
    lr.catalog.publishServices = { catalog.newService({}), catalog.newService({}) }
    outcomes = { "The API key was rejected by the gallery." }

    run()

    assert.are.equal(1, #verified)
    assert.are.same({
      {
        message = "Verifying the gallery failed",
        info = "The API key was rejected by the gallery.",
        style = "critical",
      },
    }, lr.dialogs)
  end)

  it("says nothing when cancelled", function()
    lr.catalog.publishServices = { catalog.newService({}) }
    outcomes = { lr.CANCELED }

    run()

    assert.are.same({}, lr.dialogs)
  end)
end)
