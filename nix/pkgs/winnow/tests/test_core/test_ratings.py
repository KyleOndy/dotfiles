"""Tests for XMP sidecar star ratings."""

import os

import pytest
from PIL import Image

from winnow.core.ratings import read_rating, sidecar_path, write_rating
from winnow.core.session import Session


@pytest.fixture
def photo(tmp_path):
    path = tmp_path / "DSCF1234.JPG"
    Image.new("RGB", (10, 10)).save(path)
    return path


def test_sidecar_shares_the_stem(photo):
    assert sidecar_path(photo) == photo.parent / "DSCF1234.xmp"


def test_unrated_photo_reads_zero(photo):
    assert read_rating(photo) == 0


def test_write_then_read_round_trips(photo):
    write_rating(photo, 4)

    assert read_rating(photo) == 4
    assert 'xmp:Rating="4"' in sidecar_path(photo).read_text()


def test_rewrite_replaces_the_rating(photo):
    write_rating(photo, 2)
    write_rating(photo, 5)

    assert read_rating(photo) == 5


def test_zero_removes_the_sidecar(photo):
    write_rating(photo, 3)
    write_rating(photo, 0)

    assert not sidecar_path(photo).exists()
    assert read_rating(photo) == 0


def test_clearing_an_unrated_photo_is_a_no_op(photo):
    write_rating(photo, 0)

    assert not sidecar_path(photo).exists()


@pytest.mark.parametrize("rating", [-1, 6])
def test_out_of_range_rating_is_rejected(photo, rating):
    with pytest.raises(ValueError):
        write_rating(photo, rating)
    assert not sidecar_path(photo).exists()


@pytest.mark.parametrize(
    "content",
    [
        "not xml at all",
        "<x/>",
        '<x xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="9"/>',
    ],
)
def test_unreadable_sidecar_reads_zero(photo, content):
    sidecar_path(photo).write_text(content)

    assert read_rating(photo) == 0


@pytest.mark.skipif(os.geteuid() == 0, reason="root ignores directory permissions")
def test_failed_write_leaves_no_temp_file(photo):
    write_rating(photo, 2)
    photo.parent.chmod(0o555)
    try:
        with pytest.raises(OSError):
            write_rating(photo, 4)
    finally:
        photo.parent.chmod(0o755)

    assert read_rating(photo) == 2
    assert sorted(p.name for p in photo.parent.iterdir()) == [
        "DSCF1234.JPG",
        "DSCF1234.xmp",
    ]


def test_session_loads_ratings_from_sidecars(photo):
    write_rating(photo, 3)
    session = Session(directory=photo.parent, images=[photo])

    session.load_ratings([photo])

    assert session.get_rating(photo) == 3


@pytest.mark.skipif(os.geteuid() == 0, reason="root ignores directory permissions")
def test_session_keeps_old_rating_when_write_fails(photo):
    session = Session(directory=photo.parent, images=[photo])
    session.set_rating(photo, 1)
    photo.parent.chmod(0o555)
    try:
        with pytest.raises(OSError):
            session.set_rating(photo, 5)
    finally:
        photo.parent.chmod(0o755)

    assert session.get_rating(photo) == 1


def test_deleting_a_photo_deletes_its_sidecar(photo, monkeypatch):
    session = Session(directory=photo.parent, images=[photo])
    session.set_rating(photo, 2)
    session.deletes.add(photo)
    monkeypatch.setattr(Session, "uses_trash", lambda self: False)

    assert session.count_sidecar_deletes() == 1
    assert session.delete_marked_files() == []
    assert not photo.exists()
    assert not sidecar_path(photo).exists()
