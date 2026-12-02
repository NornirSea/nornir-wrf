#!/usr/bin/env python3
"""Turn WRF 1 km (d03) output into things we can check against the water:
  out/points.csv        hourly wind at key Derwent spots (Hobart local time)
  out/summary.txt       quick table for the upper Derwent and Hobart
  out/maps/*.png        hourly wind maps of the Derwent, 5am-9pm
  out/wrf_d03_surface.nc  surface fields, for feeding WindNinja later
Usage: postprocess.py <wrf_run_dir | wrf_d03_surface.nc> <YYYY-MM-DD> <out_dir> [gfs|ecmwf]
Spots on the water use the nearest WATER cell (the upper Derwent is only 1-2 cells wide
at 1 km, so the plain nearest cell is often land). Stations use the nearest cell.
"""
import sys, os, glob, csv, subprocess, datetime as dt
from zoneinfo import ZoneInfo
import numpy as np
from netCDF4 import Dataset
try:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
except ImportError:
    plt = None

RUN, DAY, OUT = sys.argv[1], sys.argv[2], sys.argv[3]
SRC = (sys.argv[4] if len(sys.argv) > 4 else "gfs").upper()
HOB = ZoneInfo("Australia/Hobart")
KN = 1.943844

# Approximate positions (nearest 1 km grid cell is used)
POINTS = [
    ("Upper Derwent - Shag Bay/Stanhope Pt", -42.843, 147.330),
    ("Bowen Bridge reach",                   -42.822, 147.303),
    ("Cornelian Bay",                        -42.857, 147.340),
    ("Tasman Bridge",                        -42.866, 147.345),
    ("Sandy Bay - off RYCT",                 -42.900, 147.357),
    ("Mid river - Howrah/Taroona",           -42.940, 147.375),
    ("Derwent mouth - Iron Pot",             -43.055, 147.420),
    ("Storm Bay",                            -43.150, 147.550),
    ("Dennes Point",                         -43.060, 147.355),
    ("Hobart Ellerslie Rd (station)",        -42.890, 147.328),
    ("Hobart Airport (station)",             -42.836, 147.503),
]

os.makedirs(os.path.join(OUT, "maps"), exist_ok=True)
if os.path.isdir(RUN):
    files = sorted(glob.glob(os.path.join(RUN, "wrfout_d03_*")))
    steps = [(f, 0) for f in files]
else:                                   # one merged file with all the hours
    files = [RUN] if os.path.exists(RUN) else []
    with Dataset(RUN) as d:
        steps = [(RUN, k) for k in range(d["Times"].shape[0])]
if not files:
    sys.exit("no wrfout_d03 files found")

with Dataset(files[0]) as d:
    lat = d["XLAT"][0].astype(float); lon = d["XLONG"][0].astype(float)
    land = d["LANDMASK"][0].astype(float); hgt = d["HGT"][0].astype(float)

def dist_km(la, lo):
    return 111.2 * np.hypot(lat - la, (lon - lo) * np.cos(np.radians(la)))

def nearest(la, lo, water):
    dk = dist_km(la, lo)
    if water:
        dw = np.where(land < 0.5, dk, np.inf)
        if np.isfinite(dw).any() and dw.min() <= 3.0:     # nearest water cell within 3 km
            dk = dw
    k = np.argmin(dk)
    j, i = np.unravel_index(k, lat.shape)
    return (j, i), float(dk[j, i])

idx = []
for n, la, lo in POINTS:
    (j, i), off = nearest(la, lo, water="(station)" not in n)
    idx.append((n, (j, i)))
    print(f"{n:38s} cell {j:3d},{i:3d}  {'water' if land[j, i] < 0.5 else 'LAND '}  {off:.1f} km from the spot")

rows, frames = [], []
for f, k in steps:
    with Dataset(f) as d:
        t = d["Times"][k].tobytes().decode().replace("_", " ")
        tu = dt.datetime.strptime(t, "%Y-%m-%d %H:%M:%S").replace(tzinfo=dt.timezone.utc)
        u, v = d["U10"][k].astype(float), d["V10"][k].astype(float)
        ca = d["COSALPHA"][k] if "COSALPHA" in d.variables else 1.0
        sa = d["SINALPHA"][k] if "SINALPHA" in d.variables else 0.0
        ue, ve = u * ca - v * sa, v * ca + u * sa
        t2 = d["T2"][k].astype(float) - 273.15
        pbl = d["PBLH"][k].astype(float) if "PBLH" in d.variables else np.full_like(t2, np.nan)
    tl = tu.astimezone(HOB)
    spd = np.hypot(ue, ve) * KN
    dirn = (np.degrees(np.arctan2(-ue, -ve)) + 360) % 360
    for n, (j, i) in idx:
        rows.append([tl.strftime("%Y-%m-%d %H:%M"), n, round(spd[j, i], 1), int(round(dirn[j, i])) % 360,
                     round(t2[j, i], 1), round(pbl[j, i]), "water" if land[j, i] < 0.5 else "land"])
    frames.append((tl, ue, ve, spd))

with open(os.path.join(OUT, "points.csv"), "w", newline="") as fh:
    w = csv.writer(fh)
    w.writerow(["time_hobart", "spot", "wind_kn", "dir_from_deg", "temp_c", "mixing_height_m", "grid_cell"])
    w.writerows(rows)

# Summary: the spot the boat was at this morning, plus Hobart, on the chosen day
day = dt.date.fromisoformat(DAY)
with open(os.path.join(OUT, "summary.txt"), "w") as fh:
    fh.write(f"WRF 1 km, started from {SRC}" + (" (contains modified ECMWF data, CC-BY-4.0)" if SRC == "ECMWF" else "") + "\n")
    for spot in (POINTS[0][0], POINTS[4][0], POINTS[9][0], POINTS[7][0]):
        fh.write(f"\n{spot}\n  time   kn  from\n")
        for r in rows:
            if r[1] == spot and r[0].startswith(DAY):
                hh = int(r[0][11:13])
                if 5 <= hh <= 20:
                    fh.write(f"  {r[0][11:]}  {r[2]:4.1f}  {r[3]:3d}\n")
print(open(os.path.join(OUT, "summary.txt")).read())

# Maps of the Derwent area
box = (147.10, 147.65, -43.20, -42.75)
sel = (lon >= box[0]) & (lon <= box[1]) & (lat >= box[2]) & (lat <= box[3])
jj, ii = np.where(sel)
js, is_ = slice(jj.min(), jj.max() + 1), slice(ii.min(), ii.max() + 1)
levels = np.arange(0, 32, 2)
for tl, ue, ve, spd in (frames if plt is not None else []):
    if tl.date() != day or not (5 <= tl.hour <= 21):
        continue
    fig, ax = plt.subplots(figsize=(7, 7.6), dpi=110)
    cf = ax.contourf(lon[js, is_], lat[js, is_], spd[js, is_], levels=levels, cmap="turbo", extend="max")
    ax.contour(lon[js, is_], lat[js, is_], land[js, is_], levels=[0.5], colors="k", linewidths=0.8)
    ax.contour(lon[js, is_], lat[js, is_], hgt[js, is_], levels=[200, 400, 600, 800, 1000],
               colors="k", linewidths=0.3, alpha=0.4)
    s = (slice(js.start, js.stop, 2), slice(is_.start, is_.stop, 2))
    sp = np.maximum(spd[s], 0.1)
    ax.quiver(lon[s], lat[s], ue[s] * KN / sp, ve[s] * KN / sp, scale=45, width=0.0025, color="k")
    for n, la, lo in POINTS:
        if box[0] <= lo <= box[1] and box[2] <= la <= box[3]:
            ax.plot(lo, la, "o", ms=3, mfc="w", mec="k")
    ax.set_aspect(1 / np.cos(np.radians(-43)))
    ax.set_title(f"WRF 1 km ({SRC} start) wind at 10 m  -  {tl:%a %d %b %H:%M} Hobart")
    fig.colorbar(cf, ax=ax, shrink=0.7, label="knots")
    fig.tight_layout()
    fig.savefig(os.path.join(OUT, "maps", f"derwent_{tl:%m%d_%H%M}.png"))
    plt.close(fig)

# Surface-only copy of d03 for WindNinja (small enough to download)
keep = "Times,XLAT,XLONG,U10,V10,T2,Q2,PSFC,HGT,LANDMASK,COSALPHA,SINALPHA,PBLH,HFX,UST,QCLOUD"
try:
    if not os.path.isdir(RUN):
        raise RuntimeError("already a merged file")
    subprocess.run(["ncrcat", "-O", "-v", keep] + files + [os.path.join(OUT, "wrf_d03_surface.nc")], check=True)
except Exception as e:
    print("surface subset skipped:", e)
print("done:", len(frames), "hourly frames")
