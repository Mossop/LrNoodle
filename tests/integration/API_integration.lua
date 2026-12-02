-- The tests use the API's private fields to inspect the server directly.
---@diagnostic disable: invisible

local server = require("server")
local catalog = require("lr_catalog")
local API = require("API")
local Sidecar = require("Sidecar")
local Utils = require("Utils")

-- Lightroom timestamps: 2001-01-01T00:00:00Z and 2001-01-02T01:00:00Z.
local dates = { created = 0, modified = 90000 }

-- An ID that no asset or album has.
local MISSING_ID = "00000000-0000-4000-8000-000000000000"

-- Defines a test that only runs against Noodle Gallery, e.g. for shared spaces.
-- It is reported as pending against Immich.
local noodleOnly = server.isNoodle and it or pending

describe("API against a real server", function()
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

  -- Asserts that a result is an error with the given code.
  local function fails(code, result)
    ---@diagnostic disable-next-line: redundant-parameter
    assert.is_true(Utils.isError(result), "Expected an error")
    assert.are.equal(code, Utils.error(result).code)
  end

  ---@param path string
  ---@return UploadResult
  local function uploadFile(path)
    return ok(api:uploadAsset(path, "photo.jpg", dates))
  end

  -- Uploads a new photo and returns its asset ID.
  ---@return string
  local function upload()
    local path = server.photo()
    local result = uploadFile(path)
    os.remove(path)
    assert.are.equal("created", result.status)
    return result.id
  end

  ---@param ids string[]
  ---@return string[]
  local function sorted(ids)
    local copy = { unpack(ids) }
    table.sort(copy)
    return copy
  end

  before_each(function()
    api, setup = server.reset()
  end)

  describe("connection", function()
    it("connects with the api key", function()
      local user = ok(api:checkConnection())
      assert.are.equal(server.email, user.email)
    end)

    it("rejects a bad api key", function()
      local bad = API.new({ url = server.url, apiKey = "not a key" })
      fails("badApiKey", bad:checkConnection())
    end)
  end)

  describe("identifying the gallery", function()
    it("reads the repository the server was built from", function()
      assert.are.equal(server.isNoodle, ok(api:isNoodle()))
    end)

    it("checks for shared spaces when the API key can't read the server's details", function()
      local permissions = {}
      for _, permission in ipairs(server.permissions) do
        if permission ~= "server.about" then
          table.insert(permissions, permission)
        end
      end
      local key = ok(setup:request("POST", "/api-keys", { name = "without about", permissions = permissions }))
      local limited = API.new({ url = server.url, apiKey = key.secret })

      fails("badApiKey", limited:request("GET", "/server/about"))
      assert.are.equal(server.isNoodle, ok(limited:isNoodle()))
      -- The key can't read shared spaces either, which Noodle Gallery reports.
      assert.are.equal(server.isNoodle and "badApiKey" or "notFound", Utils.error(limited:request("GET", "/shared-spaces")).code)
    end)
  end)

  describe("uploads", function()
    it("creates an asset with the given dates", function()
      local id = upload()

      local asset = ok(api:getAsset(id))
      assert.are.equal(id, asset.id)
      assert.is_false(asset.isTrashed)
      assert.are.equal("2001-01-01T00:00:00.000Z", asset.fileCreatedAt)
      assert.are.equal("2001-01-02T01:00:00.000Z", asset.fileModifiedAt)
    end)

    it("reports a duplicate with the existing asset", function()
      local path = server.photo()
      local first = uploadFile(path)
      local second = uploadFile(path)
      os.remove(path)

      assert.are.equal("created", first.status)
      assert.are.equal("duplicate", second.status)
      assert.are.equal(first.id, second.id)
    end)
  end)

  describe("missing items", function()
    it("reports a missing asset as not found", function()
      fails("notFound", api:getAsset(MISSING_ID))
      assert.is_false(ok(api:assetExists(MISSING_ID)))
      assert.is_false(ok(api:findAsset(MISSING_ID)))
    end)

    it("reports a missing album as not found", function()
      fails("notFound", api:getAlbum(MISSING_ID))
    end)

    it("reports deleting a missing album as not found", function()
      fails("notFound", api:deleteAlbum(MISSING_ID))
    end)

    it("reports validation errors", function()
      fails("serverError", api:getAsset("not-an-id"))
    end)
  end)

  describe("deletion", function()
    it("moves assets to the trash and restores them", function()
      local id = upload()

      ok(api:deleteAssets({ id }))
      assert.is_true(ok(api:getAsset(id)).isTrashed)
      assert.is_true(ok(api:assetExists(id)))
      assert.is_true(ok(api:findAsset(id)).isTrashed)

      ok(api:restoreAssets({ id }))
      assert.is_false(ok(api:getAsset(id)).isTrashed)
    end)

    it("permanently deletes assets when forced", function()
      local id = upload()

      ok(api:deleteAssets({ id }, true))
      server.waitUntilDeleted(api, id)
    end)

    it("permanently deletes trashed assets when forced", function()
      local id = upload()

      ok(api:deleteAssets({ id }))
      ok(api:deleteAssets({ id }, true))
      server.waitUntilDeleted(api, id)
    end)

    it("rejects the whole request when an asset is missing", function()
      local id = upload()

      fails("notFound", api:deleteAssets({ id, MISSING_ID }))
      assert.is_false(ok(api:getAsset(id)).isTrashed)
    end)

    it("trashes only the assets that exist", function()
      local id = upload()

      assert.is_true(ok(api:deleteAssetsIfExists({ id, MISSING_ID })))
      assert.is_true(ok(api:getAsset(id)).isTrashed)
    end)

    it("permanently deletes only the assets that exist when forced", function()
      local id = upload()

      assert.is_true(ok(api:deleteAssetsIfExists({ id, MISSING_ID }, true)))
      server.waitUntilDeleted(api, id)
    end)

    it("succeeds when every asset is missing", function()
      assert.is_true(ok(api:deleteAssetsIfExists({ MISSING_ID })))
    end)
  end)

  -- After a replacement the asset's metadata should match Lightroom's as
  -- closely as possible, so Lightroom's metadata wins over anything set in the
  -- gallery. Details only the gallery has are copied from the old asset.
  describe("copying", function()
    -- The details of an asset that copying should either keep or replace.
    ---@param id string
    local function details(id)
      local asset = ok(api:getAsset(id))
      local exif = asset.exifInfo or {}

      local tags = {}
      for _, tag in ipairs(asset.tags or {}) do
        table.insert(tags, tag.value)
      end

      local albums = {}
      for _, album in ipairs(ok(api:getAlbumsForAsset(id))) do
        table.insert(albums, album.id)
      end

      return {
        description = exif.description or "",
        rating = exif.rating,
        dateTimeOriginal = exif.dateTimeOriginal,
        latitude = exif.latitude,
        longitude = exif.longitude,
        tags = sorted(tags),
        isFavorite = asset.isFavorite,
        visibility = asset.visibility,
        albums = sorted(albums),
      }
    end

    -- The server reads metadata in the background, so this waits for the
    -- asset's details to match before asserting them, which shows the
    -- differences if they never do.
    local function assertDetails(expected, id)
      pcall(server.waitFor, "the asset's details", function()
        return (pcall(assert.same, expected, details(id)))
      end)
      assert.same(expected, details(id))
    end

    -- Tag names must be unique on the server.
    local tagCount = 0

    -- Uploads an asset and gives it details in the gallery, checking that the
    -- server stored them. Returns the asset ID and its album.
    ---@return string, string
    local function galleryAsset()
      tagCount = tagCount + 1
      local tagName = "Gallery tag " .. tagCount

      local id = upload()
      -- Let the server read the file's own metadata first so it can't replace
      -- what is set below.
      server.waitFor("the server to read the file's metadata", function()
        local exif = ok(api:getAsset(id)).exifInfo
        return exif and exif.exifImageWidth
      end)

      local album = ok(api:createAlbum("Made in the gallery"))
      ok(api:addAssetsToAlbum(album.id, { id }))
      ok(setup:request("PUT", "/assets/" .. id, {
        description = "Added in the gallery",
        rating = 2,
        dateTimeOriginal = "2010-06-01T12:00:00.000Z",
        latitude = 51.5,
        longitude = -0.12,
        isFavorite = true,
        visibility = "archive",
      }))
      -- The edit is written to a sidecar that is then read back, which can
      -- drop a tag added in the meantime.
      server.waitForJobs(setup)
      local tag = ok(setup:request("POST", "/tags", { name = tagName }))
      ok(setup:request("PUT", "/tags/" .. tag.id .. "/assets", { ids = { id } }))

      assertDetails({
        description = "Added in the gallery",
        rating = 2,
        dateTimeOriginal = "2010-06-01T12:00:00+00:00",
        latitude = 51.5,
        longitude = -0.12,
        tags = { tagName },
        isFavorite = true,
        visibility = "archive",
        albums = { album.id },
      }, id)

      return id, album.id
    end

    -- A copy of details with some of them changed.
    local function with(base, changes)
      local result = {}
      for key, value in pairs(base) do
        result[key] = value
      end
      for key, value in pairs(changes) do
        result[key] = value
      end
      return result
    end

    -- Uploads a new photo with a sidecar holding a Lightroom photo's metadata,
    -- standing in for the metadata Lightroom embeds in a rendered photo. Checks
    -- that the server has read the expected metadata before returning the
    -- asset ID.
    ---@return string
    local function lightroomAsset(metadata, expected)
      local path = server.photo()
      local sidecarPath = path .. ".xmp"
      ok(Sidecar.write(sidecarPath, assert(Sidecar.build(catalog.newPhoto(1, metadata), {}))))

      local result = ok(api:uploadAsset(path, "photo.jpg", dates, nil, sidecarPath))
      os.remove(path)
      os.remove(sidecarPath)
      assert.are.equal("created", result.status)

      assertDetails(with(expected, { isFavorite = false, visibility = "timeline", albums = {} }), result.id)

      return result.id
    end

    it("keeps the gallery's details but uses Lightroom's metadata", function()
      local old, album = galleryAsset()
      local lightroom = {
        description = "From Lightroom",
        rating = 4,
        -- The gallery takes the capture time to be in the location's time zone,
        -- one hour ahead of UTC in France in January.
        dateTimeOriginal = "2001-01-02T00:00:00+00:00",
        latitude = 48.8584,
        longitude = -2.2945,
        tags = { "Paris" },
      }
      local new = lightroomAsset({
        -- 2001-01-02T01:00:00Z
        dateTimeOriginal = 90000,
        dateTimeOriginalISO8601 = "2001-01-02T01:00:00",
        rating = 4,
        gps = { latitude = 48.8584, longitude = -2.2945 },
        keywords = { catalog.newKeyword("Paris") },
        formatted = { caption = "From Lightroom", keywordTagsForExport = "Paris" },
      }, lightroom)

      assert.is_true(ok(api:copyFromAsset(ok(api:getAsset(old)), new)))

      assertDetails(with(lightroom, { isFavorite = true, visibility = "archive", albums = { album } }), new)
    end)

    it("uses Lightroom's metadata even where Lightroom has none", function()
      local old, album = galleryAsset()
      -- The sidecar's capture date differs from the upload's file dates, so
      -- seeing it shows the server has read the sidecar.
      local lightroom = {
        description = "",
        dateTimeOriginal = "2001-01-02T01:00:00+00:00",
        tags = {},
      }
      local new =
        lightroomAsset({ dateTimeOriginal = 90000, dateTimeOriginalISO8601 = "2001-01-02T01:00:00" }, lightroom)

      assert.is_true(ok(api:copyFromAsset(ok(api:getAsset(old)), new)))

      assertDetails(with(lightroom, { isFavorite = true, visibility = "archive", albums = { album } }), new)
    end)

    it("copies from an asset in the trash", function()
      local old, album = galleryAsset()
      ok(api:deleteAssets({ old }))
      local lightroom = { description = "", dateTimeOriginal = "2001-01-02T01:00:00+00:00", tags = {} }
      local new =
        lightroomAsset({ dateTimeOriginal = 90000, dateTimeOriginalISO8601 = "2001-01-02T01:00:00" }, lightroom)

      assert.is_true(ok(api:copyFromAsset(ok(api:getAsset(old)), new)))

      assertDetails(with(lightroom, { isFavorite = true, visibility = "archive", albums = { album } }), new)
    end)
  end)

  describe("albums", function()
    it("creates, renames and deletes albums", function()
      local album = ok(api:createAlbum("First name"))
      assert.are.equal("First name", album.albumName)

      local renamed = ok(api:renameAlbum(album.id, "Second name"))
      assert.are.equal("Second name", renamed.albumName)
      assert.are.equal("Second name", ok(api:getAlbum(album.id)).albumName)

      ok(api:deleteAlbum(album.id))
      fails("notFound", api:getAlbum(album.id))
    end)

    it("adds and removes assets", function()
      local first = upload()
      local second = upload()
      local album = ok(api:createAlbum("Assets"))

      local added = ok(api:addAssetsToAlbum(album.id, { first, second }))
      assert.are.equal(2, #added)
      assert.is_true(added[1].success)
      assert.is_true(added[2].success)

      local albums = ok(api:getAlbumsForAsset(first))
      assert.are.equal(1, #albums)
      assert.are.equal(album.id, albums[1].id)

      local removed = ok(api:removeAssetsFromAlbum(album.id, { first }))
      assert.are.equal(1, #removed)
      assert.is_true(removed[1].success)
      assert.are.equal(0, #ok(api:getAlbumsForAsset(first)))
      assert.are.equal(1, #ok(api:getAlbumsForAsset(second)))
    end)

    it("reports assets that can't be added", function()
      local id = upload()
      local album = ok(api:createAlbum("Rejections"))
      ok(api:addAssetsToAlbum(album.id, { id }))

      local added = ok(api:addAssetsToAlbum(album.id, { id, MISSING_ID }))
      assert.are.equal(2, #added)
      assert.is_false(added[1].success)
      assert.are.equal("duplicate", added[1].error)
      assert.is_false(added[2].success)
    end)

    it("lists an album's assets", function()
      local first = upload()
      local second = upload()
      upload()
      local album = ok(api:createAlbum("Listed"))
      ok(api:addAssetsToAlbum(album.id, { first, second }))

      local ids = {}
      for _, asset in ipairs(ok(api:getAlbumAssets(album.id))) do
        table.insert(ids, asset.id)
      end
      assert.same(sorted({ first, second }), sorted(ids))
    end)
  end)

  describe("searching", function()
    -- The IDs of every asset the search finds.
    ---@return { [string]: boolean }
    local function searched()
      local ids = {}
      for _, asset in ipairs(ok(api:searchAssets())) do
        ids[asset.id] = true
      end
      return ids
    end

    it("finds every asset except those in the trash", function()
      local timeline = upload()
      local archived = upload()
      local hidden = upload()
      local trashed = upload()
      ok(setup:request("PUT", "/assets", { ids = { archived }, visibility = "archive" }))
      ok(setup:request("PUT", "/assets", { ids = { hidden }, visibility = "hidden" }))
      ok(api:deleteAssets({ trashed }))

      local ids = searched()

      assert.is_true(ids[timeline])
      assert.is_true(ids[archived])
      assert.is_true(ids[hidden])
      assert.is_nil(ids[trashed])
    end)

    it("reads the plugin's metadata", function()
      local source = { publishService = "service", photoUuid = "photo" }
      local path = server.photo()
      local withSource = ok(api:uploadAsset(path, "photo.jpg", dates, source)).id
      os.remove(path)
      local without = upload()

      assert.same(source, ok(api:getUploadSource(withSource)))
      assert.is_false(ok(api:getUploadSource(without)))
    end)

    it("doesn't store the plugin's metadata for a duplicate", function()
      local source = { publishService = "service", photoUuid = "photo" }
      local path = server.photo()
      local first = ok(api:uploadAsset(path, "photo.jpg", dates))
      local second = ok(api:uploadAsset(path, "photo.jpg", dates, source))
      os.remove(path)

      assert.are.equal("duplicate", second.status)
      assert.is_false(ok(api:getUploadSource(first.id)))
    end)

    it("sets the plugin's metadata on an existing asset", function()
      local id = upload()
      local first = { publishService = "service", photoUuid = "photo" }
      local second = { publishService = "other", photoUuid = "another" }

      assert.is_true(ok(api:setUploadSource(id, first)))
      assert.same(first, ok(api:getUploadSource(id)))

      assert.is_true(ok(api:setUploadSource(id, second)))
      assert.same(second, ok(api:getUploadSource(id)))
    end)
  end)

  describe("shared spaces", function()
    ---@param name string
    ---@return string
    local function createSpace(name)
      return ok(setup:request("POST", "/shared-spaces", { name = name })).id
    end

    it("reports no spaces for assets in none", function()
      local id = upload()
      assert.same({}, ok(api:getAssetSpaces({ id })))
    end)

    noodleOnly("reports spaces assets were added to", function()
      local first = upload()
      local second = upload()
      local space = createSpace("Direct")

      ok(api:addAssetsToSpace(space, { first }))

      assert.same({ [first] = { space } }, ok(api:getAssetSpaces({ first, second })))
    end)

    noodleOnly("reports spaces showing assets through a linked album", function()
      local id = upload()
      local direct = createSpace("Direct")
      local linked = createSpace("Linked")
      local album = ok(api:createAlbum("Linked album"))
      ok(api:addAssetsToAlbum(album.id, { id }))
      ok(api:addAssetsToSpace(direct, { id }))
      ok(setup:request("PUT", "/shared-spaces/" .. linked .. "/albums/" .. album.id))

      local spaces = ok(api:getAssetSpaces({ id }))
      assert.same(sorted({ direct, linked }), sorted(spaces[id]))
    end)
  end)
end)
