"""Generate the conservative SPC Day 1 Wind/RH coverage resource from NWS fire zones."""

import argparse
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile
import zlib

import shapefile
from shapely import make_valid, union_all
from shapely.geometry import Polygon, shape


ARCHIVE_MD5 = "17862cbdb414d7b0807ac1765b2af3d0"
LOWER_48 = set("""
AL AZ AR CA CO CT DC DE FL GA IA ID IL IN KS KY LA MA MD ME MI MN MO MS MT
NC ND NE NH NJ NM NV NY OH OK OR PA RI SC SD TN TX UT VA VT WA WI WV WY
""".split())


def polygons(geometry):
    if geometry.is_empty:
        return
    if geometry.geom_type == "Polygon":
        yield geometry
    elif geometry.geom_type in ("MultiPolygon", "GeometryCollection"):
        for part in geometry.geoms:
            yield from polygons(part)


def coverage(archive: Path):
    if hashlib.md5(archive.read_bytes()).hexdigest() != ARCHIVE_MD5:
        raise ValueError("Unexpected NWS fire-zone archive")
    with TemporaryDirectory() as directory:
        with ZipFile(archive) as bundle:
            bundle.extractall(directory)
        with shapefile.Reader(str(Path(directory) / "fz16ap26"), encoding="latin1") as reader:
            areas = [
                polygon for row in reader.iterShapeRecords() if row.record["STATE"] in LOWER_48
                for polygon in polygons(make_valid(shape(row.shape.__geo_interface__)))
            ]

    result = []
    for source in polygons(union_all(areas)):
        # An inward margin accommodates simplification, rounding and the NAD83/WGS84 difference.
        inset = source.buffer(-0.0025).simplify(0.0015, preserve_topology=True)
        for component in polygons(inset):
            rings = [
                [[round(x, 6), round(y, 6)] for x, y in ring.coords]
                for ring in [component.exterior, *component.interiors]
            ]
            rounded = Polygon(rings[0], rings[1:])
            if not rounded.is_valid or not source.covers(rounded):
                raise ValueError(f"Generated polygon exceeded the source footprint at {component.bounds}")
            result.append((component.bounds, rings))

    result.sort(key=lambda polygon: polygon[0])
    return [rings for _, rings in result]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    data = (json.dumps(coverage(args.archive), separators=(",", ":")) + "\n").encode()
    compressor = zlib.compressobj(level=9, wbits=-15)
    args.output.write_bytes(compressor.compress(data) + compressor.flush())
