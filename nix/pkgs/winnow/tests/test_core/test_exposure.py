"""Tests for the exposure readout: settings line and histograms."""

from PIL import ExifTags, Image
from PIL.TiffImagePlugin import IFDRational

from winnow.core.exposure import measure, settings_line


def exif_with(**tags):
    exif = Image.Exif()
    ifd = exif.get_ifd(ExifTags.IFD.Exif)
    for name, value in tags.items():
        ifd[ExifTags.Base[name]] = value
    return exif


def saved_and_read(tmp_path, exif):
    """The EXIF as it comes back out of a JPEG."""
    path = tmp_path / "shot.jpg"
    Image.new("RGB", (8, 8)).save(path, exif=exif)
    with Image.open(path) as img:
        return img.getexif()


def test_settings_line_reads_a_camera_jpeg(tmp_path):
    exif = exif_with(
        ExposureTime=IFDRational(1, 250),
        FNumber=IFDRational(40, 10),
        ISOSpeedRatings=400,
        ExposureBiasValue=IFDRational(-67, 100),
    )

    assert settings_line(saved_and_read(tmp_path, exif)) == "1/250 f/4 ISO 400 -0.7 EV"


def test_settings_line_long_exposure_at_zero_compensation():
    exif = exif_with(
        ExposureTime=IFDRational(2, 1),
        FNumber=IFDRational(11, 1),
        ISOSpeedRatings=160,
        ExposureBiasValue=IFDRational(0, 1),
    )

    assert settings_line(exif) == "2s f/11 ISO 160 0 EV"


def test_settings_line_positive_compensation_and_fractional_aperture():
    exif = exif_with(FNumber=IFDRational(28, 10), ExposureBiasValue=IFDRational(1, 3))

    assert settings_line(exif) == "f/2.8 +0.3 EV"


def test_settings_line_skips_missing_and_undefined_fields():
    exif = exif_with(ExposureTime=IFDRational(0, 0), ISOSpeedRatings=(800,))

    assert settings_line(exif) == "ISO 800"
    assert settings_line(Image.Exif()) == ""


def test_measure_bins_each_channel_and_luminance():
    img = Image.new("RGB", (10, 4), (200, 100, 50))
    luma = img.convert("L").getpixel((0, 0))

    exposure = measure(img, Image.Exif())

    assert exposure.red[200] == exposure.green[100] == exposure.blue[50] == 40
    assert exposure.luma[luma] == 40
    assert sum(exposure.luma) == 40
    assert len(exposure.red) == len(exposure.luma) == 256


def test_measure_grayscale_photo():
    exposure = measure(Image.new("L", (5, 5), 255), Image.Exif())

    assert exposure.red[255] == exposure.luma[255] == 25
