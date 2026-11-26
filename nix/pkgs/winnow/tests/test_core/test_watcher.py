"""Tests for the directory watcher's arrival and removal reporting."""

from types import SimpleNamespace

import pytest
from PIL import Image

from winnow.core import watcher as watcher_module
from winnow.core.watcher import GIVE_UP_S, SETTLE_S, DirectoryWatcher

# A poll never lands exactly on the threshold, and float clock arithmetic
# makes an exact step fall just short of it.
SETTLED = SETTLE_S + 0.05
GAVE_UP = GIVE_UP_S + 0.05


@pytest.fixture
def clock(monkeypatch):
    """A fake monotonic clock the test advances by hand."""
    now = [1000.0]
    monkeypatch.setattr(
        watcher_module, "time", SimpleNamespace(monotonic=lambda: now[0])
    )

    def advance(seconds):
        now[0] += seconds

    return advance


@pytest.fixture
def watched(tmp_path, qapp, clock):
    """A watcher over an empty directory that records what it reports."""
    watcher = DirectoryWatcher(tmp_path, [])
    events = {"added": [], "removed": []}
    watcher.photos_added.connect(events["added"].extend)
    watcher.photos_removed.connect(events["removed"].extend)
    yield watcher, events
    watcher.stop()


def save_jpeg(path):
    Image.new("RGB", (20, 20), color=(200, 0, 0)).save(path, "JPEG")
    return path


def test_new_jpeg_waits_until_its_size_settles(tmp_path, watched, clock):
    watcher, events = watched
    photo = save_jpeg(tmp_path / "DSCF0001.JPG")

    watcher.rescan()
    assert events["added"] == []

    clock(SETTLED)
    watcher.rescan()
    assert events["added"] == [photo]


def test_growing_file_restarts_the_settle_window(tmp_path, watched, clock):
    watcher, events = watched
    photo = save_jpeg(tmp_path / "DSCF0001.JPG")
    data = photo.read_bytes()
    photo.write_bytes(data[: len(data) // 2])

    watcher.rescan()
    clock(SETTLED)
    photo.write_bytes(data)
    watcher.rescan()
    assert events["added"] == []

    clock(SETTLED)
    watcher.rescan()
    assert events["added"] == [photo]


def test_file_without_end_marker_is_accepted_after_give_up(tmp_path, watched, clock):
    watcher, events = watched
    photo = save_jpeg(tmp_path / "DSCF0001.JPG")
    photo.write_bytes(photo.read_bytes()[:-2])

    watcher.rescan()
    clock(SETTLED)
    watcher.rescan()
    assert events["added"] == []

    clock(GAVE_UP)
    watcher.rescan()
    assert events["added"] == [photo]


def test_empty_file_is_never_reported(tmp_path, watched, clock):
    watcher, events = watched
    (tmp_path / "DSCF0001.JPG").touch()

    watcher.rescan()
    clock(GIVE_UP_S * 2)
    watcher.rescan()

    assert events["added"] == []


def test_pending_file_keeps_the_poll_running(tmp_path, watched, clock):
    watcher, _events = watched
    save_jpeg(tmp_path / "DSCF0001.JPG")

    watcher.rescan()
    assert watcher._poll.isActive()

    clock(SETTLED)
    watcher.rescan()
    assert not watcher._poll.isActive()


def test_batch_is_reported_sorted_by_name(tmp_path, watched, clock):
    watcher, events = watched
    later = save_jpeg(tmp_path / "DSCF0002.JPG")
    earlier = save_jpeg(tmp_path / "DSCF0001.JPG")

    watcher.rescan()
    clock(SETTLED)
    watcher.rescan()

    assert events["added"] == [earlier, later]


def test_known_photos_and_other_files_are_not_reported(tmp_path, qapp, clock):
    known = save_jpeg(tmp_path / "DSCF0001.JPG")
    watcher = DirectoryWatcher(tmp_path, [known])
    added = []
    watcher.photos_added.connect(added.extend)
    (tmp_path / "DSCF0001.xmp").write_text("<x/>")
    (tmp_path / "DSCF0001.RAF").write_bytes(b"raw")

    watcher.rescan()
    clock(GAVE_UP)
    watcher.rescan()
    watcher.stop()

    assert added == []


def test_removed_photo_is_reported_once(tmp_path, qapp, clock):
    photo = save_jpeg(tmp_path / "DSCF0001.JPG")
    watcher = DirectoryWatcher(tmp_path, [photo])
    removed = []
    watcher.photos_removed.connect(removed.extend)

    photo.unlink()
    watcher.rescan()
    watcher.rescan()
    watcher.stop()

    assert removed == [photo]


def test_file_event_reports_an_arrival(tmp_path, qapp, qtbot):
    """End to end on the real clock: the directory event starts the poll."""
    watcher = DirectoryWatcher(tmp_path, [])
    with qtbot.waitSignal(watcher.photos_added, timeout=5000) as blocker:
        photo = save_jpeg(tmp_path / "DSCF0001.JPG")
    watcher.stop()

    assert blocker.args == [[photo]]
