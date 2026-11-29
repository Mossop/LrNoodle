local lr = require("lr_stubs")
local catalog = require("lr_catalog")
local Provider = require("Provider")

describe("UpdateMetadata", function()
  local updateMetadata = Provider.updateMetadata
  -- The result or error message updating each service gives, in order.
  local outcomes
  -- The service and photos each update was given.
  local updated

  before_each(function()
    lr.reset()
    outcomes = {}
    updated = {}

    Provider.updateMetadata = function(service, photos, scope)
      table.insert(updated, { service = service, photos = photos })
      scope:advance()
      local outcome = table.remove(outcomes, 1)
      if outcome == lr.CANCELED or type(outcome) ~= "table" then
        error(outcome, 0)
      end
      return outcome
    end
  end)

  after_each(function()
    Provider.updateMetadata = updateMetadata
  end)

  local function run()
    dofile("LrNoodle.lrdevplugin/UpdateMetadata.lua")
  end

  it("updates the target photos in every publish service", function()
    local first, second = catalog.newService({}), catalog.newService({})
    lr.catalog.publishServices = { first, second }
    lr.catalog.targetPhotos = { catalog.newPhoto(1), catalog.newPhoto(2) }
    outcomes = { { updated = 2, missing = 0, republish = 0 }, { updated = 1, missing = 0, republish = 0 } }

    run()

    assert.are.same({
      { service = first, photos = lr.catalog.targetPhotos },
      { service = second, photos = lr.catalog.targetPhotos },
    }, updated)
    assert.are.same({ { message = "Updated the metadata of 3 photos in the gallery.", style = "info" } }, lr.dialogs)
  end)

  it("reports missing photos and photos that need republishing", function()
    lr.catalog.publishServices = { catalog.newService({}), catalog.newService({}) }
    outcomes = { { updated = 2, missing = 1, republish = 1 }, { updated = 1, missing = 0, republish = 2 } }

    run()

    assert.are.same({
      {
        message = "Updated the metadata of 3 photos in the gallery.",
        info = "1 photos are missing from the gallery. Verify Remote Status will fix them. "
          .. "3 photos need republishing to update their location or capture time.",
        style = "info",
      },
    }, lr.dialogs)
  end)

  it("says when none of the photos are published", function()
    lr.catalog.publishServices = { catalog.newService({}) }
    outcomes = { { updated = 0, missing = 0, republish = 0 } }

    run()

    assert.are.same({ { message = "None of the photos have been published to the gallery.", style = "info" } }, lr.dialogs)
  end)

  it("reports a failure and stops", function()
    lr.catalog.publishServices = { catalog.newService({}), catalog.newService({}) }
    outcomes = { "The API key was rejected by the gallery." }

    run()

    assert.are.equal(1, #updated)
    assert.are.same({
      {
        message = "Updating the metadata in the gallery failed",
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
