"""Directory watcher that reports JPEGs arriving in or leaving a directory.

QFileSystemWatcher reports entries being created, renamed or removed, but
not a file growing, and a tethering app may create the JPEG first and stream
its bytes in afterwards. A new file is therefore held back and re-polled
until it looks complete, so the viewer never decodes half a photo.
"""

import os
import time
from pathlib import Path

from PySide6.QtCore import QFileSystemWatcher, QObject, QTimer, Signal

from winnow.core.scanner import scan_directory

POLL_INTERVAL_MS = 250

# How long a new file's size must hold still, in seconds, before it counts
# as complete: SETTLE_S when it already ends in the JPEG end-of-image
# marker, GIVE_UP_S when it does not (a camera may write trailing bytes
# after the marker).
SETTLE_S = 0.4
GIVE_UP_S = 2.0

_JPEG_EOI = b"\xff\xd9"


def _ends_with_eoi(path: Path) -> bool:
    try:
        with path.open("rb") as f:
            f.seek(-len(_JPEG_EOI), os.SEEK_END)
            return f.read() == _JPEG_EOI
    except OSError:
        return False


class DirectoryWatcher(QObject):
    """Watches one directory and reports complete JPEGs as they arrive.

    Signals:
        photos_added(list): Paths that just became complete, sorted by name.
        photos_removed(list): Known paths that are gone, sorted by name.
    """

    photos_added = Signal(list)
    photos_removed = Signal(list)

    def __init__(
        self, directory: Path, known: list[Path], parent: QObject | None = None
    ) -> None:
        """Start watching directory.

        Args:
            directory: The directory to watch.
            known: Photos already loaded; only changes from this set are
                reported.
            parent: Qt parent that owns the watcher.
        """
        super().__init__(parent)
        self._directory = directory
        self._known = set(known)
        # New files not yet complete: path -> (size, monotonic time the
        # size was first seen).
        self._pending: dict[Path, tuple[int, float]] = {}

        self._fs_watcher = QFileSystemWatcher([str(directory)], self)
        self._fs_watcher.directoryChanged.connect(self.rescan)

        self._poll = QTimer(self)
        self._poll.setInterval(POLL_INTERVAL_MS)
        self._poll.timeout.connect(self.rescan)

    def stop(self) -> None:
        """Stop reporting changes, e.g. before winnow deletes files itself."""
        self._fs_watcher.blockSignals(True)
        self._poll.stop()

    def rescan(self, *_args: object) -> None:
        """Compare the directory against the known photos and report changes."""
        try:
            present = set(scan_directory(self._directory))
        except OSError:
            return

        removed = sorted(self._known - present, key=lambda p: p.name)
        self._known -= set(removed)
        self._pending = {p: v for p, v in self._pending.items() if p in present}

        added = sorted(
            (p for p in present - self._known if self._is_complete(p)),
            key=lambda p: p.name,
        )
        self._known |= set(added)

        if self._pending:
            self._poll.start()
        else:
            self._poll.stop()

        if removed:
            self.photos_removed.emit(removed)
        if added:
            self.photos_added.emit(added)

    def _is_complete(self, path: Path) -> bool:
        """Record path's size and report whether it has stopped growing."""
        try:
            size = path.stat().st_size
        except OSError:
            self._pending.pop(path, None)
            return False
        now = time.monotonic()
        last_size, since = self._pending.get(path, (-1, now))
        if size != last_size:
            since = now
        held = now - since
        if size > 0 and (
            held >= GIVE_UP_S or (held >= SETTLE_S and _ends_with_eoi(path))
        ):
            self._pending.pop(path, None)
            return True
        self._pending[path] = (size, since)
        return False
