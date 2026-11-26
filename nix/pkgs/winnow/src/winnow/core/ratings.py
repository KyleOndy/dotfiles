"""Star ratings stored in XMP sidecars.

winnow is the only program that reads or writes these sidecars, so it owns
each one outright: a write replaces the whole file and clearing a rating
removes it. The sidecar is named for the photo's stem, so DSCF1234.xmp also
sits beside DSCF1234.RAF once the card is imported into the same directory.
"""

import os
import xml.etree.ElementTree as ET
from pathlib import Path

MAX_RATING = 5

_XMP_NS = "http://ns.adobe.com/xap/1.0/"

_SIDECAR = """<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:xmp="{ns}" xmp:Rating="{rating}"/>
 </rdf:RDF>
</x:xmpmeta>
"""


def sidecar_path(photo: Path) -> Path:
    """Return the sidecar path for a photo: DSCF1234.JPG -> DSCF1234.xmp."""
    return photo.with_suffix(".xmp")


def read_rating(photo: Path) -> int:
    """Return the photo's star rating.

    Returns:
        1-5, or 0 when there is no sidecar or it holds no valid rating.
    """
    try:
        root = ET.parse(sidecar_path(photo)).getroot()
    except (OSError, ET.ParseError):
        return 0
    for element in root.iter():
        value = element.get(f"{{{_XMP_NS}}}Rating")
        if value is None:
            continue
        try:
            rating = int(value)
        except ValueError:
            return 0
        return rating if 1 <= rating <= MAX_RATING else 0
    return 0


def write_rating(photo: Path, rating: int) -> None:
    """Store a star rating for a photo; 0 removes its sidecar.

    The sidecar is written to a temp file and renamed into place, so a
    crash mid-write leaves the previous rating rather than a truncated file.

    Raises:
        ValueError: If rating is outside 0-5.
        OSError: If the sidecar cannot be written or removed.
    """
    if not 0 <= rating <= MAX_RATING:
        raise ValueError(f"rating must be 0-{MAX_RATING}, got {rating}")
    path = sidecar_path(photo)
    if rating == 0:
        path.unlink(missing_ok=True)
        return
    tmp = path.with_name(f".{path.name}.part")
    try:
        tmp.write_text(_SIDECAR.format(ns=_XMP_NS, rating=rating), encoding="utf-8")
        os.replace(tmp, path)
    except OSError:
        tmp.unlink(missing_ok=True)
        raise
