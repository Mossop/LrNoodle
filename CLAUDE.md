# LrNoodle

A Lightroom Classic publish service plugin for Noodle Gallery, a fork of Immich. The server API is
Immich compatible; the spec is at `https://gallery.clantownsend.com/api/spec.json`.

## Layout

- `LrNoodle.lrdevplugin/`
  - `Provider.lua`: the export and publish service provider. Lightroom callbacks, the settings dialog, and
    the exporting, publishing, deletion, album and verification logic.
  - `VerifyRemote.lua`: the Verify Remote Status menu item. Runs `Provider.verifyService` for each of the
    plugin's publish services and reports the result.
  - `UpdateMetadata.lua`: the Update Metadata in Gallery menu item. Runs `Provider.updateMetadata` for the
    target photos in each of the plugin's publish services and reports the result.
  - `API.lua`: all server communication. Every call returns `T | Error`.
  - `Sidecar.lua`: builds XMP sidecars for videos from Lightroom metadata, filtered by the publish settings,
    and tag-only sidecars for photos with people.
  - `PluginInfo.lua`: the Plug-in Manager section (the debug logging checkbox).
  - `Types.lua`: `---@meta` type definitions for server responses and settings.
  - `Utils.lua`, `Logging.lua`, `ProgressScope.lua`, `json.lua`: shared helpers.
- `tests/`: busted specs, one per module. `lr_stubs.lua` stands in for the Lightroom SDK.

## Commands

Use mise tasks, not the tools directly: `mise r test`, `mise r stylua`, `mise r luacheck`,
`mise r typecheck`. All four must pass after every change.

## Conventions

- Functions that can fail return `T | Error` using `Utils.throw`, `Utils.isError`, `Utils.error` and
  `Utils.result`. LuaLS doesn't narrow types through `Utils.isError`, so use `Utils.error(x)` /
  `Utils.result(x)` or `--[[@as T]]` casts rather than returning the union directly.
- Annotate function parameters and returns with LuaLS types.
- Add user facing error messages to `ERROR_CODES` in `Utils.lua`.
- Log every decision about a photo at debug level, including asset IDs, so problems can be diagnosed from
  the log. Use warn for problems that don't stop publishing. trace, debug and info are only written when
  debug logging is enabled in the Plug-in Manager.

## Lightroom environment gotchas

- Lightroom runs Lua 5.1: no `goto`, no integer division and so on.
- Lightroom doesn't provide `os.remove`. Use `LrFileUtils.delete`. `os.date` and `io.open` are available.
  The tests run on plain Lua, so they won't catch a missing Lightroom global. Check the SDK before using
  any `os` or `io` function.
- `LrPrefs`, `LrPasswords` and similar modules are stubbed in `tests/lr_stubs.lua`. Add a stub there when
  using a new SDK module, and call `lr.reset()` in `before_each`.
- The SDK docs are in `/Users/dave/workspace/lightroom-lua/LrC_16.0_202611041403-7ac14c66.release_SDK` and
  the LuaLS definitions in `/Users/dave/workspace/lightroom-lua/library`.

## Server quirks

- Missing assets and albums are sometimes reported as `400 {"message":"Not found ..."}` or, for an asset deleted mid-request, `400 {"message":"Asset not found"}`
  rather than 404.
  `parseResponse` maps these to `notFound`.
- Uploads return `status = "duplicate"` with an existing asset's ID when the server already has an
  identical file, even one in the trash. Lightroom owns that asset from then on (see the user decisions
  below), so `uploadRendition` restores it from the trash and uses it like a newly created asset, copying
  the replaced asset's details to it, unless it is already one of the photo's candidates. It existed before
  the upload, so it is never deleted if publishing fails.
- The server only stores the `LrNoodle` metadata sent with an upload when the upload creates an asset. For
  a duplicate, `uploadRendition` sets it with `API:setUploadSource` before the asset is recorded, so
  `verifyService` treats the asset as one the service uploaded. If that fails the photo fails to publish.
- Tags come from a `digiKam:TagsList` if there is one, otherwise from the union of `HierarchicalSubject` and
  `Keywords`. A sidecar's values override the embedded ones key by key, but an empty `TagsList` is ignored.
  The union is Noodle only (https://github.com/open-noodle/gallery/pull/575). Immich ignores `Keywords`
  when there is a `HierarchicalSubject`, so with hierarchical keywords it creates no flat tags. Both use
  every tag in a `TagsList`. `updateMetadata` must leave the same tags as a fresh upload to whichever server
  it is, so it asks `API:isNoodle`.
- `PUT /assets/copy` copies the sidecar by default. The plugin always sends `sidecar = false` so a new
  sidecar isn't overwritten.
- `DELETE /assets` moves to the trash unless `force = true`.
- Validation errors return `message` as an array of strings before Immich v4. From v4 `message` is just
  "Validation failed" and the details are in `errors`, a list of issues with a `message` and a `path`.
  `parseResponse` handles both.
- `PUT /assets/{id}` can't clear a location, and clears a rating only with `null` (`json.null`). It takes
  `dateTimeOriginal` as an instant, a time without an offset being UTC, and for an asset with a location
  shows it in the location's time zone. Noodle also recomputes the shown time when the location changes;
  Immich doesn't. So `updateMetadata` only sends capture times for photos without a location and marks the
  others to be republished if their time or location differs.
- Assets can't be searched by their metadata, and `hasMetadata` is true even for assets with none, so finding
  the service's assets means reading `GET /assets/{id}/metadata` for each one. The sync stream would give
  the metadata in one request but rejects API keys.
- `POST /search/metadata` only returns `nextCursor` when the request has a `filter` or `orderBy`. `json.lua`
  encodes an empty table as an array, so `searchAssets` always sends `orderBy`. With an order the search
  includes trashed assets, which `searchAssets` drops, and leaves out locked ones.

## Publishing design

- A collection publishes to an album only if its `collectionSettings.publishToAlbum` is true
  (`publishesToAlbum`). Otherwise, including when it has no settings as for the default collection, its
  photos are only uploaded. A collection without an album never records a remote collection ID. Code that
  works on albums goes by `getRemoteId()`, so it skips such collections without checking the setting.
  These collections add published photos to `ServiceContents` but no albums, so the deletion rules below
  apply unchanged: an asset used only by collections without an album has no allowed albums, and any album
  or shared space keeps it.
- A photo's asset ID is stored as the `LrPublishedPhoto` remote ID in each collection. There is no separate
  storage, so the existing asset for a photo is found by looking at its copies in the service's other
  collections.
- Each asset is fetched at most once per publish (`assetChecker`), and the fetched asset is reused, e.g. for
  its visibility when copying.
- Before rendering, planning only checks an unedited copy elsewhere, restoring it from the trash: if it
  exists its asset is reused without uploading. Otherwise the photo is uploaded, and after the upload the
  candidates (this collection's ID, then the other copies' IDs) are checked in order and the first that exists,
  even in the trash, is replaced. Trashed candidates aren't restored since they are permanently deleted.
- A replacement uploads a new asset (or matches a duplicate), then copies the old asset's details to it with
  `copyFromAsset`. The copy doesn't include shared spaces, so `copySpaces` adds the new asset to any space
  that showed the old asset but doesn't show the new one (spaces linked to albums already show it, since
  albums are copied). It doesn't include the visibility (archived, hidden, locked) either, so
  `copyFromAsset` sets that.
- After publishing, an asset's metadata should match Lightroom's as closely as possible. Lightroom's
  metadata (description, rating, capture date, location, keywords as tags) comes from the new upload and
  wins over anything set in the gallery, even where Lightroom has no value. Only details the gallery alone
  has (albums, favourite, shared links, stack, visibility, shared spaces) are copied from the old asset.
- `publishAndRecord` protects everything from the upload until `recordPublishedPhotoId`. If anything fails,
  including exceptions and cancellation, an asset created by the upload is permanently deleted.
- Only after the new ID is recorded does `finishPublish` queue the assets previously used for the photo for
  deletion. It also queues updates pointing the other copies at the new asset. Copies in collections with
  an album are marked edited so the asset is added to their album. Copies in collections without one are
  marked not edited, since they are then as republishing would leave them (`ServiceContents.withAlbum`). The
  queued assets are checked and deleted together by `cleanUp` once every photo is published, or once
  publishing ends if it is interrupted.
  - The replaced asset (only set when its details were copied to the uploaded or duplicate asset) is always
    permanently deleted.
  - Every other previously seen ID (this collection's old ID or the other copies' IDs) is permanently
    deleted unless `withoutAssetsUsedElsewhere` finds it in a shared space or in an album other than those
    of the collections with a published photo using it (`ServiceContents.assetAlbums`). So an asset added
    in the gallery to another published album is kept.
  - When one of these other IDs is deleted, every published photo in the service still referencing it
    (e.g. an identical virtual copy matched as a duplicate) is marked edited so it is republished. The
    photos it was previously used for are skipped.
  - The replaced asset could also be another photo's asset; that case is accepted and not handled.
- Catalog updates are batched and applied in one write transaction when publishing ends, even if it is
  interrupted.
- A collection's album is chosen in `viewForCollectionSettings` when it is created: an existing album or a
  new one. `updateCollectionSettings` creates or checks it and links it by setting the collection's remote
  ID and saving `albumName` in its settings. If that fails `ensureAlbum` links or creates it on publish.
  The collection's name has nothing to do with the album, so renaming doesn't touch it.
- Several collections can be linked to one album (`linkedCollections`, by remote ID). Code that changes an
  album's contents goes by every collection linked to it: removing photos and deleting a collection leave
  assets that another linked collection uses (`withoutAssetsInLinkedCollections`), and verify checks each
  album once against all of its collections.
- A deleted album is recreated empty with its saved `albumName`, every collection linked to the old album is
  linked to the new one, then all of their unedited assets are added in bulk. Photos whose assets are
  rejected are marked edited.
- Deleting a collection never deletes its album. It only removes the collection's assets from it.
- Removing photos or deleting a collection moves assets to the trash only if no other photo in any
  collection of the service still uses them, and `withoutAssetsUsedElsewhere` finds them in no shared space
  and no album other than the collection's own. If those checks fail the assets are kept.

## Export design

- One provider serves both plain exports and publish services (`supportsIncrementalPublish = true`). The
  settings dialog tells them apart with `LR_isExportForPublish`, and `processRenderedPhotos` by
  `exportContext.publishService` being nil, in which case `exportPhotos` runs instead of the publish path.
- Exports don't generate a `serviceId` and never get the new-service format defaults.
- An export only shows the Album section: `exportToAlbum` and `exportAlbumId`. The album list loads when a
  connection check succeeds. A saved album missing from the list stays chosen, shown as "Unknown album".
  `LR_cantExportBecause` comes from `updateCantExport`, combining the connection check and a missing album
  choice. The main dialog's property table is used directly; it doesn't need a task keeping it alive.
- New Album… creates the album on the server immediately. It stays if the export is cancelled.
- The album is stored by ID. If it no longer exists, or can't be checked, the whole export fails before
  rendering.
- Exported uploads have no `LrNoodle` metadata and nothing is recorded in the catalog, so the export keeps
  no link between photo and asset.
- A duplicate upload response is used as it is: restored from the trash if needed, its metadata left
  alone, and never deleted. A publish service that later uploads the same file takes it over like any
  duplicate.
- `protectUpload` covers each exported photo as it does each published one: if anything fails, including
  exceptions and cancellation, an asset created by its upload is permanently deleted and the photo fails.
  The other photos carry on.

## Immich compatibility

The plugin must keep working with plain Immich, though it has only been tested with Noodle Gallery. Noodle
only endpoints (currently just shared spaces: `POST /assets/spaces`, `POST /shared-spaces/{id}/assets`)
must degrade gracefully: Immich returns 404 for them, which `getAssetSpaces` treats as no spaces and
remembers so it doesn't ask again.

Where the servers behave differently, `API:isNoodle` says which one it is. It reads `repository` from
`GET /server/about` ("open-noodle/gallery" or "immich-app/immich"). If that is unknown, or the API key lacks
the optional `server.about` permission, it falls back to `GET /shared-spaces`: Immich returns 404, Noodle
returns the spaces, or 403 when the key lacks `sharedSpace.read` (as the plugin's key does). Both servers
report the same version, so the version can't be used.

## User decisions to respect

- API key auth (`x-api-key`), stored with `LrPasswords` keyed by the gallery URL, never in the preset
  fields. Only https URLs are allowed.
- Permanent deletion versus the trash:
  - Permanently deleted: replaced and stale assets after a publish, and an asset created by an upload for
    a photo that then failed to publish. The photo is still in the gallery as its new asset, so these are
    redundant.
  - Trashed: orphans from removing photos, deleting a collection, and Verify Remote Status. The photo
    leaves the gallery entirely, so the trash is the only undo: removals run on the next publish, the
    gallery copy may be the last one if the photo was also removed from the catalog, and Verify can mistake
    assets for orphans when run against an older copy of the catalog. The gallery empties its trash itself.
  - Don't propose changing these to permanent deletes.
- Shared links don't protect an asset from deletion. If the photo's asset is deleted its shared links
  should stop working. Don't raise it.
- Stacks and favourites on a stale asset aren't copied to the photo's current asset and don't protect it
  from deletion. Stale assets only exist when a photo has different assets in different collections, which
  is rare, so losing them is accepted. Replaced assets keep them since `PUT /assets/copy` copies both.
  Don't raise it.
- Publish services can't be created from presets (the SDK says so), so a `serviceId` can't be duplicated
  through Lightroom. Two copies of one catalog publishing to the same gallery are out of scope. Don't raise
  it.
- Videos get an XMP sidecar on upload rather than metadata set through the API. It mirrors Lightroom's
  export behaviour: "Remove Person Info" drops person keywords and their parents; "Export Containing
  Keywords" affects the flat list but not the hierarchical paths.
- When `replacePeopleTags` is set and the export settings include people, photos with exported person
  keywords are uploaded with a sidecar holding only a `digiKam:TagsList` of their other tags plus the
  optional replacement tag (`peopleReplacementTag`), so people come from the face regions alone. An empty
  replacement tag is allowed and only warned about in the settings dialog. Videos do the same only when
  `replacePeopleInVideos` is also set.
- Without a replacement tag, a photo whose only exported keywords are people gets an empty `TagsList`, which
  the gallery ignores, so an upload keeps the people as tags, while `updateMetadata` leaves it with no tags.
  This is known and handled by the replacement tag option, and documented in README.md. Don't raise it.
- The Person Tags section is at the bottom of the dialog, since plug-in sections can't go next to Metadata.
  Its controls are disabled, not hidden, when the metadata settings exclude people, since Lightroom can't
  hide a whole section. The rows below the main checkbox are hidden while it is unchecked. Rows and columns
  don't accept `visible`, so anything that hides is wrapped in an `f:view`. State that depends on several
  settings comes from plain properties
  set by observers in `startDialog` (e.g. `includesPeople`), since a multi-key `bind` didn't work.
- Published photo URLs are `<gallery>/photos/<assetId>`.
- Whether a collection publishes to an album, and which album, is chosen when it is created
  (`viewForCollectionSettings` only shows the album when editing) and never changes. The album popup's items
  live in a property table that a task keeps alive until `endDialogForCollectionSettings`, since the
  dialog callbacks have no function context. This is untested in Lightroom. New collections and the default collection have no
  album. A collection without an album records `<gallery>/photos` (the timeline) as its remote URL so Show
  in Noodle Gallery opens it. Services created before the setting existed aren't supported. Don't add
  migration for them.
- Once a photo is in Lightroom, Lightroom owns its original. An asset recorded for a photo through a
  duplicate upload response, e.g. one uploaded by the gallery's mobile app, is given the service's
  `LrNoodle` metadata and treated exactly like a plugin-uploaded asset: it is restored from the trash,
  takes over the details of the asset it replaces, and is replaced and permanently deleted if the photo
  later changes, losing its original file. Duplicates are very rare since Lightroom re-encodes photos on
  export. README.md documents it.
- Problems caused by virtual copies that render byte-identical files, and so share one asset through a
  duplicate upload response, are intentionally ignored. Don't raise them, propose fixes for them or ask
  about them.
- The user manages version control (jj). Don't commit.
