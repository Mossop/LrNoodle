local lr = require("lr_stubs")
local catalog = require("lr_catalog")
local Utils = require("Utils")
local Sidecar = require("Sidecar")

local newKeyword = catalog.newKeyword

local function newPhoto(raw, formatted)
  local photo = { raw = raw or {}, formatted = formatted or {} }

  function photo:getRawMetadata(key)
    return self.raw[key]
  end
  function photo:getFormattedMetadata(key)
    return self.formatted[key]
  end

  return photo
end

local function photoWithPerson()
  local people = newKeyword("People")
  return newPhoto({
    keywords = {
      newKeyword("Alice Smith", people, true, "person", { "Ali" }),
      newKeyword("bike"),
    },
  }, {
    keywordTagsForExport = "Alice Smith, Ali, People, bike",
  })
end

local function fullPhoto()
  local places = newKeyword("Places")
  local france = newKeyword("France", places)
  local private = newKeyword("Private", nil, false)

  return newPhoto({
    -- 2001-01-02T01:00:00Z
    dateTimeOriginal = 90000,
    dateTimeOriginalISO8601 = "2001-01-02T03:00:00",
    rating = 4,
    gps = { latitude = 48.8584, longitude = -2.2945 },
    keywords = { newKeyword("Paris", france), newKeyword("Secret", private) },
    isoSpeedRating = 200,
    shutterSpeed = 1 / 60,
    aperture = 2.8,
    focalLength = 132,
  }, {
    title = "Eiffel & friends",
    caption = 'A "tall" <tower>',
    keywordTagsForExport = "Paris, France, Places",
    cameraMake = "Canon",
    cameraModel = "Canon EOS R5",
    lens = "RF24-105mm F4 L IS USM",
  })
end

local function contains(xmp, text)
  return string.find(xmp, text, 1, true) ~= nil
end

describe("Sidecar", function()
  before_each(function()
    lr.reset()
  end)

  it("includes all the metadata", function()
    local xmp = Sidecar.build(fullPhoto(), {
      LR_embeddedMetadataOption = "all",
      LR_metadata_keywordOptions = "lightroomHierarchical",
    })

    assert.is_truthy(xmp)
    assert.is_true(contains(xmp, "<exif:DateTimeOriginal>2001-01-02T03:00:00</exif:DateTimeOriginal>"))
    assert.is_true(contains(xmp, '<rdf:li xml:lang="x-default">Eiffel &amp; friends</rdf:li>'))
    assert.is_true(contains(xmp, '<rdf:li xml:lang="x-default">A &quot;tall&quot; &lt;tower&gt;</rdf:li>'))
    assert.is_true(contains(xmp, "<xmp:Rating>4</xmp:Rating>"))
    assert.is_true(contains(xmp, "<exif:GPSLatitude>48,51.504000N</exif:GPSLatitude>"))
    assert.is_true(contains(xmp, "<exif:GPSLongitude>2,17.670000W</exif:GPSLongitude>"))
    assert.is_true(contains(xmp, "<rdf:li>Paris</rdf:li>"))
    assert.is_true(contains(xmp, "<rdf:li>Places</rdf:li>"))
    assert.is_true(contains(xmp, "<rdf:li>Places|France|Paris</rdf:li>"))
    assert.is_false(contains(xmp, "Secret"))
    assert.is_true(contains(xmp, "<tiff:Make>Canon</tiff:Make>"))
    assert.is_true(contains(xmp, "<tiff:Model>Canon EOS R5</tiff:Model>"))
    assert.is_true(contains(xmp, "<exifEX:LensModel>RF24-105mm F4 L IS USM</exifEX:LensModel>"))
    assert.is_true(contains(xmp, "<exif:ISOSpeedRatings>\n    <rdf:Seq>\n     <rdf:li>200</rdf:li>"))
    assert.is_true(contains(xmp, "<exif:ExposureTime>1/60</exif:ExposureTime>"))
    assert.is_true(contains(xmp, "<exif:FNumber>2.8</exif:FNumber>"))
    assert.is_true(contains(xmp, "<exif:FocalLength>132</exif:FocalLength>"))
  end)

  it("writes long and uneven exposure times as seconds", function()
    assert.is_true(
      contains(Sidecar.build(newPhoto({ shutterSpeed = 2.5 }), {}), "<exif:ExposureTime>2.5</exif:ExposureTime>")
    )
    assert.is_true(
      contains(Sidecar.build(newPhoto({ shutterSpeed = 0.4 }), {}), "<exif:ExposureTime>0.4</exif:ExposureTime>")
    )
  end)

  it("leaves out camera info for the other all options", function()
    for _, option in ipairs({ "allExceptCameraInfo", "allExceptCameraAndCameraRawInfo" }) do
      local xmp = Sidecar.build(fullPhoto(), { LR_embeddedMetadataOption = option })

      assert.is_true(contains(xmp, "xmp:Rating"))
      assert.is_false(contains(xmp, "<tiff:"))
      assert.is_false(contains(xmp, "<exifEX:"))
      assert.is_false(contains(xmp, "ISOSpeedRatings"))
      assert.is_false(contains(xmp, "ExposureTime"))
      assert.is_false(contains(xmp, "FNumber"))
      assert.is_false(contains(xmp, "FocalLength"))
    end
  end)

  it("writes flat keywords only when chosen", function()
    local xmp = Sidecar.build(fullPhoto(), { LR_metadata_keywordOptions = "flat" })

    assert.is_true(contains(xmp, "<dc:subject>"))
    assert.is_false(contains(xmp, "lr:hierarchicalSubject"))
  end)

  it("leaves out the location when asked", function()
    local xmp = Sidecar.build(fullPhoto(), { LR_removeLocationMetadata = true })

    assert.is_false(contains(xmp, "GPS"))
    assert.is_true(contains(xmp, "xmp:Rating"))
  end)

  it("includes people by default", function()
    local xmp = Sidecar.build(photoWithPerson(), { LR_metadata_keywordOptions = "lightroomHierarchical" })

    assert.is_true(contains(xmp, "<rdf:li>Alice Smith</rdf:li>"))
    assert.is_true(contains(xmp, "<rdf:li>Ali</rdf:li>"))
    assert.is_true(contains(xmp, "<rdf:li>People|Alice Smith</rdf:li>"))
  end)

  it("leaves out people when asked", function()
    local xmp = Sidecar.build(photoWithPerson(), {
      LR_removeFaceMetadata = true,
      LR_metadata_keywordOptions = "lightroomHierarchical",
    })

    assert.is_false(contains(xmp, "Alice"))
    assert.is_false(contains(xmp, "<rdf:li>Ali</rdf:li>"))
    -- Like Lightroom the parents of person keywords are left out too.
    assert.is_false(contains(xmp, "People"))
    assert.is_true(contains(xmp, "<rdf:li>bike</rdf:li>"))
  end)

  it("keeps a person keyword's parent that another keyword needs", function()
    local places = newKeyword("Places")
    local photo = newPhoto({
      keywords = {
        newKeyword("Alice Smith", places, true, "person"),
        newKeyword("Paris", places),
      },
    }, {
      keywordTagsForExport = "Alice Smith, Paris, Places",
    })

    local xmp = Sidecar.build(photo, { LR_removeFaceMetadata = true })

    assert.is_false(contains(xmp, "Alice"))
    assert.is_true(contains(xmp, "<rdf:li>Places</rdf:li>"))
    assert.is_true(contains(xmp, "<rdf:li>Paris</rdf:li>"))
  end)

  it("replaces people in video tags when asked", function()
    local xmp = Sidecar.build(photoWithPerson(), {
      LR_metadata_keywordOptions = "lightroomHierarchical",
      replacePeopleTags = true,
      replacePeopleInVideos = true,
      peopleReplacementTag = "Has people",
    })

    assert.is_false(contains(xmp, "Alice"))
    assert.is_false(contains(xmp, "<rdf:li>Ali</rdf:li>"))
    assert.is_false(contains(xmp, "People"))
    assert.is_true(contains(xmp, "<rdf:li>bike</rdf:li>"))
    assert.is_true(contains(xmp, "<rdf:li>Has people</rdf:li>"))
  end)

  it("keeps people in video tags unless people are replaced for photos too", function()
    local xmp = Sidecar.build(photoWithPerson(), { replacePeopleInVideos = true, peopleReplacementTag = "Has people" })

    assert.is_true(contains(xmp, "<rdf:li>Alice Smith</rdf:li>"))
    assert.is_false(contains(xmp, "Has people"))
  end)

  it("doesn't add the replacement tag to videos when people are left out", function()
    local xmp = Sidecar.build(photoWithPerson(), {
      LR_removeFaceMetadata = true,
      replacePeopleTags = true,
      replacePeopleInVideos = true,
      peopleReplacementTag = "Has people",
    })

    assert.is_false(contains(xmp, "Has people"))
    assert.is_true(contains(xmp, "<rdf:li>bike</rdf:li>"))
  end)

  it("doesn't add the replacement tag to videos without people", function()
    local xmp = Sidecar.build(fullPhoto(), {
      replacePeopleTags = true,
      replacePeopleInVideos = true,
      peopleReplacementTag = "Has people",
    })

    assert.is_false(contains(xmp, "Has people"))
  end)

  describe("buildTags", function()
    it("lists the tags without people", function()
      local xmp = Sidecar.buildTags(photoWithPerson(), { replacePeopleTags = true })

      assert.is_true(contains(xmp, 'xmlns:digiKam="http://www.digikam.org/ns/1.0/"'))
      assert.is_true(contains(xmp, "<digiKam:TagsList>\n    <rdf:Seq>\n     <rdf:li>bike</rdf:li>\n    </rdf:Seq>"))
      assert.is_false(contains(xmp, "Alice"))
      assert.is_false(contains(xmp, "<rdf:li>Ali</rdf:li>"))
      assert.is_false(contains(xmp, "People"))
      assert.is_false(contains(xmp, "dc:subject"))
    end)

    it("includes hierarchical tags the way the gallery names them", function()
      local people = newKeyword("People")
      local places = newKeyword("Places")
      local photo = newPhoto({
        keywords = {
          newKeyword("Alice Smith", people, true, "person"),
          newKeyword("Paris", newKeyword("Île-de-France", places)),
          newKeyword("AC/DC", newKeyword("Bands")),
        },
      }, {
        keywordTagsForExport = "Alice Smith, People, Paris, Île-de-France, Places, AC/DC, Bands",
      })

      local xmp = Sidecar.buildTags(photo, { replacePeopleTags = true, LR_metadata_keywordOptions = "lightroomHierarchical" })

      assert.is_true(contains(xmp, "<rdf:li>Places/Île-de-France/Paris</rdf:li>"))
      assert.is_true(contains(xmp, "<rdf:li>Bands/AC|DC</rdf:li>"))
      assert.is_true(contains(xmp, "<rdf:li>Paris</rdf:li>"))
      assert.is_true(contains(xmp, "<rdf:li>AC/DC</rdf:li>"))
      assert.is_false(contains(xmp, "Alice"))
      assert.is_false(contains(xmp, "People"))
    end)

    it("adds the replacement tag", function()
      local xmp = Sidecar.buildTags(photoWithPerson(), { replacePeopleTags = true, peopleReplacementTag = "  Has people " })

      assert.is_true(contains(xmp, "<rdf:li>bike</rdf:li>\n     <rdf:li>Has people</rdf:li>"))
    end)

    it("doesn't repeat a replacement tag the photo already has", function()
      local xmp = Sidecar.buildTags(photoWithPerson(), { replacePeopleTags = true, peopleReplacementTag = "bike" })

      local _, count = string.gsub(xmp, "<rdf:li>bike</rdf:li>", "")
      assert.are.equal(1, count)
    end)

    it("lists only the replacement tag for a photo with only people", function()
      local photo = newPhoto({
        keywords = { newKeyword("Alice Smith", nil, true, "person") },
      }, { keywordTagsForExport = "Alice Smith" })

      local xmp = Sidecar.buildTags(photo, { replacePeopleTags = true, peopleReplacementTag = "Has people" })

      assert.is_true(contains(xmp, "<rdf:Seq>\n     <rdf:li>Has people</rdf:li>\n    </rdf:Seq>"))
    end)

    it("returns nothing for a photo with only people and no replacement tag", function()
      local photo = newPhoto({
        keywords = { newKeyword("Alice Smith", nil, true, "person") },
      }, { keywordTagsForExport = "Alice Smith" })

      assert.is_nil(Sidecar.buildTags(photo, { replacePeopleTags = true, peopleReplacementTag = " " }))
    end)

    it("returns nothing for a photo without people", function()
      assert.is_nil(Sidecar.buildTags(fullPhoto(), { replacePeopleTags = true, peopleReplacementTag = "Has people" }))
    end)

    it("returns nothing for a person keyword that isn't exported", function()
      local photo = newPhoto({
        keywords = { newKeyword("Alice Smith", nil, false, "person"), newKeyword("bike") },
      }, { keywordTagsForExport = "bike" })

      assert.is_nil(Sidecar.buildTags(photo, { replacePeopleTags = true, peopleReplacementTag = "Has people" }))
    end)

    it("returns nothing when the settings leave out people", function()
      assert.is_nil(Sidecar.buildTags(photoWithPerson(), { replacePeopleTags = true, LR_removeFaceMetadata = true }))
      assert.is_nil(
        Sidecar.buildTags(photoWithPerson(), { replacePeopleTags = true, LR_embeddedMetadataOption = "copyrightOnly" })
      )
    end)

    it("returns nothing unless asked to replace people", function()
      assert.is_nil(Sidecar.buildTags(photoWithPerson(), { peopleReplacementTag = "Has people" }))
    end)
  end)

  describe("galleryMetadata", function()
    local hierarchical = { LR_metadata_keywordOptions = "lightroomHierarchical" }

    it("gives the metadata the gallery takes from an upload", function()
      assert.are.same({
        description = 'A "tall" <tower>',
        rating = 4,
        captured = "2001-01-02T03:00:00",
        latitude = 48.8584,
        longitude = -2.2945,
        tags = { "Places/France/Paris", "Paris", "France", "Places" },
      }, Sidecar.galleryMetadata(fullPhoto(), hierarchical, true))
    end)

    it("leaves out the flat keywords when there are hierarchical ones for Immich", function()
      assert.are.same({ "Places/France/Paris" }, Sidecar.galleryMetadata(fullPhoto(), hierarchical, false).tags)
      assert.are.same({ "Paris", "France", "Places" }, Sidecar.galleryMetadata(fullPhoto(), {}, false).tags)
    end)

    it("has no values for what the photo doesn't have", function()
      assert.are.same(
        { description = "", tags = {} },
        Sidecar.galleryMetadata(newPhoto({ rating = 0 }, { caption = "", keywordTagsForExport = "" }), {}, true)
      )
    end)

    it("leaves out the location when asked or when it is private", function()
      local metadata = Sidecar.galleryMetadata(fullPhoto(), { LR_removeLocationMetadata = true }, true)
      assert.is_nil(metadata.latitude)
      assert.is_nil(metadata.longitude)

      local photo = fullPhoto()
      photo.raw.locationIsPrivate = true
      assert.is_nil(Sidecar.galleryMetadata(photo, {}, true).latitude)
    end)

    it("clears everything but the capture time for the copyright options", function()
      assert.are.same(
        { description = "", tags = {} },
        Sidecar.galleryMetadata(fullPhoto(), { LR_embeddedMetadataOption = "copyrightOnly" }, true)
      )
    end)

    it("leaves out people when asked", function()
      local settings = { LR_removeFaceMetadata = true, replacePeopleTags = true }
      assert.are.same({ "bike" }, Sidecar.galleryMetadata(photoWithPerson(), settings, true).tags)
    end)

    it("replaces people in the tags of photos", function()
      local settings = { replacePeopleTags = true, peopleReplacementTag = "Has people" }
      assert.are.same({ "bike", "Has people" }, Sidecar.galleryMetadata(photoWithPerson(), settings, true).tags)
    end)

    it("uses every tag for a photo with people replaced for Immich, as from a TagsList", function()
      local settings =
        { LR_metadata_keywordOptions = "lightroomHierarchical", replacePeopleTags = true, peopleReplacementTag = "Has people" }
      assert.are.same({ "bike", "Has people" }, Sidecar.galleryMetadata(photoWithPerson(), settings, false).tags)
    end)

    it("replaces people in the tags of videos only when asked", function()
      local settings = { replacePeopleTags = true, peopleReplacementTag = "Has people" }
      local video = photoWithPerson()
      video.raw.isVideo = true

      assert.are.same(
        { "Alice Smith", "Ali", "People", "bike" },
        Sidecar.galleryMetadata(video, settings, true).tags
      )

      settings.replacePeopleInVideos = true
      assert.are.same({ "bike", "Has people" }, Sidecar.galleryMetadata(video, settings, true).tags)

      -- Immich ignores the flat keywords, which hold the replacement tag.
      settings.LR_metadata_keywordOptions = "lightroomHierarchical"
      assert.are.same({ "bike" }, Sidecar.galleryMetadata(video, settings, false).tags)
    end)
  end)

  it("knows whether the settings include people", function()
    assert.is_true(Sidecar.includesPeople({}))
    assert.is_true(Sidecar.includesPeople({ LR_embeddedMetadataOption = "allExceptCameraInfo" }))
    assert.is_false(Sidecar.includesPeople({ LR_removeFaceMetadata = true }))
    assert.is_false(Sidecar.includesPeople({ LR_embeddedMetadataOption = "copyrightAndContactOnly" }))
  end)

  it("leaves out a location marked private", function()
    local photo = fullPhoto()
    photo.raw.locationIsPrivate = true

    assert.is_false(contains(Sidecar.build(photo, {}), "GPS"))
  end)

  it("includes nothing for the copyright options", function()
    assert.is_nil(Sidecar.build(fullPhoto(), { LR_embeddedMetadataOption = "copyrightOnly" }))
    assert.is_nil(Sidecar.build(fullPhoto(), { LR_embeddedMetadataOption = "copyrightAndContactOnly" }))
  end)

  it("keeps the offset of the capture time", function()
    local xmp =
      Sidecar.build(newPhoto({ dateTimeOriginal = 0, dateTimeOriginalISO8601 = "2025-05-17T12:55:35+02:00" }), {})
    assert.is_true(contains(xmp, "<exif:DateTimeOriginal>2025-05-17T12:55:35+02:00</exif:DateTimeOriginal>"))
  end)

  it("falls back to the capture time in local time", function()
    -- Lightroom's numeric times are in the computer's time zone.
    local expected = os.date("%Y-%m-%dT%H:%M:%S", 90000 + 978307200)
    local xmp = Sidecar.build(newPhoto({ dateTimeOriginal = 90000 }), {})
    assert.is_true(contains(xmp, "<exif:DateTimeOriginal>" .. expected .. "</exif:DateTimeOriginal>"))
  end)

  it("falls back to the digitized date", function()
    local expected = os.date("%Y-%m-%dT%H:%M:%S", 978307200)
    local xmp = Sidecar.build(newPhoto({ dateTimeDigitized = 0 }), {})
    assert.is_true(contains(xmp, "<exif:DateTimeOriginal>" .. expected .. "</exif:DateTimeOriginal>"))
  end)

  it("returns nothing when there is no metadata", function()
    assert.is_nil(Sidecar.build(newPhoto({ rating = 0 }, { title = "", keywordTagsForExport = "" }), {}))
  end)

  it("writes sidecars to files", function()
    local path = os.tmpname()

    assert.is_true(Sidecar.write(path, "<xmp/>"))

    local file = assert(io.open(path, "r"))
    assert.are.equal("<xmp/>", file:read("*a"))
    file:close()
    os.remove(path)
  end)

  it("reports failures writing files", function()
    local result = Sidecar.write("/nonexistent/directory/file.xmp", "<xmp/>")

    assert.is_true(Utils.isError(result))
    assert.are.equal("sidecarWrite", Utils.error(result).code)
  end)
end)
