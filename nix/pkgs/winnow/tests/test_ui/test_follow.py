"""Tests for following photos as they arrive in the watched directory."""

import pytest
from PIL import Image
from PySide6.QtCore import QCoreApplication, QEvent, Qt

from test_ui.test_keyboard_shortcuts import displayed, press
from winnow.core.ratings import write_rating
from winnow.ui.main_window import MainWindow


def save_jpeg(path):
    Image.new("RGB", (40, 40), color=(0, 120, 0)).save(path, "JPEG")
    return path


@pytest.fixture
def shoot_dir(tmp_path):
    for n in (1, 2, 3):
        save_jpeg(tmp_path / f"DSCF000{n}.JPG")
    return tmp_path


@pytest.fixture
def win(shoot_dir, qtbot, monkeypatch):
    """An active window over shoot_dir; arrivals are fed in by hand."""
    monkeypatch.setattr(MainWindow, "_start_image_loading", lambda self: None)
    window = MainWindow(shoot_dir)
    window.watcher.stop()
    window.show()
    window.activateWindow()
    qtbot.waitUntil(window.isActiveWindow)
    yield window
    window.session.keepers.clear()
    window.session.deletes.clear()
    window.close()
    window.deleteLater()
    QCoreApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
    QCoreApplication.processEvents()


def show(window, name):
    path = window.session.directory / name
    window.thumbnail_strip.handle_thumbnail_click(
        path, ctrl_pressed=False, shift_pressed=False
    )
    return path


def arrive(window, *names):
    paths = [save_jpeg(window.session.directory / name) for name in names]
    window._on_photos_added(paths)
    return paths


def strip_paths(window):
    return [w.path for w in window.thumbnail_strip.thumbnail_widgets]


def test_on_newest_photo_jumps_to_arrival(win):
    show(win, "DSCF0003.JPG")

    (new,) = arrive(win, "DSCF0004.JPG")

    assert displayed(win) == [new]
    assert win.arrivals_label.isHidden()


def test_arrival_scrolls_the_strip_to_the_end(win):
    win.resize(400, 600)
    show(win, "DSCF0003.JPG")

    for n in range(4, 20):
        arrive(win, f"DSCF{n:04d}.JPG")

    bar = win.thumbnail_strip.scroll_area.horizontalScrollBar()
    assert bar.maximum() > 0
    assert bar.value() == bar.maximum()


def test_follow_continues_across_arrivals(win):
    show(win, "DSCF0003.JPG")

    arrive(win, "DSCF0004.JPG")
    (newer,) = arrive(win, "DSCF0005.JPG")

    assert displayed(win) == [newer]


def test_burst_lands_on_its_last_photo(win):
    show(win, "DSCF0003.JPG")

    paths = arrive(win, "DSCF0004.JPG", "DSCF0005.JPG", "DSCF0006.JPG")

    assert displayed(win) == [paths[-1]]


def test_empty_view_shows_the_arrival(win):
    (new,) = arrive(win, "DSCF0004.JPG")

    assert displayed(win) == [new]


def test_older_photo_stays_put_and_counts(win):
    older = show(win, "DSCF0001.JPG")

    arrive(win, "DSCF0004.JPG", "DSCF0005.JPG")

    assert displayed(win) == [older]
    assert win.arrivals_label.text() == "2 new · G"
    assert not win.arrivals_label.isHidden()


def test_g_jumps_to_newest_and_resumes_following(win, qtbot):
    show(win, "DSCF0001.JPG")
    (new,) = arrive(win, "DSCF0004.JPG")

    press(qtbot, win, Qt.Key_G, Qt.KeyboardModifier.ShiftModifier)

    assert displayed(win) == [new]
    assert win.arrivals_label.isHidden()
    (newer,) = arrive(win, "DSCF0005.JPG")
    assert displayed(win) == [newer]


def test_reaching_newest_by_navigation_clears_count(win, qtbot):
    show(win, "DSCF0003.JPG")
    press(qtbot, win, Qt.Key_H)
    arrive(win, "DSCF0004.JPG")

    press(qtbot, win, Qt.Key_L)
    press(qtbot, win, Qt.Key_L)

    assert win.arrivals_label.isHidden()


def test_counter_wrap_still_follows_the_arrival(win, qtbot):
    """DSCF9999 then DSCF0001: the newest sorts first but is still followed."""
    last = save_jpeg(win.session.directory / "DSCF9999.JPG")
    win._on_photos_added([last])
    show(win, "DSCF9999.JPG")

    (wrapped,) = arrive(win, "DSCF0000.JPG")

    assert displayed(win) == [wrapped]
    assert strip_paths(win)[0] == wrapped

    press(qtbot, win, Qt.Key_H)
    press(qtbot, win, Qt.Key_G, Qt.KeyboardModifier.ShiftModifier)
    assert displayed(win) == [wrapped]


def test_comparison_is_not_interrupted(win):
    pair = [
        win.session.directory / "DSCF0002.JPG",
        win.session.directory / "DSCF0003.JPG",
    ]
    win.viewing_area.set_images(pair)

    arrive(win, "DSCF0004.JPG")

    assert displayed(win) == pair
    assert win.arrivals_label.text() == "1 new · G"


def test_arrival_hidden_by_filter_is_counted(win):
    show(win, "DSCF0003.JPG")
    win.thumbnail_strip.unmarked_btn.click()

    (new,) = arrive(win, "DSCF0004.JPG")

    assert new not in displayed(win)
    assert new not in strip_paths(win)
    assert win.arrivals_label.text() == "1 new · G"


def test_arrival_joins_the_strip_in_name_order(win):
    arrive(win, "DSCF0002a.JPG")

    names = [p.name for p in strip_paths(win)]
    assert names == sorted(names)
    assert strip_paths(win) == win.session.filtered_images()


def test_arrival_with_a_sidecar_shows_its_rating(win):
    path = win.session.directory / "DSCF0004.JPG"
    save_jpeg(path)
    write_rating(path, 4)

    win._on_photos_added([path])

    assert win.session.get_rating(path) == 4
    assert win.thumbnail_strip._widgets[path].stars.text() == "★★★★"


def test_removed_photo_on_screen_moves_to_the_next(win):
    shown = show(win, "DSCF0002.JPG")
    shown.unlink()

    win._on_photos_removed([shown])

    assert displayed(win) == [win.session.directory / "DSCF0003.JPG"]
    assert shown not in win.session.images
    assert shown not in strip_paths(win)


def test_removed_last_photo_falls_back_to_previous(win):
    shown = show(win, "DSCF0003.JPG")
    shown.unlink()

    win._on_photos_removed([shown])

    assert displayed(win) == [win.session.directory / "DSCF0002.JPG"]
    assert win.newest == win.session.directory / "DSCF0002.JPG"


def test_removed_photo_off_screen_leaves_the_view(win):
    shown = show(win, "DSCF0001.JPG")
    gone = win.session.directory / "DSCF0003.JPG"
    gone.unlink()

    win._on_photos_removed([gone])

    assert displayed(win) == [shown]
    assert gone not in strip_paths(win)


def test_real_arrival_is_followed(shoot_dir, qtbot, monkeypatch):
    """End to end: a file written to disk shows up on screen by itself."""
    monkeypatch.setattr(MainWindow, "_start_image_loading", lambda self: None)
    window = MainWindow(shoot_dir)
    window.show()
    show(window, "DSCF0003.JPG")

    new = save_jpeg(shoot_dir / "DSCF0004.JPG")

    qtbot.waitUntil(lambda: displayed(window) == [new], timeout=5000)
    window.close()
