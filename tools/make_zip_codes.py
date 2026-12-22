#!/usr/bin/env python3
"""Makes data/us_zip_codes.txt from the Census Bureau's ZIP Code Tabulation Areas.

Download the national ZCTA gazetteer file (public domain) from
https://www.census.gov/geographies/reference-files/time-series/geo/gazetteer-files.html
then:

    python tools/make_zip_codes.py 2026_Gaz_zcta_national.zip

Each line of the result is a ZIP code and the latitude and longitude of a point
inside its area.
"""
import csv
import io
import pathlib
import sys
import zipfile

source = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(source) as archive:
    text = archive.read(archive.namelist()[0]).decode("utf-8-sig")
delimiter = "|" if "|" in text.splitlines()[0] else "\t"
rows = []
for row in csv.DictReader(io.StringIO(text), delimiter=delimiter):
    row = {key.strip(): value.strip() for key, value in row.items() if key}
    rows.append(f"{row['GEOID']} {float(row['INTPTLAT']):.4f} {float(row['INTPTLONG']):.4f}")
rows.sort()
out = pathlib.Path(__file__).resolve().parent.parent / "data" / "us_zip_codes.txt"
out.write_text(f"# {source.stem}, US Census Bureau (public domain). Made by tools/make_zip_codes.py\n" + "\n".join(rows) + "\n", newline="\n")
print(f"{len(rows)} ZIP codes, {out.stat().st_size} bytes")
