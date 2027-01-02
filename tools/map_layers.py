#!/usr/bin/env python3
"""Turn USGS National Map boundary and structure downloads into map layers for RadioProp.

Reads, for any state:
  Governmental Unit Boundaries (GOVTUNIT_<State>_State_GPKG or _GDB): counties,
      cities, towns, census places and divisions, parks and refuges, tribal areas,
      congressional districts, the state line and the international border.
  National Structures Dataset (STRUCT_<State>_State_GDB or _GPKG): schools, fire
      and EMS stations, police, hospitals, government buildings and other named
      places, and every building footprint (FEMA USA Structures).

Download them from https://apps.nationalmap.gov/downloader/ (Boundaries and
Structures, State, GeoPackage or FileGDB), then:

    pip install pyogrio shapely numpy
    python map_layers.py GOVTUNIT_Texas_State_GPKG.gpkg STRUCT_Texas_State_GDB.gdb -o texas_layers

Writes a folder with layers.json and one .bin file per layer. In RadioProp, open
layers.json on the Terrain tab, under Map layers. The app then shows the layers on
every map that lies inside them; buildings also go into the radio calculations.
Several states can be converted together into one folder.

About buildings: footprints keep their outer outline only, simplified to about a
foot. About a quarter of them carry a measured height. The others get the median
measured height of buildings of the same use and size, and are marked estimated.
"""
import argparse
import datetime
import json
import math
import struct
import sys
import warnings
import zlib
from collections import defaultdict
from pathlib import Path

import numpy as np
import pyogrio
import shapely
from pyogrio.raw import read

FORMAT = "radioprop-layers"
VERSION = 1
DEG = 1e7             # area, line and point coordinates: 1e-7 degree steps (about 1 cm)
BUILDING_DEG = 1e6    # building coordinates: 1e-6 degree steps (about 4 in)
TILE_DEG = 0.05       # buildings are stored in tiles this many degrees square
SIMPLIFY_DEG = 5e-5   # boundaries: about 16 ft
BUILDING_SIMPLIFY_DEG = 3e-6  # footprints: about 1 ft
BATCH = 400000

# Boundary layers: (id, source layer, title, kind, color, shown at first, name, info).
BOUNDARIES = [
    ("state", "GU_StateOrTerritory", "State line", "areas", "#f4f4f4", True,
     lambda r: r["STATE_NAME"], lambda r: "State"),
    ("international", "GU_InternationalBoundaryLine", "International border", "lines", "#ff7070", True,
     lambda r: "Border with " + (r["COUNTRY_NAME"] or "another country"), lambda r: "International border"),
    ("counties", "GU_CountyOrEquivalent", "Counties", "areas", "#ffd84d", True,
     lambda r: r["GNIS_NAME"] or (r["COUNTY_NAME"] or "") + " County", lambda r: _with_people(r["FCODE_desc"] or "County", r["POPULATION"])),
    ("cities", "GU_IncorporatedPlace", "Cities and towns", "areas", "#7fd6ff", True,
     lambda r: r["PLACE_NAME"], lambda r: _with_people(_place_kind(r), r["POPULATION"])),
    ("places", "GU_UnincorporatedPlace", "Unincorporated places", "areas", "#b7a6ff", False,
     lambda r: r["PLACE_NAME"], lambda r: _with_people(r["FCODE_desc"] or "Unincorporated place", r["POPULATION"])),
    ("divisions", "GU_MinorCivilDivision", "County divisions", "areas", "#c9c9a3", False,
     lambda r: r["MINORCIVILDIVISION_NAME"], lambda r: _with_people(r["FCODE_desc"] or "County division", r["POPULATION"])),
    ("reserves", "GU_Reserve", "Parks, forests and refuges", "areas", "#7ee08a", False,
     lambda r: r["NAME"], lambda r: _join(r["OWNERORMANAGINGAGENCY_desc"], r["ADMINTYPE_desc"], skip=("Undefined", "Unknown"))),
    ("tribal", "GU_NativeAmericanArea", "Tribal areas", "areas", "#e6a46c", False,
     lambda r: r["NAME"], lambda r: r["FCODE_desc"] or "Tribal area"),
    ("districts", "GU_Jurisdictional", "Congressional districts", "areas", "#ff9ed2", False,
     lambda r: r["NAME"], lambda r: "Congress %s" % r["DESIGNATION"] if r["DESIGNATION"] else "District"),
    ("townships", "GU_PLSSTownship", "Survey townships", "areas", "#a0a0a0", False,
     lambda r: r["TWNSHPLAB"], lambda r: "Public Land Survey township"),
    ("sections", "GU_PLSSFirstDivision", "Survey sections", "areas", "#8a8a8a", False,
     lambda r: r["FRSTDIVLAB"], lambda r: r["FRSTDIVTXT"] or "Public Land Survey section"),
    ("special_surveys", "GU_PLSSSpecialSurvey", "Special surveys", "areas", "#8a8a8a", False,
     lambda r: r["SURVLAB"], lambda r: r["SURVTYPTXT"] or "Special survey"),
]

# Named places from the structures dataset, by FCode: (layer, what it is).
PLACE_CODES = {
    73002: ("schools", "School"), 73003: ("schools", "Elementary school"), 73004: ("schools", "Middle school"),
    73005: ("schools", "High school"), 73006: ("schools", "College or university"), 73007: ("schools", "Technical or trade school"),
    74001: ("fire_ems", "Ambulance service"), 74026: ("fire_ems", "Fire station or EMS station"),
    74034: ("police", "Law enforcement"), 74036: ("police", "Prison or jail"),
    80012: ("hospitals", "Hospital or medical center"),
    78006: ("government", "Post office"), 83006: ("government", "State capitol"), 83010: ("government", "State supreme court"),
    83011: ("government", "Courthouse"), 83044: ("government", "City or town hall"),
    83023: ("government", "Park headquarters"), 83033: ("government", "Ranger station"),
    82008: ("recreation", "Campground"), 82040: ("recreation", "Picnic or day use area"), 82047: ("recreation", "Trailhead"),
    82048: ("recreation", "Visitor center"), 82010: ("cemeteries", "Cemetery"),
}
# (id, title, color, shown at first)
PLACE_LAYERS = [
    ("fire_ems", "Fire and EMS stations", "#ff5a4a", True),
    ("police", "Police and jails", "#5a8cff", True),
    ("hospitals", "Hospitals", "#ffffff", True),
    ("schools", "Schools", "#ffb340", False),
    ("government", "Government buildings", "#d9a6ff", False),
    ("recreation", "Parks and recreation", "#6fdc6f", False),
    ("cemeteries", "Cemeteries", "#b0b0b0", False),
    ("other_places", "Other places", "#cccccc", False),
]

# Building use, as stored: index into this list.
OCCUPANCY = ["Unclassified", "Residential", "Commercial", "Industrial", "Agriculture", "Education", "Government",
             "Assembly", "Utility and Misc"]
AREA_BINS_M2 = [100, 200, 400, 1000, 3000, 10000]


def _place_kind(r):
    kind = r["FCODE_desc"] or "City"
    return kind + (", county seat" if r.get("ISCOUNTYSEAT_desc") == "Yes" else "")


def _with_people(kind, population):
    try:
        people = int(population)
    except (TypeError, ValueError):
        return kind
    return "%s, population %s" % (kind, format(people, ",")) if people > 0 else kind


def _join(*parts, skip=()):
    return ", ".join(p for p in parts if p and p not in skip)


def parse_args():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("inputs", nargs="+", help="GOVTUNIT and STRUCT downloads (.gpkg or .gdb), any number of states")
    p.add_argument("-o", "--output", type=Path, required=True, help="folder to write (made if missing)")
    p.add_argument("--name", help="title shown in the app (default: from the input names)")
    p.add_argument("--no-buildings", action="store_true", help="leave out building footprints (much smaller and faster)")
    return p.parse_args()


def layers_in(path):
    """{lower-case layer name: real name} of a dataset."""
    try:
        return {str(name).lower(): str(name) for name, _ in pyogrio.list_layers(path)}
    except Exception as e:  # pyogrio raises its own errors; say which file failed
        sys.exit("Could not open %s: %s" % (path, e))


def read_layer(path, layer, columns, skip=0, limit=None, geometry=True):
    """(attributes {name: array}, WKB geometries or None) of one layer."""
    meta, _, geom, fields = read(path, layer=layer, columns=columns, read_geometry=geometry,
                                 skip_features=skip, max_features=limit)
    return dict(zip(meta["fields"], fields)), geom


def feature_count(path, layer):
    return pyogrio.read_info(path, layer=layer)["features"]


def fixed(values):
    return np.round(np.asarray(values) * DEG).astype("<i4")


class ShapeWriter:
    """One areas, lines or points layer file. See write_shape() for the record layout."""

    def __init__(self):
        self.chunks = []
        self.count = 0
        self.bounds = [math.inf, math.inf, -math.inf, -math.inf]

    def add(self, name, info, bbox, label, rings):
        name = (name or "").strip().encode("utf-8")[:65535]
        info = (info or "").strip().encode("utf-8")[:65535]
        out = [struct.pack("<4i2i", *fixed(bbox), *fixed(label)),
               struct.pack("<H", len(name)), name, struct.pack("<H", len(info)), info,
               struct.pack("<H", len(rings))]
        for ring in rings:
            out.append(struct.pack("<I", len(ring)))
            out.append(fixed(ring).tobytes())
        self.chunks.append(b"".join(out))
        self.count += 1
        self.bounds = [min(self.bounds[0], bbox[0]), min(self.bounds[1], bbox[1]),
                       max(self.bounds[2], bbox[2]), max(self.bounds[3], bbox[3])]

    def save(self, path):
        with open(path, "wb") as f:
            f.write(b"RPL1")
            f.write(struct.pack("<I", self.count))
            for c in self.chunks:
                f.write(c)


def rings_of(geom, kind):
    """Coordinate arrays (n x 2, lon/lat) to store for one geometry."""
    rings = []
    for part in shapely.get_parts(geom):
        if kind == "areas":
            if part.geom_type != "Polygon":
                continue
            for ring in [part.exterior, *part.interiors]:
                coords = np.asarray(ring.coords)[:-1, :2]  # the closing point is implied
                if len(coords) >= 3:
                    rings.append(coords)
        elif part.geom_type == "LineString":
            coords = np.asarray(part.coords)[:, :2]
            if len(coords) >= 2:
                rings.append(coords)
    return rings


def convert_boundaries(path, found, writers, info):
    for lid, source, title, kind, color, shown, name_of, info_of in BOUNDARIES:
        real = found.get(source.lower())
        if real is None or feature_count(path, real) == 0:
            continue
        columns = [c for c in pyogrio.read_info(path, layer=real)["fields"]]
        attrs, geoms = read_layer(path, real, columns)
        shapes = shapely.from_wkb(geoms)
        shapes = shapely.force_2d(shapes)
        shapes = shapely.simplify(shapes, SIMPLIFY_DEG, preserve_topology=True)
        w = writers.setdefault(lid, ShapeWriter())
        info.setdefault(lid, {"title": title, "kind": kind, "color": color, "shown": shown})
        for k, shape in enumerate(shapes):
            if shape is None or shape.is_empty:
                continue
            row = {c: attrs[c][k] for c in attrs}
            rings = rings_of(shape, kind)
            if not rings:
                continue
            spot = shapely.point_on_surface(shape) if kind == "areas" else shapely.line_interpolate_point(
                max(shapely.get_parts(shape), key=lambda p: p.length), 0.5, normalized=True)
            w.add(name_of(row), info_of(row), shape.bounds, (spot.x, spot.y), rings)
        print("  %-28s %6d" % (title, w.count))


def convert_places(path, layer, writers, info):
    columns = ["fcode", "name", "address", "city", "state", "zipcode"]
    attrs, geoms = read_layer(path, layer, columns)
    points = shapely.from_wkb(geoms)
    for lid, title, color, shown in PLACE_LAYERS:
        info.setdefault(lid, {"title": title, "kind": "points", "color": color, "shown": shown})
    for k, pt in enumerate(points):
        if pt is None or pt.is_empty:
            continue
        if pt.geom_type != "Point":
            pt = shapely.point_on_surface(pt)
        lid, what = PLACE_CODES.get(int(attrs["fcode"][k]), ("other_places", "Place"))
        where = _join(attrs["address"][k], attrs["city"][k])
        w = writers.setdefault(lid, ShapeWriter())
        w.add(attrs["name"][k] or what, _join(what, where, skip=()), (pt.x, pt.y, pt.x, pt.y), (pt.x, pt.y), [])
    for lid, title, _, _ in PLACE_LAYERS:
        if lid in writers:
            print("  %-28s %6d" % (title, writers[lid].count))


class Heights:
    """Median measured height by use and size, for buildings without one."""

    def __init__(self, sources):
        heights, areas, uses = [], [], []
        for path, layer in sources:
            a, _ = read_layer(path, layer, ["height", "sqmeters", "occ_cls"], geometry=False)
            h = np.asarray(a["height"], dtype=float)
            ok = np.isfinite(h) & (h > 0.5) & (h < 600)
            heights.append(h[ok])
            areas.append(np.asarray(a["sqmeters"], dtype=float)[ok])
            uses.append(self.use_codes(a["occ_cls"][ok]))
        h, area, use = np.concatenate(heights), np.concatenate(areas), np.concatenate(uses)
        self.overall = float(np.median(h)) if len(h) else 4.0
        self.table = np.full((len(OCCUPANCY), len(AREA_BINS_M2) + 1), self.overall)
        bins = np.digitize(area, AREA_BINS_M2)
        for u in range(len(OCCUPANCY)):
            in_use = use == u
            fallback = float(np.median(h[in_use])) if in_use.sum() >= 50 else self.overall
            for b in range(len(AREA_BINS_M2) + 1):
                both = in_use & (bins == b)
                self.table[u, b] = float(np.median(h[both])) if both.sum() >= 50 else fallback
        self.measured = len(h)

    @staticmethod
    def use_codes(names):
        lookup = {n.lower(): k for k, n in enumerate(OCCUPANCY)}
        return np.array([lookup.get(str(n).lower(), 0) for n in names], dtype=np.uint8)

    def estimate(self, use, area):
        return self.table[use, np.digitize(area, AREA_BINS_M2)]


class BuildingWriter:
    """buildings.bin: a tile index, then each tile's buildings, zlib-compressed.

    One building: u8 point count n, u8 use, u16 height in decimeters (top bit set
    when measured), i32 lon and i32 lat of the first point in 1e-6 degrees, then
    n - 1 pairs of i16 steps (lon, lat) to the next point.
    """

    def __init__(self):
        self.tiles = defaultdict(list)  # (tx, ty) -> encoded batches
        self.counts = defaultdict(int)
        self.count = 0
        self.skipped = 0
        self.bounds = [math.inf, math.inf, -math.inf, -math.inf]

    def add(self, rings, use, height_dm):
        """rings: list of (n x 2) lon/lat arrays, one per building."""
        n = np.array([len(r) for r in rings])
        coords = np.round(np.concatenate(rings) * BUILDING_DEG).astype(np.int64)
        starts = np.concatenate([[0], np.cumsum(n)[:-1]])
        steps = np.diff(coords, axis=0, prepend=coords[:1])
        steps[starts] = 0
        too_far = np.abs(steps).max(axis=1) > 32767
        bad = np.zeros(len(n), bool)
        bad[np.searchsorted(starts, np.nonzero(too_far)[0], side="right") - 1] = True
        keep = ~bad & (n >= 3) & (n <= 255)
        self.skipped += int((~keep).sum())
        first = coords[starts]
        tx = np.floor(first[:, 0] / BUILDING_DEG / TILE_DEG).astype(int)
        ty = np.floor(first[:, 1] / BUILDING_DEG / TILE_DEG).astype(int)
        lo, hi = coords.min(axis=0) / BUILDING_DEG, coords.max(axis=0) / BUILDING_DEG
        self.bounds = [min(self.bounds[0], lo[0]), min(self.bounds[1], lo[1]),
                       max(self.bounds[2], hi[0]), max(self.bounds[3], hi[1])]
        sel = np.nonzero(keep)[0]
        sel = sel[np.lexsort((ty[sel], tx[sel]))]  # tile by tile
        if len(sel) == 0:
            return
        per = n[sel] - 1
        sizes = 12 + 4 * per
        at = np.concatenate([[0], np.cumsum(sizes)[:-1]])
        head = np.zeros(len(sel), dtype=[("n", "u1"), ("use", "u1"), ("h", "<u2"), ("lon", "<i4"), ("lat", "<i4")])
        head["n"], head["use"], head["h"] = n[sel], use[sel], height_dm[sel]
        head["lon"], head["lat"] = first[sel, 0], first[sel, 1]
        out = np.zeros(int(sizes.sum()), np.uint8)
        out[(at[:, None] + np.arange(12)).ravel()] = head.view(np.uint8).reshape(-1, 12).ravel()
        # Each building's steps follow its 12-byte header.
        within = np.arange(per.sum()) - np.repeat(np.cumsum(per) - per, per)
        tail = steps[np.repeat(starts[sel] + 1, per) + within].astype("<i2")
        step_at = np.repeat(at + 12, per) + 4 * within
        out[(step_at[:, None] + np.arange(4)).ravel()] = tail.view(np.uint8).reshape(-1, 4).ravel()
        keys = np.stack([tx[sel], ty[sel]], axis=1)
        cut = np.concatenate([[0], np.nonzero(np.any(np.diff(keys, axis=0) != 0, axis=1))[0] + 1, [len(sel)]])
        ends = np.concatenate([at, [len(out)]])
        for g in range(len(cut) - 1):
            key = (int(keys[cut[g], 0]), int(keys[cut[g], 1]))
            self.tiles[key].append(out[ends[cut[g]]:ends[cut[g + 1]]].tobytes())
            self.counts[key] += int(cut[g + 1] - cut[g])
        self.count += len(sel)

    def save(self, path):
        keys = sorted(self.tiles)
        blobs = []
        for key in keys:
            raw = b"".join(self.tiles[key])
            blobs.append((key, zlib.compress(raw, 6), len(raw)))
            self.tiles[key] = None  # let go as we go
        index_size = 16 + 32 * len(blobs)
        with open(path, "wb") as f:
            f.write(b"RPB1")
            f.write(struct.pack("<Id", len(blobs), TILE_DEG))
            offset = index_size
            for (tx, ty), packed, raw_size in blobs:
                f.write(struct.pack("<iiQIII4x", tx, ty, offset, len(packed), raw_size, self.counts[(tx, ty)]))
                offset += len(packed)
            for _, packed, _ in blobs:
                f.write(packed)


def footprints(shapes):
    """(outer outlines, index of the source feature for each) of polygons."""
    parts, owner = shapely.get_parts(shapes, return_index=True)
    rings = shapely.get_exterior_ring(parts)
    ok = ~shapely.is_empty(rings)
    rings, owner = rings[ok], owner[ok]
    coords, which = shapely.get_coordinates(rings, return_index=True)
    sizes = np.bincount(which, minlength=len(rings))
    split = np.split(coords, np.cumsum(sizes)[:-1])
    return [c[:-1] for c in split], owner  # the closing point is implied


def convert_buildings(sources, writer):
    heights = Heights(sources)
    print("  measured heights: %s (median %.1f ft)" % (format(heights.measured, ","), heights.overall / 0.3048))
    for path, layer in sources:
        total = feature_count(path, layer)
        for skip in range(0, total, BATCH):
            attrs, geoms = read_layer(path, layer, ["height", "sqmeters", "occ_cls"], skip=skip, limit=BATCH)
            shapes = shapely.from_wkb(geoms)
            shapes = shapely.simplify(shapely.force_2d(shapes), BUILDING_SIMPLIFY_DEG, preserve_topology=True)
            rings, owner = footprints(shapes)
            use = Heights.use_codes(attrs["occ_cls"])
            measured = np.asarray(attrs["height"], dtype=float)
            ok = np.isfinite(measured) & (measured > 0.5) & (measured < 600)
            h = np.where(ok, measured, heights.estimate(use, np.asarray(attrs["sqmeters"], dtype=float)))
            dm = np.clip(np.round(h * 10), 1, 32767).astype(np.uint16) | np.where(ok, 0x8000, 0).astype(np.uint16)
            # Rare huge outlines: simplify until they fit 255 points.
            for k, r in enumerate(rings):
                tolerance = BUILDING_SIMPLIFY_DEG
                while len(r) > 255:
                    tolerance *= 2
                    r = np.asarray(shapely.simplify(shapely.Polygon(r), tolerance).exterior.coords)[:-1]
                rings[k] = r
            if rings:
                writer.add(rings, use[owner], dm[owner])
            done = min(skip + BATCH, total)
            print("\r  buildings: %s of %s" % (format(done, ","), format(total, ",")), end="", flush=True)
        print()


def main():
    args = parse_args()
    warnings.filterwarnings("ignore", message="Measured \\(M\\) geometry")
    args.output.mkdir(parents=True, exist_ok=True)
    writers, info = {}, {}
    building_sources = []
    used = []
    for path in args.inputs:
        found = layers_in(path)
        print(Path(path).name)
        known = False
        if any(source.lower() in found for _, source, *_ in BOUNDARIES):
            convert_boundaries(path, found, writers, info)
            known = True
        if "struct_point" in found:
            convert_places(path, found["struct_point"], writers, info)
            known = True
        if "struct_poly_fema" in found:
            known = True
            if not args.no_buildings:
                building_sources.append((path, found["struct_poly_fema"]))
        if not known:
            sys.exit("%s has no USGS Governmental Unit or Structures layers." % path)
        used.append(Path(path).name)

    layers = []
    order = [b[0] for b in BOUNDARIES] + [p[0] for p in PLACE_LAYERS]
    for lid in order:
        if lid not in writers or writers[lid].count == 0:
            continue
        w = writers[lid]
        file = lid + ".bin"
        w.save(args.output / file)
        layers.append(dict(id=lid, file=file, count=w.count, bounds=w.bounds, **info[lid]))
    if building_sources:
        print("Buildings")
        bw = BuildingWriter()
        convert_buildings(building_sources, bw)
        bw.save(args.output / "buildings.bin")
        if bw.skipped:
            print("  left out %d damaged or odd outlines" % bw.skipped)
        layers.append(dict(id="buildings", title="Buildings", kind="buildings", color="#d8c8b0", shown=True,
                           file="buildings.bin", count=bw.count, bounds=bw.bounds))
    name = args.name or ", ".join(sorted({u.split("_")[1] for u in used if u.count("_") >= 2})) or "Map layers"
    manifest = {
        "format": FORMAT, "version": VERSION, "name": name + " (USGS National Map)",
        "made": datetime.date.today().isoformat(), "sources": used, "occupancy": OCCUPANCY, "layers": layers,
    }
    (args.output / "layers.json").write_text(json.dumps(manifest, indent=1))
    size = sum(f.stat().st_size for f in args.output.iterdir())
    print("Wrote %s (%d layers, %.0f MB). Open layers.json in RadioProp, Terrain tab, Map layers."
          % (args.output / "layers.json", len(layers), size / 1e6))


if __name__ == "__main__":
    main()
