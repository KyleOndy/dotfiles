"""MainWindow for the Winnow photo culling application.

This module provides the main application window containing the viewing area
and thumbnail strip widgets, along with session state management.
"""

import sys
from pathlib import Path

from PySide6.QtCore import QTimer
from PySide6.QtGui import QCloseEvent
from PySide6.QtWidgets import (
    QLabel,
    QMainWindow,
    QMessageBox,
    QStatusBar,
    QVBoxLayout,
    QWidget,
)

from winnow.core.image_cache import ImageCache
from winnow.core.scanner import scan_directory
from winnow.core.session import Session
from winnow.core.thumbnailer import Thumbnailer
from winnow.core.watcher import DirectoryWatcher
from winnow.ui.help_overlay import HelpOverlay
from winnow.ui.keyboard_controller import KeyboardController
from winnow.ui.keymap import Mode, legend_text, mode_style
from winnow.ui.thumbnail_strip import ThumbnailStrip
from winnow.ui.viewing_area import ViewingArea


class MainWindow(QMainWindow):
    """Main application window for photo culling.

    This window serves as the primary container for the application, managing:
    - Session initialization and state
    - Layout of ViewingArea (top) and ThumbnailStrip (bottom)
    - Window lifecycle events (close handling)
    """

    def __init__(self, directory: Path, max_memory_mb: float = 8192.0) -> None:
        """Initialize the MainWindow with a photo directory.

        Scans the directory for JPEG files and initializes a new session.

        Args:
            directory: Path to the directory containing JPEG photos to cull.
            max_memory_mb: Soft memory budget (MB) for the full-resolution
                image cache - see ImageCache and the --max-memory CLI flag.
                This constructor default is a conservative fallback for
                direct construction; winnow.app computes the real default
                as a fraction of physical RAM.
        """
        super().__init__()

        self.max_memory_mb = max_memory_mb
        self.lights_out = False

        # Scan directory and initialize session
        images = scan_directory(directory)
        self.session = Session(directory=directory, images=images)
        self.session.load_ratings(images)

        # Create thumbnailer for generating thumbnails
        self.thumbnailer = Thumbnailer()

        # Set window properties
        self.setWindowTitle(f"Winnow - {directory.name}")
        self.resize(1200, 800)

        # Create central widget with vertical layout
        central_widget = QWidget()
        self.setCentralWidget(central_widget)
        layout = QVBoxLayout(central_widget)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.setSpacing(0)

        # Create and add widgets
        self.viewing_area = ViewingArea(self.session)
        self.thumbnail_strip = ThumbnailStrip(self.session, self.thumbnailer)

        # Connect signals
        self.thumbnail_strip.selection_changed.connect(self.viewing_area.set_images)
        # When displayed images change, refresh the memory usage readout
        self.viewing_area.current_images_changed.connect(self._refresh_memory_label)
        # Sync thumbnail selection when viewing area changes (e.g., auto-advance)
        self.viewing_area.current_images_changed.connect(
            self.thumbnail_strip.set_selection
        )

        layout.addWidget(self.viewing_area)
        layout.addWidget(self.thumbnail_strip)

        # Create status bar for displaying memory usage
        self._setup_status_bar()

        # Full-keymap cheat sheet, toggled with ?
        self.help_overlay = HelpOverlay(central_widget)

        # Keyboard-driven culling: shortcuts, marking pipeline, undo
        self.keyboard = KeyboardController(self)
        self.keyboard.mode_changed.connect(self._on_mode_changed)
        self._on_mode_changed(self.keyboard.mode)

        # Follow new arrivals: sitting on the newest photo (or on nothing)
        # jumps to each one; anywhere else, they are counted until G.
        self.newest: Path | None = images[-1] if images else None
        self._unseen = 0
        self.viewing_area.current_images_changed.connect(self._on_view_changed)
        self.watcher = DirectoryWatcher(directory, images, parent=self)
        self.watcher.photos_added.connect(self._on_photos_added)
        self.watcher.photos_removed.connect(self._on_photos_removed)

        # Initialize image cache after the window is shown. Deferred via
        # QTimer so the window paints first.
        QTimer.singleShot(0, self._start_image_loading)

    def _setup_status_bar(self) -> None:
        """Create the status bar: mode badge, key legend left, memory right."""
        status_bar = QStatusBar()
        self.setStatusBar(status_bar)

        # Colored SELECT/COMPARE/VISUAL badge; styled by _on_mode_changed
        # whenever the keyboard mode changes.
        self.mode_badge = QLabel()
        status_bar.addWidget(self.mode_badge)

        # Context-sensitive key legend; content set by _on_mode_changed
        # whenever the keyboard mode changes. Transient showMessage
        # notices ("pass complete") temporarily cover both and auto-restore.
        self.legend_label = QLabel()
        status_bar.addWidget(self.legend_label)

        # Count of arrivals not yet looked at; hidden while following.
        self.arrivals_label = QLabel()
        self.arrivals_label.setStyleSheet(
            "background-color: #FF9800; color: white; "
            "font-weight: bold; border-radius: 4px; padding: 1px 6px;"
        )
        self.arrivals_label.hide()
        status_bar.addPermanentWidget(self.arrivals_label)

        # Memory usage label (permanent widget on the right)
        self.memory_label = QLabel("Memory: 0 MB")
        status_bar.addPermanentWidget(self.memory_label)

    def _on_mode_changed(self, mode: Mode) -> None:
        """Refresh every mode-driven presentation: badge, legend, frame.

        Args:
            mode: The mode to reflect in the UI.
        """
        # Lights-out is single view only, and stays off after a comparison.
        if mode is not Mode.SINGLE and self.lights_out:
            self.set_lights_out(False)
        self.legend_label.setText(legend_text(mode))
        style = mode_style(mode)
        self.mode_badge.setText(f" {style.label} ")
        self.mode_badge.setStyleSheet(
            f"background-color: {style.color}; color: white; "
            "font-weight: bold; border-radius: 4px; padding: 1px 6px;"
        )
        self.viewing_area.set_mode_frame(mode)

    def set_lights_out(self, on: bool) -> None:
        """Show only the photo, on black: no strip, status bar or overlays.

        Args:
            on: True for lights-out, False for the normal view.
        """
        self.lights_out = on
        self.thumbnail_strip.setVisible(not on)
        self.statusBar().setVisible(not on)
        self.viewing_area.set_lights_out(on)
        if not on and self.session.selected:
            # Arrivals may have joined the strip while it was hidden.
            self.thumbnail_strip.scroll_to_path(self.session.selected[0])

    def toggle_full_screen(self) -> None:
        if self.isFullScreen():
            self.showNormal()
        else:
            self.showFullScreen()

    def start_tethered(self) -> None:
        """Open full screen in lights-out with the histogram, on the newest photo."""
        self.set_lights_out(True)
        self.viewing_area.set_show_exposure(True)
        self.showFullScreen()
        # Queued behind _start_image_loading, so the photo decodes on the
        # cache's workers rather than synchronously on the UI thread.
        QTimer.singleShot(0, self._show_newest)

    def _show_newest(self) -> None:
        if self.newest is not None:
            self.thumbnail_strip.handle_thumbnail_click(
                self.newest, ctrl_pressed=False, shift_pressed=False
            )

    def _is_following(self) -> bool:
        """Whether the view tracks new arrivals: single view on the newest
        photo, or nothing displayed at all."""
        if self.keyboard.mode is not Mode.SINGLE:
            return False
        displayed = [w.path for w in self.viewing_area.image_widgets]
        return not displayed or displayed == [self.newest]

    def _on_photos_added(self, paths: list[Path]) -> None:
        """Take in arrivals, then jump to the newest or count them."""
        following = self._is_following()
        self.session.add_images(paths)
        self.thumbnail_strip.add_photos(paths)
        self.newest = paths[-1]
        if following and self.newest in self.session.filtered_images():
            self.thumbnail_strip.handle_thumbnail_click(
                self.newest, ctrl_pressed=False, shift_pressed=False
            )
        else:
            self._unseen += len(paths)
            self._refresh_arrivals()

    def _on_photos_removed(self, paths: list[Path]) -> None:
        """Forget photos deleted from disk and keep something on screen."""
        gone = set(paths)
        displayed = [w.path for w in self.viewing_area.image_widgets]
        visible = self.session.filtered_images()
        landing = None
        if displayed and gone.issuperset(displayed) and displayed[0] in visible:
            start = visible.index(displayed[0])
            after = [p for p in visible[start:] if p not in gone]
            before = [p for p in visible[:start] if p not in gone]
            landing = after[0] if after else (before[-1] if before else None)

        self.session.remove_images(paths)
        self.thumbnail_strip.remove_photos(paths)
        if self.newest in gone:
            self.newest = self.session.images[-1] if self.session.images else None

        kept = [p for p in displayed if p not in gone]
        if kept == displayed:
            return
        if kept:
            self.viewing_area.set_images(kept)
        elif landing is not None:
            self.thumbnail_strip.handle_thumbnail_click(
                landing, ctrl_pressed=False, shift_pressed=False
            )
        else:
            self.viewing_area.set_images([])

    def _on_view_changed(self, paths: list) -> None:
        """Reaching the newest photo clears the arrivals count."""
        if self._unseen and paths == [self.newest]:
            self._unseen = 0
            self._refresh_arrivals()

    def _refresh_arrivals(self) -> None:
        self.arrivals_label.setText(f"{self._unseen} new · G")
        self.arrivals_label.setVisible(self._unseen > 0)

    def _start_image_loading(self) -> None:
        """Create the bounded image cache once the window is visible.

        The cache holds every image decoded so far, up to max_memory_mb,
        evicting least-recently-used entries once over budget (see
        ImageCache) - there is no bulk preload, but there's no eager
        eviction either, so revisiting a photo is a cache hit.
        """
        # Skip if there are no images
        if not self.session.images:
            return

        # Skip in test environments, which never show the window. Tests then
        # run without a cache, using ImageWidget's synchronous on-demand
        # decode instead - this keeps test behavior simple and deterministic.
        if not self.isVisible():
            return

        self.session.image_cache = ImageCache(
            max_threads=6, max_memory_mb=self.max_memory_mb, parent=self
        )
        self.session.image_cache.image_ready.connect(self._refresh_memory_label)
        self.session.image_cache.image_ready.connect(self.viewing_area.on_image_ready)
        self.session.image_cache.load_failed.connect(
            self.viewing_area.on_image_load_failed
        )

    def _refresh_memory_label(self, *_args: object) -> None:
        """Update the status bar's memory usage readout from the cache.

        Connected to both ImageCache.image_ready (Path) and
        ViewingArea.current_images_changed (list) - accepts and ignores
        whatever argument the sender passes, since only the current memory
        total matters here.
        """
        if self.session.image_cache is not None:
            memory_mb = self.session.image_cache.get_memory_usage_mb()
            self.memory_label.setText(f"Memory: {memory_mb:.1f} MB")

    def resizeEvent(self, event) -> None:  # noqa: N802, ANN001
        """Keep the help overlay covering the central area on resize."""
        super().resizeEvent(event)
        if self.help_overlay.isVisible():
            self.help_overlay.setGeometry(self.centralWidget().rect())

    def closeEvent(self, event: QCloseEvent) -> None:  # noqa: N802
        """Handle window close with a quit confirmation when marks exist.

        Any mark - keeper or delete - triggers the confirmation, because
        the session is ephemeral: keeper and other non-delete marks are
        always lost on quit. Pending deletes are only applied if the user
        picks Yes; Discard quits without touching disk; No keeps the
        window open. A session with no marks closes silently.

        On an accepted close, background image and thumbnail loading are
        stopped and drained before teardown or file deletion - a worker
        thread emitting into an ImageCache or Thumbnailer mid-teardown
        would otherwise fire into an object being deleted.

        Args:
            event: The close event to accept or ignore.
        """
        keeper_count = len(self.session.keepers)
        delete_count = self.session.count_deletes()
        raw_count = self.session.count_raw_deletes()
        sidecar_count = self.session.count_sidecar_deletes()

        apply_deletes = True
        if keeper_count > 0 or delete_count > 0:
            extras = [
                text
                for count, text in (
                    (raw_count, f"+{raw_count} RAW"),
                    (sidecar_count, f"+{sidecar_count} ratings"),
                )
                if count > 0
            ]
            delete_text = f"{delete_count} deletes" + (
                f" ({', '.join(extras)})" if extras else ""
            )
            delete_action = (
                "moves the marked photos to the Trash"
                if self.session.uses_trash()
                else "permanently deletes the marked photos"
            )
            reply = QMessageBox.question(
                self,
                "Confirm Quit",
                f"{keeper_count} keepers, {delete_text} marked. "
                f"Yes {delete_action} and quits; Discard quits "
                "without deleting anything; other marks are lost either way.",
                QMessageBox.StandardButton.Yes
                | QMessageBox.StandardButton.Discard
                | QMessageBox.StandardButton.No,
                QMessageBox.StandardButton.No,  # Default to No for safety
            )
            if reply == QMessageBox.StandardButton.No:
                event.ignore()
                return
            apply_deletes = reply == QMessageBox.StandardButton.Yes

        # Stop watching and background image loading, and wait for
        # in-flight decodes to finish, before any further teardown or file
        # deletion below.
        self.watcher.stop()
        if self.session.image_cache is not None:
            self.session.image_cache.shutdown()
        self.thumbnailer.shutdown()

        if delete_count > 0 and apply_deletes:
            # Attempt deletion
            failed = self.session.delete_marked_files()

            if failed:
                for path in failed:
                    print(f"Failed to delete: {path}", file=sys.stderr)
                # A GUI launch has no visible stderr.
                names = "\n".join(p.name for p in failed[:20])
                more = f"\n...and {len(failed) - 20} more" if len(failed) > 20 else ""
                QMessageBox.warning(
                    self,
                    "Delete Failed",
                    f"{len(failed)} files were not deleted:\n{names}{more}",
                )

        event.accept()
