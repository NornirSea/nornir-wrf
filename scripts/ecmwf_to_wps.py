#!/usr/bin/env python3
"""Download ECMWF IFS open data (CC-BY-4.0) and write WPS intermediate files
(FILE:YYYY-MM-DD_HH) that metgrid reads directly - no ungrib needed.

Usage: ecmwf_to_wps.py <cycle YYYYMMDDHH> <run_hours> <out_dir> [resol]
Data: Copyright ECMWF, CC-BY-4.0.
"""
import sys, os, struct, datetime as dt
import numpy as np

CYC, RH, OUT = sys.argv[1], int(sys.argv[2]), sys.argv[3]
RESOL = sys.argv[4] if len(sys.argv) > 4 else "0p25"
T0 = dt.datetime.strptime(CYC, "%Y%m%d%H")
STEPS = list(range(0, RH + 1, 3))
PLEVS = [1000, 925, 850, 700, 600, 500, 400, 300, 250, 200, 150, 100, 50]   # WRF top is 50 hPa
BOX = dict(n=-30.0, s=-52.0, w=134.0, e=162.0)   # comfortably around the 9 km domain
os.makedirs(OUT, exist_ok=True)
G = 9.80665


# ---------------------------------------------------------------- download
def download(work):
    from ecmwf.opendata import Client
    last = None
    date, time = T0.strftime("%Y%m%d"), T0.hour
    for src in ("aws", "ecmwf", "azure", "google"):
        try:
            c = Client(source=src, model="ifs", resol=RESOL)
            # essential: without these there is no run
            c.retrieve(date=date, time=time, step=STEPS, type="fc", stream="oper", levtype="pl",
                       levelist=PLEVS, param=["gh", "t", "u", "v", "r"], target=f"{work}/pl.grib2")
            c.retrieve(date=date, time=time, step=STEPS, type="fc", stream="oper", levtype="sfc",
                       param=["sp", "msl", "2t", "2d", "10u", "10v", "skt", "lsm", "sd"],
                       target=f"{work}/sfc.grib2")
            print("downloaded from", src)
            break
        except Exception as e:
            print(f"source {src} failed: {e}")
            last = e
    else:
        raise SystemExit(f"ECMWF download failed: {last}")
    # optional: soil layers (one at a time, keep whatever exists) and terrain height
    for lv in (1, 2, 3, 4):
        try:
            c.retrieve(date=date, time=time, step=STEPS, type="fc", stream="oper", levtype="sol",
                       levelist=[lv], param=["sot", "vsw"], target=f"{work}/sol{lv}.grib2")
        except Exception as e:
            print(f"soil layer {lv} not available ({e}) - carrying on without it")
    try:
        c.retrieve(date=date, time=time, step=0, type="fc", stream="oper", levtype="sfc",
                   param=["z"], target=f"{work}/orog.grib2")
    except Exception as e:
        print(f"terrain height not available ({e}) - carrying on without it")


# ---------------------------------------------------------------- read GRIB
def read(path):
    """Return {(shortName, level, step): 2-D array (south->north, west->east)} and grid info."""
    import eccodes as ec
    out, grid = {}, None
    with open(path, "rb") as fh:
        while True:
            h = ec.codes_grib_new_from_file(fh)
            if h is None:
                break
            try:
                sn = ec.codes_get(h, "shortName")
                lev = ec.codes_get(h, "level")
                step = ec.codes_get(h, "step")
                ni, nj = ec.codes_get(h, "Ni"), ec.codes_get(h, "Nj")
                la1 = ec.codes_get(h, "latitudeOfFirstGridPointInDegrees")
                la2 = ec.codes_get(h, "latitudeOfLastGridPointInDegrees")
                lo1 = ec.codes_get(h, "longitudeOfFirstGridPointInDegrees")
                di = ec.codes_get(h, "iDirectionIncrementInDegrees")
                dj = ec.codes_get(h, "jDirectionIncrementInDegrees")
                v = ec.codes_get_values(h).reshape(nj, ni)
                lats = np.linspace(la1, la2, nj)
                lons = (lo1 + di * np.arange(ni)) % 360.0
                jj = np.where((lats >= BOX["s"]) & (lats <= BOX["n"]))[0]
                ii = np.where((lons >= BOX["w"]) & (lons <= BOX["e"]))[0]
                sub = v[np.ix_(jj, ii)]
                la = lats[jj]
                if la[0] > la[-1]:            # make it south -> north
                    sub, la = sub[::-1], la[::-1]
                out[(sn, lev, step)] = sub.astype(np.float32)
                g = (float(la[0]), float(lons[ii[0]]), float(dj), float(di), sub.shape)
                if grid is None:
                    grid = g
                elif g[4] != grid[4]:
                    raise SystemExit(f"grid mismatch for {sn}: {g} vs {grid}")
            finally:
                ec.codes_release(h)
    return out, grid


# ---------------------------------------------------------------- WPS intermediate writer
def rec(fh, payload):
    fh.write(struct.pack(">i", len(payload))); fh.write(payload); fh.write(struct.pack(">i", len(payload)))

def write_field(fh, hdate, field, units, desc, xlvl, data, grid):
    lat0, lon0, dlat, dlon, (ny, nx) = grid
    rec(fh, struct.pack(">i", 5))
    rec(fh, struct.pack(">24sf32s9s25s46sfiii",
                        hdate.ljust(24).encode(), 0.0, b"ECMWF IFS open data".ljust(32),
                        field.ljust(9).encode(), units.ljust(25).encode(), desc.ljust(46).encode(),
                        float(xlvl), nx, ny, 0))
    rec(fh, struct.pack(">8sfffff", b"SWCORNER", lat0, lon0, dlat, dlon, 6367.47))
    rec(fh, struct.pack(">i", 0))                                   # winds earth-relative
    rec(fh, np.ascontiguousarray(data, dtype=">f4").tobytes())     # (ny, nx) C order = Fortran (nx, ny)


def pick(d, name, step):
    """Single-level field by name and step, whatever level number ECMWF gave it
    (2 m fields come as level 2, 10 m winds as level 10, the rest as 0)."""
    hits = [v for (n, lev, st), v in d.items() if n == name and st == step]
    if not hits:
        raise SystemExit(f"ECMWF field {name} missing at step {step}")
    return hits[0]


def rh_from_dew(t, td):
    es = lambda x: 6.112 * np.exp(17.67 * (x - 273.15) / (x - 29.65))
    return np.clip(100.0 * es(td) / es(t), 0, 100)


def main():
    work = os.path.join(OUT, "ecmwf_grib")
    os.makedirs(work, exist_ok=True)
    download(work)
    pl, grid = read(f"{work}/pl.grib2")
    sf, g2 = read(f"{work}/sfc.grib2")
    assert g2[4] == grid[4], "surface/pressure grids differ"
    so = {}
    for lv in (1, 2, 3, 4):
        f = f"{work}/sol{lv}.grib2"
        if os.path.exists(f) and os.path.getsize(f) > 0:
            d, g = read(f)
            assert g[4] == grid[4], "soil/pressure grids differ"
            so.update({("sot" if k[0] == "sot" else "vsw", lv, k[2]): v for k, v in d.items()})
    soilhgt = None
    f = f"{work}/orog.grib2"
    if os.path.exists(f) and os.path.getsize(f) > 0:
        og, g = read(f)
        assert g[4] == grid[4], "terrain/pressure grids differ"
        soilhgt = pick(og, "z", 0) / G
    print("grid SW corner", grid[:2], "spacing", grid[2:4], "size", grid[4])
    print("soil layers:", sorted({k[1] for k in so}) or "none", "| terrain height:", "yes" if soilhgt is not None else "no")
    layers = {1: "000007", 2: "007028", 3: "028100", 4: "100289"}

    for step in STEPS:
        t = T0 + dt.timedelta(hours=step)
        hdate = t.strftime("%Y-%m-%d_%H:00:00")
        fn = os.path.join(OUT, "FILE:" + t.strftime("%Y-%m-%d_%H"))
        with open(fn, "wb") as fh:
            for p in PLEVS:
                pa = p * 100.0
                write_field(fh, hdate, "TT", "K", "Temperature", pa, pl[("t", p, step)], grid)
                write_field(fh, hdate, "UU", "m s-1", "U", pa, pl[("u", p, step)], grid)
                write_field(fh, hdate, "VV", "m s-1", "V", pa, pl[("v", p, step)], grid)
                write_field(fh, hdate, "RH", "%", "Relative humidity", pa, np.clip(pl[("r", p, step)], 0, 100), grid)
                write_field(fh, hdate, "GHT", "m", "Height", pa, pl[("gh", p, step)], grid)
            s = lambda n: pick(sf, n, step)
            write_field(fh, hdate, "TT", "K", "Temperature at 2 m", 200100, s("2t"), grid)
            write_field(fh, hdate, "RH", "%", "Relative humidity at 2 m", 200100, rh_from_dew(s("2t"), s("2d")), grid)
            write_field(fh, hdate, "UU", "m s-1", "U at 10 m", 200100, s("10u"), grid)
            write_field(fh, hdate, "VV", "m s-1", "V at 10 m", 200100, s("10v"), grid)
            write_field(fh, hdate, "PSFC", "Pa", "Surface pressure", 200100, s("sp"), grid)
            write_field(fh, hdate, "PMSL", "Pa", "Sea-level pressure", 201300, s("msl"), grid)
            write_field(fh, hdate, "SKINTEMP", "K", "Skin temperature", 200100, s("skt"), grid)
            lsm = (s("lsm") > 0.5).astype(np.float32)
            write_field(fh, hdate, "LANDSEA", "proprtn", "Land/Sea flag", 200100, lsm, grid)
            if soilhgt is not None:
                write_field(fh, hdate, "SOILHGT", "m", "Terrain field of source analysis", 200100, soilhgt, grid)
            write_field(fh, hdate, "SEAICE", "proprtn", "Ice flag", 200100, np.zeros_like(lsm), grid)
            write_field(fh, hdate, "SNOW", "kg m-2", "Water equivalent snow depth", 200100, s("sd") * 1000.0, grid)
            for k, lay in layers.items():
                if ("sot", k, step) in so and ("vsw", k, step) in so:
                    write_field(fh, hdate, "ST" + lay, "K", f"Soil temperature {lay}", 200100, so[("sot", k, step)], grid)
                    write_field(fh, hdate, "SM" + lay, "m3 m-3", f"Soil moisture {lay}", 200100, so[("vsw", k, step)], grid)
        print("wrote", fn)


if __name__ == "__main__":
    main()
