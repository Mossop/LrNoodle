# LrNoodle

A Lightroom Classic plugin supporting publishing photos to [Noodle Gallery](https://opennoodle.de/) and
[Immich](https://immich.app/).

A publish collection can upload its photos to the gallery's timeline or also add them to an album of the
same name. A photo is stored in the gallery once, no matter how many collections it is published in, and is
added to the album of each collection that has one.

## Requirements

- Lightroom Classic 16 or later.
- A Noodle Gallery or Immich server reachable over https.
- An API key for your gallery account.

## Compatibility

The plugin works with both Noodle Gallery and Immich. It only uses features Immich also has, apart from
Noodle Gallery's shared spaces, which it handles where present and skips on Immich. It has only been
full tested with Noodle Gallery so far. If you use it with Immich, please report any problems.

With hierarchical keywords, Noodle Gallery creates tags from both the hierarchical and the flat keywords,
while Immich only uses the hierarchical ones. [Update Metadata in Gallery](#updating-metadata-in-the-gallery)
gives the same tags as an upload to whichever gallery you use.

## Installation

1. Download `LrNoodle.zip` and unzip it to get `LrNoodle.lrplugin`.
2. In Lightroom choose File → Plug-in Manager, click Add and select `LrNoodle.lrplugin`.

## Setting up

1. In the gallery, open your account settings and create an API key with the permissions listed below.
2. In Lightroom's Publish Services panel click the + next to Noodle Gallery (or Set Up) to open the Publish
   Manager.
3. Enter your gallery's address (it must start with `https://`) and the API key. The plugin checks the
   connection and shows any problem in red below the fields.
4. Choose your export settings and click Save.

New services default to JPEG at 90% quality for photos and H.264 High for videos, with videos included. You
can change these like any other export setting.

The API key is stored in Lightroom's encrypted password storage, not in the publish settings or presets. If
you change the gallery address you will need to enter the key again.

### API key permissions

The API key can be given every permission, or limited to just the ones the plugin needs:

- every `asset` permission (`asset.read`, `asset.upload`, `asset.update`, `asset.delete`, `asset.copy` and
  the rest),
- every `album` permission (`album.read`, `album.create`, `album.update`, `album.delete` and the rest),
- `albumAsset.create` and `albumAsset.delete`,
- `tag.create` and `tag.asset`, for updating metadata in the gallery,
- `user.read`,
- `server.about` (optional), so the plugin can tell Noodle Gallery from Immich. Without it the plugin checks
  whether the gallery has shared spaces instead,
- `sharedSpaceAsset.create` (Noodle Gallery only), so a changed photo's new asset can be added to the shared
  spaces the old one was in.

## Publishing

- **Collections and albums**: when you create a collection, tick **Add photos to an album in the gallery**
  and choose one of the gallery's albums, or create a new one (named after the collection unless you change
  it). Otherwise its photos are only uploaded. The default collection of a new service has no album. You
  can't change the album once the collection exists, and the collection's name has nothing to do with it:
  renaming either one doesn't rename the other. Several collections can share an album, which then holds
  the photos of all of them. **Show in Noodle Gallery** opens the album, or the gallery's timeline for a
  collection without one.
- **Photos in several collections**: a photo is uploaded once and the same gallery asset is added to every
  album it is published to. Adding an already published photo to another collection just adds it to that
  album without uploading it again.
- **Changed photos**: the gallery can't replace an asset's file, so a changed photo is uploaded as a new
  asset. Everything is copied over from the old asset (albums, favourites, shared links and so on, and on
  Noodle Gallery its shared spaces) and the old asset is permanently deleted. Copies of the photo in other
  collections with an album are marked to be republished so the new asset is added to their albums. Copies
  in collections without one use the new asset straight away.
- **Leftover assets**: if a photo ended up with different assets in different collections, for example
  after publishing was interrupted, the extra ones are permanently deleted once the photo is republished.
  Their favourite, stack and shared links aren't carried over. They are kept if they are in a shared
  space, in an album that isn't published from Lightroom, or in a published album you added them to in the
  gallery.
- **Photos deleted in the gallery**: if a photo or album has been deleted in the gallery it is uploaded or
  created again the next time you publish. A recreated album gets the name it had when it was chosen, and
  every collection that shared the old album uses the new one. Assets in the gallery's trash are restored.
- **Duplicates**: if the gallery already has an identical file, for example one uploaded from your phone,
  that asset is used instead of uploading another copy, and restored if it is in the gallery's trash. From
  then on Lightroom owns it: it takes over the albums, favourite and so on of any asset previously
  published for the photo, and Verify Remote Status treats it like an asset the service uploaded. If you
  later change the photo in Lightroom, that asset is replaced like any other: the new upload takes over its
  albums, favourite and so on, and the existing asset, including its original file, is permanently deleted.
  This is very unlikely, since Lightroom re-encodes photos when it exports them.
- **Errors**: if publishing a photo fails part way through, anything uploaded for it is removed again so
  nothing is left behind in the gallery.

## Exporting

You can also upload photos once without a publish service: choose **File → Export**, pick **Noodle
Gallery** under Export To, and enter the gallery's address and API key as for a publish service. Photos and
videos are uploaded with the same metadata, sidecars and person tag settings as publishing. An export
doesn't change your format settings.

- **Albums**: in the Album section, tick **Add photos to an album in the gallery** and choose one of the
  gallery's albums. **New Album…** asks for a name and creates the album in the gallery straight away, even
  if you then cancel the export. The album is remembered by the gallery's ID for it, so renaming it in the
  gallery is fine, but if it has been deleted the whole export fails without uploading anything.
- **No link to the photo**: an export keeps no record of what it uploaded. Exporting a photo again uploads
  it again, unless the file is identical to one already in the gallery (see Duplicates below), and changing
  or removing it in Lightroom doesn't touch the gallery.
- **Duplicates**: if the gallery already has an identical file, that asset is used, restored from the trash
  if needed, and added to the album. Its metadata is left as it is. If a publish service later uploads the
  same file, it takes that asset over like any other duplicate (see [Publishing](#publishing)).
- **Errors**: if a photo fails part way through, an asset uploaded for it is permanently deleted again. An
  existing duplicate asset is never deleted. The other photos are still exported.

## Removing photos and collections

- Removing a photo from a collection removes it from that collection's album, if it has one, unless another
  collection sharing the album still has the photo.
- Deleting a collection removes its photos from its album in the same way, but never deletes the album.

A photo is only moved to the gallery's trash if nothing else is using it. It is kept if it is:

- still in another published collection,
- in an album that isn't published from Lightroom, or in a published album you added it to in the gallery
  without it being in the matching collection. A photo removed from a collection without an album is kept
  if it is in any album,
- in a shared space (Noodle Gallery only).

If the plugin can't check, it keeps the photo rather than risk trashing something still in use.

Removed photos go to the trash rather than being permanently deleted, so a mistake can be undone from the
gallery's trash until the gallery empties it. Shared links to a removed photo stop working.

## Verifying the gallery

**File › Plug-in Extras › Verify Remote Status** checks every Noodle Gallery publish service against the
gallery and fixes what it can:

- Photos whose asset has been deleted from the gallery, or whose collection's album has been deleted, are
  marked to be republished.
- Each published album gets any of its collections' photos it is missing, and photos from Lightroom that
  aren't in any of its collections are removed. Photos added to the album in the gallery are left alone.
  Collections without an album have no album to check, and their photos count as in use.
- Assets uploaded by the service that no published photo uses any more are moved to the gallery's trash,
  unless they are in use as described above. They aren't permanently deleted, so if you run it against an
  older copy of your catalog, photos published from the newer one can be restored from the trash.

It looks at every asset in your gallery, so it can take a while for a large library. Assets in the locked
folder aren't checked.

## Updating metadata in the gallery

**File › Plug-in Extras › Update Metadata in Gallery** sends Lightroom's current metadata for the selected
photos, or every photo in the filmstrip if none are selected, to the gallery without uploading them again.
It replaces the gallery's caption, rating, location and tags with what publishing would upload, following
the publish settings as described under [Videos](#videos) and [Person tags](#person-tags). Tags added in the
gallery are removed. Photos that have never been published are skipped.

Photos marked to be republished are updated too but stay marked, since more than their metadata may have
changed. Some changes can only be made by republishing, so these photos are marked to be republished
instead, and the number newly marked is reported:

- The gallery has a location that Lightroom wouldn't upload. The gallery can't remove a location.
- The photo has a location and its capture time differs from the gallery's, or its location is changing.
  The gallery shows the capture time in the location's time zone, which the plugin can't work out.
- The gallery has tags but Lightroom wouldn't upload any. The gallery may restore tags from the keywords
  in the uploaded file when every tag is removed.

## Videos

Lightroom doesn't embed metadata in exported videos, so the plugin uploads videos with an XMP sidecar file
holding their metadata. It follows the Metadata section of the publish settings:

- Capture date, title, caption and rating.
- GPS location, unless "Remove Location Info" is checked or the location is marked private.
- Camera make and model, lens, ISO, exposure time, aperture and focal length, unless the metadata setting
  is "All Except Camera Info" or "All Except Camera & Camera Raw Info".
- Keywords, following each keyword's "Include on Export" and "Export Containing Keywords" settings and the
  choice of flat or hierarchical keywords. With "Remove Person Info" checked, person keywords and their
  parents are left out. They are also left out, and the replacement tag added, when "Leave people out of
  video tags too" is checked (see [Person tags](#person-tags)).
- Nothing is included if the metadata setting is "Copyright Only" or "Copyright & Contact Info Only".

## Person tags

When the Metadata section includes person info, Lightroom embeds each person both as a face region and as
a keyword, so the gallery shows them as a person and as a tag. The "Person Tags" section at the bottom of
the publish settings, enabled only when the Metadata section includes person info, can stop that:

- **Leave people out of photo tags**: keeps the face regions but stops person keywords and their parents
  becoming tags. The plugin uploads photos with people with an XMP sidecar listing the photo's other tags,
  which the gallery uses instead of the embedded keywords.
- **Replacement tag**: added to photos with people in place of the person keywords. Use `/` to nest tags,
  e.g. `Subjects/People`. If it is empty, a photo whose only exported keywords are people keeps them as
  tags when it is uploaded, since the gallery ignores an empty list of tags in a sidecar. [Update Metadata in
  Gallery](#updating-metadata-in-the-gallery) leaves such a photo with no tags instead. Set a replacement
  tag to avoid both.
- **Leave people out of video tags too**: videos have no face regions, so by default their person keywords
  stay as tags. Check this to treat them like photos.

The gallery only creates people from face regions if "Import faces" is enabled in its metadata settings.

### Known limitations

- Changing only a video's metadata may not update the gallery. The video file itself is unchanged, so the
  gallery treats the upload as a duplicate and may ignore the new metadata. Use
  [Update Metadata in Gallery](#updating-metadata-in-the-gallery) instead.
- The gallery has no title field, so a video's title is not shown.

## Troubleshooting

The plugin writes a log file, `LrNoodle.log`, to Lightroom's log folder (on macOS
`~/Library/Logs/Adobe/Lightroom/LrClassicLogs/`). By default only warnings and errors are logged. To log
details of every decision the plugin makes while publishing, check "Enable debug logging" for Noodle Gallery
in the Plug-in Manager.

## Development

Use [mise](https://mise.jdx.dev/) tasks to perform checks and packaging. Run `mise tasks` to see what is
available:

- `mise r setup` installs luacheck and busted.
- `mise r test` runs the tests.
- `mise r integration:noodle` and `mise r integration:immich` run the integration tests against a Noodle
  Gallery or Immich server they start in Docker. `mise r integration` runs both. They need Docker and curl.
- `mise r stylua`, `mise r luacheck` and `mise r typecheck` format, lint and type check the plugin.
- `mise r package` runs the checks and builds `LrNoodle.zip` for distribution.

The type check uses the Lightroom SDK type definitions from
[lightroom-lua](https://github.com/Mossop/lightroom-lua); `.luarc.json` points at a local checkout.
