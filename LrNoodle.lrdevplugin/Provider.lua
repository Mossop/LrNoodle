local LrApplication = import("LrApplication")
local LrBinding = import("LrBinding")
local LrDate = import("LrDate")
local LrDialogs = import("LrDialogs")
local LrExportSettings = import("LrExportSettings")
local LrErrors = import("LrErrors")
local LrFileUtils = import("LrFileUtils")
local LrFunctionContext = import("LrFunctionContext")
local LrView = import("LrView")
local LrColor = import("LrColor")
local LrPathUtils = import("LrPathUtils")
local LrTasks = import("LrTasks")

local API = require("API")
local json = require("json")
local Utils = require("Utils")
local ProgressScope = require("ProgressScope")
local Sidecar = require("Sidecar")

local logger = require("Logging")("Provider")

local bind = LrView.bind

local Provider = {}

-- The same provider handles plain exports, which keep no link between photos
-- and assets, and publish services.
Provider.supportsIncrementalPublish = true

Provider.canExportVideo = true

Provider.small_icon = "icon.png"

Provider.hideSections = {
  "exportLocation",
  "fileNaming",
}

-- The API key is kept in Lightroom's encrypted password storage rather than in
-- the settings. Lightroom only enables saving an existing service when a
-- setting changes, so editing the key sets `apiKeyChanged` to the time of the
-- edit.
Provider.exportPresetFields = {
  { key = "url", default = "" },
  { key = "replacePeopleTags", default = false },
  { key = "peopleReplacementTag", default = "" },
  { key = "replacePeopleInVideos", default = false },
  { key = "serviceId", default = "" },
  { key = "apiKeyChanged", default = 0 },
  { key = "exportToAlbum", default = false },
  { key = "exportAlbumId", default = "" },
}

Provider.publish_fallbackNameBinding = "url"

Provider.titleForGoToPublishedCollection = LOC("$$$/LrNoodle/GoToCollection=Show in Noodle Gallery")

---@param publishSettings PublishSettings
---@return boolean
function Provider.canAddCommentsToService(publishSettings) -- luacheck: ignore publishSettings
  return false
end

---@param publishSettings PublishSettings
---@return table
function Provider.getCollectionBehaviorInfo(publishSettings) -- luacheck: ignore publishSettings
  return {
    defaultCollectionName = LOC("$$$/LrNoodle/DefaultCollection=Photos"),
    defaultCollectionCanBeDeleted = true,
    canAddCollection = true,
  }
end

--- The settings stored with the collection.
---@param collection LrPublishedCollection
---@return CollectionSettings
local function collectionSettings(collection)
  return collection:getCollectionInfoSummary().collectionSettings or {}
end

--- Whether the collection's photos are added to an album in the gallery. A
--- collection without an album never records a remote ID.
---@param collection LrPublishedCollection
---@return boolean
local function publishesToAlbum(collection)
  return collectionSettings(collection).publishToAlbum == true
end

--- Treats an album that no longer exists on the server as success.
---@generic T
---@param result T | Error
---@return T | true | Error
local function ignoreMissingAlbum(result)
  if Utils.isError(result) and Utils.error(result).code == "notFound" then
    logger:info("Album no longer exists on the server")
    return true
  end

  return result
end

--- The service's collections linked to the album.
---@param publishService LrPublishService
---@param albumId string
---@return LrPublishedCollection[]
local function linkedCollections(publishService, albumId)
  ---@type LrPublishedCollection[]
  local linked = {}
  for _, collection in ipairs(Utils.listCollections(publishService)) do
    local remoteId = collection:getRemoteId()
    if remoteId and tostring(remoteId) == albumId then
      table.insert(linked, collection)
    end
  end
  return linked
end

--- Leaves out the assets that published photos in the album's other linked
--- collections still use, so they stay in the album.
---@param publishService LrPublishService
---@param collection LrPublishedCollection
---@param albumId string
---@param assetIds string[]
---@return string[]
local function withoutAssetsInLinkedCollections(publishService, collection, albumId, assetIds)
  ---@type { [string]: string }
  local usedBy = {}
  for _, other in ipairs(linkedCollections(publishService, albumId)) do
    if other.localIdentifier ~= collection.localIdentifier then
      for _, published in ipairs(other:getPublishedPhotos()) do
        local remoteId = published:getRemoteId()
        if remoteId then
          usedBy[tostring(remoteId)] = other:getName()
        end
      end
    end
  end

  ---@type string[]
  local result = {}
  for _, id in ipairs(assetIds) do
    if usedBy[id] then
      logger:debug("Keeping asset", id, "in album", albumId, "since it is used by collection", usedBy[id])
    else
      table.insert(result, id)
    end
  end
  return result
end

------------------------ Publishing

---@class RenditionPlan
---@field assetId string? An existing asset to use without uploading.
---@field needsUpload boolean Whether the image data must be uploaded.
---@field candidates string[] Assets an upload may replace, in order. The first that exists is replaced.
---@field others LrPublishedPhoto[] Published copies of this photo in the service's other collections.
---@field error Error? Set if the photo cannot be published.

--- A change to a published photo, applied to the catalog once publishing is
--- complete.
---@class PublishedPhotoUpdate
---@field published LrPublishedPhoto
---@field remoteId string? The new remote ID, if it is changing.
---@field remoteUrl string? The new remote URL, if it is changing.
---@field edited boolean? The new edited flag, if it is changing.

--- Applies the collected updates in a single catalog write.
---@param updates PublishedPhotoUpdate[]
local function applyUpdates(updates)
  if #updates == 0 then
    return
  end

  Utils.runWithWriteAccess(logger, "Update Published Photos", function()
    for _, update in ipairs(updates) do
      if update.remoteId then
        update.published:setRemoteId(update.remoteId)
      end
      if update.remoteUrl then
        update.published:setRemoteUrl(update.remoteUrl)
      end
      if update.edited ~= nil then
        update.published:setEditedFlag(update.edited)
      end
    end
  end)
end

--- Adds the collections' unedited published photos to a recreated album. Any
--- the server rejects are marked as edited so they will be republished.
---@param api API
---@param albumId string
---@param collections LrPublishedCollection[] The collections linked to the album.
---@param updates PublishedPhotoUpdate[]
local function restoreAlbumContents(api, albumId, collections, updates)
  ---@type { [string]: LrPublishedPhoto[] }
  local byAsset = {}
  ---@type string[]
  local assetIds = {}

  for _, collection in ipairs(collections) do
    for _, published in ipairs(collection:getPublishedPhotos()) do
      local remoteId = published:getRemoteId()
      if remoteId and not published:getEditedFlag() then
        local id = tostring(remoteId)
        if not byAsset[id] then
          byAsset[id] = {}
          table.insert(assetIds, id)
        end
        table.insert(byAsset[id], published)
      end
    end
  end

  if #assetIds == 0 then
    return
  end

  ---@param id string
  ---@param reason string
  local function republish(id, reason)
    logger:debug("Asset", id, "could not be added to the recreated album", reason, "so marking it edited")
    for _, published in ipairs(byAsset[id]) do
      table.insert(updates, { published = published, edited = true })
    end
  end

  logger:debug("Adding existing assets to the recreated album", table.concat(assetIds, ", "))
  local added = api:addAssetsToAlbum(albumId, assetIds)
  if Utils.isError(added) then
    logger:warn("Failed to add existing assets to the recreated album", Utils.errorString(added))
    for _, id in ipairs(assetIds) do
      republish(id, Utils.errorString(added))
    end
    return
  end

  for _, result in ipairs(Utils.result(added)) do
    if not result.success and result.error ~= "duplicate" and byAsset[result.id] then
      republish(result.id, tostring(result.error))
    end
  end
end

--- Whether a setting is missing or only whitespace.
---@param value string?
---@return boolean
local function isBlank(value)
  return string.match(value or "", "^%s*$") ~= nil
end

--- The name to create the collection's album with: the linked album's saved
--- name, otherwise the name chosen for a new album, otherwise the collection's.
---@param collection LrPublishedCollection
---@return string
local function albumNameFor(collection)
  local settings = collectionSettings(collection)
  if not isBlank(settings.albumName) then
    return settings.albumName --[[@as string]]
  end
  if not isBlank(settings.newAlbumName) then
    return settings.newAlbumName --[[@as string]]
  end
  return collection:getName()
end

--- Finds the album for the collection. The album is normally linked when the
--- collection is created, but if that failed the chosen album is linked now,
--- or a new one created. An album deleted from the server is recreated, and
--- every collection linked to it is linked to the new album.
---@param api API
---@param exportContext LrExportContext
---@param updates PublishedPhotoUpdate[]
---@return string | Error
local function ensureAlbum(api, exportContext, updates)
  local collection = exportContext.publishedCollection
  local settings = collectionSettings(collection)
  local remoteId = collection:getRemoteId()

  ---@type string?
  local albumId = remoteId and tostring(remoteId) or nil
  if not albumId and not isBlank(settings.albumId) and settings.albumId ~= "new" then
    logger:debug("Collection", collection:getName(), "isn't linked to its chosen album", settings.albumId, "yet")
    albumId = settings.albumId
  end

  if albumId then
    local existing = api:getAlbum(albumId)
    if Utils.isSuccess(existing) then
      if remoteId then
        logger:debug("Using existing album", albumId)
      else
        logger:debug("Linking collection", collection:getName(), "to album", albumId)
        exportContext.exportSession:recordRemoteCollectionId(albumId)
        exportContext.exportSession:recordRemoteCollectionUrl(api:albumUrl(albumId))
      end
      return albumId
    end

    if Utils.error(existing).code ~= "notFound" then
      return Utils.error(existing)
    end

    logger:warn("Album no longer exists on the server, creating a new one", albumId)
  end

  local album = api:createAlbum(albumNameFor(collection))
  if Utils.isError(album) then
    return Utils.error(album)
  end

  local newAlbumId = Utils.result(album).id
  local newAlbumUrl = api:albumUrl(newAlbumId)
  logger:debug("Created album", newAlbumId, "for collection", collection:getName())
  exportContext.exportSession:recordRemoteCollectionId(newAlbumId)
  exportContext.exportSession:recordRemoteCollectionUrl(newAlbumUrl)

  if not albumId then
    return newAlbumId
  end

  -- The other collections linked to the deleted album share the new one.
  local linked = { collection }
  ---@type LrPublishedCollection[]
  local others = {}
  for _, other in ipairs(linkedCollections(exportContext.publishService, albumId)) do
    if other.localIdentifier ~= collection.localIdentifier then
      table.insert(linked, other)
      table.insert(others, other)
    end
  end

  if #others > 0 then
    Utils.runWithWriteAccess(logger, "Link Recreated Album", function()
      for _, other in ipairs(others) do
        logger:debug("Linking collection", other:getName(), "to recreated album", newAlbumId)
        other:setRemoteId(newAlbumId)
        other:setRemoteUrl(newAlbumUrl)
      end
    end)
  end

  restoreAlbumContents(api, newAlbumId, linked, updates)

  return newAlbumId
end

--- The service's published photos and albums.
---@class ServiceContents
---@field elsewhere { [number]: LrPublishedPhoto[] } Published copies of photos in the collections other than the
---one given, keyed by the photo's local identifier.
---@field byAsset { [string]: LrPublishedPhoto[] } Published photos in all of the collections, keyed by asset.
---@field albums { [string]: string[] } The albums published from the collections, mapped to the names of the
---collections linked to them.
---@field assetAlbums { [string]: { [string]: boolean } } For each asset, the albums of the collections with a
---published photo that uses it.
---@field withAlbum { [LrPublishedPhoto]: boolean } The published photos in collections that add them to an
---album.

--- Records that a published photo using the asset belongs in the album.
---@param contents ServiceContents
---@param assetId string
---@param albumId string
local function addAssetAlbum(contents, assetId, albumId)
  contents.assetAlbums[assetId] = contents.assetAlbums[assetId] or {}
  contents.assetAlbums[assetId][albumId] = true
end

--- Records that the collection's published photos belong in the album.
---@param contents ServiceContents
---@param collection LrPublishedCollection
---@param albumId string
local function addCollectionAlbum(contents, collection, albumId)
  contents.albums[albumId] = contents.albums[albumId] or {}
  table.insert(contents.albums[albumId], collection:getName())

  for _, published in ipairs(collection:getPublishedPhotos()) do
    local remoteId = published:getRemoteId()
    if remoteId then
      addAssetAlbum(contents, tostring(remoteId), albumId)
    end
  end
end

--- Lists the service's published photos and albums in one pass over its
--- collections. Photos that have never been published are ignored.
---@param publishService LrPublishService
---@param exclude LrPublishedCollection?
---@return ServiceContents
local function serviceContents(publishService, exclude)
  ---@type ServiceContents
  local contents = { elsewhere = {}, byAsset = {}, albums = {}, assetAlbums = {}, withAlbum = {} }

  for _, collection in ipairs(Utils.listCollections(publishService)) do
    -- A collection without an album has no remote ID so adds no albums.
    local albumId = collection:getRemoteId()
    if albumId then
      addCollectionAlbum(contents, collection, tostring(albumId))
    end
    local withAlbum = publishesToAlbum(collection)

    local excluded = exclude ~= nil and collection.localIdentifier == exclude.localIdentifier
    for _, published in ipairs(collection:getPublishedPhotos()) do
      local remoteId = published:getRemoteId()
      if remoteId then
        local id = tostring(remoteId)
        contents.byAsset[id] = contents.byAsset[id] or {}
        table.insert(contents.byAsset[id], published)
        if withAlbum then
          contents.withAlbum[published] = true
        end

        if not excluded then
          local localId = published:getPhoto().localIdentifier
          contents.elsewhere[localId] = contents.elsewhere[localId] or {}
          table.insert(contents.elsewhere[localId], published)
        end
      end
    end
  end

  return contents
end

--- Looks up assets on the server, remembering them so each asset is only
--- fetched once.
---@class AssetChecker
---@field find fun(id: string): Asset | false | Error Gets an asset, including one in the trash, without restoring it.
---False if it doesn't exist.
---@field ensure fun(id: string): boolean | Error Checks an asset exists, restoring it from the trash.

---@param api API
---@return AssetChecker
local function assetChecker(api)
  ---@type { [string]: Asset | false }
  local assets = {}

  ---@param id string
  ---@return Asset | false | Error
  local function find(id)
    if assets[id] == nil then
      local asset = api:findAsset(id)
      if Utils.isError(asset) then
        return Utils.error(asset)
      end
      assets[id] = Utils.result(asset) --[[@as Asset | false]]
    end

    return assets[id]
  end

  ---@param id string
  ---@return boolean | Error
  local function ensure(id)
    local found = find(id)
    if Utils.isError(found) then
      return Utils.error(found)
    end

    local asset = Utils.result(found) --[[@as Asset | false]]
    if not asset then
      return false
    end

    if asset.isTrashed then
      logger:info("Restoring asset from the trash", id)
      local restored = api:restoreAssets({ id })
      if Utils.isError(restored) then
        return Utils.error(restored)
      end
      asset.isTrashed = false
    end

    return true
  end

  return { find = find, ensure = ensure }
end

--- Only an unedited copy elsewhere can avoid an upload, so only its asset is
--- checked here. The assets an upload may replace are checked once the photo
--- is rendered.
---@param rendition LrExportRendition
---@param others LrPublishedPhoto[]
---@param assets AssetChecker
---@return RenditionPlan
local function planRendition(rendition, others, assets)
  local photoId = rendition.photo.localIdentifier

  ---@type string[]
  local otherDescriptions = {}
  for _, other in ipairs(others) do
    table.insert(otherDescriptions, tostring(other:getRemoteId()) .. (other:getEditedFlag() and " (edited)" or ""))
  end
  logger:debug(
    "Planning photo",
    photoId,
    "current asset",
    rendition.publishedPhotoId,
    "copies elsewhere",
    table.concat(otherDescriptions, ", ")
  )

  -- If another copy is unedited the image on the server is already up to date.
  -- This collection's record of the asset may be stale so use the other copy's.
  for _, other in ipairs(others) do
    if not other:getEditedFlag() then
      local id = tostring(other:getRemoteId())
      local exists = assets.ensure(id)
      if Utils.isError(exists) then
        logger:warn("Photo", photoId, "failed to check asset", id, Utils.errorString(exists))
        return { needsUpload = false, candidates = {}, others = others, error = Utils.error(exists) }
      end

      if exists then
        logger:debug("Photo", photoId, "reusing unedited asset", id, "without uploading")
        return { assetId = id, needsUpload = false, candidates = {}, others = others }
      end

      logger:warn("Photo", photoId, "asset", id, "does not exist on the server")
    end
  end

  ---@type string[]
  local candidates = {}
  if rendition.publishedPhotoId then
    table.insert(candidates, tostring(rendition.publishedPhotoId))
  end
  for _, other in ipairs(others) do
    table.insert(candidates, tostring(other:getRemoteId()))
  end

  if #candidates == 0 then
    logger:debug("Photo", photoId, "has no existing asset, will upload a new asset")
  else
    logger:debug(
      "Photo",
      photoId,
      "will upload and replace the first existing asset of",
      table.concat(candidates, ", ")
    )
  end

  return { needsUpload = true, candidates = candidates, others = others }
end

---@param photo LrPhoto
---@return AssetDates
local function photoDates(photo)
  local created = photo:getRawMetadata("dateTimeOriginal")
    or photo:getRawMetadata("dateTimeDigitized")
    or photo:getRawMetadata("dateTime")
    or LrDate.currentTime()

  return {
    created = created,
    modified = photo:getRawMetadata("lastEditTime") or created,
  }
end

--- Lightroom doesn't embed metadata in videos so writes a sidecar holding it.
--- Photos with people get a sidecar holding their tags without the people.
--- Returns the sidecar's path, or nil if there is no sidecar to upload.
---@param rendition LrExportRendition
---@param path string The rendered file.
---@param settings MetadataSettings
---@return string | Error | nil
local function writeSidecar(rendition, path, settings)
  ---@type string?
  local xmp
  if rendition.photo:getRawMetadata("isVideo") then
    xmp = Sidecar.build(rendition.photo, settings)
  else
    xmp = Sidecar.buildTags(rendition.photo, settings)
  end

  if not xmp then
    logger:debug("Photo", rendition.photo.localIdentifier, "has no metadata for a sidecar")
    return nil
  end

  local sidecarPath = path .. ".xmp"
  local written = Sidecar.write(sidecarPath, xmp)
  if Utils.isError(written) then
    return Utils.error(written)
  end

  logger:debug("Photo", rendition.photo.localIdentifier, "uploading with sidecar", xmp)
  return sidecarPath
end

--- Copying an asset doesn't copy its shared spaces. Spaces that show the asset
--- through a linked album show the replacement already since its albums were
--- copied, but the replacement must be added to any others directly.
---@param api API
---@param photoId number
---@param oldId string
---@param newId string
---@return true | Error
local function copySpaces(api, photoId, oldId, newId)
  local spaces = api:getAssetSpaces({ oldId, newId })
  if Utils.isError(spaces) then
    return Utils.error(spaces)
  end
  spaces = Utils.result(spaces) --[[@as { [string]: string[] }]]

  ---@type { [string]: boolean }
  local alreadyShown = {}
  for _, spaceId in ipairs(spaces[newId] or {}) do
    alreadyShown[spaceId] = true
  end

  for _, spaceId in ipairs(spaces[oldId] or {}) do
    if not alreadyShown[spaceId] then
      logger:debug("Photo", photoId, "adding replacement asset", newId, "to shared space", spaceId)
      local added = api:addAssetsToSpace(spaceId, { newId })
      if Utils.isError(added) then
        return Utils.error(added)
      end
    end
  end

  return true
end

--- Tracks an asset uploaded while publishing a photo that the photo doesn't
--- reference yet. If publishing fails it must be deleted so it isn't left
--- orphaned on the server.
---@class UploadTracker
---@field uploadedId string?

--- Uploads a rendered file with the photo's dates and any sidecar it needs,
--- deleting the sidecar afterwards. An asset the upload creates is recorded in
--- the tracker.
---@param api API
---@param rendition LrExportRendition
---@param path string
---@param settings MetadataSettings
---@param source UploadSource? Stored as the asset's "LrNoodle" metadata if the upload creates an asset.
---@param tracker UploadTracker
---@return UploadResult | Error
local function uploadFile(api, rendition, path, settings, source, tracker)
  local photoId = rendition.photo.localIdentifier
  local fileName = LrPathUtils.leafName(path)
  local dates = photoDates(rendition.photo)

  local sidecar = writeSidecar(rendition, path, settings)
  if Utils.isError(sidecar) then
    return Utils.error(sidecar)
  end
  local sidecarPath = Utils.result(sidecar) --[[@as string?]]

  local uploaded = api:uploadAsset(path, fileName, dates, source, sidecarPath)

  if Utils.isSuccess(uploaded) and Utils.result(uploaded).status == "created" then
    -- A duplicate existed before the upload so is never tracked for deletion.
    tracker.uploadedId = Utils.result(uploaded).id
  end

  if sidecarPath then
    local deleted, reason = LrFileUtils.delete(sidecarPath)
    if not deleted then
      logger:warn("Photo", photoId, "failed to delete sidecar", sidecarPath, reason)
    end
  end

  if Utils.isError(uploaded) then
    logger:debug("Photo", photoId, "failed to upload", Utils.errorString(uploaded))
    return Utils.error(uploaded)
  end

  local result = Utils.result(uploaded) --[[@as UploadResult]]
  logger:debug("Photo", photoId, "uploaded as asset", result.id, result.status)
  return result
end

---@class UploadedRendition
---@field assetId string
---@field replacedId string? An asset whose details were all copied to the new asset.

---@param api API
---@param assets AssetChecker
---@param rendition LrExportRendition
---@param plan RenditionPlan
---@param path string
---@param settings MetadataSettings
---@param tracker UploadTracker
---@return UploadedRendition | Error
local function uploadRendition(api, assets, rendition, plan, path, settings, tracker)
  local photoId = rendition.photo.localIdentifier

  ---@type UploadSource
  local source = {
    publishService = (settings --[[@as PublishSettings]]).serviceId --[[@as string]],
    photoUuid = rendition.photo:getRawMetadata("uuid") --[[@as string]],
  }

  local uploaded = uploadFile(api, rendition, path, settings, source, tracker)
  if Utils.isError(uploaded) then
    return Utils.error(uploaded)
  end
  local result = Utils.result(uploaded) --[[@as UploadResult]]

  ---@type UploadedRendition
  local uploadedRendition = { assetId = result.id }

  if result.status == "duplicate" then
    -- The server already has an identical file, possibly uploaded some other
    -- way. Lightroom owns it from now on, so it is used like a new upload. It
    -- may be in the trash, which the server doesn't report.
    local exists = assets.ensure(result.id)
    if Utils.isError(exists) then
      logger:debug("Photo", photoId, "failed to check existing asset", result.id, Utils.errorString(exists))
      return Utils.error(exists)
    end

    -- The server doesn't store the metadata for a duplicate.
    logger:debug("Photo", photoId, "recording the publish service on existing asset", result.id)
    local recorded = api:setUploadSource(result.id, source)
    if Utils.isError(recorded) then
      logger:debug("Photo", photoId, "failed to set upload source of", result.id, Utils.errorString(recorded))
      return Utils.error(recorded)
    end

    -- If the photo already uses the asset there is nothing to copy to it.
    for _, id in ipairs(plan.candidates) do
      if id == result.id then
        logger:debug("Photo", photoId, "already uses existing asset", result.id, "so replacing nothing")
        return uploadedRendition
      end
    end
  end

  -- An asset in the trash is copied without restoring it since it will be
  -- permanently deleted.
  for _, id in ipairs(plan.candidates) do
    local found = assets.find(id)
    if Utils.isError(found) then
      logger:debug("Photo", photoId, "failed to check asset to replace", id, Utils.errorString(found))
      return Utils.error(found)
    end

    local old = Utils.result(found) --[[@as Asset | false]]
    if old then
      local copied = api:copyFromAsset(old, result.id)
      if Utils.isError(copied) then
        logger:debug("Photo", photoId, "failed to replace asset", id, Utils.errorString(copied))
        return Utils.error(copied)
      end

      local spaces = copySpaces(api, photoId, id, result.id)
      if Utils.isError(spaces) then
        logger:debug("Photo", photoId, "failed to copy shared spaces", id, Utils.errorString(spaces))
        return Utils.error(spaces)
      end

      logger:debug("Photo", photoId, "replaced asset", id, "with", result.id)
      uploadedRendition.replacedId = id
      return uploadedRendition
    end

    logger:debug("Photo", photoId, "asset to replace", id, "no longer exists")
  end

  if #plan.candidates > 0 then
    logger:debug("Photo", photoId, "has no existing asset to replace")
  end

  return uploadedRendition
end

--- The outcome of publishing a photo. Cleaning up after it must wait until
--- the photo references the new asset.
---@class PublishResult
---@field assetId string
---@field replacedId string? An asset whose details were all copied to the new asset.
---@field staleIds string[] Other assets previously used for the photo.
---@field changed LrPublishedPhoto[] Copies in other collections that reference a different asset.

--- Adds an asset to an album. An asset already in the album is fine.
---@param api API
---@param photoId number
---@param albumId string
---@param assetId string
---@return true | Error
local function addToAlbum(api, photoId, albumId, assetId)
  local added = api:addAssetsToAlbum(albumId, { assetId })
  if Utils.isError(added) then
    logger:debug("Photo", photoId, "failed to add asset", assetId, "to album", albumId, Utils.errorString(added))
    return Utils.error(added)
  end

  for _, result in ipairs(Utils.result(added)) do
    if not result.success and result.error ~= "duplicate" then
      logger:debug("Photo", photoId, "album", albumId, "rejected asset", assetId, result.error)
      return Utils.throw("albumAdd", { tostring(result.error) })
    end
  end

  return true
end

---@param api API
---@param assets AssetChecker
---@param albumId string? The collection's album, nil for a collection without one.
---@param rendition LrExportRendition
---@param plan RenditionPlan
---@param path string?
---@param settings MetadataSettings
---@param tracker UploadTracker
---@return PublishResult | Error
local function publishRendition(api, assets, albumId, rendition, plan, path, settings, tracker)
  local photoId = rendition.photo.localIdentifier
  local assetId = plan.assetId
  ---@type string?
  local replacedId

  if plan.needsUpload then
    if not path then
      return Utils.throw("renderFailed")
    end

    local uploaded = uploadRendition(api, assets, rendition, plan, path, settings, tracker)
    if Utils.isError(uploaded) then
      return Utils.error(uploaded)
    end
    local result = Utils.result(uploaded) --[[@as UploadedRendition]]
    assetId = result.assetId
    replacedId = result.replacedId
  end

  if not assetId then
    return Utils.throw("renderFailed")
  end

  if albumId then
    local added = addToAlbum(api, photoId, albumId, assetId)
    if Utils.isError(added) then
      return Utils.error(added)
    end

    logger:debug("Photo", photoId, "published as asset", assetId, "in album", albumId)
  else
    logger:debug("Photo", photoId, "published as asset", assetId, "without an album")
  end

  -- Once the photo references this asset every other published copy of the
  -- photo must reference it too and any other asset previously used for the
  -- photo must be removed.

  ---@type { [string]: boolean }
  local stale = {}

  ---@param id string
  local function seen(id)
    if id ~= assetId and id ~= replacedId then
      stale[id] = true
    end
  end

  -- This collection's previous asset if the photo now uses a different one.
  if rendition.publishedPhotoId then
    seen(tostring(rendition.publishedPhotoId))
  end

  ---@type LrPublishedPhoto[]
  local changed = {}
  for _, other in ipairs(plan.others) do
    local otherId = tostring(other:getRemoteId())
    if otherId ~= assetId then
      table.insert(changed, other)
      seen(otherId)
    end
  end

  ---@type string[]
  local staleIds = {}
  for id in pairs(stale) do
    table.insert(staleIds, id)
  end
  table.sort(staleIds)

  return {
    assetId = assetId,
    replacedId = replacedId,
    staleIds = staleIds,
    changed = changed,
  }
end

--- Filters out assets that are in use somewhere Lightroom doesn't control, so
--- they are never deleted: in a shared space, or in an album other than those
--- allowed. If the checks fail the assets are kept.
---@param api API
---@param assetIds string[]
---@param allowedAlbums fun(id: string): { [string]: any } The albums each asset may be in and still be deleted.
---@param collectionsForAlbum { [string]: string[] } The published albums, for explaining decisions in the log.
---@return string[] # The assets that can be deleted.
local function withoutAssetsUsedElsewhere(api, assetIds, allowedAlbums, collectionsForAlbum)
  if #assetIds == 0 then
    return assetIds
  end

  local spaces = api:getAssetSpaces(assetIds)
  if Utils.isError(spaces) then
    logger:warn("Keeping assets since checking shared spaces failed", Utils.errorString(spaces))
    return {}
  end
  spaces = Utils.result(spaces) --[[@as { [string]: string[] }]]

  ---@type string[]
  local deletable = {}
  for _, id in ipairs(assetIds) do
    local keep = false

    if spaces[id] and #spaces[id] > 0 then
      logger:debug("Keeping asset", id, "which is in shared spaces", table.concat(spaces[id], ", "))
      keep = true
    else
      local albums = api:getAlbumsForAsset(id)
      if Utils.isError(albums) then
        logger:warn("Keeping asset", id, "since checking its albums failed", Utils.errorString(albums))
        keep = true
      else
        local allowed = allowedAlbums(id)
        for _, album in
          ipairs(Utils.result(albums) --[[@as Album[] ]])
        do
          if not allowed[album.id] then
            local collectionNames = collectionsForAlbum[album.id]
            if collectionNames then
              logger:debug(
                "Keeping asset",
                id,
                "which is in album",
                album.albumName,
                "but not in its collections",
                table.concat(collectionNames, ", ")
              )
            else
              logger:debug("Keeping asset", id, "which is in album", album.albumName, "not published from Lightroom")
            end
            keep = true
            break
          end
        end
      end
    end

    if not keep then
      table.insert(deletable, id)
    end
  end

  return deletable
end

--- Deletes an asset uploaded for a photo that failed to publish or export.
---@param api API
---@param photoId number
---@param action string "publish" or "export", for the log.
---@param tracker UploadTracker
local function discardUpload(api, photoId, action, tracker)
  local id = tracker.uploadedId
  if not id then
    return
  end

  logger:warn("Photo", photoId, "failed to " .. action .. ", permanently deleting its uploaded asset", id)
  local deleted = api:deleteAssets({ id }, true)
  if Utils.isError(deleted) then
    logger:error("Photo", photoId, "failed to delete uploaded asset", id, Utils.errorString(deleted))
  end
end

--- The assets to delete once every photo has been published.
---@class Cleanup
---@field replaced string[] Assets whose details were all copied to a new asset.
---@field stale string[] Other assets previously used for the published photos.
---@field staleFor { [string]: { [number]: boolean } } The photos each stale asset was previously used for.

--- Deletes the assets the published photos no longer use, in one request.
---@param api API
---@param cleanup Cleanup
---@param contents ServiceContents
---@param updates PublishedPhotoUpdate[]
local function cleanUp(api, cleanup, contents, updates)
  ---@type { [string]: boolean }
  local replaced = {}
  ---@type string[]
  local toDelete = {}

  -- Everything was copied from a replaced asset so it is always deleted.
  for _, id in ipairs(cleanup.replaced) do
    if not replaced[id] then
      replaced[id] = true
      table.insert(toDelete, id)
    end
  end

  ---@type string[]
  local stale = {}
  for _, id in ipairs(cleanup.stale) do
    if not replaced[id] then
      table.insert(stale, id)
    end
  end

  -- Nothing was copied from these so keep any that are used somewhere
  -- Lightroom doesn't control, including a published album that it was added
  -- to in the gallery rather than through its collection.
  local staleToDelete = withoutAssetsUsedElsewhere(api, stale, function(id)
    return contents.assetAlbums[id] or {}
  end, contents.albums)
  for _, id in ipairs(staleToDelete) do
    table.insert(toDelete, id)
  end

  if #toDelete == 0 then
    return
  end

  logger:debug("Permanently deleting stale assets", table.concat(toDelete, ", "))
  local deleted = api:deleteAssetsIfExists(toDelete, true)
  if Utils.isError(deleted) then
    logger:warn("Failed to delete stale assets", Utils.errorString(deleted))
    return
  end

  -- Other photos may still reference a deleted asset, e.g. a virtual copy that
  -- matched it as a duplicate, so they must be republished. The copies of the
  -- photos that used it were already pointed at their new assets.
  for _, id in ipairs(staleToDelete) do
    for _, published in ipairs(contents.byAsset[id] or {}) do
      local photoId = published:getPhoto().localIdentifier
      if not cleanup.staleFor[id][photoId] then
        logger:debug("Photo", photoId, "used deleted asset", id, "so marking it edited")
        table.insert(updates, { published = published, edited = true })
      end
    end
  end
end

--- Once the photo references its new asset, queues the assets the photo
--- previously used for deletion and points the photo's other published copies
--- at the new asset.
---@param api API
---@param photoId number
---@param result PublishResult
---@param assets AssetChecker
---@param cleanup Cleanup
---@param contents ServiceContents
---@param updates PublishedPhotoUpdate[]
local function finishPublish(api, photoId, result, assets, cleanup, contents, updates)
  local assetId = result.assetId

  if result.replacedId then
    logger:debug("Photo", photoId, "will permanently delete replaced asset", result.replacedId)
    table.insert(cleanup.replaced, result.replacedId)
  end

  for _, id in ipairs(result.staleIds) do
    local found = assets.find(id)
    if Utils.isError(found) then
      logger:warn("Photo", photoId, "failed to check stale asset", id, Utils.errorString(found))
    elseif Utils.result(found) then
      logger:debug("Photo", photoId, "will permanently delete stale asset", id, "unless it is used outside Lightroom")
      if not cleanup.staleFor[id] then
        cleanup.staleFor[id] = {}
        table.insert(cleanup.stale, id)
      end
      cleanup.staleFor[id][photoId] = true
    else
      logger:debug("Photo", photoId, "stale asset", id, "is already gone from the server")
    end
  end

  -- The new asset may not be in the other collections' albums so copies in
  -- collections with an album need to be republished. A copy in a collection
  -- without one is then exactly as republishing it would leave it, so it is
  -- no longer edited.
  for _, other in ipairs(result.changed) do
    local withAlbum = contents.withAlbum[other] == true
    logger:debug(
      "Photo",
      photoId,
      "changing copy elsewhere from asset",
      other:getRemoteId(),
      "to",
      assetId,
      withAlbum and "and marking it edited" or "and marking it published since its collection has no album"
    )
    table.insert(updates, {
      published = other,
      remoteId = assetId,
      remoteUrl = api:assetUrl(assetId),
      edited = withAlbum,
    })
  end
end

--- Publishes or exports a photo. Any asset uploaded that is still in the
--- tracker is permanently deleted if anything fails, including an unexpected
--- error or cancellation.
---@generic T
---@param api API
---@param photoId number
---@param action string "publish" or "export".
---@param func fun(tracker: UploadTracker): T | Error
---@return T | Error
local function protectUpload(api, photoId, action, func)
  ---@type UploadTracker
  local tracker = {}

  local success, result = LrFunctionContext.pcallWithContext(action .. "Photo", function()
    return func(tracker)
  end)

  if success and Utils.isSuccess(result) then
    return result
  end

  discardUpload(api, photoId, action, tracker)

  if success then
    return result
  end

  if LrErrors.isCanceledError(result) then
    LrErrors.throwCanceled()
  end

  logger:error("Photo", photoId, "failed to " .. action, result)
  return Utils.throw("exception", { tostring(result) })
end

--- Publishes a photo and records its asset. Any asset uploaded is deleted if
--- anything fails, including an unexpected error, before the photo references
--- it.
---@param api API
---@param assets AssetChecker
---@param albumId string? The collection's album, nil for a collection without one.
---@param rendition LrExportRendition
---@param plan RenditionPlan
---@param path string?
---@param settings MetadataSettings
---@return PublishResult | Error
local function publishAndRecord(api, assets, albumId, rendition, plan, path, settings)
  return protectUpload(api, rendition.photo.localIdentifier, "publish", function(tracker)
    local published = publishRendition(api, assets, albumId, rendition, plan, path, settings, tracker)
    if Utils.isError(published) then
      return published
    end

    local assetId = Utils.result(published).assetId
    rendition:recordPublishedPhotoId(assetId)
    -- The photo now references the asset so it must not be deleted.
    tracker.uploadedId = nil
    rendition:recordPublishedPhotoUrl(api:assetUrl(assetId))

    return published
  end)
end

--- The work left once photos have been published, done even if publishing is
--- interrupted.
---@class PublishSession
---@field updates PublishedPhotoUpdate[] Changes to published photos, applied to the catalog at the end.
---@field cleanUp fun()? Deletes the assets the published photos no longer use, if that hasn't been done yet.

--- Deletes the assets the published photos no longer use, unless already done.
---@param session PublishSession
local function runCleanUp(session)
  local clean = session.cleanUp
  session.cleanUp = nil
  if clean then
    clean()
  end
end

-- The steps publishPhotos reports progress for: setup, planning, then
-- rendering and uploading, which take most of the time so get the rest.
local PUBLISH_STEPS = 10
local PUBLISH_UPLOAD_STEPS = 8

--- Publishes the photos in the export, collecting the changes needed to other
--- published photos.
---@param exportContext LrExportContext
---@param scope ProgressScope
---@param session PublishSession
local function publishPhotos(exportContext, scope, session)
  local updates = session.updates
  local exportSession = exportContext.exportSession
  local photoCount = exportSession:countRenditions()

  local settings = exportContext.propertyTable --[[@as PublishSettings]]

  -- Lightroom only saves the settings from the settings dialog, so a service
  -- created before the ID existed must have its settings saved first.
  if (settings.serviceId or "") == "" then
    logger:warn("The publish service has no ID")
    error(Utils.errorString(Utils.throw("noServiceId")))
  end

  local api = API.new(settings)

  ---@type string?
  local albumId
  if publishesToAlbum(exportContext.publishedCollection) then
    local album = ensureAlbum(api, exportContext, updates)
    if Utils.isError(album) then
      error(Utils.errorString(album))
    end
    albumId = Utils.result(album) --[[@as string]]
  else
    logger:debug("Collection", exportContext.publishedCollection:getName(), "publishes without an album")
    exportContext.exportSession:recordRemoteCollectionUrl(api:timelineUrl())
  end

  local contents = serviceContents(exportContext.publishService, exportContext.publishedCollection)
  local recordedAlbum = exportContext.publishedCollection:getRemoteId()
  if albumId and (not recordedAlbum or tostring(recordedAlbum) ~= albumId) then
    -- The collection's album may have just been linked or created so isn't
    -- recorded yet.
    addCollectionAlbum(contents, exportContext.publishedCollection, albumId)
  end

  ---@type Cleanup
  local cleanup = { replaced = {}, stale = {}, staleFor = {} }
  session.cleanUp = function()
    cleanUp(api, cleanup, contents, updates)
  end

  scope:advance()

  ---@type { [number]: RenditionPlan }
  local plans = {}
  -- Assets that may be used are restored from the trash but assets being
  -- replaced or cleaned up are not, since they will be permanently deleted.
  local assets = assetChecker(api)

  scope:childScope(photoCount, function(renditionScope)
    for _, rendition in renditionScope:iter(exportSession:renditions()) do
      if albumId and rendition.publishedPhotoId then
        addAssetAlbum(contents, tostring(rendition.publishedPhotoId), albumId)
      end

      local plan = planRendition(rendition, contents.elsewhere[rendition.photo.localIdentifier] or {}, assets)
      plans[rendition.photo.localIdentifier] = plan

      if plan.error or not plan.needsUpload then
        rendition:skipRender()
      end
    end
  end)

  exportContext:startRendering()

  scope:childScope(photoCount, function(renditionScope)
    for _, rendition in renditionScope:iter(exportSession:renditions()) do
      local plan = plans[rendition.photo.localIdentifier]

      local success, pathOrMessage = rendition:waitForRender()

      if plan.error then
        rendition:uploadFailed(Utils.errorString(plan.error))
      elseif plan.needsUpload and not success then
        logger:debug("Photo", rendition.photo.localIdentifier, "failed to render", pathOrMessage)
        rendition:uploadFailed(pathOrMessage or Utils.errorString(Utils.throw("renderFailed")))
      else
        local path = success and pathOrMessage or nil
        local result = publishAndRecord(
          api,
          assets,
          albumId,
          rendition,
          plan,
          path,
          exportContext.propertyTable --[[@as MetadataSettings]]
        )

        if Utils.isError(result) then
          rendition:uploadFailed(Utils.errorString(result))
        else
          finishPublish(api, rendition.photo.localIdentifier, Utils.result(result), assets, cleanup, contents, updates)
        end
      end
    end
  end, PUBLISH_UPLOAD_STEPS)

  -- Done here so the progress covers it. If publishing is interrupted it is
  -- done once publishing ends.
  runCleanUp(session)
end

------------------------ Exporting

--- Uploads an exported photo and adds it to the album, if there is one. An
--- export keeps no link between the photo and its asset, so the upload has no
--- "LrNoodle" metadata and a duplicate asset is used as it is.
---@param api API
---@param assets AssetChecker
---@param albumId string? The album chosen for the export, if any.
---@param rendition LrExportRendition
---@param path string
---@param settings MetadataSettings
---@param tracker UploadTracker
---@return string | Error # The asset's ID.
local function exportRendition(api, assets, albumId, rendition, path, settings, tracker)
  local photoId = rendition.photo.localIdentifier

  local uploaded = uploadFile(api, rendition, path, settings, nil, tracker)
  if Utils.isError(uploaded) then
    return Utils.error(uploaded)
  end
  local result = Utils.result(uploaded) --[[@as UploadResult]]

  if result.status == "duplicate" then
    -- It may be in the trash, which the server doesn't report.
    logger:debug("Photo", photoId, "matched existing asset", result.id, "so using it with its existing metadata")
    local exists = assets.ensure(result.id)
    if Utils.isError(exists) then
      logger:debug("Photo", photoId, "failed to check existing asset", result.id, Utils.errorString(exists))
      return Utils.error(exists)
    end
  end

  if albumId then
    local added = addToAlbum(api, photoId, albumId, result.id)
    if Utils.isError(added) then
      return Utils.error(added)
    end

    logger:debug("Photo", photoId, "exported as asset", result.id, "in album", albumId)
  else
    logger:debug("Photo", photoId, "exported as asset", result.id, "without an album")
  end

  return result.id
end

-- The steps exportPhotos reports progress for: checking the album, then
-- rendering and uploading.
local EXPORT_STEPS = 10
local EXPORT_UPLOAD_STEPS = 9

--- Uploads the photos of a plain export. Nothing is recorded in the catalog.
---@param exportContext LrExportContext
---@param scope ProgressScope
local function exportPhotos(exportContext, scope)
  local exportSession = exportContext.exportSession
  local settings = exportContext.propertyTable --[[@as PublishSettings]]
  local api = API.new(settings)

  ---@type string?
  local albumId
  if settings.exportToAlbum == true then
    if isBlank(settings.exportAlbumId) then
      logger:warn("The export has no album chosen")
      error(Utils.errorString(Utils.throw("noExportAlbum")))
    end

    albumId = settings.exportAlbumId
    local album = api:getAlbum(albumId --[[@as string]])
    if Utils.isError(album) then
      if Utils.error(album).code == "notFound" then
        logger:warn("The export's album no longer exists on the server", albumId)
        error(Utils.errorString(Utils.throw("exportAlbumMissing")))
      end
      logger:warn("Failed to check the export's album", albumId, Utils.errorString(album))
      error(Utils.errorString(album))
    end
    logger:debug("Exporting to album", albumId)
  else
    logger:debug("Exporting without an album")
  end

  scope:advance()

  exportContext:startRendering()

  local assets = assetChecker(api)

  scope:childScope(exportSession:countRenditions(), function(renditionScope)
    for _, rendition in renditionScope:iter(exportSession:renditions()) do
      local photoId = rendition.photo.localIdentifier
      local success, pathOrMessage = rendition:waitForRender()

      if not success then
        logger:debug("Photo", photoId, "failed to render", pathOrMessage)
        rendition:uploadFailed(pathOrMessage or Utils.errorString(Utils.throw("renderFailed")))
      else
        local result = protectUpload(api, photoId, "export", function(tracker)
          return exportRendition(
            api,
            assets,
            albumId,
            rendition,
            pathOrMessage,
            exportContext.propertyTable --[[@as MetadataSettings]],
            tracker
          )
        end)

        if Utils.isError(result) then
          rendition:uploadFailed(Utils.errorString(result))
        end
      end
    end
  end, EXPORT_UPLOAD_STEPS)
end

---@param context LrFunctionContext
---@param exportContext LrExportContext
function Provider.processRenderedPhotos(context, exportContext)
  Utils.logFailures(context, logger, "processRenderedPhotos")

  local photoCount = exportContext.exportSession:countRenditions()

  if not exportContext.publishService then
    local exportTitle = photoCount > 1
        and LOC("$$$/LrNoodle/Export/Progress=Exporting ^1 photos to Noodle Gallery", photoCount)
      or LOC("$$$/LrNoodle/Export/ProgressOne=Exporting one photo to Noodle Gallery")

    ProgressScope.forExportContext(exportTitle, EXPORT_STEPS, exportContext, function(scope)
      exportPhotos(exportContext, scope)
    end)
    return
  end

  local title = photoCount > 1
      and LOC("$$$/LrNoodle/Publish/Progress=Publishing ^1 photos to Noodle Gallery", photoCount)
    or LOC("$$$/LrNoodle/Publish/ProgressOne=Publishing one photo to Noodle Gallery")

  -- Old assets are deleted and changes to published photos are applied once
  -- publishing ends, even if it is interrupted, so the catalog matches what is
  -- on the server.
  ---@type PublishSession
  local session = { updates = {} }

  local success, failure = LrFunctionContext.pcallWithContext("publishPhotos", function()
    ProgressScope.forExportContext(title, PUBLISH_STEPS, exportContext, function(scope)
      publishPhotos(exportContext, scope, session)
    end)
  end)

  if success then
    applyUpdates(session.updates)
    return
  end

  -- Don't let a failure cleaning up hide the original failure.
  local cleaned, cleanUpMessage = LrFunctionContext.pcallWithContext("cleanUp", function()
    runCleanUp(session)
  end)
  if not cleaned then
    logger:error("Failed to delete old assets", cleanUpMessage)
  end

  local applied, message = LrFunctionContext.pcallWithContext("applyUpdates", function()
    applyUpdates(session.updates)
  end)
  if not applied then
    logger:error("Failed to apply updates to published photos", message)
  end

  error(failure, 0)
end

------------------------ Deleting

--- Finds the assets used by any of the service's collections except the one
--- given.
---@param contents ServiceContents
---@return { [string]: boolean }
local function assetsUsedElsewhere(contents)
  ---@type { [string]: boolean }
  local used = {}

  for _, list in pairs(contents.elsewhere) do
    for _, published in ipairs(list) do
      used[tostring(published:getRemoteId())] = true
    end
  end

  return used
end

--- Deletes the assets for photos being removed from a collection that are not
--- used by any of the collection's remaining photos or by the service's other
--- collections.
---@param api API
---@param publishService LrPublishService
---@param collection LrPublishedCollection
---@param assetIds string[] The asset for each photo being removed.
---@return true | Error
local function deleteOrphanedAssets(api, publishService, collection, assetIds)
  local contents = serviceContents(publishService, collection)
  local used = assetsUsedElsewhere(contents)

  -- Count how many of this collection's photos will still use each asset.
  ---@type { [string]: number }
  local remaining = {}
  for _, published in ipairs(collection:getPublishedPhotos()) do
    local remoteId = published:getRemoteId()
    if remoteId then
      local id = tostring(remoteId)
      remaining[id] = (remaining[id] or 0) + 1
    end
  end
  for _, id in ipairs(assetIds) do
    remaining[id] = (remaining[id] or 1) - 1
  end

  ---@type string[]
  local orphans = {}
  ---@type { [string]: boolean }
  local seen = {}
  for _, id in ipairs(assetIds) do
    if not seen[id] then
      seen[id] = true

      if used[id] then
        logger:debug("Keeping asset", id, "which is used by another collection")
      elseif remaining[id] > 0 then
        logger:debug("Keeping asset", id, "which is used by another photo in this collection")
      else
        table.insert(orphans, id)
      end
    end
  end

  -- No published photo uses these assets, so any album other than the
  -- collection's own is either not published from Lightroom or its collection
  -- doesn't contain the photo.
  ---@type { [string]: boolean }
  local allowed = {}
  local ownAlbum = collection:getRemoteId()
  if ownAlbum then
    allowed[tostring(ownAlbum)] = true
  end
  orphans = withoutAssetsUsedElsewhere(api, orphans, function()
    return allowed
  end, contents.albums)

  if #orphans == 0 then
    return true
  end

  logger:debug("Moving orphaned assets to the trash", table.concat(orphans, ", "))
  return api:deleteAssetsIfExists(orphans)
end

--- Removes assets from the collection's album, if it has one, except those
--- the album's other linked collections still use.
---@param api API
---@param publishService LrPublishService
---@param collection LrPublishedCollection
---@param assetIds string[]
---@return true | Error
local function removeFromAlbum(api, publishService, collection, assetIds)
  local remoteId = collection:getRemoteId()
  if not remoteId then
    return true
  end

  local albumId = tostring(remoteId)
  local ids = withoutAssetsInLinkedCollections(publishService, collection, albumId, assetIds)
  if #ids == 0 then
    return true
  end

  logger:debug("Removing assets", table.concat(ids, ", "), "from album", albumId)
  local removed = ignoreMissingAlbum(api:removeAssetsFromAlbum(albumId, ids))
  if Utils.isError(removed) then
    return Utils.error(removed)
  end
  return true
end

---@param publishSettings PublishSettings
---@param arrayOfPhotoIds (string | number)[]
---@param deletedCallback fun(id: string | number)
---@param localCollectionId number
function Provider.deletePhotosFromPublishedCollection(
  publishSettings,
  arrayOfPhotoIds,
  deletedCallback,
  localCollectionId
)
  local api = API.new(publishSettings)
  local catalog = LrApplication.activeCatalog()
  local collection = catalog:getPublishedCollectionByLocalIdentifier(localCollectionId) --[[@as LrPublishedCollection]]

  ---@type string[]
  local ids = {}
  for _, id in ipairs(arrayOfPhotoIds) do
    table.insert(ids, tostring(id))
  end

  local removed = removeFromAlbum(api, collection:getService(), collection, ids)
  if Utils.isError(removed) then
    error(Utils.errorString(removed))
  end

  local deleted = deleteOrphanedAssets(api, collection:getService(), collection, ids)
  if Utils.isError(deleted) then
    error(Utils.errorString(deleted))
  end

  for _, id in ipairs(arrayOfPhotoIds) do
    deletedCallback(id)
  end
end

---@param publishSettings PublishSettings
---@param info table
function Provider.deletePublishedCollection(publishSettings, info)
  local api = API.new(publishSettings)

  ---@type LrPublishedCollection
  local collection = info.publishedCollection

  ---@type string[]
  local ids = {}
  for _, published in ipairs(collection:getPublishedPhotos()) do
    local remoteId = published:getRemoteId()
    if remoteId then
      table.insert(ids, tostring(remoteId))
    end
  end

  logger:debug("Deleting collection", info.name, "with assets", table.concat(ids, ", "))

  -- The album may be shared with other collections or have existed before the
  -- collection, so it stays and only loses the collection's assets. They are
  -- removed first so they no longer appear in shared spaces that it is linked
  -- to, which would otherwise keep them.
  local removed = removeFromAlbum(api, info.publishService, collection, ids)
  if Utils.isError(removed) then
    error(Utils.errorString(removed))
  end

  local deleted = deleteOrphanedAssets(api, info.publishService, collection, ids)
  if Utils.isError(deleted) then
    error(Utils.errorString(deleted))
  end
end

------------------------ Verifying

--- What verifying a publish service changed.
---@class VerifyResult
---@field trashed number Assets moved to the trash.
---@field republish number Published photos marked to be republished.

-- The steps verifyService reports progress for.
local VERIFY_STEPS = 5

--- Throws the error, if it is one, otherwise returns the result.
---@generic T
---@param result T | Error
---@return T
local function orThrow(result)
  if Utils.isError(result) then
    error(Utils.errorString(result), 0)
  end
  return result
end

--- Like ProgressScope:ipairs but advances by one for an empty list, whose
--- progress can't be calculated.
---@generic T
---@param scope ProgressScope
---@param list T[]
---@param func fun(scope: ProgressScope, index: number, item: T)
local function eachWithProgress(scope, list, func)
  if #list == 0 then
    scope:advance()
  else
    scope:ipairs(list, func)
  end
end

--- Makes the gallery match the publish service: published photos whose asset
--- or album is gone are marked to be republished, the collections' albums get
--- the assets they should have and lose those they shouldn't, and assets the
--- service uploaded that no published photo uses are moved to the trash unless
--- they are used outside Lightroom. Throws if anything fails, after applying
--- the catalog changes made so far.
---@param publishService LrPublishService
---@param scope ProgressScope Advanced by one when done.
---@return VerifyResult
function Provider.verifyService(publishService, scope)
  local settings = publishService:getPublishSettings() --[[@as PublishSettings]]
  local serviceId = settings.serviceId or ""
  if serviceId == "" then
    logger:warn("The publish service has no ID")
    orThrow(Utils.throw("noServiceId"))
  end

  logger:info("Verifying publish service", serviceId, "for", settings.url)

  local api = API.new(settings)
  local contents = serviceContents(publishService, nil)

  ---@type VerifyResult
  local result = { trashed = 0, republish = 0 }
  ---@type PublishedPhotoUpdate[]
  local updates = {}
  ---@type { [LrPublishedPhoto]: boolean }
  local marked = {}

  ---@param published LrPublishedPhoto
  ---@param reason string
  local function republish(published, reason)
    if published:getEditedFlag() or marked[published] then
      return
    end
    marked[published] = true
    result.republish = result.republish + 1
    logger:debug("Photo", published:getPhoto().localIdentifier, reason, "so marking it edited")
    table.insert(updates, { published = published, edited = true })
  end

  local success, failure = LrFunctionContext.pcallWithContext("verifyService", function()
    scope:childScope(VERIFY_STEPS, function(steps)
      local listed = orThrow(api:searchAssets()) --[[@as Asset[] ]]
      logger:debug("The gallery has", #listed, "assets")

      ---@type { [string]: boolean }
      local onServer = {}
      ---@type string[]
      local unreferenced = {}
      for _, asset in ipairs(listed) do
        onServer[asset.id] = true
        if not contents.byAsset[asset.id] then
          table.insert(unreferenced, asset.id)
        end
      end
      steps:advance()

      -- The search leaves out assets in the trash or the locked folder, so
      -- check those the service uses individually.
      ---@type string[]
      local unlisted = {}
      for id in pairs(contents.byAsset) do
        if not onServer[id] then
          table.insert(unlisted, id)
        end
      end
      table.sort(unlisted)

      eachWithProgress(steps, unlisted, function(_, _, id)
        local found = orThrow(api:findAsset(id)) --[[@as Asset | false]]
        if not found then
          for _, published in ipairs(contents.byAsset[id]) do
            republish(published, "uses asset " .. id .. " which no longer exists")
          end
        elseif found.isTrashed then
          logger:warn("Asset", id, "is in the trash but still used by a published photo")
        end
      end)

      -- Assets the service uploaded that no published photo uses any more.
      ---@type string[]
      local orphans = {}
      ---@type { [string]: boolean }
      local isOrphan = {}
      eachWithProgress(steps, unreferenced, function(_, _, id)
        local source = orThrow(api:getUploadSource(id)) --[[@as UploadSource | false]]
        if source and source.publishService == serviceId then
          logger:debug("Asset", id, "was uploaded by this service for photo", source.photoUuid, "but is not used")
          table.insert(orphans, id)
          isOrphan[id] = true
        end
      end)

      -- Several collections may be linked to one album, so each album is
      -- checked once against all of its collections.
      ---@type string[]
      local albumIds = {}
      ---@type { [string]: LrPublishedCollection[] }
      local albumCollections = {}
      for _, collection in ipairs(Utils.listCollections(publishService)) do
        local remoteId = collection:getRemoteId()
        if not publishesToAlbum(collection) then
          logger:debug("Collection", collection:getName(), "publishes without an album")
        elseif not remoteId then
          logger:debug("Collection", collection:getName(), "has no album yet")
        else
          local albumId = tostring(remoteId)
          if not albumCollections[albumId] then
            albumCollections[albumId] = {}
            table.insert(albumIds, albumId)
          end
          table.insert(albumCollections[albumId], collection)
        end
      end

      eachWithProgress(steps, albumIds, function(_, _, albumId)
        local collections = albumCollections[albumId]

        local album = api:getAlbum(albumId)
        if Utils.isError(album) and Utils.error(album).code == "notFound" then
          for _, collection in ipairs(collections) do
            logger:warn("Album", albumId, "for collection", collection:getName(), "no longer exists")
            for _, published in ipairs(collection:getPublishedPhotos()) do
              if published:getRemoteId() then
                republish(published, "is in collection " .. collection:getName() .. " whose album no longer exists")
              end
            end
          end
          return
        end
        orThrow(album)

        ---@type { [string]: boolean }
        local inAlbum = {}
        for _, asset in
          ipairs(orThrow(api:getAlbumAssets(albumId)) --[[@as Asset[] ]])
        do
          inAlbum[asset.id] = true
        end

        ---@type { [string]: LrPublishedPhoto[] }
        local expected = {}
        ---@type string[]
        local toAdd = {}
        for _, collection in ipairs(collections) do
          for _, published in ipairs(collection:getPublishedPhotos()) do
            local publishedId = published:getRemoteId()
            if publishedId then
              local id = tostring(publishedId)
              if not expected[id] then
                expected[id] = {}
                if onServer[id] and not inAlbum[id] then
                  table.insert(toAdd, id)
                end
              end
              table.insert(expected[id], published)
            end
          end
        end

        -- Only assets from Lightroom that none of the album's collections use
        -- are removed, so assets added to the album in the gallery stay.
        ---@type string[]
        local toRemove = {}
        for id in pairs(inAlbum) do
          if not expected[id] and (contents.byAsset[id] or isOrphan[id]) then
            table.insert(toRemove, id)
          end
        end
        table.sort(toRemove)

        if #toAdd > 0 then
          logger:debug("Adding missing assets to album", albumId, table.concat(toAdd, ", "))
          for _, added in
            ipairs(orThrow(api:addAssetsToAlbum(albumId, toAdd)) --[[@as BulkIdResult[] ]])
          do
            if not added.success and added.error ~= "duplicate" and expected[added.id] then
              logger:warn("Album", albumId, "rejected asset", added.id, added.error)
              for _, published in ipairs(expected[added.id]) do
                republish(published, "could not be added to album " .. albumId)
              end
            end
          end
        end

        if #toRemove > 0 then
          logger:debug("Removing assets not in the collection from album", albumId, table.concat(toRemove, ", "))
          for _, removed in
            ipairs(orThrow(api:removeAssetsFromAlbum(albumId, toRemove)) --[[@as BulkIdResult[] ]])
          do
            if not removed.success then
              logger:warn("Album", albumId, "failed to remove asset", removed.id, removed.error)
            end
          end
        end
      end)

      -- Any published album has already lost the orphans.
      local deletable = withoutAssetsUsedElsewhere(api, orphans, function()
        return contents.albums
      end, contents.albums)
      if #deletable > 0 then
        logger:debug("Moving unused assets to the trash", table.concat(deletable, ", "))
        orThrow(api:deleteAssetsIfExists(deletable))
        result.trashed = #deletable
      end
      steps:advance()
    end)
  end)

  applyUpdates(updates)

  if not success then
    error(failure, 0)
  end

  logger:info("Verified publish service", serviceId, "trashed", result.trashed, "republishing", result.republish)
  return result
end

------------------------ Updating metadata

--- What updating the metadata of a publish service's assets did.
---@class MetadataResult
---@field updated number Assets whose metadata was updated.
---@field missing number Assets that no longer exist on the server.
---@field republish number Photos newly marked to be republished since their location or capture time can't be
---updated. Photos already waiting to be republished aren't counted.

--- The wall-clock part of an ISO 8601 time, without fractions or offset.
---@param value string?
---@return string?
local function wallClock(value)
  return value and string.match(value, "^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d") or nil
end

--- Why the gallery can't be made to match a photo's location and capture time
--- without republishing it, or nil if it can. The gallery can't remove a
--- location. Given a capture time it takes it as an exact instant, and for an
--- asset with a location shows it in the location's time zone, which the plugin
--- doesn't know. So the capture time of a photo with a location can't be sent,
--- and changing the location changes the time the gallery shows.
---@param asset Asset
---@param metadata GalleryMetadata
---@return string?
local function locationProblem(asset, metadata)
  local exif = asset.exifInfo or {}

  if not metadata.latitude or not metadata.longitude then
    if exif.latitude and exif.longitude then
      return "has a location in the gallery that can't be removed"
    end
    return nil
  end

  if not metadata.captured then
    return nil
  end

  if wallClock(metadata.captured) ~= wallClock(asset.localDateTime) then
    return "has a different capture time, " .. tostring(asset.localDateTime) .. ", which can't be updated"
  end

  if
    not exif.latitude
    or not exif.longitude
    or math.abs(exif.latitude - metadata.latitude) > 1e-6
    or math.abs(exif.longitude - metadata.longitude) > 1e-6
  then
    return "has a different location, which changes its capture time in the gallery"
  end

  return nil
end

--- Makes an asset's tags exactly the ones given, removing any others.
---@param api API
---@param asset Asset
---@param tags string[]
---@return true | Error
local function setTags(api, asset, tags)
  ---@type { [string]: boolean }
  local wanted = {}
  for _, tag in ipairs(tags) do
    wanted[tag] = true
  end

  ---@type { [string]: boolean }
  local current = {}
  for _, tag in ipairs(asset.tags or {}) do
    current[tag.value] = true
    if not wanted[tag.value] then
      logger:debug("Removing tag", tag.value, "from asset", asset.id)
      local removed = api:untagAssets(tag.id, { asset.id })
      if Utils.isError(removed) then
        return Utils.error(removed)
      end
    end
  end

  ---@type string[]
  local missing = {}
  for _, tag in ipairs(tags) do
    if not current[tag] then
      table.insert(missing, tag)
    end
  end

  if #missing == 0 then
    return true
  end

  logger:debug("Adding tags", table.concat(missing, ", "), "to asset", asset.id)
  local upserted = api:upsertTags(missing)
  if Utils.isError(upserted) then
    return Utils.error(upserted)
  end

  ---@type string[]
  local tagIds = {}
  for _, tag in
    ipairs(Utils.result(upserted) --[[@as Tag[] ]])
  do
    table.insert(tagIds, tag.id)
  end

  return api:tagAssets(tagIds, { asset.id })
end

--- Sends Lightroom's current metadata for the given photos to the assets the
--- service published them as, replacing what the gallery has. Only metadata
--- that would come from an upload is changed. A photo whose location or
--- capture time can't be updated (see locationProblem), or whose tags must
--- all be removed, is marked to be republished. Edited photos are updated but stay edited since more than
--- their metadata may have changed. Throws if anything fails, after applying
--- the catalog changes made so far.
---@param publishService LrPublishService
---@param photos LrPhoto[]
---@param scope ProgressScope Advanced by one when done.
---@return MetadataResult
function Provider.updateMetadata(publishService, photos, scope)
  local settings = publishService:getPublishSettings() --[[@as PublishSettings]]
  logger:info("Updating metadata for publish service", settings.serviceId, "for", settings.url)

  local api = API.new(settings)
  local contents = serviceContents(publishService, nil)

  ---@type { [number]: boolean }
  local targets = {}
  for _, photo in ipairs(photos) do
    targets[photo.localIdentifier] = true
  end

  ---@type string[]
  local assetIds = {}
  ---@type { [string]: LrPhoto }
  local photoFor = {}
  for id, list in pairs(contents.byAsset) do
    for _, published in ipairs(list) do
      local photo = published:getPhoto()
      if targets[photo.localIdentifier] and not photoFor[id] then
        photoFor[id] = photo
        table.insert(assetIds, id)
      end
    end
  end
  table.sort(assetIds)

  ---@type MetadataResult
  local result = { updated = 0, missing = 0, republish = 0 }
  ---@type PublishedPhotoUpdate[]
  local updates = {}
  ---@type { [number]: boolean }
  local republished = {}

  --- Marks the published photos using the asset as edited. Only photos that
  --- weren't already waiting to be republished are counted.
  ---@param id string
  ---@param reason string
  local function republish(id, reason)
    for _, published in ipairs(contents.byAsset[id]) do
      local photoId = published:getPhoto().localIdentifier
      if published:getEditedFlag() then
        logger:debug("Photo", photoId, "with asset", id, reason, "and is already edited")
      else
        logger:debug("Photo", photoId, "with asset", id, reason, "so marking it edited")
        table.insert(updates, { published = published, edited = true })
        if not republished[photoId] then
          republished[photoId] = true
          result.republish = result.republish + 1
        end
      end
    end
  end

  local success, failure = LrFunctionContext.pcallWithContext("updateMetadata", function()
    eachWithProgress(scope, assetIds, function(_, _, id)
      local photo = photoFor[id]
      local found = orThrow(api:findAsset(id)) --[[@as Asset | false]]
      if not found then
        logger:warn("Photo", photo.localIdentifier, "asset", id, "no longer exists so its metadata can't be updated")
        result.missing = result.missing + 1
        return
      end

      -- The galleries create tags from the keywords differently.
      local noodle = orThrow(api:isNoodle()) --[[@as boolean]]
      local metadata = Sidecar.galleryMetadata(photo, settings --[[@as MetadataSettings]], noodle)

      -- Checked before updating since the update changes the location.
      local problem = locationProblem(found, metadata)
      -- Removing every tag leaves an empty TagsList in the sidecar, which the
      -- gallery ignores, so reading the file back can restore its embedded
      -- keywords as tags.
      if not problem and #metadata.tags == 0 and #(found.tags or {}) > 0 then
        problem = "has tags in the gallery that can't reliably be removed"
      end

      ---@type AssetMetadataUpdate
      local update = {
        description = metadata.description,
        rating = metadata.rating or json.null,
        latitude = metadata.latitude,
        longitude = metadata.longitude,
      }
      -- Without a location the gallery shows the time as it is sent.
      if not metadata.latitude then
        update.dateTimeOriginal = metadata.captured
      end

      logger:debug(
        "Photo",
        photo.localIdentifier,
        "updating asset",
        id,
        "description",
        metadata.description,
        "rating",
        metadata.rating,
        "captured",
        metadata.captured,
        "location",
        metadata.latitude,
        metadata.longitude,
        "tags",
        table.concat(metadata.tags, ", ")
      )
      -- Changing the tags doesn't write the sidecar but updating the asset
      -- does, then reads it back, replacing the tags with the ones it finds.
      -- So the tags are changed first, and the sidecar includes them.
      orThrow(setTags(api, found, metadata.tags))
      orThrow(api:updateAsset(id, update))
      result.updated = result.updated + 1

      if problem then
        republish(id, problem)
      end
    end)
  end)

  applyUpdates(updates)

  if not success then
    error(failure, 0)
  end

  logger:info(
    "Updated metadata for publish service",
    settings.serviceId,
    "updated",
    result.updated,
    "missing",
    result.missing,
    "republishing",
    result.republish
  )
  return result
end

------------------------ UI

--- Only https is allowed since the API key is sent with every request.
---@param url string
---@return boolean
local function isValidUrl(url)
  return string.match(url, "^https://.+") ~= nil
end

-- The most recent connection check started for each settings dialog. Results
-- from older checks are ignored.
---@type { [table]: number }
local latestCheck = setmetatable({}, { __mode = "k" })

--- Whether the settings dialog is for a plain export rather than a publish
--- service.
---@param propertyTable table
---@return boolean
local function isExportDialog(propertyTable)
  return propertyTable.LR_isExportForPublish ~= true
end

--- Stops exporting while the connection isn't working or, for an export to
--- an album, no album is chosen.
---@param propertyTable table
local function updateCantExport(propertyTable)
  local reason = propertyTable.connectionProblem
  if
    not reason
    and isExportDialog(propertyTable)
    and propertyTable.exportToAlbum == true
    and isBlank(propertyTable.exportAlbumId)
  then
    reason = Utils.errorString(Utils.throw("noExportAlbum"))
  end
  propertyTable.LR_cantExportBecause = reason
end

---@param title string
---@param value string
---@return { title: string, value: string }
local function popupItem(title, value)
  return { title = title, value = value }
end

--- Sorts popup items by title, ignoring case.
---@param items { title: string, value: string }[]
local function sortItems(items)
  table.sort(items, function(a, b)
    return string.lower(a.title) < string.lower(b.title)
  end)
end

--- The gallery's albums as popup items, sorted by name.
---@param publishSettings PublishSettings
---@return { title: string, value: string }[] | Error
local function loadAlbums(publishSettings)
  local result = API.new(publishSettings):getAlbums()
  if Utils.isError(result) then
    logger:warn("Failed to load the gallery's albums", Utils.errorString(result))
    return Utils.error(result)
  end

  ---@type { title: string, value: string }[]
  local items = {}
  for _, album in
    ipairs(Utils.result(result) --[[@as Album[] ]])
  do
    table.insert(items, popupItem(album.albumName, album.id))
  end
  sortItems(items)
  logger:debug("Loaded", #items, "albums from the gallery")

  return items
end

--- Shows the export's albums in its popup. A chosen album that isn't one of
--- them is kept, shown as an unknown album, so exporting fails clearly.
---@param propertyTable table
---@param items { title: string, value: string }[]
local function setExportAlbumItems(propertyTable, items)
  local chosen = propertyTable.exportAlbumId
  if not isBlank(chosen) then
    local found = false
    for _, item in ipairs(items) do
      if item.value == chosen then
        found = true
      end
    end

    if not found then
      logger:debug("The export's album", chosen, "isn't one of the gallery's albums")
      table.insert(items, 1, popupItem(LOC("$$$/LrNoodle/Export/UnknownAlbum=Unknown album"), chosen))
    end
  end

  propertyTable.exportAlbumItems = items
end

--- Loads the gallery's albums into the export's album popup.
---@param propertyTable table
---@param settings PublishSettings
---@param isCurrent fun(): boolean Whether the connection check that loads them is still the latest.
local function loadExportAlbums(propertyTable, settings, isCurrent)
  propertyTable.exportAlbumStatus = LOC("$$$/LrNoodle/Collection/Loading=Loading the gallery's albums…")

  local loaded = loadAlbums(settings)
  if not isCurrent() then
    logger:debug("Ignoring albums loaded by an outdated connection check for", settings.url)
    return
  end

  if Utils.isError(loaded) then
    propertyTable.exportAlbumStatus = Utils.errorString(loaded)
    return
  end

  setExportAlbumItems(propertyTable, Utils.result(loaded) --[[@as { title: string, value: string }[] ]])
  propertyTable.exportAlbumStatus = ""
end

--- The New Album dialog's name field.
---@class NewAlbumProperties : LrObservableTable
---@field albumName string

--- Asks for a name and creates a new album in the gallery straight away,
--- choosing it for the export. The album stays even if the export is
--- cancelled.
---@param propertyTable table
local function newExportAlbum(propertyTable)
  -- The API key must only be sent once the connection check has passed.
  if propertyTable.connectionProblem then
    logger:debug("Not creating a new album for the export until the connection works")
    return
  end

  Utils.runAsync(logger, "newExportAlbum", function(context)
    local f = LrView.osFactory()
    local properties = LrBinding.makePropertyTable(context) --[[@as NewAlbumProperties]]
    properties.albumName = ""

    local button = LrDialogs.presentModalDialog({
      title = LOC("$$$/LrNoodle/Export/NewAlbum/Title=New Album"),
      contents = f:row({
        bind_to_object = properties,
        spacing = f:label_spacing(),

        f:static_text({
          title = LOC("$$$/LrNoodle/Collection/NameLabel=Album name:"),
        }),

        f:edit_field({
          width_in_chars = 30,
          immediate = true,
          value = bind("albumName"),
        }),
      }),
      actionVerb = LOC("$$$/LrNoodle/Export/NewAlbum/Create=Create"),
    })

    local name = string.match(properties.albumName or "", "^%s*(.-)%s*$")
    if button ~= "ok" or name == "" then
      logger:debug("Not creating a new album for the export")
      return
    end

    propertyTable.exportAlbumStatus = LOC("$$$/LrNoodle/Export/NewAlbum/Creating=Creating the album…")
    local album = API.new({ url = propertyTable.url, apiKey = propertyTable.apiKey }):createAlbum(name)
    if Utils.isError(album) then
      logger:warn("Failed to create an album for the export", Utils.errorString(album))
      propertyTable.exportAlbumStatus = Utils.errorString(album)
      return
    end

    local created = Utils.result(album) --[[@as Album]]
    logger:debug("Created album", created.id, created.albumName, "for the export")

    ---@type { title: string, value: string }[]
    local items = { popupItem(created.albumName, created.id) }
    for _, item in ipairs(propertyTable.exportAlbumItems or {}) do
      table.insert(items, item)
    end
    sortItems(items)

    propertyTable.exportAlbumItems = items
    propertyTable.exportAlbumId = created.id
    propertyTable.exportAlbumStatus = ""
  end)
end

---@param propertyTable table
local function verifySettings(propertyTable)
  local check = (latestCheck[propertyTable] or 0) + 1
  latestCheck[propertyTable] = check

  ---@param message string?
  local function setError(message)
    propertyTable.error = message or ""
    propertyTable.connectionProblem = message
    updateCantExport(propertyTable)
  end

  if not isValidUrl(propertyTable.url or "") then
    setError(LOC("$$$/LrNoodle/Settings/Url/Invalid=You must enter a valid https gallery address"))
    return
  end

  if (propertyTable.apiKey or "") == "" then
    setError(LOC("$$$/LrNoodle/Settings/ApiKey/Empty=You must enter an API key"))
    return
  end

  propertyTable.error = ""
  propertyTable.connectionProblem = LOC("$$$/LrNoodle/Settings/Checking=Checking connection to the gallery")
  updateCantExport(propertyTable)

  ---@type PublishSettings
  local settings = { url = propertyTable.url, apiKey = propertyTable.apiKey }

  Utils.runAsync(logger, "verifySettings", function()
    local result = API.new(settings):checkConnection()

    if latestCheck[propertyTable] ~= check then
      logger:debug("Ignoring result of an outdated connection check for", settings.url)
      return
    end

    if Utils.isError(result) then
      setError(Utils.errorString(result))
      return
    end

    setError(nil)

    if isExportDialog(propertyTable) then
      loadExportAlbums(propertyTable, settings, function()
        return latestCheck[propertyTable] == check
      end)
    end
  end)
end

--- Updates the properties the person tags section enables controls and shows
--- the warning with, since they depend on several settings.
---@param propertyTable table
local function updatePeopleSettings(propertyTable)
  propertyTable.includesPeople = Sidecar.includesPeople(propertyTable)
  propertyTable.peopleTagMissing = propertyTable.replacePeopleTags == true
    and string.match(propertyTable.peopleReplacementTag or "", "^%s*$") ~= nil
end

---@param propertyTable table
function Provider.startDialog(propertyTable)
  propertyTable.error = ""

  local isExport = isExportDialog(propertyTable)

  -- Defaults for new services. An export keeps the person's format settings.
  if not isExport and not propertyTable.LR_editingExistingPublishConnection then
    propertyTable.LR_format = "JPEG"
    propertyTable.LR_jpeg_quality = 0.9

    propertyTable.LR_includeVideoFiles = true
    for _, preset in ipairs(LrExportSettings.videoExportPresets()) do
      if preset:formatID() == "h.264" and preset:name() == "High" then
        LrExportSettings.applyVideoExportPreset(propertyTable, preset)
        break
      end
    end
  end

  -- Identifies the assets this service uploads. It is only kept if the
  -- settings are saved. Exports don't need one.
  if not isExport and (propertyTable.serviceId or "") == "" then
    propertyTable.serviceId = Utils.generateUuid()
  end

  if isExport then
    propertyTable.exportAlbumStatus = ""
    setExportAlbumItems(propertyTable, {})
    propertyTable:addObserver("exportToAlbum", updateCantExport)
    propertyTable:addObserver("exportAlbumId", updateCantExport)
  end

  if propertyTable.url and propertyTable.url ~= "" then
    propertyTable.apiKey = API.retrieveApiKey(propertyTable.url) or ""
  else
    propertyTable.apiKey = ""
  end

  verifySettings(propertyTable)

  propertyTable:addObserver("url", verifySettings)
  propertyTable:addObserver("apiKey", function()
    propertyTable.apiKeyChanged = LrDate.currentTime()
    verifySettings(propertyTable)
  end)

  updatePeopleSettings(propertyTable)
  for _, key in ipairs({
    "LR_embeddedMetadataOption",
    "LR_removeFaceMetadata",
    "replacePeopleTags",
    "peopleReplacementTag",
  }) do
    propertyTable:addObserver(key, updatePeopleSettings)
  end
end

---@param propertyTable table
---@param why string
function Provider.endDialog(propertyTable, why)
  if why == "ok" and isValidUrl(propertyTable.url or "") then
    API.storeApiKey(propertyTable.url, propertyTable.apiKey or "")
  end
end

--- The section choosing an album for a plain export.
---@param f LrViewFactory
---@param propertyTable table
---@return table
local function exportAlbumSection(f, propertyTable)
  return {
    title = LOC("$$$/LrNoodle/Export/Album/Title=Album"),

    f:column({
      fill_horizontal = 1,
      spacing = f:control_spacing(),

      f:checkbox({
        title = LOC("$$$/LrNoodle/Collection/Album=Add photos to an album in the gallery"),
        value = bind("exportToAlbum"),
      }),

      -- Rows and columns don't support visible, so views wrap anything to hide.
      f:view({
        fill_horizontal = 1,
        visible = bind("exportToAlbum"),

        f:column({
          fill_horizontal = 1,
          spacing = f:control_spacing(),

          f:row({
            spacing = f:label_spacing(),

            f:static_text({
              title = LOC("$$$/LrNoodle/Collection/AlbumLabel=Album:"),
              alignment = "right",
              width = LrView.share("label_width"),
            }),

            f:popup_menu({
              width_in_chars = 30,
              items = bind("exportAlbumItems"),
              value = bind("exportAlbumId"),
            }),

            f:push_button({
              title = LOC("$$$/LrNoodle/Export/NewAlbum/Button=New Album…"),
              enabled = bind({
                key = "connectionProblem",
                transform = function(value)
                  return value == nil
                end,
              }),
              action = function()
                newExportAlbum(propertyTable)
              end,
            }),
          }),

          f:view({
            fill_horizontal = 1,
            visible = bind({
              key = "exportAlbumStatus",
              transform = function(value)
                return not isBlank(value)
              end,
            }),

            f:row({
              spacing = f:label_spacing(),

              f:spacer({
                width = LrView.share("label_width"),
              }),

              f:static_text({
                fill_horizontal = 1,
                title = bind("exportAlbumStatus"),
              }),
            }),
          }),
        }),
      }),
    }),
  }
end

---@param f LrViewFactory
---@param propertyTable table
---@return table[]
function Provider.sectionsForTopOfDialog(f, propertyTable)
  local sections = {
    {
      title = LOC("$$$/LrNoodle/Settings/Title=Noodle Gallery"),

      synopsis = bind("url"),

      f:column({
        fill_horizontal = 1,
        spacing = f:control_spacing(),

        f:row({
          fill_horizontal = 1,
          spacing = f:label_spacing(),

          f:static_text({
            title = LOC("$$$/LrNoodle/Settings/Url/Label=Gallery address:"),
            alignment = "right",
            width = LrView.share("label_width"),
          }),

          f:edit_field({
            width_in_chars = 40,
            tooltip = LOC("$$$/LrNoodle/Settings/Url/Tooltip=The address of the gallery"),
            value = bind("url"),
          }),
        }),

        f:row({
          fill_horizontal = 1,
          spacing = f:label_spacing(),

          f:static_text({
            title = LOC("$$$/LrNoodle/Settings/ApiKey/Label=API key:"),
            alignment = "right",
            width = LrView.share("label_width"),
          }),

          f:password_field({
            width_in_chars = 40,
            tooltip = LOC("$$$/LrNoodle/Settings/ApiKey/Tooltip=An API key created in the gallery's account settings"),
            value = bind("apiKey"),
          }),
        }),

        -- Rows don't support visible, so a view wraps the row to hide.
        f:view({
          fill_horizontal = 1,
          visible = bind({
            key = "error",
            transform = function(value)
              return value ~= nil and value ~= ""
            end,
          }),

          f:row({
            fill_horizontal = 1,
            spacing = f:label_spacing(),

            f:spacer({
              width = LrView.share("label_width"),
            }),

            f:static_text({
              fill_horizontal = 1,
              text_color = LrColor(1, 0, 0),
              title = bind("error"),
              alignment = "left",
            }),
          }),
        }),
      }),
    },
  }

  if isExportDialog(propertyTable) then
    table.insert(sections, exportAlbumSection(f, propertyTable))
  end

  return sections
end

-- How often the task holding a collection dialog's albums checks whether the
-- dialog has closed.
local DIALOG_POLL_SECONDS = 0.5

-- The albumId setting that creates a new album.
local NEW_ALBUM = "new"

--- The collection dialog's album popup items and loading status.
---@class AlbumProperties : LrObservableTable
---@field items { title: string, value: string }[]
---@field status string

---@class CollectionDialog
---@field closed boolean Set by endDialogForCollectionSettings.
---@field albums AlbumProperties? Set once the task has started.

-- The open collection dialogs, keyed by their collection settings.
---@type { [table]: CollectionDialog }
local collectionDialogs = setmetatable({}, { __mode = "k" })

--- Lets the collection be saved only once its album is chosen: an existing
--- album, or a new one with a name.
---@param settings table
local function updateCanSaveCollection(settings)
  local choice = settings.albumId
  settings.LR_canSaveCollection = settings.publishToAlbum ~= true
    or (choice == NEW_ALBUM and not isBlank(settings.newAlbumName))
    or (choice ~= NEW_ALBUM and not isBlank(choice))
end

--- Fills the album popup with the albums on the server, after the item that
--- creates a new one.
---@param publishSettings PublishSettings
---@param albums AlbumProperties
local function loadCollectionAlbums(publishSettings, albums)
  albums.status = LOC("$$$/LrNoodle/Collection/Loading=Loading the gallery's albums…")

  local loaded = loadAlbums(publishSettings)
  if Utils.isError(loaded) then
    albums.status = Utils.errorString(loaded)
    return
  end

  local items = { albums.items[1] }
  for _, item in
    ipairs(Utils.result(loaded) --[[@as { title: string, value: string }[] ]])
  do
    table.insert(items, item)
  end

  albums.items = items
  albums.status = ""
end

--- Makes the property table holding the album popup's items. A property
--- table only notifies the dialog while its function context is alive and the
--- dialog callbacks have none, so a task keeps one alive until
--- endDialogForCollectionSettings.
---@param publishSettings PublishSettings
---@param settings table The dialog's collection settings.
---@return AlbumProperties
local function albumProperties(publishSettings, settings)
  ---@type CollectionDialog
  local dialog = { closed = false }
  collectionDialogs[settings] = dialog

  Utils.runAsync(logger, "collectionDialog", function(context)
    local albums = LrBinding.makePropertyTable(context) --[[@as AlbumProperties]]
    albums.items = {
      { title = LOC("$$$/LrNoodle/Collection/NewAlbum=Create a new album"), value = NEW_ALBUM },
    }
    albums.status = ""
    dialog.albums = albums

    loadCollectionAlbums(publishSettings, albums)

    while not dialog.closed do
      LrTasks.sleep(DIALOG_POLL_SECONDS)
    end
  end)

  while not dialog.albums do
    LrTasks.yield()
  end
  return dialog.albums --[[@as AlbumProperties]]
end

--- The view for a new collection: whether it publishes to an album, and which.
---@param f LrViewFactory
---@param publishSettings PublishSettings
---@param settings table
---@return table
local function newCollectionView(f, publishSettings, settings)
  if settings.albumId == nil then
    settings.albumId = NEW_ALBUM
  end

  -- A new album is named after the collection until its name is edited.
  local liveName = settings.LR_liveName or ""
  if settings.newAlbumName == nil then
    settings.newAlbumName = liveName
  end
  settings:addObserver("LR_liveName", function(_, _, name)
    if settings.newAlbumName == liveName then
      settings.newAlbumName = name or ""
    end
    liveName = name or ""
  end)

  updateCanSaveCollection(settings)
  for _, key in ipairs({ "publishToAlbum", "albumId", "newAlbumName" }) do
    settings:addObserver(key, updateCanSaveCollection)
  end

  local albums = albumProperties(publishSettings, settings)

  return f:group_box({
    title = LOC("$$$/LrNoodle/Collection/Title=Noodle Gallery"),
    fill_horizontal = 1,
    bind_to_object = settings,

    f:column({
      fill_horizontal = 1,
      spacing = f:control_spacing(),

      f:checkbox({
        title = LOC("$$$/LrNoodle/Collection/Album=Add photos to an album in the gallery"),
        value = bind("publishToAlbum"),
      }),

      -- Rows and columns don't support visible, so views wrap anything to hide.
      f:view({
        fill_horizontal = 1,
        visible = bind("publishToAlbum"),

        f:column({
          fill_horizontal = 1,
          spacing = f:control_spacing(),

          f:row({
            spacing = f:label_spacing(),

            f:static_text({
              title = LOC("$$$/LrNoodle/Collection/AlbumLabel=Album:"),
              alignment = "right",
              width = LrView.share("collection_label_width"),
            }),

            f:popup_menu({
              width_in_chars = 30,
              items = bind({ key = "items", bind_to_object = albums }),
              value = bind("albumId"),
            }),
          }),

          f:view({
            fill_horizontal = 1,
            visible = bind({
              key = "albumId",
              transform = function(value)
                return value == NEW_ALBUM
              end,
            }),

            f:row({
              spacing = f:label_spacing(),

              f:static_text({
                title = LOC("$$$/LrNoodle/Collection/NameLabel=Album name:"),
                alignment = "right",
                width = LrView.share("collection_label_width"),
              }),

              f:edit_field({
                width_in_chars = 30,
                immediate = true,
                value = bind("newAlbumName"),
              }),
            }),
          }),

          f:view({
            fill_horizontal = 1,
            visible = bind({
              key = "status",
              bind_to_object = albums,
              transform = function(value)
                return not isBlank(value)
              end,
            }),

            f:row({
              spacing = f:label_spacing(),

              f:spacer({
                width = LrView.share("collection_label_width"),
              }),

              f:static_text({
                fill_horizontal = 1,
                title = bind({ key = "status", bind_to_object = albums }),
              }),
            }),
          }),
        }),
      }),

      f:static_text({
        title = LOC("$$$/LrNoodle/Collection/AlbumFixed=This can't be changed once the collection is created."),
      }),
    }),
  })
end

--- The album can only be chosen when the collection is created.
---@param f LrViewFactory
---@param publishSettings PublishSettings
---@param info table
---@return table
function Provider.viewForCollectionSettings(f, publishSettings, info)
  local settings = info.collectionSettings
  if settings.publishToAlbum == nil then
    settings.publishToAlbum = false
  end

  if info.publishedCollection == nil then
    return newCollectionView(f, publishSettings, settings)
  end

  local column = {
    spacing = f:control_spacing(),

    f:checkbox({
      title = LOC("$$$/LrNoodle/Collection/Album=Add photos to an album in the gallery"),
      value = bind("publishToAlbum"),
      enabled = false,
    }),
  }

  if settings.publishToAlbum == true and not isBlank(settings.albumName) then
    table.insert(
      column,
      f:static_text({
        title = LOC("$$$/LrNoodle/Collection/LinkedAlbum=Album: ^1", settings.albumName),
      })
    )
  end

  table.insert(
    column,
    f:static_text({
      title = LOC("$$$/LrNoodle/Collection/AlbumFixed=This can't be changed once the collection is created."),
    })
  )

  return f:group_box({
    title = LOC("$$$/LrNoodle/Collection/Title=Noodle Gallery"),
    fill_horizontal = 1,
    bind_to_object = settings,

    f:column(column),
  })
end

--- Lets the task holding the dialog's albums end.
---@param publishSettings PublishSettings
---@param info table
function Provider.endDialogForCollectionSettings(publishSettings, info) -- luacheck: ignore publishSettings
  local dialog = collectionDialogs[info.collectionSettings]
  if dialog then
    dialog.closed = true
    collectionDialogs[info.collectionSettings] = nil
  end
end

--- Links a new collection to the album chosen for it, creating the album if a
--- new one was chosen. If that fails the album is linked when the collection
--- is published. Does nothing for a collection without an album or one that
--- is already linked, such as when an existing collection is edited.
---@param publishSettings PublishSettings
---@param info table
function Provider.updateCollectionSettings(publishSettings, info)
  local settings = info.collectionSettings
  ---@type LrPublishedCollection
  local collection = info.publishedCollection
  if settings.publishToAlbum ~= true or collection:getRemoteId() then
    return
  end

  local api = API.new(publishSettings)

  ---@type Album | Error
  local album
  if isBlank(settings.albumId) or settings.albumId == NEW_ALBUM then
    local name = isBlank(settings.newAlbumName) and info.name or settings.newAlbumName
    logger:debug("Creating album", name, "for collection", info.name)
    album = api:createAlbum(name)
  else
    logger:debug("Linking collection", info.name, "to album", settings.albumId)
    album = api:getAlbum(settings.albumId)
  end

  if Utils.isError(album) then
    logger:warn(
      "Failed to link collection",
      info.name,
      "to its album, so it will be linked when published",
      Utils.errorString(album)
    )
    return
  end

  local linked = Utils.result(album) --[[@as Album]]
  logger:debug("Linked collection", info.name, "to album", linked.id, linked.albumName)
  Utils.runWithWriteAccess(logger, "Link Album", function()
    collection:setRemoteId(linked.id)
    collection:setRemoteUrl(api:albumUrl(linked.id))
    collection:setCollectionSettings({ publishToAlbum = true, albumId = linked.id, albumName = linked.albumName })
  end)
end

---@param f LrViewFactory
---@param propertyTable table
---@return table[]
function Provider.sectionsForBottomOfDialog(f, propertyTable) -- luacheck: ignore propertyTable
  return {
    {
      title = LOC("$$$/LrNoodle/Settings/People/Title=Person Tags"),

      f:column({
        fill_horizontal = 1,
        spacing = f:control_spacing(),

        f:checkbox({
          title = LOC(
            "$$$/LrNoodle/Settings/People/Replace=Leave people out of photo tags. Face regions still identify them."
          ),
          value = bind("replacePeopleTags"),
          enabled = bind("includesPeople"),
        }),

        -- Rows and columns don't support visible, so a view wraps the rows to hide.
        f:view({
          fill_horizontal = 1,
          visible = bind("replacePeopleTags"),

          f:column({
            fill_horizontal = 1,
            spacing = f:control_spacing(),

            f:row({
              fill_horizontal = 1,
              spacing = f:label_spacing(),

              f:static_text({
                title = LOC("$$$/LrNoodle/Settings/People/Tag/Label=Replacement tag:"),
                alignment = "right",
                width = LrView.share("label_width"),
              }),

              f:edit_field({
                width_in_chars = 40,
                immediate = true,
                enabled = bind("includesPeople"),
                tooltip = LOC(
                  "$$$/LrNoodle/Settings/People/Tag/Tooltip=Added to photos with people instead. Use / to nest tags."
                ),
                value = bind("peopleReplacementTag"),
              }),
            }),

            f:view({
              fill_horizontal = 1,
              visible = bind("peopleTagMissing"),

              f:row({
                fill_horizontal = 1,
                spacing = f:label_spacing(),

                f:spacer({
                  width = LrView.share("label_width"),
                }),

                f:static_text({
                  fill_horizontal = 1,
                  text_color = LrColor(1, 0, 0),
                  title = LOC(
                    "$$$/LrNoodle/Settings/People/Tag/Empty=Without one, photos with only people keep them as tags."
                  ),
                }),
              }),
            }),

            f:row({
              fill_horizontal = 1,
              spacing = f:label_spacing(),

              f:spacer({
                width = LrView.share("label_width"),
              }),

              f:checkbox({
                title = LOC("$$$/LrNoodle/Settings/People/Videos=Leave people out of video tags too"),
                value = bind("replacePeopleInVideos"),
                enabled = bind("includesPeople"),
              }),
            }),
          }),
        }),
      }),
    },
  }
end

return Provider
