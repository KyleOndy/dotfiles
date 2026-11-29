"""Tests for the clipping paint."""

from PySide6.QtGui import QColor, QImage, QPixmap

from winnow.ui.exposure_panel import paint_clipping


def test_clipping_marks_blown_channels_and_true_black_only(qapp):
    colors = [(255, 255, 255), (255, 40, 0), (0, 0, 0), (230, 10, 0), (1, 1, 1)]
    image = QImage(len(colors), 1, QImage.Format.Format_RGB32)
    for x, rgb in enumerate(colors):
        image.setPixelColor(x, 0, QColor(*rgb))

    painted = paint_clipping(QPixmap.fromImage(image)).toImage()

    assert [painted.pixelColor(x, 0).getRgb()[:3] for x in range(len(colors))] == [
        (255, 0, 0),
        (255, 0, 0),
        (0, 0, 255),
        (230, 10, 0),
        (1, 1, 1),
    ]
