"""Session state management module.

This module provides the core state management for photo culling sessions,
including photo status tracking and session state.
"""

import bisect
import sys
from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path

from PySide6.QtCore import QStorageInfo
from PySide6.QtGui import QPixmap
from send2trash import send2trash

from winnow.core.exposure import Exposure
from winnow.core.image_cache import ImageCache
from winnow.core.ratings import read_rating, sidecar_path, write_rating

# macOS network filesystem types, as statfs(2) reports them in f_fstypename.
NETWORK_FILESYSTEMS = frozenset({"smbfs", "nfs", "afpfs", "webdav"})

# RAW extensions whose sibling file should be deleted alongside a JPEG.
# Fuji writes uppercase .RAF; both cases are checked since some filesystems
# (ext4, most Linux) are case-sensitive. Extend this tuple to support other
# RAW formats.
RAW_EXTENSIONS = (".raf",)


def raw_siblings(jpeg_path: Path) -> list[Path]:
    """Find sibling RAW files for a JPEG, matched by filename stem.

    Fuji (and similar RAW+JPEG workflows) write a RAW file alongside the JPEG
    under the same base name in the same directory, e.g. DSCF1234.JPG next to
    DSCF1234.RAF. This checks both lowercase and uppercase forms of each known
    RAW extension and returns the ones that actually exist on disk.

    On a case-insensitive filesystem (e.g. macOS's default APFS), the
    lowercase and uppercase candidates for a given extension both exist and
    refer to the same on-disk file, so a naive existence check would return
    it twice - and later delete it twice. Results are deduped with
    Path.samefile() (device + inode comparison), which correctly identifies
    "same file on disk" regardless of *why* two path strings collide (case
    folding, a hard link, a bind mount, etc.), unlike comparing resolved path
    strings, which wouldn't reliably collapse a same-file-different-case pair.

    Args:
        jpeg_path: Path to the JPEG file to find RAW siblings for.

    Returns:
        List of existing sibling RAW paths (possibly empty), deduped.
    """
    siblings: list[Path] = []
    for ext in RAW_EXTENSIONS:
        for candidate_ext in (ext, ext.upper()):
            candidate = jpeg_path.with_suffix(candidate_ext)
            if not candidate.exists():
                continue
            if any(candidate.samefile(existing) for existing in siblings):
                continue
            siblings.append(candidate)
    return siblings


class PhotoStatus(Enum):
    """Enumeration of possible photo states during culling.

    Each photo can be in one of three states:
    - UNMARKED: Photo has not been evaluated yet (default state)
    - KEEPER: Photo has been marked as a keeper to retain
    - DELETE: Photo has been marked for deletion
    """

    UNMARKED = "unmarked"
    KEEPER = "keeper"
    DELETE = "delete"


@dataclass
class Session:
    """All session state. Only star ratings persist between runs.

    This is the central state management for the photo culling application.
    It tracks all photos in the directory, their status (keeper/delete/unmarked),
    star ratings, selection state, filter settings, and cached thumbnails.
    """

    directory: Path
    images: list[Path]

    # Photo status tracking
    keepers: set[Path] = field(default_factory=set)
    deletes: set[Path] = field(default_factory=set)

    # Star ratings (1-5) mirrored from each photo's XMP sidecar. An unrated
    # photo has no entry.
    ratings: dict[Path, int] = field(default_factory=dict)

    # UI state
    selected: list[Path] = field(default_factory=list)

    # Filter state
    show_unmarked: bool = True
    show_keepers: bool = True
    show_deletes: bool = False  # Hide deleted photos by default

    # Thumbnail cache (in-memory only)
    thumbnails: dict[Path, QPixmap] = field(default_factory=dict)

    # Full-resolution image cache
    image_cache: ImageCache | None = None

    def get_status(self, path: Path) -> PhotoStatus:
        """Get the status of a photo.

        Args:
            path: Path to the photo file.

        Returns:
            PhotoStatus enum value (DELETE, KEEPER, or UNMARKED).
        """
        if path in self.deletes:
            return PhotoStatus.DELETE
        if path in self.keepers:
            return PhotoStatus.KEEPER
        return PhotoStatus.UNMARKED

    def set_status(self, path: Path, status: PhotoStatus) -> None:
        """Set the status of a photo.

        Removes the photo from other status sets and adds it to the
        appropriate set based on the new status.

        Args:
            path: Path to the photo file.
            status: New status to set (KEEPER, DELETE, or UNMARKED).
        """
        # Remove from other sets
        self.keepers.discard(path)
        self.deletes.discard(path)

        # Add to appropriate set
        if status == PhotoStatus.KEEPER:
            self.keepers.add(path)
        elif status == PhotoStatus.DELETE:
            self.deletes.add(path)

    def add_images(self, paths: list[Path]) -> None:
        """Insert newly arrived photos in filename order and read their ratings."""
        for path in paths:
            bisect.insort(self.images, path, key=lambda p: p.name)
        self.load_ratings(paths)

    def remove_images(self, paths: list[Path]) -> None:
        """Forget photos that are gone from disk, along with their state."""
        gone = set(paths)
        self.images[:] = [p for p in self.images if p not in gone]
        self.selected[:] = [p for p in self.selected if p not in gone]
        self.keepers -= gone
        self.deletes -= gone
        for path in gone:
            self.ratings.pop(path, None)
            self.thumbnails.pop(path, None)

    def load_ratings(self, paths: list[Path]) -> None:
        """Read the star ratings of paths from their sidecars."""
        for path in paths:
            rating = read_rating(path)
            if rating:
                self.ratings[path] = rating
            else:
                self.ratings.pop(path, None)

    def get_rating(self, path: Path) -> int:
        """Return a photo's star rating, 0 when unrated."""
        return self.ratings.get(path, 0)

    def set_rating(self, path: Path, rating: int) -> None:
        """Write a photo's star rating to its sidecar, then record it.

        Args:
            path: Path to the photo file.
            rating: 1-5, or 0 to clear.

        Raises:
            OSError: If the sidecar cannot be written; the session keeps the
                old rating, so the display never claims a rating the disk
                does not hold.
        """
        write_rating(path, rating)
        if rating:
            self.ratings[path] = rating
        else:
            self.ratings.pop(path, None)

    def filtered_images(self) -> list[Path]:
        """Return images matching current filter settings.

        Filters the images list based on show_unmarked, show_keepers,
        and show_deletes flags, preserving the original order.

        Returns:
            List of Path objects for photos matching filter criteria.
        """
        result = []
        for img in self.images:
            status = self.get_status(img)

            if status == PhotoStatus.DELETE and not self.show_deletes:
                continue
            if status == PhotoStatus.KEEPER and not self.show_keepers:
                continue
            if status == PhotoStatus.UNMARKED and not self.show_unmarked:
                continue

            result.append(img)

        return result

    def count_deletes(self) -> int:
        """Count photos marked for deletion.

        Returns:
            Number of photos in the deletes set.
        """
        return len(self.deletes)

    def uses_trash(self) -> bool:
        """Whether deleting sends files to the Trash rather than unlinking them.

        Only on macOS, and only off a network volume. send2trash's ctypes
        backend cannot find a Trash on one (smbfs raises "Directory not
        found"), so a cull there would delete nothing. Files on a network
        volume are unlinked instead, and recovery is whatever the server
        keeps.

        Returns:
            True if delete_marked_files() will use send2trash.
        """
        if sys.platform != "darwin":
            return False
        fs_type = bytes(QStorageInfo(str(self.directory)).fileSystemType()).decode()
        return fs_type not in NETWORK_FILESYSTEMS

    def delete_marked_files(self) -> list[Path]:
        """Delete all files marked for deletion, with RAW siblings and sidecars.

        Attempts to delete each file in the deletes set and, for each, any
        sibling RAW file found by raw_siblings() and its rating sidecar. If a
        file cannot be deleted (permission error, file not found, etc.), it
        is skipped and added to the failed list. A JPEG that fails keeps its
        RAW siblings and sidecar, which are reported as failed too, so a
        surviving JPEG never loses its RAW. The session state is not
        modified.

        Where uses_trash() holds, files are sent to the Trash (recoverable
        from Finder), since that's the platform's native expectation.
        Elsewhere, files are unlinked permanently.

        Returns:
            List of paths that failed to delete (empty if all succeeded).
        """
        trash = self.uses_trash()
        failed = []
        for path in self.deletes:
            siblings = raw_siblings(path)
            if sidecar_path(path).exists():
                siblings.append(sidecar_path(path))
            for target in (path, *siblings):
                try:
                    if trash:
                        send2trash(target)
                    else:
                        target.unlink()
                except OSError:
                    failed.append(target)
                    if target == path:
                        failed.extend(siblings)
                        break
        return failed

    def count_raw_deletes(self) -> int:
        """Count RAW sibling files that will be deleted alongside marked photos.

        Returns:
            Total number of existing RAW siblings across all marked deletes.
        """
        return sum(len(raw_siblings(path)) for path in self.deletes)

    def count_sidecar_deletes(self) -> int:
        """Count rating sidecars that will be deleted alongside marked photos."""
        return sum(sidecar_path(path).exists() for path in self.deletes)

    def get_full_image(self, path: Path) -> QPixmap | None:
        """Get full-resolution image from cache.

        Args:
            path: Path to the image file.

        Returns:
            Cached QPixmap if available, None otherwise.
        """
        if self.image_cache is None:
            return None
        return self.image_cache.get(path)

    def get_exposure(self, path: Path) -> Exposure | None:
        """Get the exposure measured when path's full image was cached."""
        if self.image_cache is None:
            return None
        return self.image_cache.get_exposure(path)
