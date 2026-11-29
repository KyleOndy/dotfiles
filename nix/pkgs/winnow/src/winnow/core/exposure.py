"""What a photo's exposure was and where its tones landed.

Measured on the camera JPEG, the only file winnow reads. A camera JPEG
clips highlights before its raw data does, so the RAF beside it can hold
detail the JPEG histogram shows as lost:
https://www.rawdigger.com/howtouse/beware-histogram
"""

import math
from dataclasses import dataclass

from PIL import ExifTags, Image


@dataclass(frozen=True)
class Exposure:
    """Camera settings and 256-bin histograms (bin n counts pixels of value n).

    Attributes:
        settings: e.g. "1/250 f/4 ISO 400 -0.7 EV", with any field the EXIF
            lacks left out; empty when it has none of them.
    """

    settings: str
    luma: list[int]
    red: list[int]
    green: list[int]
    blue: list[int]


def measure(img: Image.Image, exif: Image.Exif) -> Exposure:
    """Measure a decoded photo.

    Args:
        img: The decoded photo, in any mode.
        exif: The file's EXIF, read before ImageOps.exif_transpose.
    """
    rgb = img if img.mode == "RGB" else img.convert("RGB")
    bins = rgb.histogram()
    return Exposure(
        settings=settings_line(exif),
        luma=rgb.convert("L").histogram(),
        red=bins[0:256],
        green=bins[256:512],
        blue=bins[512:768],
    )


def settings_line(exif: Image.Exif) -> str:
    """Format shutter, aperture, ISO and exposure compensation."""
    ifd = exif.get_ifd(ExifTags.IFD.Exif)
    parts = []

    shutter = _number(ifd.get(ExifTags.Base.ExposureTime))
    if shutter is not None and shutter > 0:
        parts.append(
            f"1/{round(1 / shutter)}" if shutter < 0.5 else f"{round(shutter, 1):g}s"
        )

    aperture = _number(ifd.get(ExifTags.Base.FNumber))
    if aperture is not None and aperture > 0:
        parts.append(f"f/{round(aperture, 1):g}")

    iso = ifd.get(ExifTags.Base.ISOSpeedRatings)
    if isinstance(iso, tuple):
        iso = iso[0] if iso else None
    if iso:
        parts.append(f"ISO {iso}")

    bias = _number(ifd.get(ExifTags.Base.ExposureBiasValue))
    if bias is not None:
        bias = round(bias, 1)
        parts.append("0 EV" if bias == 0 else f"{bias:+g} EV")

    return " ".join(parts)


def _number(value: object) -> float | None:
    """A finite float from an EXIF rational, or None (a 0/0 rational is NaN)."""
    try:
        number = float(value)
    except (TypeError, ValueError, ZeroDivisionError):
        return None
    return number if math.isfinite(number) else None
