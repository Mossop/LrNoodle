-- Run from the Update Metadata in Gallery menu item. Sends Lightroom's current
-- metadata for the selected photos, or every photo in the filmstrip if none are
-- selected, to the assets the plugin's publish services published them as.

local LrApplication = import("LrApplication")
local LrDialogs = import("LrDialogs")
local LrErrors = import("LrErrors")
local LrFunctionContext = import("LrFunctionContext")

local Provider = require("Provider")
local ProgressScope = require("ProgressScope")
local Utils = require("Utils")

local logger = require("Logging")("UpdateMetadata")

Utils.runAsync(logger, "UpdateMetadata", function()
  local catalog = LrApplication.activeCatalog()
  local photos = catalog:getTargetPhotos()
  local services = catalog:getPublishServices(_PLUGIN.id)

  logger:info("Updating metadata for", #photos, "photos")

  local updated = 0
  local missing = 0
  local republish = 0

  -- Failures are caught inside the progress scope so the message isn't
  -- changed by it being thrown again.
  ---@type boolean, any
  local success, failure
  ProgressScope.new(
    LOC("$$$/LrNoodle/Metadata/Progress=Updating metadata in Noodle Gallery"),
    #services,
    function(scope)
      success, failure = LrFunctionContext.pcallWithContext("updateMetadata", function()
        for _, service in scope:iter(ipairs(services)) do
          local result = Provider.updateMetadata(service, photos, scope)
          updated = updated + result.updated
          missing = missing + result.missing
          republish = republish + result.republish
        end
      end)
    end
  )

  if not success then
    if LrErrors.isCanceledError(failure) then
      logger:info("Updating metadata cancelled")
      return
    end

    logger:error("Updating metadata failed", failure)
    LrDialogs.message(
      LOC("$$$/LrNoodle/Metadata/Failed=Updating the metadata in the gallery failed"),
      tostring(failure),
      "critical"
    )
    return
  end

  ---@type string[]
  local details = {}
  if missing > 0 then
    table.insert(
      details,
      LOC(
        "$$$/LrNoodle/Metadata/Missing=^1 photos are missing from the gallery. Verify Remote Status will fix them.",
        missing
      )
    )
  end
  if republish > 0 then
    table.insert(
      details,
      LOC(
        "$$$/LrNoodle/Metadata/Republish=^1 photos need republishing to update their location or capture time.",
        republish
      )
    )
  end

  local message
  if updated == 0 and missing == 0 then
    message = LOC("$$$/LrNoodle/Metadata/None=None of the photos have been published to the gallery.")
  else
    message = LOC("$$$/LrNoodle/Metadata/Done=Updated the metadata of ^1 photos in the gallery.", updated)
  end

  LrDialogs.message(message, #details > 0 and table.concat(details, " ") or nil, "info")
end)
