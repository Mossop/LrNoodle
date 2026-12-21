local LrApplication = import("LrApplication")
local LrDate = import("LrDate")
local LrFunctionContext = import("LrFunctionContext")
local LrErrors = import("LrErrors")

local json = require("json")

local ERROR_CODES = {
  invalidUrl = "The gallery address is not valid (^1).",
  unknownHost = "Could not find the gallery server (^1).",
  connection = "Could not connect to the gallery server (^1).",
  badApiKey = "The API key was rejected by the gallery.",
  notFound = "The item could not be found on the gallery.",
  serverError = "The gallery returned an error: ^1",
  albumAdd = "Could not add the photo to the album: ^1",
  renderFailed = "The photo could not be rendered.",
  sidecarWrite = "Could not write the metadata file: ^1",
  invalidJson = "The gallery returned an invalid response.",
  noServiceId = "Open and save this publish service's settings before publishing.",
  noExportAlbum = "Choose an album to add the photos to.",
  exportAlbumMissing = "The album chosen for this export no longer exists in the gallery.",
  exception = "An unexpected error occurred: ^1",
}

---@class Error
---@field code string
---@field args string[]
local Error = {}

---@class Utils
local Utils = {}

---@param code string
---@param args string[]?
---@return Error
function Utils.throw(code, args)
  if not args then
    args = {}
  end

  local error = {
    code = code,
    args = args,
  }

  setmetatable(error, { __index = Error })

  return error
end

---@generic T
---@param val T | Error
---@return boolean
function Utils.isSuccess(val)
  return not Utils.isError(val)
end

---@generic T
---@param val T | Error
---@return boolean
function Utils.isError(val)
  if type(val) ~= "table" then
    return false
  end

  local meta = getmetatable(val)
  return meta ~= nil and meta["__index"] == Error
end

---@generic T
---@param val T | Error
---@return Error
function Utils.error(val)
  if Utils.isError(val) then
    return val
  end

  error("Unexpected error access on success")
end

---@generic T
---@param val T | Error
---@return string
function Utils.errorString(val)
  local error = Utils.error(val)

  local message = "Unknown Error (" .. error.code .. ")"
  if ERROR_CODES[error.code] then
    message = ERROR_CODES[error.code]
  end

  return LOC("$$$/LrNoodle/error/" .. error.code .. "=" .. message, unpack(val.args))
end

---@generic T
---@param val T | Error
---@return T
function Utils.result(val)
  if Utils.isSuccess(val) then
    return val
  end

  error("Unexpected result access on error")
end

---@param context LrFunctionContext
---@param logger Logger
---@param action string
function Utils.logFailures(context, logger, action)
  context:addFailureHandler(function(_, message)
    if LrErrors.isCanceledError(message) then
      logger:info(action, "User cancelled")
    else
      logger:error(action, message)
    end
  end)
end

---@param logger Logger
---@param action string
---@param func fun(context: LrFunctionContext)
function Utils.runWithWriteAccess(logger, action, func)
  local catalog = LrApplication.activeCatalog()

  if catalog.hasWriteAccess then
    LrFunctionContext.callWithContext(action, function(context)
      Utils.logFailures(context, logger, action)

      func(context)
    end)
  else
    catalog:withWriteAccessDo(action, function(context)
      Utils.logFailures(context, logger, action)

      func(context)
    end)
  end
end

---@param logger Logger
---@param action string
---@param func fun(context: LrFunctionContext)
function Utils.runAsync(logger, action, func)
  LrFunctionContext.postAsyncTaskWithContext("init", function(context)
    Utils.logFailures(context, logger, action)

    func(context)
  end)
end

---@generic T
---@param logger Logger
---@param action string
---@param func fun(context: LrFunctionContext): T
---@return T | Error
function Utils.safeCall(logger, action, func)
  ---@type boolean, any
  local success, result = LrFunctionContext.pcallWithContext(action, function(context)
    return func(context)
  end)

  if not success then
    if LrErrors.isCanceledError(result) then
      LrErrors.throwCanceled()
    end

    logger:error(action, result)
    return Utils.throw("exception", { result })
  end

  return result
end

---@param logger Logger
---@param table table
---@return string | Error
function Utils.jsonEncode(logger, table)
  local result = Utils.safeCall(logger, "json encode", function()
    return json.encode(table)
  end)

  if Utils.isError(result) then
    return Utils.throw("invalidJson", result.args)
  end

  return result
end

---@generic T
---@param logger Logger
---@param str string
---@return T | Error
function Utils.jsonDecode(logger, str)
  local result = Utils.safeCall(logger, "json decode", function()
    return json.decode(str)
  end)

  if Utils.isError(result) then
    return Utils.throw("invalidJson", result.args)
  end

  return result
end

---@param publishService LrPublishService
---@return LrPublishedCollection[]
function Utils.listCollections(publishService)
  local collections = {}

  ---@param outer LrPublishService | LrPublishedCollectionSet
  local function list(outer)
    for _, collectionSet in ipairs(outer:getChildCollectionSets()) do
      list(collectionSet)
    end

    for _, collection in ipairs(outer:getChildCollections()) do
      table.insert(collections, collection)
    end
  end

  list(publishService)

  return collections
end

--- Formats a Lightroom timestamp as an ISO 8601 UTC date and time.
---@param time number Seconds since midnight UTC on January 1, 2001.
---@return string
function Utils.formatTimestamp(time)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(LrDate.timeToPosixDate(time))) --[[@as string]]
end

local seeded = false

--- Generates a random version 4 UUID. Lightroom has no API for this.
---@return string
function Utils.generateUuid()
  if not seeded then
    math.randomseed(math.floor(LrDate.currentTime() * 1000) % 2147483647)
    seeded = true
  end

  return (
    string.gsub("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx", "[xy]", function(c)
      local value = c == "x" and math.random(0, 15) or math.random(8, 11)
      return string.format("%x", value)
    end)
  )
end

---@param tbl table
---@return number
function Utils.length(tbl)
  local result = 0
  for _ in pairs(tbl) do
    result = result + 1
  end
  return result
end

return Utils
