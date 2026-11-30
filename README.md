# Nornir Sea – WRF Derwent test

Stage 1 of the WRF + WindNinja project: rerun a past day at 1 km over the Derwent
and check it against what was seen on the water.

Domains: 9 km (Tasmania + Bass Strait) → 3 km (south-east Tas) → 1 km (Derwent,
Storm Bay, Channel, ~120 × 120 km). Starts from the NOAA GFS run at 11pm the night
before (free US government data, so results can go on the public site).

## Run it
Actions tab → **WRF Derwent test** → **Run workflow** → enter the day → Run.

- First run: about 2–3 hours (compiles WRF and builds the terrain grids, both
  are then cached).
- Later runs: about 1–1.5 hours.

## Results
Open the finished run and download the **wrf-YYYY-MM-DD** artifact:

- `summary.txt` – hourly wind at the upper Derwent, Sandy Bay, Hobart station and Storm Bay
- `points.csv` – hourly wind at 11 spots
- `maps/` – hourly wind maps of the Derwent, 5am–9pm
- `wrf_d03_surface.nc` – surface fields for WindNinja (stage 2)
- `logs/` – build and run logs if something fails
