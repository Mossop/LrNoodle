---@meta

---@class PublishSettings The settings of a publish service or a plain export.
---@field url string The base address of the gallery.
---@field apiKey string? An API key for the gallery. Only present while editing the settings, otherwise it is
---retrieved from the password storage.
---@field serviceId string? A random UUID identifying the publish service, created when its settings are first
---opened. Services created before it was added have none until their settings are saved.
---@field apiKeyChanged number? When the API key was last edited, so that Lightroom enables saving the settings.
---@field exportToAlbum boolean? Plain exports only: whether to add the exported photos to an album in the gallery.
---@field exportAlbumId string? Plain exports only: the ID of the album to add the exported photos to. Exporting
---fails if the album no longer exists.

---@class CollectionSettings Stored with each published collection.
---@field publishToAlbum boolean? Whether the collection's photos are added to an album in the gallery. Chosen
---when the collection is created and never changed. Anything but true, including no settings at all as for the
---default collection, means the photos are only uploaded.
---@field albumId string? The album chosen when the collection was created, or "new" to create one. Replaced by
---the album's ID once it is linked to the collection.
---@field newAlbumName string? The name for a new album.
---@field albumName string? The linked album's name, used if the album has to be recreated.

---@class UploadSource Recorded in the "LrNoodle" metadata of every uploaded asset.
---@field publishService string The `serviceId` of the publish service that uploaded the asset.
---@field photoUuid string The UUID of the Lightroom photo the asset was rendered from.

---@class PluginPrefs : LrObservableTable
---@field debugLogging boolean? Whether to log debugging output.

---@class User
---@field id string
---@field name string
---@field email string

---@alias AssetVisibility
---| "timeline"
---| "archive"
---| "hidden"
---| "locked"

---@class Tag
---@field id string
---@field value string The tag's full path, e.g. "Places/France/Paris".

---@class AssetExifInfo
---@field latitude number?
---@field longitude number?

---@class Asset
---@field id string
---@field isTrashed boolean
---@field visibility AssetVisibility? Missing on servers too old to have it.
---@field exifInfo AssetExifInfo?
---@field tags Tag[]?
---@field localDateTime string? The capture time as a wall-clock time, marked as UTC.

--- The metadata `PUT /assets/{id}` sets. Fields left out are unchanged.
---@class AssetMetadataUpdate
---@field description string?
---@field rating number | table | nil A rating from 1 to 5, or `json.null` to clear it.
---@field dateTimeOriginal string?
---@field latitude number?
---@field longitude number?

---@class AssetDates
---@field created number Lightroom timestamp for when the photo was captured.
---@field modified number Lightroom timestamp for when the photo was last modified.

---@class Album
---@field id string
---@field albumName string

---@class AssetSpaces
---@field assetId string
---@field spaceIds string[]

---@class AssetSpacesResponse
---@field assets AssetSpaces[]

---@alias UploadStatus
---| "created"
---| "duplicate"

---@class UploadResult
---@field id string
---@field status UploadStatus

---@class BulkIdResult
---@field id string
---@field success boolean
---@field error string?
