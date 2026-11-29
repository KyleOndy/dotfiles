# winnow

**winnow:** _verb_, to separate the good from the chaff

Fast photo viewer for culling. Compare multiple photos side-by-side
with synchronized zoom and pan. Star, filter, and quickly separate keepers
from rejects. Built for batch culling JPEGs without the weight of a full DAM.

```
winnow /path/to/photos
```

winnow watches the directory, so it doubles as a viewer for a tethered
shoot. A new JPEG joins the strip once it stops growing. On the newest
photo, or with nothing on screen, each arrival is shown as it lands, at
the current zoom. Anywhere else the view stays put, the status bar counts
the arrivals, and `G` jumps to the newest and resumes following. A JPEG
deleted from disk drops out of the strip.

`winnow --tether DIR` starts full screen in lights-out on the newest
photo, with the histogram showing, creating DIR if the tether app has not
made it yet. Lights-out (`o`) shows only the photo on black: no strip,
status bar or overlays, though every key still works. It is single view
only, so starting a comparison turns it off.

`i` shows each photo's shutter, aperture, ISO and exposure compensation
over its luminance and red, green and blue histograms. `w` paints any
pixel with a channel at 255 red and pure black (all three at 0) blue. Both
are measured on the camera JPEG, which clips highlights before the raw data
does, so the RAF can still hold some of what shows red. RawDigger measured
a JPEG-based warning firing
[about half a stop early](https://www.rawdigger.com/howtouse/beware-histogram)
on one camera, though nobody has published an X-T5 figure. `i` and `w`
work in every view and in lights-out, and stay on across photos until
pressed again.

Marks are in-memory and ephemeral: no config files, no thumbnail cache.
Star ratings are the one thing that persists. Each is written the moment
you press the key, to an XMP sidecar named for the photo's stem
(`DSCF1234.xmp`, holding `xmp:Rating`), so it also covers the `.RAF` that
lands beside the JPEG later. winnow owns these sidecars outright: it
rewrites the whole file and removes it when a rating is cleared.

Deletion is two-phase: mark in-app (undoable), confirm and delete on quit,
so a stray keystroke can't lose a whole cull pass. Deleting a JPEG also
deletes its `.RAF` sibling (same stem, either case) and its sidecar, and the
quit dialog counts those.

On macOS, deleted files go to the Trash, except on a network volume (SMB,
NFS, AFP, WebDAV), where send2trash cannot reach a Trash and files are
unlinked permanently. The quit dialog says which one Yes will do. On Linux,
deletion is always permanent.

Linux and macOS, JPEG only (`.jpg`/`.jpeg` in the top level of the directory,
not subdirectories). A few hundred photos per directory is the sweet spot;
comparisons top out around 5 photos before things degrade.
`--max-memory MB` caps the full-resolution image cache (default 50% of
physical RAM).

## Keys

The whole cull loop is keyboard-driven. The status bar shows the keys for
the current context; press `?` in the app for the full map.

| Key               | Action                                                                                     |
| ----------------- | ------------------------------------------------------------------------------------------ |
| h / l (or arrows) | previous / next photo                                                                      |
| Space             | mark keeper and advance                                                                    |
| x                 | mark delete and advance                                                                    |
| c                 | clear mark                                                                                 |
| 1-5               | star rating, in single view; the same number again clears it                               |
| u / Ctrl+r        | undo / redo a mark                                                                         |
| v                 | visual mode: h/l grow a comparison span, Space/x/c mark it all, Enter commits, Esc cancels |
| h/l/j/k, 1-9      | move or jump the focus ring in a comparison                                                |
| Esc               | leave comparison for the focused photo                                                     |
| gg / G            | first / newest photo; G also resumes following new arrivals                                |
| tu / tk / td      | toggle unmarked / keepers / deletes in the strip                                           |
| - / = / 0 / f     | zoom out / in / 100% / fit                                                                 |
| o                 | lights-out, in single view                                                                 |
| F                 | toggle full screen                                                                         |
| i                 | histogram and exposure settings                                                            |
| w                 | clipping: blown highlights red, crushed shadows blue                                       |
| Shift+h/j/k/l     | pan the view                                                                               |
| Ctrl+h/j/k/l      | nudge the focused tile to align a mismatched shot                                          |
| Ctrl+0            | reset the focused tile's alignment                                                         |
| ?                 | key map overlay                                                                            |
| q                 | quit (confirms when marks exist)                                                           |

Selecting one photo shows the single-image view; selecting 2+ switches to
an automatic comparison grid with synchronized zoom/pan. Marking a
comparison tile as delete drops it from the grid; the last tile standing
collapses back to single view.

## Non-goals

Persistent state beyond star ratings, thumbnail caching to disk, RAW
support, editing, metadata beyond keeper/delete and stars, catalogs, export,
cloud sync, video, printing. This is a culling tool, not a DAM.

## Structure

`src/winnow/core/` is the logic below the widgets (scanner, session state,
ratings sidecars, directory watcher, thumbnailer, LRU image cache, undo
stack), unit-tested on its own. Only the scanner and ratings are free of
Qt; the session, watcher, thumbnailer and image cache use PySide6's QtCore
and QtGui (pixmaps, worker threads, file watching) but no widgets, and the undo stack imports the session. `src/winnow/ui/` is the Qt/PySide6 layer (main
window, thumbnail strip, viewing area, image widget, keyboard controller)
that drives it.

Thumbnailing and full-resolution decode both run on `QThreadPool` worker
threads, off the UI thread, to keep navigation responsive.

## Development

```
nix develop .#winnow
pytest          # unit + pytest-qt UI tests, runs headless via QT_QPA_PLATFORM=offscreen
ruff check .
ruff format .
```

Run pytest on the platform you are changing. Deletion routes through
send2trash on a local macOS volume and `Path.unlink` elsewhere, Qt's
Ctrl/Cmd swap is disabled only on macOS, and APFS is case-insensitive by
default, so a green suite on one platform says nothing about the other.
Two tests skip themselves on a case-insensitive filesystem.
