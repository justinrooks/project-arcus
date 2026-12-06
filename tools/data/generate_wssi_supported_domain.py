"""Generate SkyAware's conservative WSSI geographic domain from 2025 Census state outlines."""

import argparse
import hashlib
from io import BytesIO
import json
from pathlib import Path
from zipfile import ZipFile
import zlib

import shapefile
from shapely import get_parts, make_valid, union_all
from shapely.geometry import Polygon, shape


SOURCE = "cb_2025_us_state_500k"
SOURCE_SHA256 = "9cbfe171dad1555e11770c981d8f4db9e687a65c86f5bdae684eeb487e2e9b80"
CONUS = set("""
AL AZ AR CA CO CT DC DE FL GA IA ID IL IN KS KY LA MA MD ME MI MN MO MS MT
NC ND NE NH NJ NM NV NY OH OK OR PA RI SC SD TN TX UT VA VT WA WI WV WY
""".split())


def generate(archive: Path) -> bytes:
    if hashlib.sha256(archive.read_bytes()).hexdigest() != SOURCE_SHA256:
        raise ValueError("Unexpected Census boundary archive")

    with ZipFile(archive) as source:
        with shapefile.Reader(
            shp=BytesIO(source.read(f"{SOURCE}.shp")),
            dbf=BytesIO(source.read(f"{SOURCE}.dbf")),
        ) as boundaries:
            states = {
                row.record["STUSPS"]: make_valid(shape(row.shape.__geo_interface__))
                for row in boundaries.iterShapeRecords()
                if row.record["STUSPS"] in CONUS
            }
    if states.keys() != CONUS:
        raise ValueError("Missing contiguous states or District of Columbia")

    # Dissolve state lines before insetting the generalized coastline and international borders.
    footprint = union_all(list(states.values()))
    inset = footprint.buffer(-0.005, quad_segs=2).simplify(0.002, preserve_topology=True)
    result = []
    for polygon in get_parts(inset.normalize()):
        rings = [
            [[round(x, 6), round(y, 6)] for x, y in ring.coords]
            for ring in [polygon.exterior, *polygon.interiors]
        ]
        rounded = Polygon(rings[0], rings[1:])
        if not rounded.is_valid or not footprint.covers(rounded):
            raise ValueError(f"Generated polygon exceeds the source footprint at {polygon.bounds}")
        result.append(rings)

    data = json.dumps(result, separators=(",", ":")).encode()
    # Foundation's .zlib decompressor expects raw DEFLATE framing.
    compressor = zlib.compressobj(level=9, wbits=-15)
    return compressor.compress(data) + compressor.flush()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.write_bytes(generate(args.archive))
