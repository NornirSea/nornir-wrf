#!/usr/bin/env bash
# One-off: download the WRF static geography and make geo_em files for our 3 domains.
# Only the small geo_em files are kept (cached), the big download is deleted.
set -euo pipefail
G=$HOME/WPS_GEOG_DL
mkdir -p "$G"
cd "$G"
echo "Downloading high-resolution static geography (large, streamed straight into place)..."
curl -fsSL --retry 5 https://www2.mmm.ucar.edu/wrf/src/wps_files/geog_high_res_mandatory.tar.gz | tar xz
GEOG=$(find "$G" -maxdepth 2 -type d -name 'WPS_GEOG' | head -1)
[ -n "$GEOG" ] || GEOG=$G
df -h /

W=$HOME/geo_work
rm -rf "$W"; mkdir -p "$W"; cd "$W"
cp -r "$HOME/wrfbin/wps/"* .
sed -e "s|__GEOG__|$GEOG|" \
    -e "s|__S__|2000-01-01_00:00:00|g" -e "s|__E__|2000-01-01_00:00:00|g" \
    "$GITHUB_WORKSPACE/config/namelist.wps.template" > namelist.wps
./geogrid.exe > geogrid.log 2>&1 || true
tail -5 geogrid.log
ls geo_em.d03.nc >/dev/null || { cat geogrid.log; exit 1; }

mkdir -p "$HOME/geo"
cp geo_em.d0*.nc "$HOME/geo/"
rm -rf "$G"
ls -l "$HOME/geo"
