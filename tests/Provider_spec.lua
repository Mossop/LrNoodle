local lr = require("lr_stubs")
local catalog = require("lr_catalog")
local json = require("json")
local Provider = require("Provider")
local ProgressScope = require("ProgressScope")

local settings = { url = "https://gallery.example.com", apiKey = "secret", serviceId = "service-uuid" }

-- A settings dialog's property table. It is a publish service's unless the
-- values set LR_isExportForPublish to false.
local function newPropertyTable(values)
  local properties = { observers = {}, LR_isExportForPublish = true }
  for k, v in pairs(values) do
    properties[k] = v
  end

  function properties:addObserver(key, func)
    self.observers[key] = func
  end

  return properties
end

local newPhoto = catalog.newPhoto
local newPublishedPhoto = catalog.newPublishedPhoto
local newCollection = catalog.newCollection
local newService = catalog.newService
local newRendition = catalog.newRendition

local function newExportContext(service, collection, renditions)
  return catalog.newExportContext(service, collection, renditions, settings)
end

local function publish(exportContext)
  lr.modules.LrFunctionContext.pcallWithContext("test", function(context)
    Provider.processRenderedPhotos(context, exportContext)
  end)
end

local function calls()
  local result = {}
  for _, request in ipairs(lr.http.requests) do
    local path = request.url:gsub("^https://gallery.example.com/api", "")
    table.insert(result, request.method .. " " .. path)
  end
  return result
end

local function requestBody(index)
  return json.decode(lr.http.requests[index].body)
end

-- Finds a multipart chunk in a recorded request.
---@return any
local function chunk(index, name)
  for _, c in ipairs(lr.http.requests[index].chunks) do
    if c.name == name then
      return c
    end
  end
  return nil
end

-- A view factory whose views are their arguments, marked with their kind.
local f = lr.modules.LrView.osFactory()

-- The first view of the given kind.
local function find(view, kind)
  if type(view) ~= "table" then
    return nil
  end
  if view.kind == kind then
    return view
  end
  for _, child in ipairs(view) do
    local found = find(child, kind)
    if found then
      return found
    end
  end
  return nil
end

-- Every static text's title.
local function texts(view, result)
  result = result or {}
  if type(view) ~= "table" then
    return result
  end
  if view.kind == "static_text" then
    table.insert(result, view.title)
  end
  for _, child in ipairs(view) do
    texts(child, result)
  end
  return result
end

-- Responds to the check that the collection's album exists.
local function albumExists()
  lr.respondJson(200, { id = "album", albumName = "Holiday" })
end

-- Responds to a shared spaces lookup finding no spaces.
local function noSpaces()
  lr.respondJson(200, { assets = {} })
end

describe("Provider", function()
  before_each(function()
    lr.reset()
  end)

  it("allows the default collection to be deleted", function()
    local info = Provider.getCollectionBehaviorInfo(settings)
    assert.is_true(info.defaultCollectionCanBeDeleted)
    assert.is_true(info.canAddCollection)
    assert.are.equal("Photos", info.defaultCollectionName)
  end)

  describe("settings", function()
    before_each(function()
      lr.passwords["apiKey:https://gallery.example.com"] = "secret"
    end)

    it("rejects an invalid url", function()
      local properties = newPropertyTable({ url = "gallery" })
      Provider.startDialog(properties)

      assert.are.equal("You must enter a valid https gallery address", properties.LR_cantExportBecause)
      assert.are.equal(properties.LR_cantExportBecause, properties.error)
      assert.are.equal(0, #lr.http.requests)
    end)

    it("rejects an http url", function()
      local properties = newPropertyTable({ url = "http://gallery.example.com" })
      Provider.startDialog(properties)

      assert.are.equal("You must enter a valid https gallery address", properties.LR_cantExportBecause)
      assert.are.equal(0, #lr.http.requests)
    end)

    it("requires an api key", function()
      lr.passwords = {}
      local properties = newPropertyTable({ url = "https://gallery.example.com" })
      Provider.startDialog(properties)

      assert.are.equal("", properties.apiKey)
      assert.are.equal("You must enter an API key", properties.LR_cantExportBecause)
      assert.are.equal(0, #lr.http.requests)
    end)

    it("loads the stored api key and accepts working settings", function()
      lr.respondJson(200, { id = "user" })

      local properties = newPropertyTable({ url = "https://gallery.example.com" })
      Provider.startDialog(properties)

      assert.are.equal("secret", properties.apiKey)
      assert.is_nil(properties.LR_cantExportBecause)
      assert.are.equal("", properties.error)
      assert.are.equal("https://gallery.example.com/api/users/me", lr.http.requests[1].url)
      assert.are.equal("secret", lr.header(lr.http.requests[1], "x-api-key"))
    end)

    it("reports connection errors", function()
      lr.respond({ status = 401 })

      local properties = newPropertyTable({ url = "https://gallery.example.com" })
      Provider.startDialog(properties)

      assert.are.equal("The API key was rejected by the gallery.", properties.LR_cantExportBecause)
      assert.are.equal(properties.LR_cantExportBecause, properties.error)
    end)

    it("enables the person tag settings only when people are exported", function()
      local properties = newPropertyTable({ url = "gallery" })
      Provider.startDialog(properties)
      assert.is_true(properties.includesPeople)

      properties.LR_removeFaceMetadata = true
      properties.observers.LR_removeFaceMetadata(properties)
      assert.is_false(properties.includesPeople)

      properties.LR_removeFaceMetadata = false
      properties.LR_embeddedMetadataOption = "copyrightOnly"
      properties.observers.LR_embeddedMetadataOption(properties)
      assert.is_false(properties.includesPeople)
    end)

    it("warns about a missing replacement tag only when replacing people", function()
      local properties = newPropertyTable({ url = "gallery", peopleReplacementTag = "" })
      Provider.startDialog(properties)
      assert.is_false(properties.peopleTagMissing)

      properties.replacePeopleTags = true
      properties.observers.replacePeopleTags(properties)
      assert.is_true(properties.peopleTagMissing)

      properties.peopleReplacementTag = "  "
      properties.observers.peopleReplacementTag(properties)
      assert.is_true(properties.peopleTagMissing)

      properties.peopleReplacementTag = "Has people"
      properties.observers.peopleReplacementTag(properties)
      assert.is_false(properties.peopleTagMissing)
    end)

    it("rechecks when settings change", function()
      lr.respond({ status = 401 })
      local properties = newPropertyTable({ url = "https://gallery.example.com" })
      Provider.startDialog(properties)

      lr.respondJson(200, { id = "user" })
      properties.apiKey = "better"
      properties.observers.apiKey(properties)

      assert.is_nil(properties.LR_cantExportBecause)
      assert.are.equal("better", lr.header(lr.http.requests[2], "x-api-key"))
    end)

    it("records when the api key changes so the settings can be saved", function()
      lr.respondJson(200, { id = "user" })
      local properties = newPropertyTable({
        url = "https://gallery.example.com",
        LR_editingExistingPublishConnection = true,
        apiKeyChanged = 100,
      })
      Provider.startDialog(properties)
      assert.are.equal(100, properties.apiKeyChanged)

      lr.state.currentTime = 500
      lr.respondJson(200, { id = "user" })
      properties.apiKey = "better"
      properties.observers.apiKey(properties)

      assert.are.equal(500, properties.apiKeyChanged)
    end)

    it("ignores results from outdated checks", function()
      -- Hold the async checks so they can be completed out of order.
      local tasks = {}
      lr.modules.LrFunctionContext.postAsyncTaskWithContext = function(_, func)
        table.insert(tasks, func)
      end

      local properties = newPropertyTable({ url = "https://gallery.example.com" })
      Provider.startDialog(properties)

      properties.apiKey = "better"
      properties.observers.apiKey(properties)

      local function run(task)
        lr.modules.LrFunctionContext.pcallWithContext("task", task)
      end

      -- The newer check finishes first and succeeds.
      lr.respondJson(200, { id = "user" })
      run(tasks[2])
      assert.is_nil(properties.LR_cantExportBecause)

      -- The older check finishes last and fails, but is ignored.
      lr.respond({ status = 401 })
      run(tasks[1])
      assert.is_nil(properties.LR_cantExportBecause)
      assert.are.equal("", properties.error)
    end)

    it("stores the api key when the dialog is accepted", function()
      local properties = newPropertyTable({ url = "https://other.example.com/", apiKey = "newkey" })

      Provider.endDialog(properties, "cancel")
      assert.is_nil(lr.passwords["apiKey:https://other.example.com"])

      Provider.endDialog(properties, "ok")
      assert.are.equal("newkey", lr.passwords["apiKey:https://other.example.com"])
    end)

    it("supports video", function()
      assert.is_true(Provider.canExportVideo)
    end)

    it("has an icon that exists", function()
      assert.are.equal("icon.png", Provider.small_icon)
      local file = io.open("LrNoodle.lrdevplugin/" .. Provider.small_icon, "rb")
      assert.is_truthy(file)
      if file then
        file:close()
      end
    end)

    it("defaults new services to JPEG at 90% and h.264 High video", function()
      local properties = newPropertyTable({ url = "https://gallery.example.com" })
      lr.respondJson(200, { id = "user" })
      Provider.startDialog(properties)

      assert.are.equal("JPEG", properties.LR_format)
      assert.are.equal(0.9, properties.LR_jpeg_quality)
      assert.is_true(properties.LR_includeVideoFiles)
      assert.are.same({ format = "h.264", name = "High" }, properties.LR_videoPreset)
    end)

    it("leaves the format settings alone when editing a service", function()
      local properties = newPropertyTable({
        url = "https://gallery.example.com",
        LR_editingExistingPublishConnection = true,
        LR_format = "PNG",
        LR_jpeg_quality = 0.5,
        LR_includeVideoFiles = false,
      })
      lr.respondJson(200, { id = "user" })
      Provider.startDialog(properties)

      assert.are.equal("PNG", properties.LR_format)
      assert.are.equal(0.5, properties.LR_jpeg_quality)
      assert.is_false(properties.LR_includeVideoFiles)
      assert.is_nil(properties.LR_videoPreset)
    end)

    it("creates a service ID when there isn't one", function()
      local properties = newPropertyTable({ url = "https://gallery.example.com", serviceId = "" })
      lr.respondJson(200, { id = "user" })
      Provider.startDialog(properties)

      assert.matches("^%x+%-%x+%-4%x+%-[89ab]%x+%-%x+$", properties.serviceId)
    end)

    it("keeps an existing service ID", function()
      local properties = newPropertyTable({
        url = "https://gallery.example.com",
        LR_editingExistingPublishConnection = true,
        serviceId = "existing",
      })
      lr.respondJson(200, { id = "user" })
      Provider.startDialog(properties)

      assert.are.equal("existing", properties.serviceId)
    end)

    it("doesn't keep the api key in the settings", function()
      for _, field in ipairs(Provider.exportPresetFields) do
        assert.are_not.equal("apiKey", field.key)
      end
    end)

    it("only shows the album section for exports", function()
      local publishSections = Provider.sectionsForTopOfDialog(f, newPropertyTable({}))
      assert.are.equal(1, #publishSections)

      local sections = Provider.sectionsForTopOfDialog(f, newPropertyTable({ LR_isExportForPublish = false }))
      assert.are.equal(2, #sections)
      assert.are.equal("Album", sections[2].title)
      assert.are.same({ bind = "exportToAlbum" }, find(sections[2], "checkbox").value)
      local popup = assert(find(sections[2], "popup_menu"))
      assert.are.same({ bind = "exportAlbumItems" }, popup.items)
      assert.are.same({ bind = "exportAlbumId" }, popup.value)
    end)

    describe("for an export", function()
      local function exportProperties(values)
        values.url = values.url or "https://gallery.example.com"
        values.LR_isExportForPublish = false
        return newPropertyTable(values)
      end

      it("doesn't create a service ID or change the format settings", function()
        lr.respondJson(200, { id = "user" })
        lr.respondJson(200, {})
        local properties = exportProperties({ serviceId = "", LR_format = "PNG" })
        Provider.startDialog(properties)

        assert.are.equal("", properties.serviceId)
        assert.are.equal("PNG", properties.LR_format)
        assert.is_nil(properties.LR_jpeg_quality)
        assert.is_nil(properties.LR_includeVideoFiles)
        assert.is_nil(properties.LR_videoPreset)
      end)

      it("loads the gallery's albums once connected", function()
        lr.respondJson(200, { id = "user" })
        lr.respondJson(200, {
          { id = "b", albumName = "beach" },
          { id = "a", albumName = "Alps" },
        })
        local properties = exportProperties({ exportAlbumId = "b" })
        Provider.startDialog(properties)

        assert.are.same({ "GET /users/me", "GET /albums" }, calls())
        assert.are.same({
          { title = "Alps", value = "a" },
          { title = "beach", value = "b" },
        }, properties.exportAlbumItems)
        assert.are.equal("", properties.exportAlbumStatus)
        assert.are.equal("b", properties.exportAlbumId)
      end)

      it("doesn't load albums for a publish service", function()
        lr.respondJson(200, { id = "user" })
        Provider.startDialog(newPropertyTable({ url = "https://gallery.example.com" }))

        assert.are.same({ "GET /users/me" }, calls())
      end)

      it("keeps a chosen album missing from the gallery as an unknown album", function()
        lr.respondJson(200, { id = "user" })
        lr.respondJson(200, { { id = "a", albumName = "Alps" } })
        local properties = exportProperties({ exportAlbumId = "gone" })
        Provider.startDialog(properties)

        assert.are.same({
          { title = "Unknown album", value = "gone" },
          { title = "Alps", value = "a" },
        }, properties.exportAlbumItems)
        assert.are.equal("gone", properties.exportAlbumId)
      end)

      it("shows a failure to load the albums", function()
        lr.respondJson(200, { id = "user" })
        lr.respond({ status = 500 })
        local properties = exportProperties({})
        Provider.startDialog(properties)

        assert.are.same({}, properties.exportAlbumItems)
        assert.are.equal("The gallery returned an error: 500", properties.exportAlbumStatus)
      end)

      it("reloads the albums when the connection settings change", function()
        lr.respond({ status = 401 })
        local properties = exportProperties({})
        Provider.startDialog(properties)
        assert.are.same({ "GET /users/me" }, calls())

        lr.respondJson(200, { id = "user" })
        lr.respondJson(200, { { id = "a", albumName = "Alps" } })
        properties.apiKey = "better"
        properties.observers.apiKey(properties)

        assert.are.same({ "GET /users/me", "GET /users/me", "GET /albums" }, calls())
        assert.are.same({ { title = "Alps", value = "a" } }, properties.exportAlbumItems)
      end)

      it("can't export to an album until one is chosen", function()
        lr.respondJson(200, { id = "user" })
        lr.respondJson(200, { { id = "a", albumName = "Alps" } })
        local properties = exportProperties({ exportToAlbum = false, exportAlbumId = "" })
        Provider.startDialog(properties)
        assert.is_nil(properties.LR_cantExportBecause)

        properties.exportToAlbum = true
        properties.observers.exportToAlbum(properties)
        assert.are.equal("Choose an album to add the photos to.", properties.LR_cantExportBecause)

        properties.exportAlbumId = "a"
        properties.observers.exportAlbumId(properties)
        assert.is_nil(properties.LR_cantExportBecause)

        properties.exportAlbumId = ""
        properties.observers.exportAlbumId(properties)
        properties.exportToAlbum = false
        properties.observers.exportToAlbum(properties)
        assert.is_nil(properties.LR_cantExportBecause)
      end)

      it("reports connection problems before a missing album, without losing either", function()
        lr.respond({ status = 401 })
        local properties = exportProperties({ exportToAlbum = true, exportAlbumId = "" })
        Provider.startDialog(properties)
        assert.are.equal("The API key was rejected by the gallery.", properties.LR_cantExportBecause)

        properties.exportAlbumId = "a"
        properties.observers.exportAlbumId(properties)
        assert.are.equal("The API key was rejected by the gallery.", properties.LR_cantExportBecause)
        properties.exportAlbumId = ""
        properties.observers.exportAlbumId(properties)

        lr.respondJson(200, { id = "user" })
        lr.respondJson(200, {})
        properties.apiKey = "better"
        properties.observers.apiKey(properties)
        assert.are.equal("Choose an album to add the photos to.", properties.LR_cantExportBecause)
      end)

      it("only offers a new album once the connection works", function()
        local properties = exportProperties({ url = "http://gallery.example.com", apiKey = "secret" })
        Provider.startDialog(properties)
        lr.state.onModalDialog = function(args)
          args.contents.bind_to_object.albumName = "Trip"
          return "ok"
        end

        local sections = Provider.sectionsForTopOfDialog(f, properties)
        local button = assert(find(sections[2], "push_button"))
        assert.are.equal("connectionProblem", button.enabled.bind.key)
        assert.is_false(button.enabled.bind.transform(properties.connectionProblem))
        assert.is_true(button.enabled.bind.transform(nil))

        button.action()

        assert.are.equal(0, #lr.modalDialogs)
        assert.are.equal(0, #lr.http.requests)
      end)

      describe("New Album button", function()
        local properties

        before_each(function()
          lr.respondJson(200, { id = "user" })
          lr.respondJson(200, {
            { id = "b", albumName = "beach" },
            { id = "a", albumName = "Alps" },
          })
          properties = exportProperties({ exportToAlbum = true, exportAlbumId = "" })
          Provider.startDialog(properties)
        end)

        local function click()
          local sections = Provider.sectionsForTopOfDialog(f, properties)
          assert(find(sections[2], "push_button")).action()
        end

        it("creates the album straight away and chooses it", function()
          lr.state.onModalDialog = function(args)
            args.contents.bind_to_object.albumName = " Trip "
            return "ok"
          end
          lr.respondJson(201, { id = "trip", albumName = "Trip" })

          click()

          assert.are.equal(1, #lr.modalDialogs)
          assert.are.same({ "GET /users/me", "GET /albums", "POST /albums" }, calls())
          assert.are.same({ albumName = "Trip" }, requestBody(3))
          assert.are.same({
            { title = "Alps", value = "a" },
            { title = "beach", value = "b" },
            { title = "Trip", value = "trip" },
          }, properties.exportAlbumItems)
          assert.are.equal("trip", properties.exportAlbumId)
          assert.are.equal("", properties.exportAlbumStatus)
        end)

        it("does nothing when cancelled", function()
          click()

          assert.are.equal(1, #lr.modalDialogs)
          assert.are.same({ "GET /users/me", "GET /albums" }, calls())
          assert.are.equal("", properties.exportAlbumId)
        end)

        it("shows a failure to create the album", function()
          lr.state.onModalDialog = function(args)
            args.contents.bind_to_object.albumName = "Trip"
            return "ok"
          end
          lr.respond({ status = 500 })

          click()

          assert.are.equal("The gallery returned an error: 500", properties.exportAlbumStatus)
          assert.are.equal("", properties.exportAlbumId)
        end)
      end)
    end)
  end)

  describe("viewForCollectionSettings", function()
    describe("when creating a collection", function()
      local collectionSettings, info, sleeps

      before_each(function()
        collectionSettings = lr.newObservableTable({ LR_liveName = "Holiday" })
        info = { collectionSettings = collectionSettings }
        sleeps = 0
        -- The task keeping the albums alive sleeps until the dialog ends.
        lr.state.onSleep = function()
          sleeps = sleeps + 1
          Provider.endDialogForCollectionSettings(settings, info)
        end
      end)

      -- Opens the dialog and returns the view and the album popup's
      -- property table.
      local function open()
        local view = Provider.viewForCollectionSettings(f, settings, info)
        local popup = assert(find(view, "popup_menu"))
        return view, popup.items.bind.bind_to_object, popup
      end

      it("starts without an album, offering the server's albums or a new one named after the collection", function()
        lr.respondJson(200, {
          { id = "b", albumName = "beach" },
          { id = "a", albumName = "Alps" },
        })

        local view, albums, popup = open()

        assert.are.same({ "GET /albums" }, calls())
        assert.is_false(collectionSettings.publishToAlbum)
        assert.are.equal("new", collectionSettings.albumId)
        assert.are.equal("Holiday", collectionSettings.newAlbumName)
        assert.are.equal(collectionSettings, view.bind_to_object)
        assert.are.same({ bind = "publishToAlbum" }, find(view, "checkbox").value)
        assert.are.same({ bind = "albumId" }, popup.value)
        assert.are.same({
          { title = "Create a new album", value = "new" },
          { title = "Alps", value = "a" },
          { title = "beach", value = "b" },
        }, albums.items)
        assert.are.equal("", albums.status)
        assert.is_true(collectionSettings.LR_canSaveCollection)
        assert.are.equal(1, sleeps)
      end)

      it("shows a failure to load the albums but still allows a new one", function()
        lr.respond({ status = 500 })

        local _, albums = open()

        assert.are.same({ { title = "Create a new album", value = "new" } }, albums.items)
        assert.are.equal("The gallery returned an error: 500", albums.status)
        collectionSettings.publishToAlbum = true
        assert.is_true(collectionSettings.LR_canSaveCollection)
      end)

      it("can only be saved once an album is chosen", function()
        lr.respondJson(200, { { id = "a", albumName = "Alps" } })
        open()

        collectionSettings.publishToAlbum = true
        assert.is_true(collectionSettings.LR_canSaveCollection)
        collectionSettings.newAlbumName = "  "
        assert.is_false(collectionSettings.LR_canSaveCollection)
        collectionSettings.albumId = "a"
        assert.is_true(collectionSettings.LR_canSaveCollection)
        collectionSettings.albumId = ""
        assert.is_false(collectionSettings.LR_canSaveCollection)
        collectionSettings.publishToAlbum = false
        assert.is_true(collectionSettings.LR_canSaveCollection)
      end)

      it("names a new album after the collection until the name is edited", function()
        lr.respondJson(200, {})
        open()

        collectionSettings.LR_liveName = "Trip"
        assert.are.equal("Trip", collectionSettings.newAlbumName)
        collectionSettings.newAlbumName = "Custom"
        collectionSettings.LR_liveName = "Other"
        assert.are.equal("Custom", collectionSettings.newAlbumName)
      end)

      it("keeps the albums' task running until the dialog ends", function()
        lr.respondJson(200, {})
        lr.state.onSleep = function()
          sleeps = sleeps + 1
          if sleeps == 3 then
            Provider.endDialogForCollectionSettings(settings, info)
          end
        end

        open()

        assert.are.equal(3, sleeps)
      end)
    end)

    it("doesn't let the album be changed when editing a collection", function()
      local collectionSettings = { publishToAlbum = true, albumId = "album", albumName = "Holiday" }
      local view = Provider.viewForCollectionSettings(f, settings, {
        collectionSettings = collectionSettings,
        publishedCollection = newCollection(10, "Holiday", "album"),
      })

      assert.is_true(collectionSettings.publishToAlbum)
      assert.is_false(assert(find(view, "checkbox")).enabled)
      assert.is_nil(find(view, "popup_menu"))
      assert.are.same({ "Album: Holiday", "This can't be changed once the collection is created." }, texts(view))
      assert.are.equal(0, #lr.http.requests)
    end)
  end)

  describe("updateCollectionSettings", function()
    local collection

    before_each(function()
      collection = newCollection(10, "Holiday", nil, {}, {})
    end)

    local function update(collectionSettings)
      Provider.updateCollectionSettings(settings, {
        collectionSettings = collectionSettings,
        publishedCollection = collection,
        name = "Holiday",
      })
    end

    it("creates a new album and links the collection to it", function()
      lr.respondJson(201, { id = "album", albumName = "Trip" })

      update({ publishToAlbum = true, albumId = "new", newAlbumName = "Trip" })

      assert.are.same({ "POST /albums" }, calls())
      assert.are.same({ albumName = "Trip" }, requestBody(1))
      assert.are.equal("album", collection.remoteId)
      assert.are.equal("https://gallery.example.com/albums/album", collection.remoteUrl)
      assert.are.same({ publishToAlbum = true, albumId = "album", albumName = "Trip" }, collection.settings)
      assert.are.same({ "Link Album" }, lr.catalog.writeActions)
    end)

    it("links the collection to an existing album", function()
      lr.respondJson(200, { id = "existing", albumName = "Alps" })

      update({ publishToAlbum = true, albumId = "existing", newAlbumName = "Holiday" })

      assert.are.same({ "GET /albums/existing" }, calls())
      assert.are.equal("existing", collection.remoteId)
      assert.are.same({ publishToAlbum = true, albumId = "existing", albumName = "Alps" }, collection.settings)
    end)

    it("does nothing for a collection without an album", function()
      update({ publishToAlbum = false, albumId = "new", newAlbumName = "Holiday" })

      assert.are.equal(0, #lr.http.requests)
      assert.is_nil(collection.remoteId)
    end)

    it("does nothing for a collection already linked to its album", function()
      collection.remoteId = "album"

      update({ publishToAlbum = true, albumId = "album", albumName = "Holiday" })

      assert.are.equal(0, #lr.http.requests)
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("leaves linking to publishing when it fails", function()
      lr.respond({ status = 500 })

      update({ publishToAlbum = true, albumId = "existing" })

      assert.is_nil(collection.remoteId)
      assert.are.same({}, collection.settings)
      assert.are.same({}, lr.catalog.writeActions)
      assert.is_truthy(lr.logged("so it will be linked when published"))
    end)
  end)

  describe("processRenderedPhotos", function()
    it("creates the album and uploads new photos", function()
      local photo = newPhoto(1)
      local collection = newCollection(10, "Holiday", nil)
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      lr.respondJson(201, { id = "album", albumName = "Holiday" })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "POST /albums", "MULTIPART /assets", "PUT /albums/album/assets" }, calls())
      assert.are.same({ albumName = "Holiday" }, requestBody(1))
      assert.are.equal("/tmp/render/photo1.jpg", chunk(2, "assetData").filePath)
      assert.are.equal("photo1.jpg", chunk(2, "assetData").fileName)
      assert.are.equal("2001-01-01T00:00:00Z", chunk(2, "fileCreatedAt").value)
      assert.are.equal("2001-01-02T01:00:00Z", chunk(2, "fileModifiedAt").value)
      assert.is_nil(chunk(2, "sidecarData"))
      assert.are.same(
        { { key = "LrNoodle", value = { publishService = "service-uuid", photoUuid = "uuid-1" } } },
        json.decode(chunk(2, "metadata").value)
      )
      assert.are.same({ ids = { "asset" } }, requestBody(3))

      assert.are.equal("album", exportContext.exportSession.remoteCollectionId)
      assert.are.equal("https://gallery.example.com/albums/album", exportContext.exportSession.remoteCollectionUrl)
      assert.is_true(exportContext.started)
      assert.is_false(rendition.skipped)
      assert.are.equal("asset", rendition.recordedId)
      assert.are.equal("https://gallery.example.com/photos/asset", rendition.recordedUrl)
      assert.is_nil(rendition.failure)
    end)

    it("only uploads for a collection without an album", function()
      local photo = newPhoto(1)
      local collection = newCollection(10, "Photos", nil, nil, { publishToAlbum = false })
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      lr.respondJson(201, { id = "asset", status = "created" })

      publish(exportContext)

      assert.are.same({ "MULTIPART /assets" }, calls())
      assert.is_nil(exportContext.exportSession.remoteCollectionId)
      assert.are.equal("https://gallery.example.com/photos", exportContext.exportSession.remoteCollectionUrl)
      assert.are.equal("asset", rendition.recordedId)
      assert.are.equal("https://gallery.example.com/photos/asset", rendition.recordedUrl)
      assert.is_nil(rendition.failure)
      assert.is_truthy(lr.logged("published as asset asset without an album"))
    end)

    it("treats a collection without settings, like the default collection, as having no album", function()
      local collection = newCollection(10, "Photos", nil)
      collection.settings = nil
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      lr.respondJson(201, { id = "asset", status = "created" })

      publish(exportContext)

      assert.are.same({ "MULTIPART /assets" }, calls())
      assert.are.equal("asset", rendition.recordedId)
    end)

    it("replaces an asset in a collection without an album", function()
      local photo = newPhoto(1)
      local collection = newCollection(10, "Photos", nil, nil, {})
      local rendition = newRendition(photo, "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "MULTIPART /assets",
        "GET /assets/old",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "old" }, force = true }, requestBody(5))
      assert.are.equal("new", rendition.recordedId)
    end)

    it("refuses to publish until the service has an ID", function()
      local photo = newPhoto(1)
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = catalog.newExportContext(
        newService({ collection }),
        collection,
        { rendition },
        { url = settings.url, apiKey = settings.apiKey, serviceId = "" }
      )

      local success, message = lr.modules.LrFunctionContext.pcallWithContext("test", function(context)
        Provider.processRenderedPhotos(context, exportContext)
      end)

      assert.is_false(success)
      assert.matches("Open and save this publish service's settings before publishing.", message, 1, true)
      assert.are.equal(0, #lr.http.requests)
      assert.is_nil(rendition.recordedId)
    end)

    describe("sidecars", function()
      local render

      -- A video rendition rendered to a real file so the sidecar can be
      -- written next to it.
      local function newVideo(metadata, publishedPhotoId)
        metadata.isVideo = true
        local rendition = newRendition(newPhoto(1, metadata), publishedPhotoId)
        render = os.tmpname()
        ---@diagnostic disable-next-line: duplicate-set-field
        function rendition:waitForRender()
          return true, render
        end
        return rendition
      end

      -- The same for a photo.
      local function newImage(metadata)
        local rendition = newVideo(metadata)
        metadata.isVideo = false
        return rendition
      end

      local function contextFor(rendition, metadataSettings)
        local collection = newCollection(10, "Holiday", "album")
        local exportContext = newExportContext(newService({ collection }), collection, { rendition })
        local properties = { url = settings.url, apiKey = settings.apiKey, serviceId = settings.serviceId }
        for k, v in pairs(metadataSettings) do
          properties[k] = v
        end
        exportContext.propertyTable = properties
        return exportContext
      end

      after_each(function()
        os.remove(render)
        os.remove(render .. ".xmp")
      end)

      it("uploads videos with a sidecar of their metadata", function()
        local rendition = newVideo({
          dateTimeOriginal = 0,
          dateTimeOriginalISO8601 = "2001-01-01T00:00:00",
          rating = 3,
          formatted = { caption = "Waves" },
        })
        local exportContext = contextFor(rendition, { LR_embeddedMetadataOption = "all" })

        albumExists()
        lr.respondJson(201, { id = "asset", status = "created" })
        lr.respondJson(200, { { id = "asset", success = true } })

        publish(exportContext)

        local sidecar = chunk(2, "sidecarData")
        assert.are.equal(render .. ".xmp", sidecar.filePath)
        assert.is_truthy(string.find(sidecar.content, "<xmp:Rating>3</xmp:Rating>", 1, true))
        assert.is_truthy(string.find(sidecar.content, "Waves", 1, true))
        assert.is_truthy(
          string.find(sidecar.content, "<exif:DateTimeOriginal>2001-01-01T00:00:00</exif:DateTimeOriginal>", 1, true)
        )
        assert.are.equal("asset", rendition.recordedId)

        -- The sidecar is removed once uploaded.
        assert.is_nil(io.open(render .. ".xmp", "r"))
      end)

      it("uploads a sidecar when replacing a video without copying the old one", function()
        local rendition = newVideo({ rating = 2 }, "old")
        local exportContext = contextFor(rendition, {})

        albumExists()
        lr.respondJson(201, { id = "new", status = "created" })
        lr.respondJson(200, { id = "old", isTrashed = false })
        lr.respond({ status = 204 })
        noSpaces()
        lr.respondJson(200, { { id = "new", success = true } })
        lr.respond({ status = 204 })

        publish(exportContext)

        assert.is_truthy(string.find(chunk(2, "sidecarData").content, "<xmp:Rating>2</xmp:Rating>", 1, true))
        assert.are.same({ sourceId = "old", targetId = "new", sidecar = false }, requestBody(4))
        assert.are.equal("new", rendition.recordedId)
      end)

      it("uploads photos with people with a sidecar of their tags", function()
        local rendition = newImage({
          keywords = { catalog.newKeyword("Alice", nil, true, "person"), catalog.newKeyword("bike") },
          formatted = { keywordTagsForExport = "Alice, bike" },
        })
        local exportContext = contextFor(rendition, { replacePeopleTags = true, peopleReplacementTag = "Has people" })

        albumExists()
        lr.respondJson(201, { id = "asset", status = "created" })
        lr.respondJson(200, { { id = "asset", success = true } })

        publish(exportContext)

        local sidecar = chunk(2, "sidecarData")
        assert.are.equal(render .. ".xmp", sidecar.filePath)
        assert.is_truthy(string.find(sidecar.content, "<digiKam:TagsList>", 1, true))
        assert.is_truthy(string.find(sidecar.content, "<rdf:li>Has people</rdf:li>", 1, true))
        assert.is_falsy(string.find(sidecar.content, "Alice", 1, true))
        assert.are.equal("asset", rendition.recordedId)
        assert.is_nil(io.open(render .. ".xmp", "r"))
      end)

      it("doesn't upload a sidecar when the settings exclude the metadata", function()
        local rendition = newVideo({ rating = 3 })
        local exportContext = contextFor(rendition, { LR_embeddedMetadataOption = "copyrightOnly" })

        albumExists()
        lr.respondJson(201, { id = "asset", status = "created" })
        lr.respondJson(200, { { id = "asset", success = true } })

        publish(exportContext)

        assert.is_nil(chunk(2, "sidecarData"))
        assert.are.equal("asset", rendition.recordedId)
      end)
    end)

    it("falls back through the photo's dates", function()
      local photo = newPhoto(1, { dateTimeDigitized = 3600 })
      local collection = newCollection(10, "Holiday", "album")
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(photo, nil) })

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.equal("2001-01-01T01:00:00Z", chunk(2, "fileCreatedAt").value)
      assert.are.equal("2001-01-01T01:00:00Z", chunk(2, "fileModifiedAt").value)
    end)

    it("uses an existing album", function()
      local collection = newCollection(10, "Holiday", "album")
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(newPhoto(1), nil) })

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "MULTIPART /assets", "PUT /albums/album/assets" }, calls())
      assert.is_nil(exportContext.exportSession.remoteCollectionId)
    end)

    it("keeps the name of an album renamed on the server", function()
      local collection = newCollection(10, "Holiday", "album")
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(newPhoto(1), nil) })

      lr.respondJson(200, { id = "album", albumName = "Renamed" })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "MULTIPART /assets", "PUT /albums/album/assets" }, calls())
      assert.is_nil(exportContext.exportSession.remoteCollectionId)
    end)

    it("recreates an album missing from the server with its unedited photos", function()
      local missing = newPublishedPhoto(newPhoto(5), "missing", false)
      local edited = newPublishedPhoto(newPhoto(3), "edited", true)
      local collection = newCollection(10, "Holiday", "gone", {
        newPublishedPhoto(newPhoto(2), "unedited", false),
        edited,
        newPublishedPhoto(newPhoto(4), nil, false),
        missing,
      })
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(newPhoto(1), nil) })

      lr.respond({ status = 404 })
      lr.respondJson(201, { id = "album", albumName = "Holiday" })
      lr.respondJson(200, {
        { id = "unedited", success = true },
        { id = "missing", success = false, error = "not_found" },
      })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/gone",
        "POST /albums",
        "PUT /albums/album/assets",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.same({ albumName = "Holiday" }, requestBody(2))
      assert.are.same({ ids = { "unedited", "missing" } }, requestBody(3))
      assert.are.equal("album", exportContext.exportSession.remoteCollectionId)

      -- The rejected photo is republished next time.
      assert.is_true(missing.edited)
      assert.are.same({ "Update Published Photos" }, lr.catalog.writeActions)
    end)

    it("marks every photo edited when restoring a recreated album fails", function()
      local published = newPublishedPhoto(newPhoto(2), "unedited", false)
      local collection = newCollection(10, "Holiday", "gone", { published })
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(newPhoto(1), nil) })

      lr.respond({ status = 404 })
      lr.respondJson(201, { id = "album", albumName = "Holiday" })
      lr.respond({ status = 400, body = json.encode({ message = "Bad request" }) })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.is_true(published.edited)
      assert.are.equal("album", exportContext.exportSession.remoteCollectionId)
    end)

    it("creates a new album without photos", function()
      local collection = newCollection(10, "Holiday", nil, {
        newPublishedPhoto(newPhoto(2), nil, false),
      })
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(newPhoto(1), nil) })

      lr.respondJson(201, { id = "album", albumName = "Holiday" })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ albumName = "Holiday" }, requestBody(1))
    end)

    it("links the chosen album if linking it when the collection was created failed", function()
      local collection = newCollection(10, "Holiday", nil, {}, { publishToAlbum = true, albumId = "chosen" })
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(newPhoto(1), nil) })

      lr.respondJson(200, { id = "chosen", albumName = "Alps" })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "GET /albums/chosen", "MULTIPART /assets", "PUT /albums/chosen/assets" }, calls())
      assert.are.equal("chosen", exportContext.exportSession.remoteCollectionId)
      assert.are.equal("https://gallery.example.com/albums/chosen", exportContext.exportSession.remoteCollectionUrl)
    end)

    it("creates the chosen new album if creating it when the collection was created failed", function()
      local collection =
        newCollection(10, "Holiday", nil, {}, { publishToAlbum = true, albumId = "new", newAlbumName = "Trip" })
      local exportContext = newExportContext(newService({ collection }), collection, { newRendition(newPhoto(1), nil) })

      lr.respondJson(201, { id = "album", albumName = "Trip" })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "POST /albums", "MULTIPART /assets", "PUT /albums/album/assets" }, calls())
      assert.are.same({ albumName = "Trip" }, requestBody(1))
      assert.are.equal("album", exportContext.exportSession.remoteCollectionId)
    end)

    it("recreates a missing album with its saved name for every collection linked to it", function()
      local collection = newCollection(
        10,
        "Holiday",
        "gone",
        { newPublishedPhoto(newPhoto(2), "mine", false) },
        { publishToAlbum = true, albumId = "gone", albumName = "Alps" }
      )
      local edited = newPublishedPhoto(newPhoto(4), "edited", true)
      local sibling = newCollection(11, "Trip", "gone", { newPublishedPhoto(newPhoto(3), "theirs", false), edited })
      local unrelated = newCollection(12, "Other", "otherAlbum", { newPublishedPhoto(newPhoto(5), "other", false) })
      local service = newService({ collection, sibling, unrelated })
      local exportContext = newExportContext(service, collection, { newRendition(newPhoto(1), nil) })

      lr.respond({ status = 404 })
      lr.respondJson(201, { id = "album", albumName = "Alps" })
      lr.respondJson(200, { { id = "mine", success = true }, { id = "theirs", success = true } })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/gone",
        "POST /albums",
        "PUT /albums/album/assets",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.same({ albumName = "Alps" }, requestBody(2))
      assert.are.same({ ids = { "mine", "theirs" } }, requestBody(3))
      assert.are.equal("album", exportContext.exportSession.remoteCollectionId)
      assert.are.equal("album", sibling.remoteId)
      assert.are.equal("https://gallery.example.com/albums/album", sibling.remoteUrl)
      assert.are.equal("otherAlbum", unrelated.remoteId)
      assert.are.same({ "Link Recreated Album" }, lr.catalog.writeActions)
    end)

    it("reuses an unedited asset from another collection without uploading", function()
      local photo = newPhoto(1)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(photo, "asset", false) })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "asset", isTrashed = false })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "GET /assets/asset", "PUT /albums/album/assets" }, calls())
      assert.are.same({ ids = { "asset" } }, requestBody(3))
      assert.is_true(rendition.skipped)
      assert.are.equal("asset", rendition.recordedId)
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("restores a trashed asset before reusing it", function()
      local photo = newPhoto(1)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(photo, "asset", false) })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "asset", isTrashed = true })
      lr.respond({ status = 204 })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same(
        { "GET /albums/album", "GET /assets/asset", "POST /trash/restore/assets", "PUT /albums/album/assets" },
        calls()
      )
      assert.are.same({ ids = { "asset" } }, requestBody(3))
      assert.is_true(rendition.skipped)
      assert.are.equal("asset", rendition.recordedId)
    end)

    it("prefers the unedited copy's asset and deletes this collection's previous asset", function()
      local photo = newPhoto(1)
      local otherPublished = newPublishedPhoto(photo, "current", false)
      local other = newCollection(11, "Other", "otherAlbum", { otherPublished })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "previous")
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = false, error = "duplicate" } })
      lr.respondJson(200, { id = "previous", isTrashed = false })
      noSpaces()
      lr.respondJson(200, { { id = "album", albumName = "Holiday" } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "GET /assets/current",
        "PUT /albums/album/assets",
        "GET /assets/previous",
        "POST /assets/spaces",
        "GET /albums?assetId=previous",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "previous" }, force = true }, requestBody(7))
      assert.is_true(rendition.skipped)
      assert.are.equal("current", rendition.recordedId)
      assert.is_nil(rendition.failure)

      -- The other copy already had the right asset so is left alone.
      assert.is_false(otherPublished.edited)
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("marks other photos using a deleted old asset as edited", function()
      local photo = newPhoto(1)
      local virtualCopy = newPhoto(2)
      local own = newPublishedPhoto(photo, "previous", false)
      local sharing = newPublishedPhoto(virtualCopy, "previous", false)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(photo, "current", false) })
      local collection = newCollection(10, "Holiday", "album", { own, sharing })
      local rendition = newRendition(photo, "previous")
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = true } })
      lr.respondJson(200, { id = "previous", isTrashed = false })
      noSpaces()
      lr.respondJson(200, { { id = "album", albumName = "Holiday" } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({ ids = { "previous" }, force = true }, requestBody(7))
      -- The virtual copy must be republished but this photo isn't touched.
      assert.is_true(sharing.edited)
      assert.is_false(own.edited)
      assert.are.same({ "Update Published Photos" }, lr.catalog.writeActions)
    end)

    it("doesn't mark photos edited when deleting the old asset fails", function()
      local photo = newPhoto(1)
      local sharing = newPublishedPhoto(newPhoto(2), "previous", false)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(photo, "current", false) })
      local collection = newCollection(10, "Holiday", "album", { sharing })
      local rendition = newRendition(photo, "previous")
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = true } })
      lr.respondJson(200, { id = "previous", isTrashed = false })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 500 })

      publish(exportContext)

      assert.is_false(sharing.edited)
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("keeps this collection's asset when it is still the one in use", function()
      local photo = newPhoto(1)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(photo, "current", false) })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "current")
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = false, error = "duplicate" } })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "GET /assets/current", "PUT /albums/album/assets" }, calls())
      assert.are.equal("current", rendition.recordedId)
    end)

    it("republishes a photo deleted from the server that is in two collections", function()
      local photo = newPhoto(1)
      local otherPublished = newPublishedPhoto(photo, "deleted", false)
      local other = newCollection(11, "Other", "otherAlbum", { otherPublished })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "deleted")
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respond({ status = 400, body = json.encode({ message = "Not found or no asset.read access" }) })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "GET /assets/deleted",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
      }, calls())
      assert.is_nil(rendition.failure)
      assert.are.equal("asset", rendition.recordedId)
      assert.are.equal("asset", otherPublished.remoteId)
      assert.is_true(otherPublished.edited)
    end)

    it("uploads when the unedited copy's asset is missing from the server", function()
      local photo = newPhoto(1)
      local otherPublished = newPublishedPhoto(photo, "gone", false)
      local other = newCollection(11, "Other", "otherAlbum", { otherPublished })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respond({ status = 404 })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "GET /assets/gone", "MULTIPART /assets", "PUT /albums/album/assets" }, calls())
      assert.is_false(rendition.skipped)
      assert.are.equal("asset", rendition.recordedId)

      -- The other collection now shares the new asset but must be republished
      -- to add it to that album.
      assert.are.equal("asset", otherPublished.remoteId)
      assert.are.equal("https://gallery.example.com/photos/asset", otherPublished.remoteUrl)
      assert.is_true(otherPublished.edited)
    end)

    it("deletes stray assets referenced by other copies", function()
      local photo = newPhoto(1)
      local current = newPublishedPhoto(photo, "current", false)
      local stray = newPublishedPhoto(photo, "stray", true)
      local first = newCollection(11, "First", "firstAlbum", { current })
      local second = newCollection(12, "Second", "secondAlbum", { stray })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ first, second, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = true } })
      lr.respondJson(200, { id = "stray", isTrashed = false })
      noSpaces()
      -- Only in published albums so it can be deleted.
      lr.respondJson(200, { { id = "secondAlbum", albumName = "Second" } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "GET /assets/current",
        "PUT /albums/album/assets",
        "GET /assets/stray",
        "POST /assets/spaces",
        "GET /albums?assetId=stray",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "stray" }, force = true }, requestBody(7))
      assert.are.equal("current", rendition.recordedId)

      assert.are.equal("current", stray.remoteId)
      assert.is_true(stray.edited)
      assert.is_false(current.edited)
    end)

    it("deletes a stray asset already in the trash without restoring it", function()
      local photo = newPhoto(1)
      local stray = newPublishedPhoto(photo, "stray", true)
      local first = newCollection(11, "First", "firstAlbum", { newPublishedPhoto(photo, "current", false) })
      local second = newCollection(12, "Second", "secondAlbum", { stray })
      local collection = newCollection(10, "Holiday", "album")
      local exportContext =
        newExportContext(newService({ first, second, collection }), collection, { newRendition(photo, nil) })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = true } })
      lr.respondJson(200, { id = "stray", isTrashed = true })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "GET /assets/current",
        "PUT /albums/album/assets",
        "GET /assets/stray",
        "POST /assets/spaces",
        "GET /albums?assetId=stray",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "stray" }, force = true }, requestBody(7))
    end)

    describe("keeps stray assets used outside Lightroom", function()
      local stray, exportContext

      before_each(function()
        local photo = newPhoto(1)
        stray = newPublishedPhoto(photo, "stray", true)
        local first = newCollection(11, "First", "firstAlbum", { newPublishedPhoto(photo, "current", false) })
        local second = newCollection(12, "Second", "secondAlbum", { stray })
        local collection = newCollection(10, "Holiday", "album")
        exportContext =
          newExportContext(newService({ first, second, collection }), collection, { newRendition(photo, nil) })

        albumExists()
        lr.respondJson(200, { id = "current", isTrashed = false })
        lr.respondJson(200, { { id = "current", success = true } })
        lr.respondJson(200, { id = "stray", isTrashed = false })
      end)

      it("in a shared space", function()
        lr.respondJson(200, { assets = { { assetId = "stray", spaceIds = { "family" } } } })

        publish(exportContext)

        assert.are.equal("POST /assets/spaces", calls()[5])
        assert.are.equal(5, #lr.http.requests)
        -- The copy is still pointed at the asset being used.
        assert.are.equal("current", stray.remoteId)
      end)

      it("in an album not published from Lightroom", function()
        noSpaces()
        lr.respondJson(200, { { id = "secondAlbum", albumName = "Second" }, { id = "handmade", albumName = "Favourites" } })

        publish(exportContext)

        assert.are.equal("GET /albums?assetId=stray", calls()[6])
        assert.are.equal(6, #lr.http.requests)
        assert.is_truthy(lr.logged("not published from Lightroom"))
      end)

      it("in a published album it was added to in the gallery", function()
        noSpaces()
        -- The first collection's photo uses a different asset.
        lr.respondJson(200, { { id = "secondAlbum", albumName = "Second" }, { id = "firstAlbum", albumName = "First" } })

        publish(exportContext)

        assert.are.equal("GET /albums?assetId=stray", calls()[6])
        assert.are.equal(6, #lr.http.requests)
        assert.is_truthy(lr.logged("which is in album First but not in its collections First"))
      end)
    end)

    it("deletes a stray asset that is only in the albums of collections using it", function()
      local photo = newPhoto(1)
      local first = newCollection(11, "First", "firstAlbum", { newPublishedPhoto(photo, "current", false) })
      local second = newCollection(12, "Second", "secondAlbum", { newPublishedPhoto(photo, "stray", true) })
      local collection = newCollection(10, "Holiday", "album")
      local exportContext =
        newExportContext(newService({ first, second, collection }), collection, { newRendition(photo, nil) })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = true } })
      lr.respondJson(200, { id = "stray", isTrashed = false })
      noSpaces()
      lr.respondJson(200, { { id = "secondAlbum", albumName = "Second" } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.equal("DELETE /assets", calls()[7])
      assert.are.same({ ids = { "stray" }, force = true }, requestBody(7))
    end)

    describe("a stray asset used by a collection without an album", function()
      local stray, exportContext

      before_each(function()
        local photo = newPhoto(1)
        stray = newPublishedPhoto(photo, "stray", false)
        local first = newCollection(11, "First", "firstAlbum", { newPublishedPhoto(photo, "current", false) })
        local second = newCollection(12, "Second", nil, { stray }, {})
        local collection = newCollection(10, "Holiday", "album")
        exportContext =
          newExportContext(newService({ first, second, collection }), collection, { newRendition(photo, nil) })

        albumExists()
        lr.respondJson(200, { id = "current", isTrashed = false })
        lr.respondJson(200, { { id = "current", success = true } })
        lr.respondJson(200, { id = "stray", isTrashed = false })
        noSpaces()
      end)

      it("is deleted when it is in no album", function()
        lr.respondJson(200, {})
        lr.respond({ status = 204 })

        publish(exportContext)

        assert.are.equal("DELETE /assets", calls()[7])
        assert.are.same({ ids = { "stray" }, force = true }, requestBody(7))
        assert.are.equal("current", stray.remoteId)
        assert.is_false(stray.edited)
      end)

      it("is kept when it is in any album", function()
        lr.respondJson(200, { { id = "firstAlbum", albumName = "First" } })

        publish(exportContext)

        assert.are.equal("GET /albums?assetId=stray", calls()[6])
        assert.are.equal(6, #lr.http.requests)
        assert.is_truthy(lr.logged("which is in album First but not in its collections First"))
      end)
    end)

    it("marks copies with a stray missing asset as edited", function()
      local photo = newPhoto(1)
      local current = newPublishedPhoto(photo, "current", false)
      local stray = newPublishedPhoto(photo, "stray", false)
      local first = newCollection(11, "First", "firstAlbum", { current })
      local second = newCollection(12, "Second", "secondAlbum", { stray })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ first, second, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, { { id = "current", success = true } })
      lr.respond({ status = 404 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "GET /assets/current",
        "PUT /albums/album/assets",
        "GET /assets/stray",
      }, calls())
      assert.are.equal("current", stray.remoteId)
      assert.is_true(stray.edited)
    end)

    it("ignores unpublished copies in other collections", function()
      local photo = newPhoto(1)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(photo, nil, false) })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "MULTIPART /assets", "PUT /albums/album/assets" }, calls())
      assert.is_false(rendition.skipped)
    end)

    it("replaces edited assets and updates the other collections", function()
      local photo = newPhoto(1)
      local otherPublished = newPublishedPhoto(photo, "old", true)
      local other = newCollection(11, "Other", "otherAlbum", { otherPublished })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "old")
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "new", success = false, error = "duplicate" } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/old",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "PUT /albums/album/assets",
        "DELETE /assets",
      }, calls())
      assert.are.same({ sourceId = "old", targetId = "new", sidecar = false }, requestBody(4))
      assert.are.same({ assetIds = { "old", "new" } }, requestBody(5))
      assert.are.same({ ids = { "old" }, force = true }, requestBody(7))

      assert.are.equal("new", rendition.recordedId)
      assert.is_nil(rendition.failure)

      assert.are.equal("new", otherPublished.remoteId)
      assert.are.equal("https://gallery.example.com/photos/new", otherPublished.remoteUrl)
      assert.is_true(otherPublished.edited)
      assert.are.same({ "Update Published Photos" }, lr.catalog.writeActions)
    end)

    it("marks copies in collections without an album published once they use the new asset", function()
      local photo = newPhoto(1)
      local withAlbum = newPublishedPhoto(photo, "old", true)
      local withoutAlbum = newPublishedPhoto(photo, "old", true)
      local albumCollection = newCollection(11, "Album", "otherAlbum", { withAlbum })
      local plainCollection = newCollection(12, "Plain", nil, { withoutAlbum }, {})
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "old")
      local exportContext =
        newExportContext(newService({ albumCollection, plainCollection, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "new", success = true } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.equal("new", rendition.recordedId)
      assert.are.equal("new", withAlbum.remoteId)
      assert.is_true(withAlbum.edited)
      assert.are.equal("new", withoutAlbum.remoteId)
      assert.are.equal("https://gallery.example.com/photos/new", withoutAlbum.remoteUrl)
      assert.is_false(withoutAlbum.edited)
      assert.is_truthy(lr.logged("and marking it published since its collection has no album"))
    end)

    describe("shared spaces when replacing", function()
      local rendition, exportContext

      before_each(function()
        local collection = newCollection(10, "Holiday", "album")
        rendition = newRendition(newPhoto(1), "old")
        exportContext = newExportContext(newService({ collection }), collection, { rendition })

        albumExists()
        lr.respondJson(201, { id = "new", status = "created" })
        lr.respondJson(200, { id = "old", isTrashed = false })
        lr.respond({ status = 204 })
      end)

      it("adds the replacement to spaces it isn't already shown in", function()
        -- The old asset is in two spaces. The replacement is already shown in
        -- one through a linked album that the copy carried over.
        lr.respondJson(200, {
          assets = {
            { assetId = "old", spaceIds = { "direct", "linked" } },
            { assetId = "new", spaceIds = { "linked" } },
          },
        })
        lr.respond({ status = 204 })
        lr.respondJson(200, { { id = "new", success = true } })
        lr.respond({ status = 204 })

        publish(exportContext)

        assert.are.same({
          "GET /albums/album",
          "MULTIPART /assets",
          "GET /assets/old",
          "PUT /assets/copy",
          "POST /assets/spaces",
          "POST /shared-spaces/direct/assets",
          "PUT /albums/album/assets",
          "DELETE /assets",
        }, calls())
        assert.are.same({ assetIds = { "new" } }, requestBody(6))
        assert.are.equal("new", rendition.recordedId)
      end)

      it("carries on when the server doesn't support shared spaces", function()
        lr.respond({ status = 404 })
        lr.respondJson(200, { { id = "new", success = true } })
        lr.respond({ status = 204 })

        publish(exportContext)

        assert.is_nil(rendition.failure)
        assert.are.equal("new", rendition.recordedId)
      end)

      it("fails without losing anything when adding to a space fails", function()
        lr.respondJson(200, { assets = { { assetId = "old", spaceIds = { "direct" } } } })
        lr.respond({ status = 500 })
        lr.respond({ status = 204 })

        publish(exportContext)

        -- The replacement is deleted and the old asset is left alone.
        assert.are.equal("The gallery returned an error: 500", rendition.failure)
        assert.are.same({ ids = { "new" }, force = true }, requestBody(7))
        assert.are.equal(7, #lr.http.requests)
      end)
    end)

    it("replaces the first asset from the other collections that exists", function()
      local photo = newPhoto(1)
      local missing = newPublishedPhoto(photo, "gone", true)
      local existing = newPublishedPhoto(photo, "old", true)
      local first = newCollection(11, "First", "firstAlbum", { missing })
      local second = newCollection(12, "Second", "secondAlbum", { existing })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ first, second, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respond({ status = 404 })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "new", success = true } })
      lr.respond({ status = 204 })

      publish(exportContext)

      -- The missing asset was already checked so isn't checked again before
      -- deleting.
      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/gone",
        "GET /assets/old",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "PUT /albums/album/assets",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "old" }, force = true }, requestBody(8))
      assert.are.same({ sourceId = "old", targetId = "new", sidecar = false }, requestBody(5))
      assert.are.equal("new", rendition.recordedId)
      assert.are.equal("new", missing.remoteId)
      assert.are.equal("new", existing.remoteId)
    end)

    it("reports errors checking for an existing asset", function()
      local photo = newPhoto(1)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(photo, "asset", false) })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, nil)
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respond({ status = 500 })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "GET /assets/asset" }, calls())
      assert.is_true(rendition.skipped)
      assert.are.equal("The gallery returned an error: 500", rendition.failure)
      assert.is_nil(rendition.recordedId)
    end)

    it("reports upload failures", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respond({ status = 500, body = json.encode({ message = "Disk full" }) })

      publish(exportContext)

      assert.are.equal("The gallery returned an error: Disk full", rendition.failure)
      assert.is_nil(rendition.recordedId)
    end)

    it("reports failures adding to the album", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = false, error = "no_permission" } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.equal("Could not add the photo to the album: no_permission", rendition.failure)
      assert.is_nil(rendition.recordedId)

      -- The uploaded asset isn't left orphaned.
      assert.are.same({ "GET /albums/album", "MULTIPART /assets", "PUT /albums/album/assets", "DELETE /assets" }, calls())
      assert.are.same({ ids = { "asset" }, force = true }, requestBody(4))
    end)

    it("deletes the uploaded asset when an unexpected error occurs", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), nil)
      ---@diagnostic disable-next-line: duplicate-set-field
      function rendition:recordPublishedPhotoId()
        error("catalog exploded")
      end
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({ "GET /albums/album", "MULTIPART /assets", "PUT /albums/album/assets", "DELETE /assets" }, calls())
      assert.are.same({ ids = { "asset" }, force = true }, requestBody(4))
      assert.is_truthy(string.find(rendition.failure, "catalog exploded", 1, true))
    end)

    it("deletes the uploaded asset when replacing fails", function()
      local photo = newPhoto(1)
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 500 })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/old",
        "PUT /assets/copy",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "new" }, force = true }, requestBody(5))
      assert.are.equal("The gallery returned an error: 500", rendition.failure)
    end)

    it("never deletes a duplicate asset when publishing fails", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "phone", status = "duplicate" })
      lr.respondJson(200, { id = "phone", isTrashed = false })
      lr.respondJson(200, {})
      lr.respondJson(200, { { id = "phone", success = false, error = "no_permission" } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/phone",
        "PUT /assets/phone/metadata",
        "PUT /albums/album/assets",
      }, calls())
      assert.is_truthy(rendition.failure)
    end)

    it("never deletes a duplicate asset when copying to it fails", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "phone", status = "duplicate" })
      lr.respondJson(200, { id = "phone", isTrashed = false })
      lr.respondJson(200, {})
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 500 })

      publish(exportContext)

      -- Neither the duplicate nor the old asset is deleted.
      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/phone",
        "PUT /assets/phone/metadata",
        "GET /assets/old",
        "PUT /assets/copy",
      }, calls())
      assert.are.equal("The gallery returned an error: 500", rendition.failure)
      assert.is_nil(rendition.recordedId)
    end)

    it("fails a photo whose duplicate asset can't be given the plugin's metadata", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "phone", status = "duplicate" })
      lr.respondJson(200, { id = "phone", isTrashed = false })
      lr.respond({ status = 500 })

      publish(exportContext)

      -- Neither the duplicate nor the old asset is deleted.
      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/phone",
        "PUT /assets/phone/metadata",
      }, calls())
      assert.are.equal("The gallery returned an error: 500", rendition.failure)
      assert.is_nil(rendition.recordedId)
    end)

    it("deletes the uploaded asset when cancelled and still cancels", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), nil)
      ---@diagnostic disable-next-line: duplicate-set-field
      function rendition:recordPublishedPhotoId()
        lr.modules.LrErrors.throwCanceled()
      end
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })
      lr.respond({ status = 204 })

      local ok, err = lr.modules.LrFunctionContext.pcallWithContext("test", function(context)
        Provider.processRenderedPhotos(context, exportContext)
      end)

      assert.is_false(ok)
      assert.are.equal(lr.CANCELED, err)
      assert.are.same({ ids = { "asset" }, force = true }, requestBody(4))
    end)

    it("applies updates to other collections when publishing is interrupted", function()
      local first = newPhoto(1)
      local otherPublished = newPublishedPhoto(first, "old", true)
      local other = newCollection(11, "Other", "otherAlbum", { otherPublished })
      local collection = newCollection(10, "Holiday", "album")
      local cancelled = newRendition(newPhoto(2), nil)
      ---@diagnostic disable-next-line: duplicate-set-field
      function cancelled:recordPublishedPhotoId()
        lr.modules.LrErrors.throwCanceled()
      end
      local renditions = { newRendition(first, "old"), cancelled }
      local exportContext = newExportContext(newService({ other, collection }), collection, renditions)

      albumExists()
      -- The first photo replaces the asset the other collection uses.
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "new", success = true } })
      -- The second photo is cancelled.
      lr.respondJson(201, { id = "second", status = "created" })
      lr.respondJson(200, { { id = "second", success = true } })
      lr.respond({ status = 204 })
      -- The first photo's old asset is still deleted.
      lr.respond({ status = 204 })

      local ok, err = lr.modules.LrFunctionContext.pcallWithContext("test", function(context)
        Provider.processRenderedPhotos(context, exportContext)
      end)

      assert.is_false(ok)
      assert.are.equal(lr.CANCELED, err)

      -- The cancelled photo's upload was removed.
      assert.are.same({ ids = { "second" }, force = true }, requestBody(9))

      -- The old asset was deleted so the other collection must reference the
      -- new one.
      assert.are.same({ ids = { "old" }, force = true }, requestBody(10))
      assert.are.equal(10, #lr.http.requests)
      assert.are.equal("new", otherPublished.remoteId)
      assert.is_true(otherPublished.edited)
      assert.are.same({ "Update Published Photos" }, lr.catalog.writeActions)
    end)

    it("doesn't delete old assets until the photo references the new one", function()
      local photo = newPhoto(1)
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "old")
      local recordedBeforeDelete = false
      ---@diagnostic disable-next-line: duplicate-set-field
      function rendition:recordPublishedPhotoId(id)
        self.recordedId = id
      end
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "new", success = true } })
      lr.respond({ status = 204 })

      local post = lr.modules.LrHttp.post
      lr.modules.LrHttp.post = function(url, body, headers, method)
        if method == "DELETE" and url:match("/assets$") then
          recordedBeforeDelete = rendition.recordedId == "new"
        end
        return post(url, body, headers, method)
      end

      publish(exportContext)

      assert.are.same({ ids = { "old" }, force = true }, requestBody(7))
      assert.is_true(recordedBeforeDelete)
    end)

    it("reports photos that failed to render", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), nil)
      rendition.renderSuccess = false
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()

      publish(exportContext)

      assert.are.same({ "GET /albums/album" }, calls())
      assert.are.equal("render failed", rendition.failure)
      assert.is_nil(rendition.recordedId)
    end)

    it("keeps old assets when adding to the album fails", function()
      local photo = newPhoto(1)
      local otherPublished = newPublishedPhoto(photo, "old", true)
      local other = newCollection(11, "Other", "otherAlbum", { otherPublished })
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "old")
      local exportContext = newExportContext(newService({ other, collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "new", success = false, error = "no_permission" } })
      lr.respond({ status = 204 })

      publish(exportContext)

      -- Only the new upload is deleted.
      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/old",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "PUT /albums/album/assets",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "new" }, force = true }, requestBody(7))
      assert.are.equal("Could not add the photo to the album: no_permission", rendition.failure)
      assert.are.equal("old", otherPublished.remoteId)
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("replaces the old asset with a duplicate asset like a new upload", function()
      local photo = newPhoto(1)
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(photo, "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "phone", status = "duplicate" })
      lr.respondJson(200, { id = "phone", isTrashed = false })
      lr.respondJson(200, {})
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "phone", success = true } })
      lr.respond({ status = 204 })

      publish(exportContext)

      -- Everything was copied from the old asset so it is deleted unchecked.
      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/phone",
        "PUT /assets/phone/metadata",
        "GET /assets/old",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "PUT /albums/album/assets",
        "DELETE /assets",
      }, calls())
      -- The server doesn't store the metadata sent with a duplicate upload.
      assert.are.same({
        items = { { key = "LrNoodle", value = { publishService = "service-uuid", photoUuid = "uuid-1" } } },
      }, requestBody(4))
      assert.are.same({ sourceId = "old", targetId = "phone", sidecar = false }, requestBody(6))
      assert.are.same({ ids = { "old" }, force = true }, requestBody(9))
      assert.are.equal("phone", rendition.recordedId)
    end)

    it("uses a duplicate asset the photo already uses without replacing anything", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), "current")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", status = "duplicate" })
      lr.respondJson(200, { id = "current", isTrashed = false })
      lr.respondJson(200, {})
      lr.respondJson(200, { { id = "current", success = false, error = "duplicate" } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/current",
        "PUT /assets/current/metadata",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.equal("current", rendition.recordedId)
      assert.is_nil(rendition.failure)
    end)

    it("restores a duplicate asset from the trash", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), "current")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(200, { id = "current", status = "duplicate" })
      lr.respondJson(200, { id = "current", isTrashed = true })
      lr.respond({ status = 200 })
      lr.respondJson(200, {})
      lr.respondJson(200, { { id = "current", success = false, error = "duplicate" } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/current",
        "POST /trash/restore/assets",
        "PUT /assets/current/metadata",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.same({ ids = { "current" } }, requestBody(4))
      assert.are.equal("current", rendition.recordedId)
    end)

    it("always deletes a replaced asset even when it is used outside Lightroom", function()
      -- Its albums and spaces were all copied to the new asset.
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = false })
      lr.respond({ status = 204 })
      lr.respondJson(200, {
        assets = {
          { assetId = "old", spaceIds = { "family" } },
          { assetId = "new", spaceIds = { "family" } },
        },
      })
      lr.respondJson(200, { { id = "new", success = true } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/old",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "PUT /albums/album/assets",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "old" }, force = true }, requestBody(7))
    end)

    it("doesn't try to delete an asset to replace that is already gone", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respond({ status = 404 })
      lr.respondJson(200, { { id = "new", success = true } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/old",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.equal("new", rendition.recordedId)
      assert.is_nil(rendition.failure)
    end)

    it("replaces an asset in the trash without restoring it", function()
      local collection = newCollection(10, "Holiday", "album")
      local rendition = newRendition(newPhoto(1), "old")
      local exportContext = newExportContext(newService({ collection }), collection, { rendition })

      albumExists()
      lr.respondJson(201, { id = "new", status = "created" })
      lr.respondJson(200, { id = "old", isTrashed = true })
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, { { id = "new", success = true } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/old",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "PUT /albums/album/assets",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "old" }, force = true }, requestBody(7))
      assert.are.equal("new", rendition.recordedId)
    end)

    it("deletes the old assets of several photos in one request", function()
      local first = newPhoto(1)
      local second = newPhoto(2)
      local collection = newCollection(10, "Holiday", "album")
      local renditions = { newRendition(first, "old1"), newRendition(second, "old2") }
      local exportContext = newExportContext(newService({ collection }), collection, renditions)

      albumExists()
      lr.respondJson(201, { id = "new1", status = "created" })
      lr.respondJson(200, { id = "old1", isTrashed = false })
      lr.respond({ status = 204 })
      -- The server doesn't support shared spaces, which is only asked once.
      lr.respond({ status = 404 })
      lr.respondJson(200, { { id = "new1", success = true } })
      lr.respondJson(201, { id = "new2", status = "created" })
      lr.respondJson(200, { id = "old2", isTrashed = false })
      lr.respond({ status = 204 })
      lr.respondJson(200, { { id = "new2", success = true } })
      lr.respond({ status = 204 })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/old1",
        "PUT /assets/copy",
        "POST /assets/spaces",
        "PUT /albums/album/assets",
        "MULTIPART /assets",
        "GET /assets/old2",
        "PUT /assets/copy",
        "PUT /albums/album/assets",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "old1", "old2" }, force = true }, requestBody(11))
      assert.are.equal("new1", renditions[1].recordedId)
      assert.are.equal("new2", renditions[2].recordedId)
    end)

    it("logs the decision made for each photo", function()
      local first = newPhoto(1)
      local second = newPhoto(2)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(second, "existing", false) })
      local collection = newCollection(10, "Holiday", "album")
      local renditions = { newRendition(first, nil), newRendition(second, nil) }
      local exportContext = newExportContext(newService({ other, collection }), collection, renditions)

      albumExists()
      lr.respondJson(200, { id = "existing", isTrashed = false })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })
      lr.respondJson(200, { { id = "existing", success = true } })

      publish(exportContext)

      local messages = {}
      for _, entry in ipairs(lr.logsAt("debug")) do
        local parts = {}
        for i = 2, entry.args.n do
          table.insert(parts, tostring(entry.args[i]))
        end
        table.insert(messages, table.concat(parts, " "))
      end

      local function logged(message)
        for _, m in ipairs(messages) do
          if m == message then
            return true
          end
        end
        return false
      end

      assert.is_true(logged("Photo 1 has no existing asset, will upload a new asset"))
      assert.is_true(logged("Photo 1 uploaded as asset asset created"))
      assert.is_true(logged("Photo 1 published as asset asset in album album"))
      assert.is_true(logged("Photo 2 reusing unedited asset existing without uploading"))
      assert.is_true(logged("Photo 2 published as asset existing in album album"))
    end)

    it("handles several photos", function()
      local first = newPhoto(1)
      local second = newPhoto(2)
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(second, "existing", false) })
      local collection = newCollection(10, "Holiday", "album")
      local renditions = { newRendition(first, nil), newRendition(second, nil) }
      local exportContext = newExportContext(newService({ other, collection }), collection, renditions)

      albumExists()
      lr.respondJson(200, { id = "existing", isTrashed = false })
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = true } })
      lr.respondJson(200, { { id = "existing", success = true } })

      publish(exportContext)

      assert.are.same({
        "GET /albums/album",
        "GET /assets/existing",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.equal("asset", renditions[1].recordedId)
      assert.are.equal("existing", renditions[2].recordedId)
      assert.are.equal(0, #lr.logsAt("warn"))
    end)
  end)

  describe("exporting", function()
    -- A plain export has no publish service or collection.
    local function exportContextFor(renditions, values)
      local properties = { url = settings.url, apiKey = settings.apiKey }
      for k, v in pairs(values or {}) do
        properties[k] = v
      end
      return catalog.newExportContext(nil, nil, renditions, properties)
    end

    local toAlbum = { exportToAlbum = true, exportAlbumId = "album" }

    local function export(exportContext)
      return lr.modules.LrFunctionContext.pcallWithContext("test", function(context)
        Provider.processRenderedPhotos(context, exportContext)
      end)
    end

    it("is offered alongside publishing", function()
      assert.is_true(Provider.supportsIncrementalPublish)
    end)

    it("uploads photos without the plugin's metadata and records nothing", function()
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = exportContextFor({ rendition })

      lr.respondJson(201, { id = "asset", status = "created" })

      assert.is_true(export(exportContext))

      assert.are.same({ "MULTIPART /assets" }, calls())
      assert.are.equal("/tmp/render/photo1.jpg", chunk(1, "assetData").filePath)
      assert.are.equal("2001-01-01T00:00:00Z", chunk(1, "fileCreatedAt").value)
      assert.are.equal("2001-01-02T01:00:00Z", chunk(1, "fileModifiedAt").value)
      assert.is_nil(chunk(1, "metadata"))
      assert.is_nil(chunk(1, "sidecarData"))
      assert.is_true(exportContext.started)
      assert.is_false(rendition.skipped)
      assert.is_nil(rendition.recordedId)
      assert.is_nil(rendition.recordedUrl)
      assert.is_nil(rendition.failure)
      assert.is_nil(exportContext.exportSession.remoteCollectionId)
      assert.is_nil(exportContext.exportSession.remoteCollectionUrl)
      assert.are.same({}, lr.catalog.writeActions)
      assert.are.equal("Exporting one photo to Noodle Gallery", lr.progressScopes[1].params.title)
      assert.is_truthy(lr.logged("Photo 1 exported as asset asset without an album"))
    end)

    it("adds photos to the chosen album", function()
      local first = newRendition(newPhoto(1), nil)
      local second = newRendition(newPhoto(2), nil)
      local exportContext = exportContextFor({ first, second }, toAlbum)

      albumExists()
      lr.respondJson(201, { id = "one", status = "created" })
      lr.respondJson(200, { { id = "one", success = true } })
      lr.respondJson(201, { id = "two", status = "created" })
      lr.respondJson(200, { { id = "two", success = false, error = "duplicate" } })

      assert.is_true(export(exportContext))

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.same({ ids = { "one" } }, requestBody(3))
      assert.are.same({ ids = { "two" } }, requestBody(5))
      assert.is_nil(first.failure)
      assert.is_nil(second.failure)
      assert.are.equal("Exporting 2 photos to Noodle Gallery", lr.progressScopes[1].params.title)
      assert.is_truthy(lr.logged("Photo 1 exported as asset one in album album"))
    end)

    it("uses a duplicate asset as it is, restoring it from the trash", function()
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = exportContextFor({ rendition }, toAlbum)

      albumExists()
      lr.respondJson(200, { id = "phone", status = "duplicate" })
      lr.respondJson(200, { id = "phone", isTrashed = true })
      lr.respond({ status = 200 })
      lr.respondJson(200, { { id = "phone", success = true } })

      assert.is_true(export(exportContext))

      -- Neither its metadata nor its upload source is changed.
      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "GET /assets/phone",
        "POST /trash/restore/assets",
        "PUT /albums/album/assets",
      }, calls())
      assert.is_nil(chunk(2, "metadata"))
      assert.are.same({ ids = { "phone" } }, requestBody(4))
      assert.are.same({ ids = { "phone" } }, requestBody(5))
      assert.is_nil(rendition.failure)
      assert.is_nil(rendition.recordedId)
      assert.is_truthy(lr.logged("matched existing asset phone so using it with its existing metadata"))
    end)

    it("deletes a created asset when adding it to the album fails", function()
      local failing = newRendition(newPhoto(1), nil)
      local next = newRendition(newPhoto(2), nil)
      local exportContext = exportContextFor({ failing, next }, toAlbum)

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respondJson(200, { { id = "asset", success = false, error = "no_permission" } })
      lr.respond({ status = 204 })
      lr.respondJson(201, { id = "other", status = "created" })
      lr.respondJson(200, { { id = "other", success = true } })

      assert.is_true(export(exportContext))

      assert.are.same({
        "GET /albums/album",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
        "DELETE /assets",
        "MULTIPART /assets",
        "PUT /albums/album/assets",
      }, calls())
      assert.are.same({ ids = { "asset" }, force = true }, requestBody(4))
      assert.are.equal("Could not add the photo to the album: no_permission", failing.failure)
      assert.is_nil(next.failure)
    end)

    it("never deletes a duplicate asset when adding it to the album fails", function()
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = exportContextFor({ rendition }, toAlbum)

      albumExists()
      lr.respondJson(200, { id = "phone", status = "duplicate" })
      lr.respondJson(200, { id = "phone", isTrashed = false })
      lr.respond({ status = 500 })

      assert.is_true(export(exportContext))

      assert.are.same({ "GET /albums/album", "MULTIPART /assets", "GET /assets/phone", "PUT /albums/album/assets" }, calls())
      assert.are.equal("The gallery returned an error: 500", rendition.failure)
    end)

    it("deletes a created asset when an unexpected error occurs", function()
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = exportContextFor({ rendition }, toAlbum)
      local post = lr.modules.LrHttp.post
      lr.modules.LrHttp.post = function(url, body, headers, method)
        if method == "PUT" then
          error("network exploded")
        end
        return post(url, body, headers, method)
      end

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respond({ status = 204 })

      assert.is_true(export(exportContext))

      assert.are.same({ "GET /albums/album", "MULTIPART /assets", "DELETE /assets" }, calls())
      assert.are.same({ ids = { "asset" }, force = true }, requestBody(3))
      assert.is_truthy(string.find(rendition.failure, "network exploded", 1, true))
    end)

    it("deletes a created asset when cancelled and still cancels", function()
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = exportContextFor({ rendition }, toAlbum)
      local post = lr.modules.LrHttp.post
      lr.modules.LrHttp.post = function(url, body, headers, method)
        if method == "PUT" then
          lr.modules.LrErrors.throwCanceled()
        end
        return post(url, body, headers, method)
      end

      albumExists()
      lr.respondJson(201, { id = "asset", status = "created" })
      lr.respond({ status = 204 })

      local ok, err = export(exportContext)

      assert.is_false(ok)
      assert.are.equal(lr.CANCELED, err)
      assert.are.same({ ids = { "asset" }, force = true }, requestBody(3))
    end)

    it("fails the whole export when the album no longer exists", function()
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = exportContextFor({ rendition }, toAlbum)

      lr.respond({ status = 400, body = json.encode({ message = "Not found or no album.read access" }) })

      local ok, message = export(exportContext)

      assert.is_false(ok)
      assert.matches("The album chosen for this export no longer exists in the gallery.", message, 1, true)
      assert.are.same({ "GET /albums/album" }, calls())
      assert.is_nil(exportContext.started)
    end)

    it("fails the whole export when the album can't be checked", function()
      local exportContext = exportContextFor({ newRendition(newPhoto(1), nil) }, toAlbum)

      lr.respond({ status = 500 })

      local ok, message = export(exportContext)

      assert.is_false(ok)
      assert.matches("The gallery returned an error: 500", message, 1, true)
      assert.are.same({ "GET /albums/album" }, calls())
    end)

    it("fails the whole export when no album is chosen", function()
      local exportContext =
        exportContextFor({ newRendition(newPhoto(1), nil) }, { exportToAlbum = true, exportAlbumId = "" })

      local ok, message = export(exportContext)

      assert.is_false(ok)
      assert.matches("Choose an album to add the photos to.", message, 1, true)
      assert.are.equal(0, #lr.http.requests)
    end)

    it("reports photos that failed to render and carries on", function()
      local broken = newRendition(newPhoto(1), nil)
      broken.renderSuccess = false
      local rendition = newRendition(newPhoto(2), nil)
      local exportContext = exportContextFor({ broken, rendition })

      lr.respondJson(201, { id = "asset", status = "created" })

      assert.is_true(export(exportContext))

      assert.are.same({ "MULTIPART /assets" }, calls())
      assert.are.equal("render failed", broken.failure)
      assert.is_nil(rendition.failure)
    end)

    it("reports upload failures", function()
      local rendition = newRendition(newPhoto(1), nil)
      local exportContext = exportContextFor({ rendition })

      lr.respond({ status = 500, body = json.encode({ message = "Disk full" }) })

      assert.is_true(export(exportContext))

      assert.are.equal("The gallery returned an error: Disk full", rendition.failure)
    end)

    describe("sidecars", function()
      local render

      -- A rendition rendered to a real file so the sidecar can be written next
      -- to it.
      local function newRendered(metadata)
        local rendition = newRendition(newPhoto(1, metadata), nil)
        render = os.tmpname()
        ---@diagnostic disable-next-line: duplicate-set-field
        function rendition:waitForRender()
          return true, render
        end
        return rendition
      end

      after_each(function()
        os.remove(render)
        os.remove(render .. ".xmp")
      end)

      it("uploads videos with a sidecar of their metadata", function()
        local rendition = newRendered({ isVideo = true, rating = 3, formatted = { caption = "Waves" } })
        local exportContext = exportContextFor({ rendition }, { LR_embeddedMetadataOption = "all" })

        lr.respondJson(201, { id = "asset", status = "created" })

        assert.is_true(export(exportContext))

        local sidecar = chunk(1, "sidecarData")
        assert.are.equal(render .. ".xmp", sidecar.filePath)
        assert.is_truthy(string.find(sidecar.content, "<xmp:Rating>3</xmp:Rating>", 1, true))
        assert.is_truthy(string.find(sidecar.content, "Waves", 1, true))
        assert.is_nil(chunk(1, "metadata"))
        assert.is_nil(io.open(render .. ".xmp", "r"))
      end)

      it("uploads photos with people with a sidecar of their tags", function()
        local rendition = newRendered({
          isVideo = false,
          keywords = { catalog.newKeyword("Alice", nil, true, "person"), catalog.newKeyword("bike") },
          formatted = { keywordTagsForExport = "Alice, bike" },
        })
        local exportContext =
          exportContextFor({ rendition }, { replacePeopleTags = true, peopleReplacementTag = "Has people" })

        lr.respondJson(201, { id = "asset", status = "created" })

        assert.is_true(export(exportContext))

        local sidecar = chunk(1, "sidecarData")
        assert.is_truthy(string.find(sidecar.content, "<rdf:li>Has people</rdf:li>", 1, true))
        assert.is_falsy(string.find(sidecar.content, "Alice", 1, true))
        assert.is_nil(io.open(render .. ".xmp", "r"))
      end)
    end)
  end)

  describe("deletePhotosFromPublishedCollection", function()
    local shared, orphan, collection, other

    before_each(function()
      shared = newPhoto(1)
      orphan = newPhoto(2)
      collection = newCollection(10, "Holiday", "album", {
        newPublishedPhoto(shared, "sharedAsset"),
        newPublishedPhoto(orphan, "orphanAsset"),
      })
      other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(shared, "sharedAsset") })
      newService({ collection, other })

      lr.catalog.getPublishedCollectionByLocalIdentifier = function(_, id)
        assert.are.equal(10, id)
        return collection
      end
    end)

    it("removes from the album and deletes orphaned assets", function()
      lr.respondJson(200, { { id = "sharedAsset", success = true }, { id = "orphanAsset", success = true } })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      local deleted = {}
      Provider.deletePhotosFromPublishedCollection(settings, { "sharedAsset", "orphanAsset" }, function(id)
        table.insert(deleted, id)
      end, 10)

      assert.are.same({
        "DELETE /albums/album/assets",
        "POST /assets/spaces",
        "GET /albums?assetId=orphanAsset",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "sharedAsset", "orphanAsset" } }, requestBody(1))
      assert.are.same({ assetIds = { "orphanAsset" } }, requestBody(2))
      assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(4))
      assert.are.same({ "sharedAsset", "orphanAsset" }, deleted)
    end)

    it("leaves assets in the album that another collection linked to it uses", function()
      local sibling = newCollection(12, "Trip", "album", { newPublishedPhoto(shared, "sharedAsset") })
      newService({ collection, other, sibling })

      lr.respondJson(200, { { id = "orphanAsset", success = true } })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      Provider.deletePhotosFromPublishedCollection(settings, { "sharedAsset", "orphanAsset" }, function() end, 10)

      assert.are.same({ ids = { "orphanAsset" } }, requestBody(1))
      assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(4))
    end)

    it("doesn't touch the album when another collection linked to it uses every asset", function()
      local sibling = newCollection(12, "Trip", "album", { newPublishedPhoto(shared, "sharedAsset") })
      newService({ collection, other, sibling })

      Provider.deletePhotosFromPublishedCollection(settings, { "sharedAsset" }, function() end, 10)

      assert.are.equal(0, #lr.http.requests)
    end)

    describe("keeps assets in use outside Lightroom", function()
      local function remove()
        local deleted = {}
        Provider.deletePhotosFromPublishedCollection(settings, { "orphanAsset" }, function(id)
          table.insert(deleted, id)
        end, 10)
        return deleted
      end

      before_each(function()
        lr.respondJson(200, { { id = "orphanAsset", success = true } })
      end)

      it("in a shared space", function()
        lr.respondJson(200, { assets = { { assetId = "orphanAsset", spaceIds = { "family" } } } })

        assert.are.same({ "orphanAsset" }, remove())
        assert.are.same({ "DELETE /albums/album/assets", "POST /assets/spaces" }, calls())
      end)

      it("in an album not published from Lightroom", function()
        noSpaces()
        lr.respondJson(200, { { id = "handmade", albumName = "Favourites" } })

        assert.are.same({ "orphanAsset" }, remove())
        assert.are.same(
          { "DELETE /albums/album/assets", "POST /assets/spaces", "GET /albums?assetId=orphanAsset" },
          calls()
        )
        assert.is_truthy(lr.logged("not published from Lightroom"))
      end)

      it("in a published album whose collection doesn't contain the photo", function()
        noSpaces()
        lr.respondJson(200, { { id = "otherAlbum", albumName = "Other" } })

        assert.are.same({ "orphanAsset" }, remove())
        assert.are.equal(3, #lr.http.requests)
        assert.is_truthy(lr.logged("but not in its collection"))
      end)

      it("when the checks fail", function()
        lr.respond({ status = 500 })

        assert.are.same({ "orphanAsset" }, remove())
        assert.are.equal(2, #lr.http.requests)
      end)

      it("unless the album is the collection's own", function()
        -- The album may still list the asset, e.g. if removing it failed.
        noSpaces()
        lr.respondJson(200, { { id = "album", albumName = "Holiday" } })
        lr.respond({ status = 204 })

        remove()

        assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(4))
      end)

      it("but carries on when the server doesn't support shared spaces", function()
        lr.respond({ status = 404 })
        lr.respondJson(200, {})
        lr.respond({ status = 204 })

        remove()

        assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(4))
      end)
    end)

    it("keeps assets used elsewhere", function()
      lr.respondJson(200, { { id = "sharedAsset", success = true } })

      local deleted = {}
      Provider.deletePhotosFromPublishedCollection(settings, { "sharedAsset" }, function(id)
        table.insert(deleted, id)
      end, 10)

      assert.are.same({ "DELETE /albums/album/assets" }, calls())
      assert.are.same({ "sharedAsset" }, deleted)
    end)

    it("keeps assets used by another photo in the same collection", function()
      local copy = newPhoto(3)
      table.insert(collection.publishedPhotos, newPublishedPhoto(copy, "orphanAsset"))

      lr.respondJson(200, { { id = "orphanAsset", success = true } })

      local deleted = {}
      Provider.deletePhotosFromPublishedCollection(settings, { "orphanAsset" }, function(id)
        table.insert(deleted, id)
      end, 10)

      assert.are.same({ "DELETE /albums/album/assets" }, calls())
      assert.are.same({ "orphanAsset" }, deleted)
    end)

    it("deletes an asset when every photo in the collection using it is removed", function()
      local copy = newPhoto(3)
      table.insert(collection.publishedPhotos, newPublishedPhoto(copy, "orphanAsset"))

      lr.respondJson(200, { { id = "orphanAsset", success = true } })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      Provider.deletePhotosFromPublishedCollection(settings, { "orphanAsset", "orphanAsset" }, function() end, 10)

      assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(4))
    end)

    it("ignores a missing album", function()
      lr.respond({ status = 404 })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      local deleted = {}
      Provider.deletePhotosFromPublishedCollection(settings, { "orphanAsset" }, function(id)
        table.insert(deleted, id)
      end, 10)

      assert.are.equal("DELETE /assets", calls()[4])
      assert.are.same({ "orphanAsset" }, deleted)
    end)

    it("ignores assets already gone from the server", function()
      local third = newPhoto(3)
      table.insert(collection.publishedPhotos, newPublishedPhoto(third, "otherOrphan"))

      lr.respondJson(200, { { id = "orphanAsset", success = true }, { id = "otherOrphan", success = true } })
      noSpaces()
      lr.respondJson(200, {})
      lr.respondJson(200, {})
      lr.respondJson(400, { message = "Not found or no asset.delete access" })
      lr.respondJson(400, { message = "Not found or no asset.read access" })
      lr.respondJson(200, { id = "otherOrphan" })
      lr.respond({ status = 204 })

      local deleted = {}
      Provider.deletePhotosFromPublishedCollection(settings, { "orphanAsset", "otherOrphan" }, function(id)
        table.insert(deleted, id)
      end, 10)

      assert.are.same({
        "DELETE /albums/album/assets",
        "POST /assets/spaces",
        "GET /albums?assetId=orphanAsset",
        "GET /albums?assetId=otherOrphan",
        "DELETE /assets",
        "GET /assets/orphanAsset",
        "GET /assets/otherOrphan",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "otherOrphan" }, force = false }, requestBody(8))
      assert.are.same({ "orphanAsset", "otherOrphan" }, deleted)
    end)

    it("succeeds when every orphaned asset is already gone from the server", function()
      lr.respondJson(200, { { id = "orphanAsset", success = true } })
      noSpaces()
      lr.respondJson(200, {})
      lr.respondJson(400, { message = "Not found or no asset.delete access" })
      lr.respond({ status = 404 })

      local deleted = {}
      Provider.deletePhotosFromPublishedCollection(settings, { "orphanAsset" }, function(id)
        table.insert(deleted, id)
      end, 10)

      assert.are.equal(5, #lr.http.requests)
      assert.are.same({ "orphanAsset" }, deleted)
    end)

    it("throws on failure", function()
      lr.respond({ status = 500 })

      local deleted = {}
      assert.has_error(function()
        Provider.deletePhotosFromPublishedCollection(settings, { "orphanAsset" }, function(id)
          table.insert(deleted, id)
        end, 10)
      end, "The gallery returned an error: 500")
      assert.are.same({}, deleted)
    end)
  end)

  describe("removing photos from a collection without an album", function()
    local collection

    before_each(function()
      local shared = newPhoto(1)
      local orphan = newPhoto(2)
      collection = newCollection(12, "Plain", nil, {
        newPublishedPhoto(shared, "sharedAsset"),
        newPublishedPhoto(orphan, "orphanAsset"),
      }, {})
      local other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(shared, "sharedAsset") })
      newService({ collection, other })

      lr.catalog.getPublishedCollectionByLocalIdentifier = function()
        return collection
      end
    end)

    local function remove()
      local deleted = {}
      Provider.deletePhotosFromPublishedCollection(settings, { "sharedAsset", "orphanAsset" }, function(id)
        table.insert(deleted, id)
      end, 12)
      return deleted
    end

    it("trashes assets no other collection uses", function()
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      assert.are.same({ "sharedAsset", "orphanAsset" }, remove())
      assert.are.same({ "POST /assets/spaces", "GET /albums?assetId=orphanAsset", "DELETE /assets" }, calls())
      assert.are.same({ assetIds = { "orphanAsset" } }, requestBody(1))
      assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(3))
    end)

    it("keeps assets in any album", function()
      noSpaces()
      lr.respondJson(200, { { id = "otherAlbum", albumName = "Other" } })

      assert.are.same({ "sharedAsset", "orphanAsset" }, remove())
      assert.are.same({ "POST /assets/spaces", "GET /albums?assetId=orphanAsset" }, calls())
      assert.is_truthy(lr.logged("which is in album Other but not in its collections Other"))
    end)

    it("trashes unused assets when the collection is deleted", function()
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      Provider.deletePublishedCollection(settings, {
        publishService = collection:getService(),
        publishedCollection = collection,
        name = "Plain",
      })

      assert.are.same({ "POST /assets/spaces", "GET /albums?assetId=orphanAsset", "DELETE /assets" }, calls())
      assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(3))
    end)
  end)

  describe("deletePublishedCollection", function()
    local collection, other, service

    before_each(function()
      local shared = newPhoto(1)
      local orphan = newPhoto(2)
      collection = newCollection(10, "Holiday", "album", {
        newPublishedPhoto(shared, "sharedAsset"),
        newPublishedPhoto(orphan, "orphanAsset"),
      })
      other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(shared, "sharedAsset") })
      service = newService({ collection, other })
    end)

    local function info()
      return {
        publishService = service,
        publishedCollection = collection,
        remoteId = "album",
      }
    end

    it("removes its assets from the album, keeping the album, and then deletes orphaned assets", function()
      lr.respondJson(200, { { id = "sharedAsset", success = true }, { id = "orphanAsset", success = true } })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      Provider.deletePublishedCollection(settings, info())

      assert.are.same({
        "DELETE /albums/album/assets",
        "POST /assets/spaces",
        "GET /albums?assetId=orphanAsset",
        "DELETE /assets",
      }, calls())
      assert.are.same({ ids = { "sharedAsset", "orphanAsset" } }, requestBody(1))
      assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(4))
    end)

    it("keeps assets that are also in another album", function()
      lr.respondJson(200, { { id = "sharedAsset", success = true }, { id = "orphanAsset", success = true } })
      noSpaces()
      lr.respondJson(200, { { id = "handmade", albumName = "Favourites" } })

      Provider.deletePublishedCollection(settings, info())

      assert.are.same(
        { "DELETE /albums/album/assets", "POST /assets/spaces", "GET /albums?assetId=orphanAsset" },
        calls()
      )
    end)

    it("only removes the assets from the album when every asset is shared", function()
      lr.respondJson(200, { { id = "sharedAsset", success = true } })

      collection.publishedPhotos = { newPublishedPhoto(newPhoto(1), "sharedAsset") }
      Provider.deletePublishedCollection(settings, info())

      assert.are.same({ "DELETE /albums/album/assets" }, calls())
    end)

    it("leaves the assets another collection linked to the album uses", function()
      local sibling = newCollection(12, "Trip", "album", { newPublishedPhoto(newPhoto(1), "sharedAsset") })
      service = newService({ collection, other, sibling })

      lr.respondJson(200, { { id = "orphanAsset", success = true } })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      Provider.deletePublishedCollection(settings, info())

      assert.are.same({ ids = { "orphanAsset" } }, requestBody(1))
      assert.are.same({ ids = { "orphanAsset" }, force = false }, requestBody(4))
      assert.is_truthy(lr.logged("Keeping asset sharedAsset in album album since it is used by collection Trip"))
    end)

    it("does nothing for a collection that was never published", function()
      collection.publishedPhotos = { newPublishedPhoto(newPhoto(2), nil) }
      Provider.deletePublishedCollection(settings, {
        publishService = service,
        publishedCollection = collection,
      })

      assert.are.equal(0, #lr.http.requests)
    end)

    it("ignores an album already deleted from the server", function()
      lr.respond({ status = 404 })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      Provider.deletePublishedCollection(settings, info())

      assert.are.equal(4, #lr.http.requests)
    end)

    it("throws on failure so Lightroom reverts", function()
      lr.respond({ status = 204 })
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 401 })

      assert.has_error(function()
        Provider.deletePublishedCollection(settings, info())
      end, "The API key was rejected by the gallery.")
      assert.are.equal(4, #lr.http.requests)
    end)
  end)

  describe("verifyService", function()
    local photo, otherPhoto, collection, other, service

    before_each(function()
      photo = newPhoto(1)
      otherPhoto = newPhoto(2)
      collection = newCollection(10, "Holiday", "album", { newPublishedPhoto(photo, "asset") })
      other = newCollection(11, "Other", "otherAlbum", { newPublishedPhoto(otherPhoto, "otherAsset") })
      service = newService({ collection, other }, settings)
    end)

    local function verify()
      local outcome
      ProgressScope.new("Verify", 1, function(scope)
        outcome = { pcall(Provider.verifyService, service, scope) }
      end)
      if not outcome[1] then
        error(outcome[2], 0)
      end
      return outcome[2]
    end

    -- Responds to a search finding the given assets.
    local function found(...)
      local items = {}
      for _, id in ipairs({ ... }) do
        table.insert(items, { id = id })
      end
      lr.respondJson(200, { assets = { items = items } })
    end

    -- Responds to a metadata lookup for an asset uploaded by the given service.
    local function uploadedBy(serviceId)
      lr.respondJson(200, { { key = "LrNoodle", value = { publishService = serviceId, photoUuid = "uuid-9" } } })
    end

    local function albumsMatch()
      albumExists()
      found("asset")
      albumExists()
      found("otherAsset")
    end

    it("changes nothing when the gallery matches", function()
      found("asset", "otherAsset")
      albumsMatch()

      assert.are.same({ trashed = 0, republish = 0 }, verify())
      assert.are.same({
        "POST /search/metadata",
        "GET /albums/album",
        "POST /search/metadata",
        "GET /albums/otherAlbum",
        "POST /search/metadata",
      }, calls())
      assert.are.same({ albumIds = { any = { "album" } } }, requestBody(3).filter)
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("leaves the assets of a collection without an album alone", function()
      local plain = newCollection(12, "Plain", nil, { newPublishedPhoto(newPhoto(3), "plainAsset") }, {})
      service = newService({ collection, other, plain }, settings)

      found("asset", "otherAsset", "plainAsset")
      albumsMatch()

      assert.are.same({ trashed = 0, republish = 0 }, verify())
      assert.are.same({
        "POST /search/metadata",
        "GET /albums/album",
        "POST /search/metadata",
        "GET /albums/otherAlbum",
        "POST /search/metadata",
      }, calls())
      assert.is_truthy(lr.logged("Collection Plain publishes without an album"))
    end)

    it("trashes unused assets the service uploaded", function()
      found("asset", "otherAsset", "orphan", "otherService", "manual")
      uploadedBy("service-uuid")
      uploadedBy("another-service")
      lr.respondJson(200, {})
      albumExists()
      found("asset", "orphan", "manual")
      lr.respondJson(200, { { id = "orphan", success = true } })
      albumExists()
      found("otherAsset")
      noSpaces()
      lr.respondJson(200, {})
      lr.respond({ status = 204 })

      assert.are.same({ trashed = 1, republish = 0 }, verify())
      assert.are.same({
        "POST /search/metadata",
        "GET /assets/orphan/metadata",
        "GET /assets/otherService/metadata",
        "GET /assets/manual/metadata",
        "GET /albums/album",
        "POST /search/metadata",
        "DELETE /albums/album/assets",
        "GET /albums/otherAlbum",
        "POST /search/metadata",
        "POST /assets/spaces",
        "GET /albums?assetId=orphan",
        "DELETE /assets",
      }, calls())
      -- Assets added to the album in the gallery stay.
      assert.are.same({ ids = { "orphan" } }, requestBody(7))
      assert.are.same({ ids = { "orphan" }, force = false }, requestBody(12))
      assert.is_truthy(lr.logged("was uploaded by this service for photo uuid-9 but is not used"))
    end)

    describe("keeps unused assets used outside Lightroom", function()
      before_each(function()
        found("asset", "otherAsset", "orphan")
        uploadedBy("service-uuid")
        albumsMatch()
      end)

      it("in a shared space", function()
        lr.respondJson(200, { assets = { { assetId = "orphan", spaceIds = { "family" } } } })

        assert.are.same({ trashed = 0, republish = 0 }, verify())
        assert.are.equal("POST /assets/spaces", calls()[#calls()])
      end)

      it("in an album not published from Lightroom", function()
        noSpaces()
        lr.respondJson(200, { { id = "handmade", albumName = "Favourites" } })

        assert.are.same({ trashed = 0, republish = 0 }, verify())
        assert.are.equal("GET /albums?assetId=orphan", calls()[#calls()])
      end)
    end)

    it("adds missing assets to albums and removes those not in the collection", function()
      found("asset", "otherAsset")
      albumExists()
      found("otherAsset")
      lr.respondJson(200, { { id = "asset", success = true } })
      lr.respondJson(200, { { id = "otherAsset", success = true } })
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 0 }, verify())
      assert.are.same({
        "POST /search/metadata",
        "GET /albums/album",
        "POST /search/metadata",
        "PUT /albums/album/assets",
        "DELETE /albums/album/assets",
        "GET /albums/otherAlbum",
        "POST /search/metadata",
      }, calls())
      assert.are.same({ ids = { "asset" } }, requestBody(4))
      assert.are.same({ ids = { "otherAsset" } }, requestBody(5))
    end)

    it("checks an album shared by several collections once, against all of them", function()
      local sibling = newCollection(12, "Trip", "album", {
        newPublishedPhoto(newPhoto(3), "siblingAsset"),
        newPublishedPhoto(newPhoto(4), "missingAsset"),
      })
      service = newService({ collection, sibling, other }, settings)

      found("asset", "otherAsset", "siblingAsset", "missingAsset", "manual")
      lr.respondJson(200, {})
      albumExists()
      found("asset", "siblingAsset", "manual")
      lr.respondJson(200, { { id = "missingAsset", success = true } })
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 0 }, verify())
      assert.are.same({
        "POST /search/metadata",
        "GET /assets/manual/metadata",
        "GET /albums/album",
        "POST /search/metadata",
        "PUT /albums/album/assets",
        "GET /albums/otherAlbum",
        "POST /search/metadata",
      }, calls())
      assert.are.same({ ids = { "missingAsset" } }, requestBody(5))
    end)

    it("republishes the photos of every collection linked to an album that no longer exists", function()
      local sibling = newCollection(12, "Trip", "album", { newPublishedPhoto(newPhoto(3), "siblingAsset") })
      service = newService({ collection, sibling, other }, settings)

      found("asset", "otherAsset", "siblingAsset")
      lr.respond({ status = 404 })
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 2 }, verify())
      assert.is_true(collection.publishedPhotos[1].edited)
      assert.is_true(sibling.publishedPhotos[1].edited)
      assert.is_false(other.publishedPhotos[1].edited)
    end)

    it("republishes a photo whose asset an album rejects", function()
      found("asset", "otherAsset")
      albumExists()
      found()
      lr.respondJson(200, { { id = "asset", success = false, error = "no_permission" } })
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 1 }, verify())
      assert.is_true(collection.publishedPhotos[1].edited)
    end)

    it("republishes photos whose asset no longer exists", function()
      found("otherAsset")
      lr.respond({ status = 404 })
      albumExists()
      found()
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 1 }, verify())
      -- The missing asset isn't added to the album.
      assert.are.same({
        "POST /search/metadata",
        "GET /assets/asset",
        "GET /albums/album",
        "POST /search/metadata",
        "GET /albums/otherAlbum",
        "POST /search/metadata",
      }, calls())
      assert.is_true(collection.publishedPhotos[1].edited)
      assert.is_false(other.publishedPhotos[1].edited)
      assert.are.same({ "Update Published Photos" }, lr.catalog.writeActions)
    end)

    it("doesn't count photos that are already edited", function()
      collection.publishedPhotos[1].edited = true
      found("otherAsset")
      lr.respond({ status = 404 })
      albumExists()
      found()
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 0 }, verify())
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("leaves photos whose asset is in the trash", function()
      found("otherAsset")
      lr.respondJson(200, { id = "asset", isTrashed = true })
      albumExists()
      found()
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 0 }, verify())
      assert.is_false(collection.publishedPhotos[1].edited)
      assert.is_truthy(lr.logged("is in the trash but still used by a published photo"))
    end)

    it("republishes the photos of a collection whose album no longer exists", function()
      found("asset", "otherAsset")
      lr.respond({ status = 404 })
      albumExists()
      found("otherAsset")

      assert.are.same({ trashed = 0, republish = 1 }, verify())
      assert.are.same({
        "POST /search/metadata",
        "GET /albums/album",
        "GET /albums/otherAlbum",
        "POST /search/metadata",
      }, calls())
      assert.is_true(collection.publishedPhotos[1].edited)
      assert.is_false(other.publishedPhotos[1].edited)
    end)

    it("throws on failure after saving the photos to republish", function()
      found("otherAsset")
      lr.respond({ status = 404 })
      lr.respond({ status = 401 })

      assert.has_error(verify, "The API key was rejected by the gallery.")
      assert.is_true(collection.publishedPhotos[1].edited)
    end)

    it("requires the service to have an ID", function()
      service.settings = { url = settings.url, apiKey = settings.apiKey }

      assert.has_error(verify, "Open and save this publish service's settings before publishing.")
      assert.are.equal(0, #lr.http.requests)
    end)
  end)

  describe("updateMetadata", function()
    local photo, otherPhoto, published, copy, collection, other, service

    before_each(function()
      photo = newPhoto(1, {
        dateTimeOriginal = 0,
        dateTimeOriginalISO8601 = "2024-03-01T10:15:00",
        rating = 3,
        formatted = { caption = "A tower", keywordTagsForExport = "Paris, France" },
      })
      otherPhoto = newPhoto(2)
      published = newPublishedPhoto(photo, "asset")
      copy = newPublishedPhoto(photo, "asset")
      collection = newCollection(10, "Holiday", "album", { published, newPublishedPhoto(otherPhoto, "otherAsset") })
      other = newCollection(11, "Other", "otherAlbum", { copy })
      service = newService({ collection, other }, settings)
    end)

    local function update(photos)
      local outcome
      ProgressScope.new("Update", 1, function(scope)
        outcome = { pcall(Provider.updateMetadata, service, photos or { photo }, scope) }
      end)
      if not outcome[1] then
        error(outcome[2], 0)
      end
      return outcome[2]
    end

    -- Responds to the server's details saying which gallery it is.
    local function about(repository)
      lr.respondJson(200, { version = "v3.4.1", repository = repository or "open-noodle/gallery" })
    end

    -- Responds to fetching the asset, then to the server's details.
    local function asset(fields)
      local response = { id = "asset", isTrashed = false, tags = {} }
      for key, value in pairs(fields or {}) do
        response[key] = value
      end
      lr.respondJson(200, response)
      about()
    end

    -- Responds to updating the asset, which comes after changing its tags.
    local function updated()
      lr.respondJson(200, { id = "asset" })
    end

    it("sends the metadata once per asset and makes the tags match", function()
      published.edited = true
      asset({ tags = { { id = "t-old", value = "Added in the gallery" }, { id = "t-paris", value = "Paris" } } })
      lr.respondJson(200, { { id = "asset", success = true } })
      lr.respondJson(200, { { id = "t-france", value = "France" } })
      lr.respondJson(200, { count = 1 })
      updated()

      assert.are.same({ updated = 1, missing = 0, republish = 0 }, update())
      -- The update writes the sidecar, so it must see the new tags.
      assert.are.same({
        "GET /assets/asset",
        "GET /server/about",
        "DELETE /tags/t-old/assets",
        "PUT /tags",
        "PUT /tags/assets",
        "PUT /assets/asset",
      }, calls())
      assert.are.same({ ids = { "asset" } }, requestBody(3))
      assert.are.same({ tags = { "France" } }, requestBody(4))
      assert.are.same({ tagIds = { "t-france" }, assetIds = { "asset" } }, requestBody(5))
      assert.are.same(
        { description = "A tower", rating = 3, dateTimeOriginal = "2024-03-01T10:15:00" },
        requestBody(6)
      )
      -- More than the metadata may have changed.
      assert.is_true(published.edited)
      assert.is_false(copy.edited)
      assert.are.same({}, lr.catalog.writeActions)
    end)

    it("clears what Lightroom doesn't have", function()
      photo.metadata = { formatted = {} }
      asset()
      updated()

      assert.are.same({ updated = 1, missing = 0, republish = 0 }, update())
      assert.are.same({ "GET /assets/asset", "GET /server/about", "PUT /assets/asset" }, calls())
      assert.matches('"rating":null', lr.http.requests[3].body)
      assert.are.same({ description = "" }, requestBody(3))
    end)

    it("removes every tag but republishes since the gallery may restore them", function()
      photo.metadata = { formatted = {} }
      asset({ tags = { { id = "t-old", value = "Old" } } })
      lr.respondJson(200, { { id = "asset", success = true } })
      updated()

      assert.are.same({ updated = 1, missing = 0, republish = 1 }, update())
      assert.are.same(
        { "GET /assets/asset", "GET /server/about", "DELETE /tags/t-old/assets", "PUT /assets/asset" },
        calls()
      )
      assert.is_true(published.edited)
      assert.is_true(copy.edited)
    end)

    describe("with hierarchical keywords", function()
      before_each(function()
        service.settings = {
          url = settings.url,
          apiKey = settings.apiKey,
          serviceId = settings.serviceId,
          LR_metadata_keywordOptions = "lightroomHierarchical",
        }
        photo.metadata.keywords = { catalog.newKeyword("Paris", catalog.newKeyword("France")) }
      end)

      -- Responds to adding the tags and to the update, then returns the tags
      -- added.
      local function tagsAdded()
        lr.respondJson(200, { { id = "t1", value = "France/Paris" } })
        lr.respondJson(200, { count = 1 })
        updated()

        assert.are.same({ updated = 1, missing = 0, republish = 0 }, update())
        for i, request in ipairs(lr.http.requests) do
          if request.url == "https://gallery.example.com/api/tags" then
            return requestBody(i).tags
          end
        end
      end

      it("adds flat tags too for Noodle Gallery", function()
        lr.respondJson(200, { id = "asset", isTrashed = false, tags = {} })
        about("open-noodle/gallery")

        assert.are.same({ "France/Paris", "Paris", "France" }, tagsAdded())
      end)

      it("leaves out the flat tags for Immich", function()
        lr.respondJson(200, { id = "asset", isTrashed = false, tags = {} })
        about("immich-app/immich")

        assert.are.same({ "France/Paris" }, tagsAdded())
      end)

      it("checks for shared spaces when the repository isn't known", function()
        lr.respondJson(200, { id = "asset", isTrashed = false, tags = {} })
        about("someone/fork")
        lr.respond({ status = 404 })

        assert.are.same({ "France/Paris" }, tagsAdded())
        assert.are.equal("GET /shared-spaces", calls()[3])
      end)

      it("checks for shared spaces when the API key can't read the server's details", function()
        lr.respondJson(200, { id = "asset", isTrashed = false, tags = {} })
        lr.respond({ status = 403 })
        lr.respond({ status = 403 })

        assert.are.same({ "France/Paris", "Paris", "France" }, tagsAdded())
        assert.are.equal("GET /shared-spaces", calls()[3])
      end)
    end)

    it("skips photos with nothing published and assets that no longer exist", function()
      lr.respond({ status = 404 })

      assert.are.same({ updated = 0, missing = 1, republish = 0 }, update({ photo, newPhoto(3) }))
      assert.are.same({ "GET /assets/asset" }, calls())
    end)

    it("republishes a photo whose location the gallery can't remove", function()
      asset({ exifInfo = { latitude = 51.5, longitude = -0.12 }, tags = { { id = "t-paris", value = "Paris" } } })
      lr.respondJson(200, { { id = "t-france", value = "France" } })
      lr.respondJson(200, { count = 1 })
      updated()

      assert.are.same({ updated = 1, missing = 0, republish = 1 }, update())
      assert.is_true(published.edited)
      assert.is_true(copy.edited)
      assert.are.same({ "Update Published Photos" }, lr.catalog.writeActions)
    end)

    describe("for a photo with a location", function()
      before_each(function()
        photo.metadata.gps = { latitude = 48.8584, longitude = 2.2945 }
        photo.metadata.formatted.keywordTagsForExport = "Paris"
      end)

      local function located(localDateTime, latitude)
        asset({
          exifInfo = { latitude = latitude or 48.8584, longitude = 2.2945 },
          localDateTime = localDateTime,
          tags = { { id = "t-paris", value = "Paris" } },
        })
        updated()
      end

      it("sets the location but not the capture time", function()
        located("2024-03-01T10:15:00.000Z")

        assert.are.same({ updated = 1, missing = 0, republish = 0 }, update())
        assert.are.same(
          { description = "A tower", rating = 3, latitude = 48.8584, longitude = 2.2945 },
          requestBody(3)
        )
        assert.is_false(published.edited)
      end)

      it("republishes it if the capture time differs", function()
        located("2024-03-01T11:15:00.000Z")

        assert.are.same({ updated = 1, missing = 0, republish = 1 }, update())
        assert.is_nil(requestBody(3).dateTimeOriginal)
        assert.is_true(published.edited)
        assert.is_true(copy.edited)
      end)

      it("republishes it if the location changes", function()
        located("2024-03-01T10:15:00.000Z", 51.5)

        assert.are.same({ updated = 1, missing = 0, republish = 1 }, update())
        assert.are.equal(48.8584, requestBody(3).latitude)
        assert.is_true(published.edited)
      end)

      it("doesn't count it if it is already waiting to be republished", function()
        published.edited = true
        copy.edited = true
        located("2024-03-01T11:15:00.000Z")

        assert.are.same({ updated = 1, missing = 0, republish = 0 }, update())
        assert.are.same({}, lr.catalog.writeActions)
      end)

      it("counts it once if only some copies are waiting to be republished", function()
        published.edited = true
        located("2024-03-01T11:15:00.000Z")

        assert.are.same({ updated = 1, missing = 0, republish = 1 }, update())
        assert.is_true(copy.edited)
      end)

      it("compares the wall-clock time when Lightroom knows the offset", function()
        photo.metadata.dateTimeOriginalISO8601 = "2024-03-01T10:15:00.123+01:00"
        located("2024-03-01T10:15:00.000Z")

        assert.are.same({ updated = 1, missing = 0, republish = 0 }, update())
      end)
    end)

    it("throws on failure after saving the photos to republish", function()
      otherPhoto.metadata = { formatted = {} }
      lr.respondJson(200, {
        id = "asset",
        isTrashed = false,
        exifInfo = { latitude = 51.5, longitude = -0.12 },
        tags = { { id = "t-france", value = "France" }, { id = "t-paris", value = "Paris" } },
      })
      about()
      lr.respondJson(200, { id = "asset" })
      -- The gallery is only identified once.
      lr.respondJson(200, { id = "otherAsset", isTrashed = false, tags = {} })
      lr.respond({ status = 401 })

      assert.has_error(function()
        update({ photo, otherPhoto })
      end, "The API key was rejected by the gallery.")
      assert.is_true(published.edited)
    end)
  end)
end)
