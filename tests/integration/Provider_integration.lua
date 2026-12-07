-- The tests use the API's private fields to inspect the server directly.
---@diagnostic disable: invisible

local server = require("server")
local lr = require("lr_stubs")
local catalog = require("lr_catalog")
local Provider = require("Provider")
local ProgressScope = require("ProgressScope")
local Utils = require("Utils")

-- Defines a test that only runs against Noodle Gallery, e.g. for shared spaces.
-- It is reported as pending against Immich.
local noodleOnly = server.isNoodle and it or pending

describe("Provider against a real server", function()
  -- Uses the API key with only the permissions the plugin needs.
  ---@type API
  local api
  -- Uses an API key with every permission, for setting up test data.
  ---@type API
  local setup

  -- Asserts that a result is not an error and returns it.
  local function ok(result)
    if Utils.isError(result) then
      error("Unexpected error: " .. Utils.errorString(result), 2)
    end
    return Utils.result(result)
  end

  ---@param ids string[]
  ---@return string[]
  local function sorted(ids)
    local copy = { unpack(ids) }
    table.sort(copy)
    return copy
  end

  -- Publish settings for the test server with any extra settings.
  local function publishSettings(extra)
    local settings = server.settings()
    for key, value in pairs(extra or {}) do
      settings[key] = value
    end
    return settings
  end

  -- Publishes the collection's new and edited photos like Lightroom does:
  -- renders each one to a new file, runs the provider and then applies what it
  -- recorded. Fails if any photo fails to publish.
  --
  -- options.files gives the rendered file for a photo by its local ID, which
  -- is otherwise a new unique photo. options.settings adds publish settings.
  local function publish(service, collection, options)
    options = options or {}
    local files = options.files or {}

    local renditions = {}
    for _, published in ipairs(collection.publishedPhotos) do
      if not published.remoteId or published.edited then
        local rendition = catalog.newRendition(published.photo, published.remoteId)
        rendition.path = files[published.photo.localIdentifier] or server.photo()
        table.insert(renditions, rendition)
      end
    end

    local exportContext = catalog.newExportContext(service, collection, renditions, publishSettings(options.settings))
    local success, message = lr.modules.LrFunctionContext.pcallWithContext("publish", function(context)
      Provider.processRenderedPhotos(context, exportContext)
    end)

    for _, rendition in ipairs(renditions) do
      os.remove(rendition.path)
    end

    assert(success, "Publishing failed: " .. tostring(message))
    for _, rendition in ipairs(renditions) do
      assert(not rendition.failure, "Photo failed to publish: " .. tostring(rendition.failure))
    end

    catalog.applyPublish(exportContext)
    return renditions
  end

  -- Removes published photos from a collection like Lightroom does, removing
  -- each from the collection once the provider reports it deleted.
  local function removePhotos(collection, publishedPhotos)
    local ids = {}
    for _, published in ipairs(publishedPhotos) do
      table.insert(ids, published.remoteId)
    end

    lr.catalog.getPublishedCollectionByLocalIdentifier = function(_, id)
      assert.are.equal(collection.localIdentifier, id)
      return collection
    end

    Provider.deletePhotosFromPublishedCollection(server.settings(), ids, function(id)
      for i, published in ipairs(collection.publishedPhotos) do
        if published.remoteId == id then
          table.remove(collection.publishedPhotos, i)
          return
        end
      end
    end, collection.localIdentifier)
  end

  -- Deletes a collection like Lightroom does.
  local function deleteCollection(service, collection)
    Provider.deletePublishedCollection(server.settings(), {
      publishService = service,
      publishedCollection = collection,
      name = collection.name,
      remoteId = collection.remoteId,
    })

    for i, candidate in ipairs(service.collections) do
      if candidate == collection then
        table.remove(service.collections, i)
      end
    end
  end

  -- The IDs of the albums an asset is in.
  ---@param assetId string
  ---@return string[]
  local function albumsFor(assetId)
    local ids = {}
    for _, album in ipairs(ok(api:getAlbumsForAsset(assetId))) do
      table.insert(ids, album.id)
    end
    return sorted(ids)
  end

  -- The IDs of the assets in an album.
  ---@param albumId string
  ---@return string[]
  local function albumAssets(albumId)
    local ids = {}
    for _, asset in ipairs(ok(api:getAlbumAssets(albumId))) do
      table.insert(ids, asset.id)
    end
    return sorted(ids)
  end

  -- Links a new collection to its album like Lightroom does when the
  -- collection dialog is saved.
  local function link(collection, collectionSettings)
    collection.settings = collectionSettings
    Provider.updateCollectionSettings(server.settings(), {
      collectionSettings = collectionSettings,
      publishedCollection = collection,
      name = collection.name,
    })
  end

  ---@param assetId string
  ---@return boolean
  local function isTrashed(assetId)
    return ok(api:getAsset(assetId)).isTrashed
  end

  ---@param name string
  ---@return string
  local function createSpace(name)
    return ok(setup:request("POST", "/shared-spaces", { name = name })).id
  end

  before_each(function()
    api, setup = server.reset()
  end)

  describe("publishing", function()
    it("replaces an edited photo with a new asset that keeps its details", function()
      local photo = catalog.newPhoto(1)
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection)

      local oldId = published.remoteId
      assert.is_string(oldId)
      assert.is_string(collection.remoteId)
      assert.same({ collection.remoteId }, albumsFor(oldId))
      ok(setup:request("PUT", "/assets", { ids = { oldId }, isFavorite = true }))

      catalog.editPhoto(service, photo)
      publish(service, collection)

      local newId = published.remoteId
      assert.is_string(newId)
      assert.are_not.equal(oldId, newId)
      assert.is_false(published.edited)
      assert.are.equal(server.url .. "/photos/" .. newId, published.remoteUrl)
      assert.is_true(ok(api:getAsset(newId)).isFavorite)
      assert.same({ collection.remoteId }, albumsFor(newId))
      server.waitUntilDeleted(api, oldId)
    end)

    it("records the publish service and photo in uploaded assets", function()
      local photo = catalog.newPhoto(1)
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection)

      local metadata = ok(api:request("GET", "/assets/" .. published.remoteId .. "/metadata/LrNoodle"))
      assert.are.equal("LrNoodle", metadata.key)
      assert.same({ publishService = server.settings().serviceId, photoUuid = "uuid-1" }, metadata.value)
    end)

    it("uses one asset for a photo in two collections", function()
      local photo = catalog.newPhoto(1)
      local first = catalog.newPublishedPhoto(photo)
      local second = catalog.newPublishedPhoto(photo)
      local firstCollection = catalog.newCollection(1, "First", nil, { first })
      local secondCollection = catalog.newCollection(2, "Second", nil, { second })
      local service = catalog.newService({ firstCollection, secondCollection })

      publish(service, firstCollection)
      local renditions = publish(service, secondCollection)

      local oldId = first.remoteId
      assert.are.equal(oldId, second.remoteId)
      assert.is_true(renditions[1].skipped)
      assert.same(sorted({ firstCollection.remoteId, secondCollection.remoteId }), albumsFor(oldId))

      -- Republishing one copy replaces the asset and points the other at it.
      catalog.editPhoto(service, photo)
      publish(service, firstCollection)

      local newId = first.remoteId
      assert.are_not.equal(oldId, newId)
      assert.are.equal(newId, second.remoteId)
      assert.is_true(second.edited)
      server.waitUntilDeleted(api, oldId)

      renditions = publish(service, secondCollection)

      assert.is_true(renditions[1].skipped)
      assert.are.equal(newId, second.remoteId)
      assert.is_false(second.edited)
      assert.same(sorted({ firstCollection.remoteId, secondCollection.remoteId }), albumsFor(newId))
    end)

    it("replaces a photo's asset with an identical asset already on the server", function()
      local photo = catalog.newPhoto(1)
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection)
      local oldId = published.remoteId
      ok(setup:request("PUT", "/assets", { ids = { oldId }, isFavorite = true }))

      -- The same file uploaded some other way, e.g. from a phone.
      local file = server.photo()
      local existing = ok(setup:uploadAsset(file, "phone.jpg", { created = 0, modified = 0 }))
      assert.are.equal("created", existing.status)

      catalog.editPhoto(service, photo)
      publish(service, collection, { files = { [1] = file } })

      -- Lightroom now owns the existing asset, so it takes over the old one's
      -- details like a new upload.
      assert.are.equal(existing.id, published.remoteId)
      assert.same({ collection.remoteId }, albumsFor(existing.id))
      assert.is_true(ok(api:getAsset(existing.id)).isFavorite)
      assert.same(
        { publishService = server.settings().serviceId, photoUuid = "uuid-1" },
        ok(api:getUploadSource(existing.id))
      )
      server.waitUntilDeleted(api, oldId)
    end)

    it("restores an identical asset from the trash", function()
      local file = server.photo()
      local existing = ok(setup:uploadAsset(file, "phone.jpg", { created = 0, modified = 0 }))
      ok(setup:deleteAssets({ existing.id }))
      assert.is_true(isTrashed(existing.id))

      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection, { files = { [1] = file } })

      assert.are.equal(existing.id, published.remoteId)
      assert.is_false(isTrashed(existing.id))
      assert.same({ collection.remoteId }, albumsFor(existing.id))
    end)

    it("keeps an old asset added in the gallery to a published album its collection doesn't use it in", function()
      local photo = catalog.newPhoto(1)
      local first = catalog.newPublishedPhoto(photo)
      local firstCollection = catalog.newCollection(1, "First", nil, { first })
      local service = catalog.newService({ firstCollection })
      publish(service, firstCollection)

      -- A second collection whose copy of the photo uses a different asset, as
      -- if an earlier publish was interrupted.
      local otherFile = server.photo()
      local otherId = ok(api:uploadAsset(otherFile, "other.jpg", { created = 0, modified = 0 })).id
      os.remove(otherFile)
      local secondAlbum = ok(api:createAlbum("Second")).id
      ok(api:addAssetsToAlbum(secondAlbum, { otherId }))
      local second = catalog.newPublishedPhoto(photo, otherId, true)
      local secondCollection = catalog.newCollection(2, "Second", secondAlbum, { second })
      table.insert(service.collections, secondCollection)
      secondCollection.service = service

      -- Someone adds that asset to the first collection's album in the gallery.
      ok(setup:addAssetsToAlbum(firstCollection.remoteId, { otherId }))

      catalog.editPhoto(service, photo)
      publish(service, firstCollection)

      assert.are.equal(first.remoteId, second.remoteId)
      assert.is_true(second.edited)
      assert.is_false(isTrashed(otherId))
      assert.same(sorted({ firstCollection.remoteId, secondAlbum }), albumsFor(otherId))
    end)

    it("replaces an identical asset already on the server once the photo changes", function()
      -- The same file uploaded some other way, e.g. from a phone.
      local file = server.photo()
      local existing = ok(setup:uploadAsset(file, "phone.jpg", { created = 0, modified = 0 }))
      assert.are.equal("created", existing.status)
      ok(setup:request("PUT", "/assets", { ids = { existing.id }, isFavorite = true }))

      local photo = catalog.newPhoto(1)
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection, { files = { [1] = file } })

      assert.are.equal(existing.id, published.remoteId)
      assert.same({ collection.remoteId }, albumsFor(existing.id))
      assert.same(
        { publishService = server.settings().serviceId, photoUuid = "uuid-1" },
        ok(api:getUploadSource(existing.id))
      )

      catalog.editPhoto(service, photo)
      publish(service, collection)

      -- The existing asset is treated like one the plugin uploaded: its details
      -- are copied to the new asset and it is permanently deleted.
      local newId = published.remoteId
      assert.are_not.equal(existing.id, newId)
      assert.is_true(ok(api:getAsset(newId)).isFavorite)
      assert.same({ collection.remoteId }, albumsFor(newId))
      server.waitUntilDeleted(api, existing.id)
    end)

    it("recreates an album deleted on the server", function()
      local first = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { first })
      local service = catalog.newService({ collection })

      publish(service, collection)
      local oldAlbum = collection.remoteId
      ok(setup:deleteAlbum(oldAlbum))

      local second = catalog.newPublishedPhoto(catalog.newPhoto(2))
      table.insert(collection.publishedPhotos, second)
      publish(service, collection)

      assert.is_string(collection.remoteId)
      assert.are_not.equal(oldAlbum, collection.remoteId)
      assert.same({ collection.remoteId }, albumsFor(first.remoteId))
      assert.same({ collection.remoteId }, albumsFor(second.remoteId))
    end)

    it("restores a trashed asset rather than uploading again", function()
      local photo = catalog.newPhoto(1)
      local first = catalog.newPublishedPhoto(photo)
      local firstCollection = catalog.newCollection(1, "First", nil, { first })
      local secondCollection = catalog.newCollection(2, "Second", nil, {})
      local service = catalog.newService({ firstCollection, secondCollection })

      publish(service, firstCollection)
      local id = first.remoteId
      ok(setup:deleteAssets({ id }))
      assert.is_true(isTrashed(id))

      local second = catalog.newPublishedPhoto(photo)
      table.insert(secondCollection.publishedPhotos, second)
      local renditions = publish(service, secondCollection)

      assert.is_true(renditions[1].skipped)
      assert.are.equal(id, second.remoteId)
      assert.is_false(isTrashed(id))
      assert.same(sorted({ firstCollection.remoteId, secondCollection.remoteId }), albumsFor(id))
    end)

    it("replaces a trashed asset without restoring it, keeping its details", function()
      local photo = catalog.newPhoto(1)
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection)
      local oldId = published.remoteId
      ok(setup:request("PUT", "/assets", { ids = { oldId }, isFavorite = true }))
      ok(setup:deleteAssets({ oldId }))
      assert.is_true(isTrashed(oldId))

      catalog.editPhoto(service, photo)
      publish(service, collection)

      local newId = published.remoteId
      assert.are_not.equal(oldId, newId)
      assert.is_false(isTrashed(newId))
      assert.is_true(ok(api:getAsset(newId)).isFavorite)
      assert.same({ collection.remoteId }, albumsFor(newId))
      server.waitUntilDeleted(api, oldId)
    end)

    noodleOnly("adds a replacement to the shared spaces the old asset was in", function()
      local photo = catalog.newPhoto(1)
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection)
      local oldId = published.remoteId

      local direct = createSpace("Direct")
      ok(setup:addAssetsToSpace(direct, { oldId }))
      local linked = createSpace("Linked")
      ok(setup:request("PUT", "/shared-spaces/" .. linked .. "/albums/" .. collection.remoteId))

      catalog.editPhoto(service, photo)
      publish(service, collection)

      local newId = published.remoteId
      assert.are_not.equal(oldId, newId)
      assert.same(sorted({ direct, linked }), sorted(ok(api:getAssetSpaces({ newId }))[newId]))
      server.waitUntilDeleted(api, oldId)
    end)

    it("uploads videos with their metadata in a sidecar", function()
      local places = catalog.newKeyword("Places")
      local france = catalog.newKeyword("France", places)
      local photo = catalog.newPhoto(1, {
        isVideo = true,
        -- 2025-05-17T11:55:35Z, Lightroom's value for 12:55:35 on a computer in
        -- British Summer Time.
        dateTimeOriginal = 769175735,
        dateTimeOriginalISO8601 = "2025-05-17T12:55:35",
        lastEditTime = 90000,
        rating = 4,
        gps = { latitude = 48.8584, longitude = -2.2945 },
        keywords = { catalog.newKeyword("Paris", france) },
        isoSpeedRating = 200,
        shutterSpeed = 1 / 60,
        aperture = 2.8,
        focalLength = 132,
        formatted = {
          caption = "A tall tower",
          keywordTagsForExport = "Paris, France, Places",
          cameraMake = "Canon",
          cameraModel = "Canon EOS R5",
          lens = "RF24-105mm F4 L IS USM",
        },
      })
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Videos", nil, { published })
      local service = catalog.newService({ collection })

      local video = server.video()
      publish(service, collection, {
        files = { [1] = video },
        settings = { LR_metadata_keywordOptions = "lightroomHierarchical" },
      })

      local file = io.open(video .. ".xmp")
      ---@diagnostic disable-next-line: redundant-parameter
      assert.is_nil(file, "The sidecar was not deleted")

      -- The server reads the sidecar in the background.
      local asset
      for _ = 1, 50 do
        asset = ok(api:getAsset(published.remoteId))
        if asset.exifInfo and asset.exifInfo.rating and asset.tags and #asset.tags > 0 then
          break
        end
        os.execute("sleep 0.2")
      end

      assert.are.equal("VIDEO", asset.type)
      assert.are.equal(4, asset.exifInfo.rating)
      assert.are.equal("A tall tower", asset.exifInfo.description)
      -- Without an offset the gallery takes the capture time to be in the
      -- location's time zone, keeping Lightroom's wall-clock time.
      assert.are.equal("2025-05-17T10:55:35+00:00", asset.exifInfo.dateTimeOriginal)
      assert.are.equal("2025-05-17T12:55:35.000Z", asset.localDateTime)
      assert.are.equal("Europe/Paris", asset.exifInfo.timeZone)
      assert.are.equal(48.8584, asset.exifInfo.latitude)
      assert.are.equal(-2.2945, asset.exifInfo.longitude)
      assert.are.equal("Canon", asset.exifInfo.make)
      assert.are.equal("Canon EOS R5", asset.exifInfo.model)
      assert.are.equal("RF24-105mm F4 L IS USM", asset.exifInfo.lensModel)
      assert.are.equal(200, asset.exifInfo.iso)
      assert.are.equal("1/60", asset.exifInfo.exposureTime)
      assert.are.equal(2.8, asset.exifInfo.fNumber)
      assert.are.equal(132, asset.exifInfo.focalLength)

      local tags = {}
      for _, tag in ipairs(asset.tags or {}) do
        table.insert(tags, tag.value)
      end
      if server.isNoodle then
        assert.same(sorted({ "France", "Paris", "Places", "Places/France/Paris" }), sorted(tags))
      else
        -- Immich ignores Keywords when there is a HierarchicalSubject.
        assert.same({ "Places/France/Paris" }, tags)
      end
    end)
  end)

  describe("person tags", function()
    -- Matches the keywords and face region embedded in the people fixture.
    local function photoWithPeople()
      return catalog.newPhoto(1, {
        dateTimeOriginal = 0,
        lastEditTime = 90000,
        keywords = {
          catalog.newKeyword("Alice Example", catalog.newKeyword("People"), true, "person"),
          catalog.newKeyword("bike"),
        },
        formatted = { keywordTagsForExport = "Alice Example, People, bike" },
      })
    end

    -- Sets whether the server creates people from face regions. The config is
    -- edited as text since decoding and encoding it again turns its empty
    -- arrays into objects, which the server rejects.
    ---@param faces boolean
    local function importFaces(faces)
      local http = require("curl_http")
      local url = setup.apiUrl .. "/system-config"
      local headers = {
        { field = "x-api-key", value = setup.apiKey },
        { field = "Content-Type", value = "application/json" },
      }

      local config = http.get(url, headers)
      local changed, count = string.gsub(config, '"faces":{"import":%a+}', '"faces":{"import":' .. tostring(faces) .. "}")
      assert.are.equal(1, count)

      local _, response = http.post(url, changed, headers, "PUT")
      assert.are.equal(200, response.status)
    end

    -- Waits for the server to read the asset's tags and people, then returns
    -- their names.
    ---@param assetId string
    ---@return string[], string[]
    local function tagsAndPeople(assetId)
      local asset = server.waitFor("the tags and people of " .. assetId, function()
        local asset = ok(api:getAsset(assetId))
        if asset.tags and #asset.tags > 0 and asset.people and #asset.people > 0 then
          return asset
        end
      end)

      local tags = {}
      for _, tag in ipairs(asset.tags) do
        table.insert(tags, tag.value)
      end
      local people = {}
      for _, person in ipairs(asset.people) do
        table.insert(people, person.name)
      end
      return sorted(tags), sorted(people)
    end

    before_each(function()
      importFaces(true)
    end)

    after_each(function()
      importFaces(false)
    end)

    it("are kept unless asked to replace them", function()
      local published = catalog.newPublishedPhoto(photoWithPeople())
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection, {
        files = { [1] = server.photo("people") },
        settings = { peopleReplacementTag = "Has people" },
      })

      local tags, people = tagsAndPeople(published.remoteId)
      assert.same({ "Alice Example", "People", "bike" }, tags)
      assert.same({ "Alice Example" }, people)
    end)

    it("are replaced when uploading a photo", function()
      local published = catalog.newPublishedPhoto(photoWithPeople())
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection, {
        files = { [1] = server.photo("people") },
        settings = { replacePeopleTags = true, peopleReplacementTag = "Has people" },
      })

      local tags, people = tagsAndPeople(published.remoteId)
      assert.same({ "Has people", "bike" }, tags)
      assert.same({ "Alice Example" }, people)
    end)

    it("are replaced when replacing a photo", function()
      local photo = photoWithPeople()
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection, {
        files = { [1] = server.photo("people") },
        settings = { replacePeopleTags = true, peopleReplacementTag = "Has people" },
      })
      local oldId = published.remoteId
      tagsAndPeople(oldId)

      catalog.editPhoto(service, photo)
      publish(service, collection, {
        files = { [1] = server.photo("people") },
        settings = { replacePeopleTags = true, peopleReplacementTag = "Family" },
      })

      local newId = published.remoteId
      assert.are_not.equal(oldId, newId)
      local tags, people = tagsAndPeople(newId)
      -- Nothing from the old asset's tags is kept.
      assert.same({ "Family", "bike" }, tags)
      assert.same({ "Alice Example" }, people)
      server.waitUntilDeleted(api, oldId)
    end)
  end)

  describe("collections without an album", function()
    it("only upload, and trash the asset of a photo removed", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Photos", nil, { published }, {})
      catalog.newService({ collection })

      publish(collection.service, collection)
      local id = published.remoteId

      assert.is_string(id)
      assert.is_nil(collection.remoteId)
      assert.same({}, albumsFor(id))
      assert.is_false(isTrashed(id))

      removePhotos(collection, { published })

      assert.are.equal(0, #collection.publishedPhotos)
      assert.is_true(isTrashed(id))
    end)

    it("keep the asset of a photo removed that is in an album", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Photos", nil, { published }, {})
      catalog.newService({ collection })

      publish(collection.service, collection)
      local id = published.remoteId
      local album = ok(setup:createAlbum("Made in the gallery"))
      ok(setup:addAssetsToAlbum(album.id, { id }))

      removePhotos(collection, { published })

      assert.same({ album.id }, albumsFor(id))
      assert.is_false(isTrashed(id))
    end)

    it("share an asset with a collection with an album", function()
      local photo = catalog.newPhoto(1)
      local plain = catalog.newPublishedPhoto(photo)
      local inAlbum = catalog.newPublishedPhoto(photo)
      local plainCollection = catalog.newCollection(1, "Photos", nil, { plain }, {})
      local albumCollection = catalog.newCollection(2, "Holiday", nil, { inAlbum })
      local service = catalog.newService({ plainCollection, albumCollection })

      publish(service, plainCollection)
      local renditions = publish(service, albumCollection)

      local oldId = plain.remoteId
      assert.are.equal(oldId, inAlbum.remoteId)
      assert.is_true(renditions[1].skipped)
      assert.same({ albumCollection.remoteId }, albumsFor(oldId))

      -- Republishing the album's copy leaves the other copy published.
      catalog.editPhoto(service, photo)
      publish(service, albumCollection)

      local newId = inAlbum.remoteId
      assert.are_not.equal(oldId, newId)
      assert.are.equal(newId, plain.remoteId)
      assert.is_false(plain.edited)
      assert.same({ albumCollection.remoteId }, albumsFor(newId))
      server.waitUntilDeleted(api, oldId)

      -- Republishing the other copy marks the album's copy to be republished.
      catalog.editPhoto(service, photo)
      publish(service, plainCollection)

      local latestId = plain.remoteId
      assert.are_not.equal(newId, latestId)
      assert.are.equal(latestId, inAlbum.remoteId)
      assert.is_true(inAlbum.edited)
      server.waitUntilDeleted(api, newId)

      -- Removing the album's copy keeps the asset but takes it out of the album.
      removePhotos(albumCollection, { inAlbum })

      assert.same({}, albumsFor(latestId))
      assert.is_false(isTrashed(latestId))
    end)

    it("trash assets used nowhere else when deleted", function()
      local shared = catalog.newPhoto(1)
      local orphan = catalog.newPublishedPhoto(catalog.newPhoto(2))
      local kept = catalog.newPublishedPhoto(shared)
      local collection = catalog.newCollection(1, "Photos", nil, { orphan, kept }, {})
      local other = catalog.newCollection(2, "Other", nil, { catalog.newPublishedPhoto(shared) })
      local service = catalog.newService({ collection, other })

      publish(service, collection)
      publish(service, other)

      deleteCollection(service, collection)

      assert.is_true(isTrashed(orphan.remoteId))
      assert.is_false(isTrashed(kept.remoteId))
      assert.same({ other.remoteId }, albumsFor(kept.remoteId))
    end)
  end)

  describe("removing photos", function()
    it("trashes the asset of a photo used nowhere else", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      catalog.newService({ collection })

      publish(collection.service, collection)
      local id = published.remoteId
      removePhotos(collection, { published })

      assert.are.equal(0, #collection.publishedPhotos)
      assert.same({}, albumsFor(id))
      assert.is_true(isTrashed(id))
    end)

    it("keeps the asset of a photo published in another collection", function()
      local photo = catalog.newPhoto(1)
      local first = catalog.newPublishedPhoto(photo)
      local second = catalog.newPublishedPhoto(photo)
      local firstCollection = catalog.newCollection(1, "First", nil, { first })
      local secondCollection = catalog.newCollection(2, "Second", nil, { second })
      local service = catalog.newService({ firstCollection, secondCollection })

      publish(service, firstCollection)
      publish(service, secondCollection)
      local id = first.remoteId
      removePhotos(firstCollection, { first })

      assert.same({ secondCollection.remoteId }, albumsFor(id))
      assert.is_false(isTrashed(id))
    end)

    it("keeps the asset of a photo in an album not published from Lightroom", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      catalog.newService({ collection })

      publish(collection.service, collection)
      local id = published.remoteId
      local album = ok(setup:createAlbum("Made in the gallery"))
      ok(setup:addAssetsToAlbum(album.id, { id }))

      removePhotos(collection, { published })

      assert.same({ album.id }, albumsFor(id))
      assert.is_false(isTrashed(id))
    end)

    noodleOnly("keeps the asset of a photo in a shared space", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      catalog.newService({ collection })

      publish(collection.service, collection)
      local id = published.remoteId
      ok(setup:addAssetsToSpace(createSpace("Family"), { id }))

      removePhotos(collection, { published })

      assert.same({}, albumsFor(id))
      assert.is_false(isTrashed(id))
    end)
  end)

  describe("albums chosen for collections", function()
    it("link a collection to an existing album", function()
      local album = ok(setup:createAlbum("Chosen"))
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection })

      link(collection, { publishToAlbum = true, albumId = album.id, newAlbumName = "Holiday" })

      assert.are.equal(album.id, collection.remoteId)
      assert.same({ publishToAlbum = true, albumId = album.id, albumName = "Chosen" }, collection.settings)

      publish(service, collection)

      assert.same({ album.id }, albumsFor(published.remoteId))
      assert.are.equal("Chosen", ok(api:getAlbum(album.id)).albumName)
    end)

    it("create a new album with the chosen name", function()
      local collection = catalog.newCollection(1, "Holiday", nil, {})
      catalog.newService({ collection })

      link(collection, { publishToAlbum = true, albumId = "new", newAlbumName = "Trip" })

      assert.is_string(collection.remoteId)
      assert.are.equal("Trip", ok(api:getAlbum(collection.remoteId)).albumName)
      assert.same({ publishToAlbum = true, albumId = collection.remoteId, albumName = "Trip" }, collection.settings)
    end)

    describe("shared by two collections", function()
      local albumId, shared, first, firstOnly, second, secondOnly, firstCollection, secondCollection, service

      before_each(function()
        albumId = ok(setup:createAlbum("Shared")).id
        local sharedPhoto = catalog.newPhoto(1)
        first = catalog.newPublishedPhoto(sharedPhoto)
        firstOnly = catalog.newPublishedPhoto(catalog.newPhoto(2))
        second = catalog.newPublishedPhoto(sharedPhoto)
        secondOnly = catalog.newPublishedPhoto(catalog.newPhoto(3))
        firstCollection = catalog.newCollection(1, "First", nil, { first, firstOnly })
        secondCollection = catalog.newCollection(2, "Second", nil, { second, secondOnly })
        -- Each service gets its own ID so earlier tests' assets aren't its own.
        service = catalog.newService(
          { firstCollection, secondCollection },
          publishSettings({ serviceId = Utils.generateUuid() })
        )

        link(firstCollection, { publishToAlbum = true, albumId = albumId })
        link(secondCollection, { publishToAlbum = true, albumId = albumId })
        publish(service, firstCollection, { settings = service.settings })
        publish(service, secondCollection, { settings = service.settings })
        shared = first.remoteId
      end)

      it("hold both collections' photos", function()
        assert.are.equal(shared, second.remoteId)
        assert.same(sorted({ shared, firstOnly.remoteId, secondOnly.remoteId }), albumAssets(albumId))
      end)

      it("keep a photo removed from one collection that the other still has", function()
        local removed = firstOnly.remoteId
        removePhotos(firstCollection, { first, firstOnly })

        assert.same(sorted({ shared, secondOnly.remoteId }), albumAssets(albumId))
        assert.is_false(isTrashed(shared))
        assert.is_true(isTrashed(removed))
      end)

      it("are left alone by verifying", function()
        local outcome
        ProgressScope.new("Verify", 1, function(scope)
          outcome = { pcall(Provider.verifyService, service, scope) }
        end)

        assert(outcome[1], "Verifying failed: " .. tostring(outcome[2]))
        assert.same({ trashed = 0, republish = 0 }, outcome[2])
        assert.same(sorted({ shared, firstOnly.remoteId, secondOnly.remoteId }), albumAssets(albumId))
      end)

      it("lose only the photos of a deleted collection that the other doesn't have", function()
        deleteCollection(service, firstCollection)

        assert.are.equal("Shared", ok(api:getAlbum(albumId)).albumName)
        assert.same(sorted({ shared, secondOnly.remoteId }), albumAssets(albumId))
        assert.is_true(isTrashed(firstOnly.remoteId))
        assert.is_false(isTrashed(shared))
      end)

      it("are recreated with their name for both collections when deleted on the server", function()
        ok(setup:deleteAlbum(albumId))

        local added = catalog.newPublishedPhoto(catalog.newPhoto(4))
        table.insert(firstCollection.publishedPhotos, added)
        publish(service, firstCollection, { settings = service.settings })

        local newAlbum = firstCollection.remoteId
        assert.are_not.equal(albumId, newAlbum)
        assert.are.equal(newAlbum, secondCollection.remoteId)
        assert.are.equal("Shared", ok(api:getAlbum(newAlbum)).albumName)
        assert.same(
          sorted({ shared, firstOnly.remoteId, secondOnly.remoteId, added.remoteId }),
          albumAssets(newAlbum)
        )
      end)
    end)
  end)

  describe("deleting collections", function()
    it("keeps the album, removing its assets, and trashes assets used nowhere else", function()
      local shared = catalog.newPhoto(1)
      local orphan = catalog.newPublishedPhoto(catalog.newPhoto(2))
      local kept = catalog.newPublishedPhoto(shared)
      local collection = catalog.newCollection(1, "Holiday", nil, { orphan, kept })
      local other = catalog.newCollection(2, "Other", nil, { catalog.newPublishedPhoto(shared) })
      local service = catalog.newService({ collection, other })

      publish(service, collection)
      publish(service, other)
      local albumId = collection.remoteId

      deleteCollection(service, collection)

      ok(api:getAlbum(albumId))
      assert.same({}, albumAssets(albumId))
      assert.is_true(isTrashed(orphan.remoteId))
      assert.is_false(isTrashed(kept.remoteId))
      assert.same({ other.remoteId }, albumsFor(kept.remoteId))
    end)

    noodleOnly("trashes assets only in a shared space linked to the album", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Family", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection)
      local id = published.remoteId
      local space = createSpace("Family")
      ok(setup:request("PUT", "/shared-spaces/" .. space .. "/albums/" .. collection.remoteId))

      deleteCollection(service, collection)

      assert.is_true(isTrashed(id))
    end)

    noodleOnly("keeps assets added to a shared space linked to the album", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Family", nil, { published })
      local service = catalog.newService({ collection })

      publish(service, collection)
      local id = published.remoteId
      local space = createSpace("Family")
      ok(setup:request("PUT", "/shared-spaces/" .. space .. "/albums/" .. collection.remoteId))
      ok(setup:addAssetsToSpace(space, { id }))

      deleteCollection(service, collection)

      assert.is_false(isTrashed(id))
      assert.same({ space }, ok(api:getAssetSpaces({ id }))[id])
    end)
  end)

  describe("verifying", function()
    -- Earlier tests leave assets on the server, so each service gets its own
    -- ID to keep their assets from counting as its own.
    local function newService(collections)
      return catalog.newService(collections, publishSettings({ serviceId = Utils.generateUuid() }))
    end

    local function publishTo(service, collection)
      return publish(service, collection, { settings = service.settings })
    end

    ---@return VerifyResult
    local function verify(service)
      local outcome
      ProgressScope.new("Verify", 1, function(scope)
        outcome = { pcall(Provider.verifyService, service, scope) }
      end)
      assert(outcome[1], "Verifying failed: " .. tostring(outcome[2]))
      return outcome[2]
    end

    -- Uploads a photo some other way, e.g. from a phone.
    ---@return string
    local function uploadElsewhere()
      local file = server.photo()
      local uploaded = ok(setup:uploadAsset(file, "phone.jpg", { created = 0, modified = 0 }))
      os.remove(file)
      return uploaded.id
    end

    it("changes nothing when the gallery matches", function()
      local collection = catalog.newCollection(1, "Holiday", nil, { catalog.newPublishedPhoto(catalog.newPhoto(1)) })
      local service = newService({ collection })
      publishTo(service, collection)
      local id = collection.publishedPhotos[1].remoteId

      assert.same({ trashed = 0, republish = 0 }, verify(service))
      assert.same({ id }, albumAssets(collection.remoteId))
      assert.is_false(collection.publishedPhotos[1].edited)
    end)

    it("trashes assets the service uploaded that no photo uses", function()
      local kept = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local forgotten = catalog.newPublishedPhoto(catalog.newPhoto(2))
      local collection = catalog.newCollection(1, "Holiday", nil, { kept, forgotten })
      local service = newService({ collection })
      publishTo(service, collection)

      -- As if Lightroom lost track of the photo without the plugin removing it.
      table.remove(collection.publishedPhotos, 2)

      assert.same({ trashed = 1, republish = 0 }, verify(service))
      assert.is_true(isTrashed(forgotten.remoteId))
      assert.is_false(isTrashed(kept.remoteId))
      assert.same({ kept.remoteId }, albumAssets(collection.remoteId))
    end)

    it("keeps the assets of a collection without an album", function()
      local plain = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Photos", nil, { plain }, {})
      local service = newService({ collection })
      publishTo(service, collection)
      local handmade = ok(setup:createAlbum("Favourites")).id
      ok(setup:addAssetsToAlbum(handmade, { plain.remoteId }))

      assert.same({ trashed = 0, republish = 0 }, verify(service))
      assert.is_false(isTrashed(plain.remoteId))
      assert.is_false(plain.edited)
      assert.same({ handmade }, albumsFor(plain.remoteId))
    end)

    it("trashes unused assets a collection without an album uploaded", function()
      local kept = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local forgotten = catalog.newPublishedPhoto(catalog.newPhoto(2))
      local collection = catalog.newCollection(1, "Photos", nil, { kept, forgotten }, {})
      local service = newService({ collection })
      publishTo(service, collection)

      table.remove(collection.publishedPhotos, 2)

      assert.same({ trashed = 1, republish = 0 }, verify(service))
      assert.is_true(isTrashed(forgotten.remoteId))
      assert.is_false(isTrashed(kept.remoteId))
    end)

    it("leaves assets uploaded some other way or by another service", function()
      local collection = catalog.newCollection(1, "Holiday", nil, { catalog.newPublishedPhoto(catalog.newPhoto(1)) })
      local service = newService({ collection })
      publishTo(service, collection)

      local otherCollection =
        catalog.newCollection(2, "Elsewhere", nil, { catalog.newPublishedPhoto(catalog.newPhoto(2)) })
      local otherService = newService({ otherCollection })
      publishTo(otherService, otherCollection)
      local otherId = otherCollection.publishedPhotos[1].remoteId

      local phone = uploadElsewhere()

      assert.same({ trashed = 0, republish = 0 }, verify(service))
      assert.is_false(isTrashed(otherId))
      assert.is_false(isTrashed(phone))
    end)

    it("keeps an unused asset in an album not published from Lightroom", function()
      local forgotten = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { forgotten })
      local service = newService({ collection })
      publishTo(service, collection)
      local handmade = ok(setup:createAlbum("Favourites")).id
      ok(setup:addAssetsToAlbum(handmade, { forgotten.remoteId }))

      collection.publishedPhotos = {}

      assert.same({ trashed = 0, republish = 0 }, verify(service))
      assert.is_false(isTrashed(forgotten.remoteId))
      -- It is still removed from the collection's album.
      assert.same({ handmade }, albumsFor(forgotten.remoteId))
    end)

    noodleOnly("keeps an unused asset in a shared space", function()
      local forgotten = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { forgotten })
      local service = newService({ collection })
      publishTo(service, collection)
      ok(setup:addAssetsToSpace(createSpace("Family"), { forgotten.remoteId }))

      collection.publishedPhotos = {}

      assert.same({ trashed = 0, republish = 0 }, verify(service))
      assert.is_false(isTrashed(forgotten.remoteId))
    end)

    it("fixes the contents of the albums", function()
      local first = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local second = catalog.newPublishedPhoto(catalog.newPhoto(2))
      local firstCollection = catalog.newCollection(1, "First", nil, { first })
      local secondCollection = catalog.newCollection(2, "Second", nil, { second })
      local service = newService({ firstCollection, secondCollection })
      publishTo(service, firstCollection)
      publishTo(service, secondCollection)

      -- The first album has lost its photo and gained the second's, and has
      -- a photo added in the gallery.
      ok(setup:removeAssetsFromAlbum(firstCollection.remoteId, { first.remoteId }))
      local phone = uploadElsewhere()
      ok(setup:addAssetsToAlbum(firstCollection.remoteId, { second.remoteId, phone }))

      assert.same({ trashed = 0, republish = 0 }, verify(service))
      assert.same(sorted({ first.remoteId, phone }), albumAssets(firstCollection.remoteId))
      assert.same({ second.remoteId }, albumAssets(secondCollection.remoteId))
    end)

    it("republishes a photo whose asset was deleted", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = newService({ collection })
      publishTo(service, collection)
      local oldId = published.remoteId
      ok(setup:deleteAssets({ oldId }, true))
      server.waitUntilDeleted(api, oldId)

      assert.same({ trashed = 0, republish = 1 }, verify(service))
      assert.is_true(published.edited)

      publishTo(service, collection)

      assert.are_not.equal(oldId, published.remoteId)
      assert.same({ published.remoteId }, albumAssets(collection.remoteId))
    end)

    it("leaves a photo whose asset is in the trash", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = newService({ collection })
      publishTo(service, collection)
      ok(setup:deleteAssets({ published.remoteId }))

      assert.same({ trashed = 0, republish = 0 }, verify(service))
      assert.is_false(published.edited)
      assert.is_true(isTrashed(published.remoteId))
    end)

    it("republishes the photos of a collection whose album was deleted", function()
      local published = catalog.newPublishedPhoto(catalog.newPhoto(1))
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = newService({ collection })
      publishTo(service, collection)
      local oldAlbum = collection.remoteId
      ok(setup:deleteAlbum(oldAlbum))

      assert.same({ trashed = 0, republish = 1 }, verify(service))
      assert.is_true(published.edited)

      publishTo(service, collection)

      assert.are_not.equal(oldAlbum, collection.remoteId)
      assert.same({ collection.remoteId }, albumsFor(published.remoteId))
    end)
  end)

  describe("updating metadata", function()
    ---@return MetadataResult
    local function updateMetadata(service, photos)
      local outcome
      ProgressScope.new("Update", 1, function(scope)
        outcome = { pcall(Provider.updateMetadata, service, photos, scope) }
      end)
      assert(outcome[1], "Updating metadata failed: " .. tostring(outcome[2]))
      return outcome[2]
    end

    -- Waits for the server to finish writing and reading back the metadata,
    -- then returns the asset.
    local function assetAfterJobs(id)
      server.waitForJobs(setup)
      return ok(api:getAsset(id))
    end

    ---@param asset Asset
    ---@return string[]
    local function tagValues(asset)
      local tags = {}
      for _, tag in ipairs(asset.tags or {}) do
        table.insert(tags, tag.value)
      end
      return sorted(tags)
    end

    -- Publishes a photo from a fixture and returns its published photo once
    -- the server has read the file's metadata.
    local function publishOne(photo, fixture)
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Holiday", nil, { published })
      local service = catalog.newService({ collection }, publishSettings())
      publish(service, collection, { files = { [1] = server.photo(fixture) } })
      server.waitForJobs(setup)
      return published, service
    end

    it("replaces the gallery's metadata with Lightroom's", function()
      local places = catalog.newKeyword("Places")
      local photo = catalog.newPhoto(1, { dateTimeOriginal = 0, lastEditTime = 90000 })
      local published, service = publishOne(photo)
      local id = published.remoteId

      local gallery = ok(setup:upsertTags({ "Added in the gallery" }))
      ok(setup:tagAssets({ gallery[1].id }, { id }))
      ok(setup:updateAsset(id, { description = "Gallery description", rating = 1 }))
      server.waitForJobs(setup)

      photo.metadata = {
        dateTimeOriginal = 0,
        dateTimeOriginalISO8601 = "2024-03-01T10:15:00",
        lastEditTime = 90000,
        rating = 4,
        keywords = { catalog.newKeyword("Paris", catalog.newKeyword("France", places)) },
        formatted = { caption = "A tall tower", keywordTagsForExport = "Paris, France, Places" },
      }
      service.settings.LR_metadata_keywordOptions = "lightroomHierarchical"
      catalog.editPhoto(service, photo)

      assert.same({ updated = 1, missing = 0, republish = 0 }, updateMetadata(service, { photo }))

      local asset = assetAfterJobs(id)
      assert.are.equal("A tall tower", asset.exifInfo.description)
      assert.are.equal(4, asset.exifInfo.rating)
      assert.are.equal("2024-03-01T10:15:00.000Z", asset.localDateTime)
      if server.isNoodle then
        assert.same(sorted({ "France", "Paris", "Places", "Places/France/Paris" }), tagValues(asset))
      else
        -- Immich ignores Keywords when there is a HierarchicalSubject.
        assert.same({ "Places/France/Paris" }, tagValues(asset))
      end
      -- The photo may have changed in other ways too.
      assert.is_true(published.edited)
    end)

    it("gives the same tags as uploading", function()
      local places = catalog.newKeyword("Places")
      local photo = catalog.newPhoto(1, {
        isVideo = true,
        dateTimeOriginal = 0,
        lastEditTime = 90000,
        keywords = { catalog.newKeyword("Paris", catalog.newKeyword("France", places)) },
        formatted = { keywordTagsForExport = "Paris, France, Places" },
      })
      local published = catalog.newPublishedPhoto(photo)
      local collection = catalog.newCollection(1, "Videos", nil, { published })
      local service =
        catalog.newService({ collection }, publishSettings({ LR_metadata_keywordOptions = "lightroomHierarchical" }))
      publish(service, collection, { files = { [1] = server.video() }, settings = service.settings })

      local id = published.remoteId
      local uploaded = tagValues(server.waitFor("the tags of " .. id, function()
        local asset = ok(api:getAsset(id))
        if asset.tags and #asset.tags > 0 then
          return asset
        end
      end))
      server.waitForJobs(setup)

      -- Replace the tags so the update has to set them all.
      -- Each edit's background jobs can overwrite a later edit, so each one
      -- must finish first.
      for _, tag in ipairs(ok(api:getAsset(id)).tags) do
        ok(setup:untagAssets(tag.id, { id }))
        server.waitForJobs(setup)
      end
      assert.same({}, tagValues(assetAfterJobs(id)))

      updateMetadata(service, { photo })

      assert.same(uploaded, tagValues(assetAfterJobs(id)))
    end)

    it("sets the location but leaves the capture time of a photo with a location", function()
      local photo = catalog.newPhoto(1, { dateTimeOriginal = 0, lastEditTime = 90000 })
      local published, service = publishOne(photo)
      local id = published.remoteId
      local before = ok(api:getAsset(id)).localDateTime

      photo.metadata = {
        dateTimeOriginal = 0,
        dateTimeOriginalISO8601 = "2024-03-01T10:15:00",
        lastEditTime = 90000,
        gps = { latitude = 48.8584, longitude = 2.2945 },
      }

      -- Moving the photo changes the time Noodle Gallery shows, though not
      -- Immich, and Lightroom's time can't be sent.
      assert.same({ updated = 1, missing = 0, republish = 1 }, updateMetadata(service, { photo }))
      assert.is_true(published.edited)
      local asset = assetAfterJobs(id)
      assert.are.equal(48.8584, asset.exifInfo.latitude)
      assert.are.equal(2.2945, asset.exifInfo.longitude)
      if server.isNoodle then
        assert.are_not.equal(before, asset.localDateTime)
      else
        assert.are.equal(before, asset.localDateTime)
      end
      assert.are_not.equal("2024-03-01T10:15:00.000Z", asset.localDateTime)

      -- Nothing to republish once the gallery shows Lightroom's time.
      published.edited = false
      photo.metadata.dateTimeOriginalISO8601 = string.sub(asset.localDateTime, 1, 19)
      assert.same({ updated = 1, missing = 0, republish = 0 }, updateMetadata(service, { photo }))
      assert.is_false(published.edited)

      -- A different time can't be sent.
      photo.metadata.dateTimeOriginalISO8601 = "2024-03-01T10:15:00"
      assert.same({ updated = 1, missing = 0, republish = 1 }, updateMetadata(service, { photo }))
      assert.is_true(published.edited)
      assert.are.equal(asset.localDateTime, assetAfterJobs(id).localDateTime)
    end)

    it("clears metadata Lightroom doesn't have", function()
      -- The people fixture has embedded keywords.
      local photo = catalog.newPhoto(1, { dateTimeOriginal = 0, lastEditTime = 90000 })
      local published, service = publishOne(photo, "people")
      local id = published.remoteId
      ok(setup:updateAsset(id, { description = "Gallery description", rating = 3 }))
      server.waitForJobs(setup)
      assert.is_true(#ok(api:getAsset(id)).tags > 0)

      -- The gallery may restore the embedded keywords as tags, so the photo
      -- is republished.
      assert.same({ updated = 1, missing = 0, republish = 1 }, updateMetadata(service, { photo }))
      assert.is_true(published.edited)

      local asset = assetAfterJobs(id)
      assert.are.equal("", asset.exifInfo.description or "")
      assert.is_nil(asset.exifInfo.rating)
    end)

    it("marks a photo to be republished if the gallery has a location Lightroom doesn't", function()
      local photo = catalog.newPhoto(1, { dateTimeOriginal = 0, lastEditTime = 90000 })
      local published, service = publishOne(photo)
      ok(setup:updateAsset(published.remoteId, { latitude = 51.5, longitude = -0.12 }))
      server.waitForJobs(setup)

      assert.same({ updated = 1, missing = 0, republish = 1 }, updateMetadata(service, { photo }))
      assert.is_true(published.edited)
    end)

    it("only updates the photos given and skips missing assets", function()
      local first = catalog.newPublishedPhoto(catalog.newPhoto(1, { dateTimeOriginal = 0, lastEditTime = 90000 }))
      local second = catalog.newPublishedPhoto(catalog.newPhoto(2, { dateTimeOriginal = 0, lastEditTime = 90000 }))
      local third = catalog.newPublishedPhoto(catalog.newPhoto(3, { dateTimeOriginal = 0, lastEditTime = 90000 }))
      local collection = catalog.newCollection(1, "Holiday", nil, { first, second, third })
      local service = catalog.newService({ collection }, publishSettings())
      publish(service, collection)
      server.waitForJobs(setup)

      ok(setup:deleteAssets({ second.remoteId }, true))
      server.waitUntilDeleted(api, second.remoteId)
      ok(setup:updateAsset(third.remoteId, { description = "Kept" }))

      local result = updateMetadata(service, { first.photo, second.photo })

      assert.same({ updated = 1, missing = 1, republish = 0 }, result)
      assert.are.equal("Kept", assetAfterJobs(third.remoteId).exifInfo.description)
    end)
  end)
end)
