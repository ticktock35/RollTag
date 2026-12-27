# User Guide

## Getting started {#start}

RollTag lets you browse photos and videos on your own disks, tag them, and search. Files stay where they are; nothing is imported into a private library.

A first session:

1. Drop a folder of photos or clips on the window (or press ⌘O).
2. Wait for the sidebar scan, then click a tile to view it.
3. Tag a few clips on the right, then search for those words in the top search field.

You do not need an API key to add a warehouse, preview, hand-tag, search, trim, or find duplicates.

## Add a warehouse {#warehouse}

A warehouse is a footage folder or an external drive.

- **Drop the folder on the window**, choose **File → Add Warehouse** (⌘O), or use ＋ at the bottom of the sidebar.
- Scanning runs in the background; progress shows on the warehouse row. Building the initial database index takes time on large drives, but you can browse files immediately as they appear.
- Removing a warehouse only unregisters it. **Files on disk are not deleted.**
- Unplug a drive and it goes offline; search hides those clips until you plug it back in.
- To unplug a drive without quitting RollTag, first click the eject button (⏏) on the warehouse row, right-click the warehouse and choose **Eject**, or use **Warehouse → Eject Selected Warehouse** (⌘E; it does nothing while you are typing in the search field or notes). ⏏ only makes RollTag let go of that warehouse; it does not eject the disk. To unplug the SSD, eject it in Finder. If several warehouses share the disk, eject each one; the status line tells you which are still in use. If AI tagging is running on clips in that warehouse, or AI tags are waiting for confirmation, it won't eject: confirm or cancel first.
- An ejected warehouse is dimmed and marked “Ejected”. To use it again, click **Reconnect** on its row (or right-click, or **Warehouse → Reconnect Selected Warehouse**). Unplugging and replugging the disk, or restarting RollTag, also brings it back.
- Rescan online warehouses with ⌘R.

Expand a warehouse to see folders. Click one level, or pin several folders, so search, tagging, and duplicates stay in that scope.

## View photos {#photos}

- Click a photo: the left pane shows the original, decoded to fit the screen — not the grid thumbnail.
- The grid stays on thumbs; hovering a photo does not play it.
- Drag a tile to a browser, DaVinci Resolve, Photoshop, Terminal, or Finder. RollTag sends the full path so the other app opens the original file. If that tile is already selected, the drag includes every selected file that is online and still on disk.
- Fullscreen (P by default) supports pinch-zoom; Z fits the frame. Two-finger pan after zoom can be reversed in Settings.
- [ and ] move to the previous / next item. In fullscreen you can also use , and .

Common still formats and camera RAW are supported (HEIC, JPEG, PNG, TIFF, AVIF, ARW, DNG, CR2, CR3, NEF, RAF, and more).

## Watch videos {#videos}

- A video thumbnail shows a faint play mark when the pointer is off it. Rest there for 2 seconds and it plays in the tile; move away and it stops. The clip already open in the main player does not play again in its tile. Photos stay still. Audio does not play in the grid; select it to hear it in the player.
- Click a clip to see the first frame. Space or Play loads the player. WebM / MKV using VP8 or VP9 play through the system browser engine. AV1 can't be decoded on this Mac; if ffmpeg from Homebrew is installed, RollTag makes a preview and plays that. The first time takes a moment. Finished previews stay on this Mac and open directly next time.
- Drag the timeline to scrub. While playing, ← → skip back / forward 5 seconds.
- Clips with an audio track show a green audio waveform above the progress bar, like DaVinci Resolve, so you can see the loud and quiet parts. The played part is brighter and the white line is the playhead; click or drag on the waveform to jump there. It is worked out the first time you select or play a clip and saved in the warehouse, so it appears at once next time. Clips without an audio track show no waveform; a silent track shows a flat line. The trim window shows it under the filmstrip too. Turn it off in **Settings → Shortcuts**.
- Hold the mouse on the picture for 2× speed; release to return. If you have zoomed in, drag moves the frame instead.
- P while playing pauses, enters fullscreen, then resumes from the same time.
- While a clip plays untouched for 2.5 seconds, the player's control bar fades out and leaves just the picture. Move the mouse over the player, click, or use a playback shortcut to bring it back. It stays while paused, while you scrub, or while a menu is open. In fullscreen the top and bottom bars also hide after 2.5 seconds.
- Video and audio tiles drag the same way: the other app receives the original file path.
- With a single video selected, **Trim** on the right cuts a new file. A long clip shows a spinner while the filmstrip is built, and a progress bar while the new file is saved.
- If the player says the file is not on disk, it may have been renamed, moved, or replaced by a `_beauty` copy. Tags stay in the library.
- If the player cannot play a file that is still there, use **Open with default app**, or **Other apps** for QuickTime, Preview, or a picker. The grid context menu has the same action.
- With two or more displays, **Window → Dual Screen** puts the player and tagging inspector on the primary display, and keeps search plus the media list on the other. **Primary Display** chooses which screen is primary. Closing the player window leaves dual-screen mode.

## Duplicates {#duplicates}

If the same photo or video exists more than once (RAW + JPEG, a copied folder, a second backup drive), RollTag groups them by content. The sidebar **Duplicates** badge is the number of groups you have not finished yet.

1. Click **Duplicates** in the sidebar, or press **⌘⇧D**.
2. Compare side by side: folder, warehouse, and an independent player on each side.
3. For each group, choose what to keep. Defaults:

- **A**: keep the left file
- **D**: keep the right file
- **S**: keep all in this group (treat them as separate)
- **Enter**: confirm — the others go to Trash
- **P**: fullscreen the selected side, then the same key or Esc returns to the comparison

If you pin folders first, only groups with at least one file in that scope are listed. The comparison still shows every copy in the group.

Trash only receives the copies you did not keep. Check the keeper before you confirm. Groups you skip stay in the list.

Only warehouses that are connected are listed. If a drive is unplugged or the warehouse is ejected in RollTag, its groups are hidden and left out of the sidebar badge; they come back, unchanged, when you plug it in or click **Reconnect**.

Temporary folders that macOS leaves behind when a save or export is interrupted (named like `DJI_0006_D.MP4.sb-1782638e-GrL5m8`, `(A Document Being Saved By …)`, or `.TemporaryItems`) are not scanned, so the copies inside no longer show up as duplicates. Clips indexed from such a folder before move to **Missing** after a rescan (⌘R), where you can delete the records. RollTag never deletes or moves those temporary files; clean them up in Finder if you want.

## Retouch review {#retouch}

An export from Lightroom or a phone editor often looks like an earlier photo, but the clock is hours later and GPS is gone. Camera originals are never treated as exports: file types HIF, HEIF, ARW, CR2, CR3, NEF, RAF, ORF, RW2, SRW, PEF, and camera file names starting with DJI_, DSC, _DSC, GOPR, GX0, GH0 or Sony clips like C0001. iPhone HEIC and IMG_ files are not on this list. If another device (another folder) shot something with GPS within 30 minutes, it does not count either: that is a camera original taken nearby (sea and sky shots often look alike). A phone edit saved back into the same folder mid-trip is still listed for you to confirm. **Retouch review** sits under Duplicates in Library. The badge is how many pairs you have not looked at yet.

1. Open **Retouch review**. The original is on the left, the likely export on the right, with time and place under each.
2. If it is a retouch, click **It's a retouch**: the warehouse copies the original’s capture time and GPS, and tags it Retouch. Original files are not changed.
3. If it is not the same shot, click **Not a retouch**. That pair leaves the list.

Pinned folders limit the list to pairs that touch those directories.

## Shortcuts {#shortcuts}

Common defaults (change them in Settings → Shortcuts; ⌘/ shows the full list):

- **Space**: play / pause
- **P**: fullscreen (again or Esc to leave)
- **[ / ]**: previous / next (in fullscreen also , / .)
- **Arrows or W A S D**: move to the neighboring tile (⇧ to extend the selection). Same keys in single- and dual-screen; they also work when the player window is in front
- **⌘A**: select all items in the current list (click a tile first; in the search field it still selects the text). Same when the dual-screen player window is in front
- **⌘+ / ⌘-**: larger / smaller font (also in Settings → Display)
- **⌘O**: add a warehouse
- **⌘R**: rescan
- **⌘E**: eject (or reconnect) the warehouse selected in the sidebar; the disk stays mounted (ignored while typing in a text field)
- **⌫ or ⌘⌫**: delete the itinerary selected in the sidebar (asks first; while typing in a text field it deletes text as usual)
- **⌘⌫** (grid focused): delete the **missing** records in the selection. Only RollTag's records go; no file is touched. Asks first for more than one
- **⌥⌘T**: AI-tag the selected video / photo
- **⌘⇧D**: duplicates
- **⌘,**: Settings
- **⌘/**: shortcut list

Help and View menus also open the shortcut list.

## Search tags {#search}

The search field at the top of the right pane only looks in **online, readable** warehouses.

- Search tags, filenames, folder names, and notes.
- Non-English words also match their English keywords (for example 海 also finds ocean).
- Add names and brands in Settings → Glossary.
- Click **Tagged** or a category (mood, place, custom, …) to see only clips that have that group.
- Pin folders first if you want the search limited to those directories.
- Drag matching tiles straight into your editor; you do not have to reveal them in Finder first.
- The grid is sorted by capture time, oldest first, by default. Change it with the sort button next to the search field.
- Files that were deleted or moved show up under **Missing** in the sidebar. Right-click a tile and choose **Delete from Library** (it reads **Delete N Records…** when several are selected), or select tiles, click in the grid, and press ⌘⌫. This deletes only RollTag's record (with its tags and notes). Files on disk are never touched. If the tile you right-click is in the selection, every missing item in the selection is deleted; items whose files still exist are skipped and have no delete option. Records in warehouses that are not connected are skipped too, and the status bar says how many. One record goes right away; for more than one RollTag asks "Delete N records?" first. Afterwards the next item is selected.

## AI tagging {#ai}

**AI descriptions and tags can be wrong**, so review them. Click a tag to remove it. Import never runs AI by itself.

1. Settings → AI (⌘,) — **Local AI** is the switch at the top (on by default). **Frames stay on this Mac and are not uploaded.** There are three choices: **Qwen3-VL 4B** (default, about 3.11 GB, steadier but slower), **Qwen3-VL 2B** (about 1.79 GB, faster, wrong more often) and **Apple Vision** (built in, nothing to download, only lists what it detects and writes no description). Qwen3-VL has to be downloaded first; an interrupted download can be resumed, and RollTag asks if you tag before it is there. You can also enter a Gemini or OpenAI key: it is only used when Local AI is off or Apple Vision fails. Keys live only in `~/rolltag/config.json` on this Mac. Do not share that file.
2. Select a **video or photo** (already tagged clips can be sent again). Audio, tiny, or unreadable files are skipped.
3. Click **AI Tag** on the right or press **⌥⌘T**. With Qwen3-VL, RollTag first shows how many items there are and about how long it takes; press **Start**. With Apple Vision or the cloud, press **Done** / Return afterwards to keep the tags, or **Cancel** / Esc to drop them.

Running AI again replaces the previous AI tags and keeps hand tags. Files with GPS get a place name written as tags first.

Tagging with Qwen3-VL:

- Each photo or video gets a one-sentence description, in Traditional Chinese and in English, and a few tags in Traditional Chinese. The description is in the panel on the right, marked **AI-generated**, and search finds words in it
- Common tags also get an English keyword from the built-in dictionary; the others stay in Chinese only.
- To do a whole folder, right-click a warehouse or folder in the sidebar and choose **Tag with On-Device AI…**
- While it runs you see the time left and can **Pause** or **Stop**. Run it again later and it skips what is done and continues with the rest. Turn on **Tag again** to redo finished items. Items tagged again with Apple Vision or the cloud since then count as not done
- If the warehouse folder is moved or deleted meanwhile, tagging stops. Put the folder back and run it again to continue
- Not happy? Press **Undo This Batch**, or later use the menu **Tag → Undo Last AI Tagging Batch…**. Tags you changed by hand since then are kept
- An item the model cannot describe is marked as failed. It gets no made-up tags and is not sent to the cloud
- Florence-2 and RAM++ from earlier versions are no longer used. If their files are still there, Settings → AI lists their size and lets you delete them

Models can live on an external SSD:

- In Settings → AI, press **Choose…** under **Model location**. If you pick a whole disk, RollTag uses a `RollTagModels` folder on it. **Restore Default** goes back to `~/rolltag/models`
- If models are already downloaded, RollTag asks whether to **Move** them or **Only Change Location**. Moving copies and checks them before removing the old ones, and takes unfinished downloads along; if it fails or you cancel, the models and the setting stay as they were
- Files in that folder that RollTag didn't download are never moved or deleted, even inside a model's own folder. After moving or deleting a model, RollTag tells you where they still are
- You can't choose a folder inside a warehouse, or one that contains a warehouse. The location also can't change during a download, a move or AI tagging
- If the disk isn't connected, RollTag names the disk to connect. There is no need to download again, and you can still tag with Apple Vision meanwhile

## Batch tagging {#batch}

Right-click sidebar **Untagged** or the grid → **AI Batch Tag**. Clips are done one by one and **kept immediately** — no confirm step for each — so check them afterwards.

- Sidebar Untagged batch: only files that **still have no tags**.
- To replace bad AI tags, select those clips in the grid and batch again.
- More than 10 files: **Stop** leaves what is already tagged and does not send the rest.

Later clips in a large batch may fail on quota even when the files are fine. Wait a few minutes and retry what is still untagged.

## Import and apply GPX {#gpx}

If a photo or video has no GPS in its header, you can fill coordinates from a GPX track (watch or phone). Coordinates go into the warehouse only. **Original files are not changed.**

1. Connect an online warehouse. **Warehouse → Import GPX…**, or right-click the warehouse / a folder. Choose a `.gpx` file.
2. The sidebar **GPX** section lists the imported track. Import does not write coordinates yet.
3. Right-click the warehouse root or a folder → **Apply GPX** and pick a track.
4. Photos and videos in that folder (and below) whose capture time falls in the track span appear under that GPX item.
5. Files with no GPS get interpolated coordinates. Header GPS is not overwritten, but those files can still appear in the list.

Right-click a warehouse or folder → **Fill in time offset…** to set years, days, hours, minutes, and seconds (plus or minus; default is zero). That difference is added to capture times in the folder before matching GPS or an itinerary. A more specific child folder wins if you apply a different track there. You can stop applying GPX on a folder. Audio is skipped.

## Itineraries and the map {#itinerary}

**Itineraries** sit under Warehouses in the sidebar. Right-click a warehouse or folder:

1. **Bring in GPX file…** copies a `.gpx` and fills missing photo/video coordinates from capture time. Header GPS is left alone. The new itinerary opens a map in the player pane.
2. **Create itinerary from timeline and GPS** groups GPS clips into stays. Clips without GPS show up in the list. A camera, drone, or Pocket 3 shot taken within 30 minutes of a phone shot with GPS is placed near it on the map as an orange guess. If the time sits in a stay, confirm “Was this taken here?” If it sits between two stays, look at the earlier or later stay on the map first, then confirm, or mark a place on the way. A confirmed place is saved in the warehouse and shows as “Confirmed in itinerary”; it stays after a reload and after you delete the itinerary.

The first time you open an itinerary, the map fits every clip with a place (including a guessed place from the timeline or GPX). After that, pan and zoom are remembered; leave and come back, and you get the same view. In dual-screen mode one display has the map and the other has the player. The map starts with the media list, and the primary display plays the photo or video you click. Press ⌘T to swap those two areas.

Pins are navy drops. Zoomed out, overlapping clips merge into a count; click the number to zoom in and split. At street scale the counts go away: each clip is its own pin with a filename. Shots stacked on the same table are fanned out so you can tell them apart. The selected pin shows a callout with a thumbnail. Dashed lines follow shooting time: straight on land, curved over sea. A jump that covers an impossible distance in a second or two is ignored.

Clips without GPS are matched to a stay. A restaurant video stays at the restaurant; it is not pulled to Sapporo just because the evening has GPS there. DJI filenames without a time zone are aligned to GPS photos from that day. An export that looks like an earlier photo, but is hours later, has no GPS, is not a camera original (by file type or camera file name), and has no GPS shot from another device within 30 minutes, can copy that photo’s time and place when you confirm, and is tagged Retouch. With a GPS shot nearby in time, it is placed there instead. Pairs you marked Not a retouch are not treated as retouches again. Original files are not changed. A file that only has 0,0 is treated as having no GPS.

Right-click an itinerary in the sidebar to **Rename** or **Delete Itinerary…**. You can also select it in the sidebar and press ⌫ or ⌘⌫, or use **Warehouse → Delete Itinerary…**. RollTag asks first. Only the itinerary goes away: photos and videos are not deleted, locations you already confirmed stay written, and the imported GPX stays.

Itineraries are saved in the warehouse. When the warehouse is offline (the drive is unplugged or ejected), its itineraries are dimmed like the warehouse, and the tooltip says the warehouse is offline. You can't open, rename, or delete them then; clicking one tells you which drive isn't connected. If the drive goes away while you are looking at one, the sidebar goes back to All. Plug it back in and they work again.

Pick a clip in the list and the map brings it into view: it stays put if the pin is already shown, zooms in if the pin is inside a count, and pans over if it is off screen. Clicking a pin on the map does not move the map. Double-click a photo or video pin and the media list below scrolls to it and selects it, so arrow keys, Space and P continue from there; if the search or a filter hides it, you get a note instead. Coordinates are stored in the warehouse only. Original files are not changed.

## Let Claude look things up (MCP) {#mcp}

Claude Desktop, Claude Code and other apps that speak MCP can look up your RollTag tags, search photos and videos, see thumbnails, and list duplicates and possible retouches. Read only: they cannot tag, move or delete anything. Off by default.

To connect:

1. Open Settings → AI Access (MCP) and turn on "Allow AI apps to read RollTag"
2. Under "Warehouses AI apps may read", turn on each warehouse you want to share
3. Claude Desktop: press Copy, paste into `~/Library/Application Support/Claude/claude_desktop_config.json` (if it already has mcpServers, add only the rolltag entry), then quit and reopen Claude Desktop
4. Claude Code: press Copy, run that line in Terminal, then start a new session
5. Ask, for example "Which videos with snow did I shoot in Hokkaido in October?" or "Which photos are duplicated?"

Good to know:

- RollTag has to be open while you ask. If it isn't, Claude says it can't connect; open RollTag and ask again, no need to restart Claude
- File names, folders, tags, notes, capture times and thumbnails that Claude reads are sent to its AI service. Original files are never provided
- Warehouses that are not shared, unplugged or ejected are invisible. Turning a switch off applies right away
- If a shared warehouse contains the folder of one that is not shared, that folder's files are withheld too. The same goes for a folder you removed from RollTag that still has its `.rolltag` inside
- If a query takes too long, Claude says RollTag didn't finish in time; ask it to narrow the search (one folder, a date range)
- GPS coordinates are withheld unless you turn on "Provide GPS locations". While it is off, tags that may contain a place name looked up from GPS are withheld too, including all free-text AI keywords (AI tags from the built-in categories are still shared); place names you typed, or that are in file names and notes, are still visible. Descriptions written by Local AI are shared too: the model only sees the picture, not the location, but it may repeat words from a sign
- Only thumbnails RollTag has already made are provided; a file that has never appeared in the grid may not have one yet
- If you move RollTag.app, copy the setup from Settings again
