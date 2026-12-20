local LrHttp = import("LrHttp")
local LrPasswords = import("LrPasswords")

local Utils = require("Utils")

local logger = require("Logging")("API")

-- Seconds to wait during each phase of an upload. Videos can be large.
local UPLOAD_TIMEOUT = 300

---@alias HttpMethod
---| "GET"
---| "POST"
---| "PUT"
---| "PATCH"
---| "DELETE"

---@class API
---@field private baseUrl string
---@field private apiUrl string
---@field private apiKey string
---@field private spacesUnsupported boolean? Set once the server has shown it has no shared spaces.
---@field private noodle boolean? Whether the server is Noodle Gallery, once known.
local API = {}

-- Whether each repository the server can report being built from is Noodle
-- Gallery.
local KNOWN_REPOSITORIES = {
  ["open-noodle/gallery"] = true,
  ["immich-app/immich"] = false,
}

---@param body string?
---@param headers table?
---@return any | Error
local function parseResponse(body, headers)
  if not headers or not headers.status then
    local error = headers and headers.error or {}
    local name = error.name or "unknown"
    logger:error("Connection to server failed", error.errorCode, name)

    if error.errorCode == "badURL" then
      return Utils.throw("invalidUrl", { name })
    elseif error.errorCode == "cannotFindHost" then
      return Utils.throw("unknownHost", { name })
    end

    return Utils.throw("connection", { name })
  end

  local status = headers.status

  if status >= 200 and status < 300 then
    if not body or body == "" then
      return true
    end

    return Utils.jsonDecode(logger, body)
  end

  if status == 401 or status == 403 then
    return Utils.throw("badApiKey")
  end

  if status == 404 then
    return Utils.throw("notFound")
  end

  local message = tostring(status)
  if body and body ~= "" then
    local decoded = Utils.jsonDecode(logger, body) --[[@as any]]
    if Utils.isSuccess(decoded) and type(decoded) == "table" then
      ---@type string[]
      local messages = {}
      if type(decoded.errors) == "table" and #decoded.errors > 0 then
        -- Immich v4 gives validation errors as a list of issues, each with a
        -- message and the path of the field it is about.
        for _, issue in ipairs(decoded.errors) do
          if type(issue) == "table" then
            local text = tostring(issue.message)
            if type(issue.path) == "table" and #issue.path > 0 then
              ---@type string[]
              local parts = {}
              for _, part in ipairs(issue.path) do
                table.insert(parts, tostring(part))
              end
              text = table.concat(parts, ".") .. ": " .. text
            end
            table.insert(messages, text)
          end
        end
      elseif type(decoded.message) == "table" then
        -- Older servers give validation errors as a list of messages.
        for _, m in ipairs(decoded.message) do
          table.insert(messages, tostring(m))
        end
      elseif decoded.message then
        table.insert(messages, tostring(decoded.message))
      end

      if #messages > 0 then
        message = table.concat(messages, "; ")
      end
    end
  end

  -- The server reports some missing items, such as deleted assets, as a bad
  -- request rather than not found: "Not found or no asset.read access" when
  -- the access check fails, or "Asset not found" when an asset is deleted
  -- after the access check passed.
  if status == 400 and (string.match(message, "^Not found") or string.match(message, "^%a+ not found$")) then
    logger:debug("Server reported item not found", body)
    return Utils.throw("notFound")
  end

  logger:error("Error response from server", status, body)
  return Utils.throw("serverError", { message })
end

---@private
---@param method HttpMethod
---@param path string
---@param body table?
---@return any | Error
function API:request(method, path, body)
  local url = self.apiUrl .. path
  logger:trace(method, url)

  local headers = {
    { field = "x-api-key", value = self.apiKey },
    { field = "Accept", value = "application/json" },
  }

  if method == "GET" then
    return parseResponse(LrHttp.get(url, headers))
  end

  local encoded = "{}"
  if body then
    local result = Utils.jsonEncode(logger, body)
    if Utils.isError(result) then
      return result
    end
    encoded = result --[[@as string]]
  end

  table.insert(headers, { field = "Content-Type", value = "application/json" })

  return parseResponse(LrHttp.post(url, encoded, headers, method))
end

---@private
---@param path string
---@param chunks table[]
---@return any | Error
function API:multipart(path, chunks)
  local url = self.apiUrl .. path
  logger:trace("MULTIPART", url)

  local headers = {
    { field = "x-api-key", value = self.apiKey },
    { field = "Accept", value = "application/json" },
  }

  return parseResponse(LrHttp.postMultipart(url, chunks, headers, UPLOAD_TIMEOUT))
end

---@return User | Error
function API:checkConnection()
  return self:request("GET", "/users/me")
end

---@param id string
---@return Asset | Error
function API:getAsset(id)
  return self:request("GET", "/assets/" .. id)
end

--- Gets an asset, including one in the trash.
---@param id string
---@return Asset | false | Error # False if the asset does not exist.
function API:findAsset(id)
  local asset = self:getAsset(id)
  if Utils.isError(asset) then
    if Utils.error(asset).code == "notFound" then
      logger:debug("Asset", id, "does not exist")
      return false
    end

    return Utils.error(asset)
  end

  logger:debug("Asset", id, Utils.result(asset).isTrashed and "is in the trash" or "exists")
  return Utils.result(asset)
end

--- Checks whether an asset exists on the server, including in the trash,
--- without restoring it.
---@param id string
---@return boolean | Error
function API:assetExists(id)
  local asset = self:findAsset(id)
  if Utils.isError(asset) then
    return Utils.error(asset)
  end

  return asset ~= false
end

-- The most assets the server returns in one page of search results.
local SEARCH_PAGE = 1000

--- Lists the assets matching a search, excluding those in the trash and those
--- in the locked folder.
---@param filter table? A search filter. Leave out for every asset.
---@return Asset[] | Error
function API:searchAssets(filter)
  ---@type Asset[]
  local assets = {}
  ---@type string?
  local cursor

  repeat
    -- The server only pages by cursor when the request has a filter or an
    -- order, and an empty filter would be sent as an array.
    local result = self:request("POST", "/search/metadata", {
      filter = filter,
      orderBy = { field = "fileCreatedAt", direction = "asc" },
      size = SEARCH_PAGE,
      cursor = cursor,
    })
    if Utils.isError(result) then
      return Utils.error(result)
    end

    local response = Utils.result(result)
    if type(response) ~= "table" or type(response.assets) ~= "table" or type(response.assets.items) ~= "table" then
      return Utils.throw("serverError", { "unexpected search response" })
    end

    -- The search includes trashed assets when it has an order.
    for _, asset in ipairs(response.assets.items) do
      if not asset.isTrashed then
        table.insert(assets, asset)
      end
    end

    cursor = response.assets.nextCursor
  until not cursor

  return assets
end

---@param albumId string
---@return Asset[] | Error
function API:getAlbumAssets(albumId)
  return self:searchAssets({ albumIds = { any = { albumId } } })
end

--- The "LrNoodle" metadata the plugin stored when it uploaded the asset.
---@param id string
---@return UploadSource | false | Error # False if the asset has none.
function API:getUploadSource(id)
  local result = self:request("GET", "/assets/" .. id .. "/metadata")
  if Utils.isError(result) then
    return Utils.error(result)
  end

  local items = Utils.result(result)
  if type(items) ~= "table" then
    return Utils.throw("serverError", { "unexpected metadata response" })
  end

  for _, item in ipairs(items) do
    if item.key == "LrNoodle" and type(item.value) == "table" then
      return item.value
    end
  end

  return false
end

--- Stores the "LrNoodle" metadata on an existing asset, replacing any there.
---@param id string
---@param source UploadSource
---@return true | Error
function API:setUploadSource(id, source)
  logger:debug("Setting upload source of asset", id, source.publishService, source.photoUuid)
  local result = self:request("PUT", "/assets/" .. id .. "/metadata", {
    items = { { key = "LrNoodle", value = source } },
  })
  if Utils.isError(result) then
    return Utils.error(result)
  end
  return true
end

---@param ids string[]
---@return true | Error
function API:restoreAssets(ids)
  return self:request("POST", "/trash/restore/assets", { ids = ids })
end

---@param filePath string
---@param fileName string
---@param dates AssetDates
---@param source UploadSource? Stored as the asset's "LrNoodle" metadata. The server only stores it when the
---upload creates an asset, not for a duplicate, so use setUploadSource for a duplicate.
---@param sidecarPath string? An XMP sidecar file with metadata for the asset.
---@return UploadResult | Error
function API:uploadAsset(filePath, fileName, dates, source, sidecarPath)
  local chunks = {
    { name = "fileCreatedAt", value = Utils.formatTimestamp(dates.created) },
    { name = "fileModifiedAt", value = Utils.formatTimestamp(dates.modified) },
    {
      name = "assetData",
      fileName = fileName,
      filePath = filePath,
      contentType = "application/octet-stream",
    },
  }

  if source then
    local metadata = Utils.jsonEncode(logger, { { key = "LrNoodle", value = source } })
    if Utils.isError(metadata) then
      return Utils.error(metadata)
    end
    table.insert(chunks, { name = "metadata", value = Utils.result(metadata) })
  end

  if sidecarPath then
    table.insert(chunks, {
      name = "sidecarData",
      fileName = fileName .. ".xmp",
      filePath = sidecarPath,
      contentType = "application/rdf+xml",
    })
  end

  return self:multipart("/assets", chunks)
end

--- Copies everything except the sidecar from one asset to another. The
--- sidecar is not copied since any sidecar for the new asset is newer.
---@param sourceId string
---@param targetId string
---@return true | Error
function API:copyAsset(sourceId, targetId)
  return self:request("PUT", "/assets/copy", { sourceId = sourceId, targetId = targetId, sidecar = false })
end

---@param ids string[]
---@param force boolean? Delete permanently instead of moving to the trash.
---@return true | Error
function API:deleteAssets(ids, force)
  logger:debug(force and "Permanently deleting assets" or "Trashing assets", table.concat(ids, ", "))
  return self:request("DELETE", "/assets", { ids = ids, force = force or false })
end

--- Like deleteAssets but ignores assets that are already gone from the server.
---@param ids string[]
---@param force boolean? Delete permanently instead of moving to the trash.
---@return true | Error
function API:deleteAssetsIfExists(ids, force)
  local deleted = self:deleteAssets(ids, force)
  if not (Utils.isError(deleted) and Utils.error(deleted).code == "notFound") then
    return deleted
  end

  -- The server rejects the whole request if any of the assets is already gone.
  ---@type string[]
  local existing = {}
  for _, id in ipairs(ids) do
    local exists = self:assetExists(id)
    if Utils.isError(exists) then
      return Utils.error(exists)
    end
    if exists then
      table.insert(existing, id)
    end
  end

  if #existing == 0 then
    return true
  end

  return self:deleteAssets(existing, force)
end

--- Since the server cannot change an asset's file, a changed file is uploaded
--- as a new asset. This copies everything from the asset being replaced to the
--- new one. The caller is responsible for deleting the old asset, and the new
--- one if this fails.
---@param old Asset The asset being replaced, as fetched from the server.
---@param newId string
---@return true | Error
function API:copyFromAsset(old, newId)
  local oldId = old.id

  logger:debug("Copying asset", oldId, "to", newId)
  local copied = self:copyAsset(oldId, newId)
  if Utils.isError(copied) then
    logger:warn("Failed to copy asset", oldId, "to", newId, Utils.errorString(copied))
    return Utils.error(copied)
  end

  -- The copy doesn't include the visibility, which only the gallery sets. A
  -- new asset is on the timeline.
  local visibility = old.visibility
  if visibility and visibility ~= "timeline" then
    logger:debug("Setting visibility of asset", newId, "to", visibility)
    local updated = self:request("PUT", "/assets", { ids = { newId }, visibility = visibility })
    if Utils.isError(updated) then
      logger:warn("Failed to copy visibility of asset", oldId, "to", newId, Utils.errorString(updated))
      return Utils.error(updated)
    end
  end

  return true
end

--- Sets an asset's metadata. Any field left out is unchanged.
---@param id string
---@param metadata AssetMetadataUpdate
---@return Asset | Error
function API:updateAsset(id, metadata)
  return self:request("PUT", "/assets/" .. id, metadata)
end

--- Finds tags by their full paths, e.g. "Places/France/Paris", creating any
--- that don't exist along with their parents.
---@param values string[]
---@return Tag[] | Error
function API:upsertTags(values)
  return self:request("PUT", "/tags", { tags = values })
end

---@param tagIds string[]
---@param assetIds string[]
---@return true | Error
function API:tagAssets(tagIds, assetIds)
  return self:request("PUT", "/tags/assets", { tagIds = tagIds, assetIds = assetIds })
end

---@param tagId string
---@param assetIds string[]
---@return BulkIdResult[] | Error
function API:untagAssets(tagId, assetIds)
  return self:request("DELETE", "/tags/" .. tagId .. "/assets", { ids = assetIds })
end

---@param id string
---@return Album | Error
function API:getAlbum(id)
  return self:request("GET", "/albums/" .. id)
end

--- The albums the user owns or that are shared with them.
---@return Album[] | Error
function API:getAlbums()
  return self:request("GET", "/albums")
end

--- The albums that contain an asset.
---@param assetId string
---@return Album[] | Error
function API:getAlbumsForAsset(assetId)
  return self:request("GET", "/albums?assetId=" .. assetId)
end

-- The most assets the server accepts in one spaces lookup.
local SPACES_BATCH = 1000

--- The shared spaces that show each of the given assets, by any route. Only
--- Noodle Gallery has shared spaces; an Immich server reports none.
---@param assetIds string[]
---@return { [string]: string[] } | Error # Space IDs keyed by asset ID. Assets in no spaces are left out.
function API:getAssetSpaces(assetIds)
  ---@type { [string]: string[] }
  local spaces = {}

  if self.spacesUnsupported then
    return spaces
  end

  for first = 1, #assetIds, SPACES_BATCH do
    ---@type string[]
    local batch = {}
    for i = first, math.min(first + SPACES_BATCH - 1, #assetIds) do
      table.insert(batch, assetIds[i])
    end

    local result = self:request("POST", "/assets/spaces", { assetIds = batch })
    if Utils.isError(result) then
      if Utils.error(result).code == "notFound" then
        logger:debug("Server doesn't support shared spaces")
        self.spacesUnsupported = true
        return {}
      end
      return Utils.error(result)
    end

    local response = Utils.result(result)
    if type(response) ~= "table" or type(response.assets) ~= "table" then
      return Utils.throw("serverError", { "unexpected shared spaces response" })
    end

    for _, item in ipairs(response.assets) do
      spaces[item.assetId] = item.spaceIds
    end
  end

  return spaces
end

--- Whether the server is Noodle Gallery rather than Immich. The repository the
--- server was built from says which, if it is a known one and the API key may
--- read it. Otherwise a server with shared spaces is taken to be Noodle
--- Gallery. Immich reports listing them as not found, whereas Noodle Gallery
--- lists them, or rejects the API key if it may not read them.
---@return boolean | Error
function API:isNoodle()
  if self.noodle ~= nil then
    return self.noodle
  end

  local about = self:request("GET", "/server/about")
  if Utils.isError(about) then
    if Utils.error(about).code ~= "badApiKey" then
      return Utils.error(about)
    end
    logger:debug("Not allowed to read the server's details")
  else
    local repository = Utils.result(about).repository
    local known = KNOWN_REPOSITORIES[tostring(repository)]
    if known ~= nil then
      logger:debug("Server is built from", repository, known and "so is Noodle Gallery" or "so is Immich")
      self.noodle = known
      return known
    end
    logger:debug("Server is built from unknown repository", repository)
  end

  local spaces = self:request("GET", "/shared-spaces")
  if Utils.isError(spaces) then
    local code = Utils.error(spaces).code
    if code ~= "notFound" and code ~= "badApiKey" then
      return Utils.error(spaces)
    end
  end

  self.noodle = not (Utils.isError(spaces) and Utils.error(spaces).code == "notFound")
  logger:debug(
    self.noodle and "Server has shared spaces so is Noodle Gallery" or "Server has no shared spaces so is Immich"
  )
  return self.noodle
end

---@param spaceId string
---@param assetIds string[]
---@return true | Error
function API:addAssetsToSpace(spaceId, assetIds)
  return self:request("POST", "/shared-spaces/" .. spaceId .. "/assets", { assetIds = assetIds })
end

---@param name string
---@return Album | Error
function API:createAlbum(name)
  return self:request("POST", "/albums", { albumName = name })
end

---@param id string
---@param name string
---@return Album | Error
function API:renameAlbum(id, name)
  return self:request("PATCH", "/albums/" .. id, { albumName = name })
end

---@param id string
---@return true | Error
function API:deleteAlbum(id)
  return self:request("DELETE", "/albums/" .. id)
end

---@param albumId string
---@param ids string[]
---@return BulkIdResult[] | Error
function API:addAssetsToAlbum(albumId, ids)
  return self:request("PUT", "/albums/" .. albumId .. "/assets", { ids = ids })
end

---@param albumId string
---@param ids string[]
---@return BulkIdResult[] | Error
function API:removeAssetsFromAlbum(albumId, ids)
  return self:request("DELETE", "/albums/" .. albumId .. "/assets", { ids = ids })
end

---@param id string
---@return string
function API:assetUrl(id)
  return self.baseUrl .. "/photos/" .. id
end

---@param id string
---@return string
function API:albumUrl(id)
  return self.baseUrl .. "/albums/" .. id
end

--- The gallery's timeline, opened for collections without an album.
---@return string
function API:timelineUrl()
  return self.baseUrl .. "/photos"
end

---@param url string
---@return string
local function normalizeUrl(url)
  return (string.gsub(url, "/+$", ""))
end

---@param url string
---@return string
local function apiKeyStorageKey(url)
  return "apiKey:" .. normalizeUrl(url)
end

--- Stores the API key for a gallery in Lightroom's encrypted password storage.
---@param url string
---@param apiKey string
function API.storeApiKey(url, apiKey)
  LrPasswords.store(apiKeyStorageKey(url), apiKey)
end

--- Retrieves the stored API key for a gallery.
---@param url string
---@return string?
function API.retrieveApiKey(url)
  return LrPasswords.retrieve(apiKeyStorageKey(url))
end

--- Creates an API for the gallery. If the settings don't include an API key
--- the stored key for the gallery is used.
---@param settings PublishSettings
---@return API
function API.new(settings)
  local baseUrl = normalizeUrl(settings.url or "")

  ---@type API
  local api = {
    baseUrl = baseUrl,
    apiUrl = baseUrl .. "/api",
    apiKey = settings.apiKey or API.retrieveApiKey(baseUrl) or "",
  }
  setmetatable(api, { __index = API })

  return api
end

return API
