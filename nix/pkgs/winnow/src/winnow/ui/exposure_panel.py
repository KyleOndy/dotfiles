"""Exposure aids drawn over a photo: the histogram panel and clipping paint."""

import math

from PIL import Image, ImageChops
from PySide6.QtCore import QRectF, Qt
from PySide6.QtGui import QColor, QFont, QImage, QPainter, QPainterPath, QPixmap
from PySide6.QtWidgets import QWidget

from winnow.core.exposure import Exposure

# Full-size layout, in pixels at scale 1.0.
MARGIN = 8
GAP = 4
GRAPH_WIDTH = 256  # one pixel per bin
TEXT_HEIGHT = 18
LUMA_HEIGHT = 64
CHANNEL_HEIGHT = 28
FULL_WIDTH = GRAPH_WIDTH + 2 * MARGIN
FULL_HEIGHT = 2 * MARGIN + TEXT_HEIGHT + GAP + LUMA_HEIGHT + 3 * (GAP + CHANNEL_HEIGHT)

# Point lookup tables: 255 where a value is clipped, 0 elsewhere.
_AT_255 = [0] * 255 + [255]
_AT_0 = [255] + [0] * 255


class ExposurePanel(QWidget):
    """Settings line over a luminance histogram, with red, green and blue under it.

    Clicks and drags pass through to the photo beneath.
    """

    def __init__(self, parent: QWidget) -> None:
        super().__init__(parent)
        self.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents, True)
        self.exposure: Exposure | None = None
        self.scale = 1.0
        self.set_scale(1.0)

    def set_exposure(self, exposure: Exposure | None) -> None:
        self.exposure = exposure
        self.update()

    def set_scale(self, scale: float) -> None:
        """Size the panel to scale times its full size."""
        self.scale = scale
        self.setFixedSize(math.ceil(FULL_WIDTH * scale), math.ceil(FULL_HEIGHT * scale))
        self.update()

    def paintEvent(self, _event) -> None:  # noqa: N802, ANN001
        if self.exposure is None:
            return
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.scale(self.scale, self.scale)
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(QColor(0, 0, 0, 160))
        painter.drawRoundedRect(QRectF(0, 0, FULL_WIDTH, FULL_HEIGHT), 5, 5)

        font = QFont()
        font.setPixelSize(13)
        painter.setFont(font)
        painter.setPen(QColor("white"))
        painter.drawText(
            QRectF(MARGIN, MARGIN, GRAPH_WIDTH, TEXT_HEIGHT),
            Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter,
            self.exposure.settings,
        )

        top = MARGIN + TEXT_HEIGHT + GAP
        _draw_graph(
            painter, self.exposure.luma, top, LUMA_HEIGHT, QColor(230, 230, 230)
        )
        top += LUMA_HEIGHT + GAP
        for bins, color in (
            (self.exposure.red, QColor(240, 80, 80)),
            (self.exposure.green, QColor(90, 210, 90)),
            (self.exposure.blue, QColor(90, 140, 255)),
        ):
            _draw_graph(painter, bins, top, CHANNEL_HEIGHT, color)
            top += CHANNEL_HEIGHT + GAP
        painter.end()


def _draw_graph(
    painter: QPainter, bins: list[int], top: float, height: float, color: QColor
) -> None:
    """Fill a 256-bin histogram as steps, scaled to its tallest inner bin.

    The 0 and 255 bins are left out of the scale, so a blown sky or a black
    border runs off the top rather than flattening every other bin.
    """
    painter.setPen(Qt.PenStyle.NoPen)
    painter.setBrush(QColor(255, 255, 255, 24))
    painter.drawRect(QRectF(MARGIN, top, GRAPH_WIDTH, height))

    peak = max(bins[1:255]) or max(bins) or 1
    bottom = top + height
    path = QPainterPath()
    path.moveTo(MARGIN, bottom)
    for value, count in enumerate(bins):
        y = bottom - min(1.0, count / peak) * height
        path.lineTo(MARGIN + value, y)
        path.lineTo(MARGIN + value + 1, y)
    path.lineTo(MARGIN + GRAPH_WIDTH, bottom)
    path.closeSubpath()
    painter.setBrush(color)
    painter.drawPath(path)


def paint_clipping(pixmap: QPixmap) -> QPixmap:
    """Paint pixels with any channel at 255 red, and pure black blue.

    Shadows need all three channels at 0: a saturated color such as
    (230, 10, 0) has one at 0 without being dark.
    """
    image = pixmap.toImage().convertToFormat(QImage.Format.Format_RGB32)
    width, height = image.width(), image.height()
    # Format_RGB32 is 0xffRRGGBB, which a little-endian machine stores B, G, R, X.
    img = Image.frombuffer(
        "RGB",
        (width, height),
        bytes(image.constBits()),
        "raw",
        "BGRX",
        image.bytesPerLine(),
        1,
    )
    red, green, blue = img.split()
    brightest = ImageChops.lighter(ImageChops.lighter(red, green), blue)
    img.paste((0, 0, 255), mask=brightest.point(_AT_0))
    img.paste((255, 0, 0), mask=brightest.point(_AT_255))
    data = img.tobytes("raw", "BGRX")
    # fromImage copies, so data only has to outlive this call.
    return QPixmap.fromImage(
        QImage(data, width, height, width * 4, QImage.Format.Format_RGB32)
    )
