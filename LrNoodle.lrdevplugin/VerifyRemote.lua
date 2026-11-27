-- Run from the Verify Remote Status menu item. Verifies every publish service
-- of the plugin and reports what changed.

local LrApplication = import("LrApplication")
local LrDialogs = import("LrDialogs")
local LrErrors = import("LrErrors")
local LrFunctionContext = import("LrFunctionContext")

local Provider = require("Provider")
local ProgressScope = require("ProgressScope")
local Utils = require("Utils")

local logger = require("Logging")("VerifyRemote")

Utils.runAsync(logger, "VerifyRemote", function()
  local services = LrApplication.activeCatalog():getPublishServices(_PLUGIN.id)

  local trashed = 0
  local republish = 0

  -- Failures are caught inside the progress scope so the message isn't
  -- changed by it being thrown again.
  ---@type boolean, any
  local success, failure
  ProgressScope.new(LOC("$$$/LrNoodle/Verify/Progress=Verifying Noodle Gallery"), #services, function(scope)
    success, failure = LrFunctionContext.pcallWithContext("verifyServices", function()
      for _, service in scope:iter(ipairs(services)) do
        local result = Provider.verifyService(service, scope)
        trashed = trashed + result.trashed
        republish = republish + result.republish
      end
    end)
  end)

  if not success then
    if LrErrors.isCanceledError(failure) then
      logger:info("Verifying cancelled")
      return
    end

    logger:error("Verifying failed", failure)
    LrDialogs.message(LOC("$$$/LrNoodle/Verify/Failed=Verifying the gallery failed"), tostring(failure), "critical")
    return
  end

  ---@type string[]
  local changes = {}
  if trashed > 0 then
    table.insert(changes, LOC("$$$/LrNoodle/Verify/Trashed=^1 unused assets were moved to the trash.", trashed))
  end
  if republish > 0 then
    table.insert(changes, LOC("$$$/LrNoodle/Verify/Republish=^1 photos need to be republished.", republish))
  end

  if #changes == 0 then
    LrDialogs.message(LOC("$$$/LrNoodle/Verify/Done=The gallery matches Lightroom."), nil, "info")
  else
    LrDialogs.message(
      LOC("$$$/LrNoodle/Verify/Changed=The gallery has been updated to match Lightroom."),
      table.concat(changes, " "),
      "info"
    )
  end
end)
