#!/usr/bin/env bash
# Compile WRF 4.6.1 (dmpar, gfortran) and WPS 4.6.0 on Ubuntu 24.04.
# Result goes to ~/wrfbin (cached by the workflow so this runs only once).
set -euo pipefail
B=$HOME/build
mkdir -p "$B"
cd "$B"
NP=$(nproc)

# --- netCDF: WRF wants one folder with include/ and lib/ ---
NC=$B/netcdf
mkdir -p "$NC/include" "$NC/lib"
for f in $(find /usr/include /usr/lib/x86_64-linux-gnu -maxdepth 3 \
           \( -name 'netcdf*.h' -o -name 'netcdf.inc' -o -name 'netcdf.mod' -o -name 'typesizes.mod' \) 2>/dev/null); do
  ln -sf "$f" "$NC/include/"
done
ln -sf /usr/lib/x86_64-linux-gnu/libnetcdf* "$NC/lib/"
ls -l "$NC/include" "$NC/lib"
export NETCDF=$NC
export WRFIO_NCD_LARGE_FILE_SUPPORT=1

# --- WRF ---
echo "=== Building WRF ==="
git clone -q --depth 1 --branch v4.6.1 --recurse-submodules https://github.com/wrf-model/WRF.git
cd WRF
printf '34\n1\n' | ./configure > configure.log 2>&1 || { cat configure.log; exit 1; }
./compile -j "$NP" em_real > compile.log 2>&1 || true
if [ ! -x main/wrf.exe ] || [ ! -x main/real.exe ]; then
  echo "WRF build failed"; grep -n -i -E ' error|Error:' compile.log | head -60; tail -80 compile.log; exit 1
fi
cd "$B"

# --- JasPer (GRIB2 decoding for WPS ungrib), static ---
echo "=== Building JasPer ==="
curl -fsSL -o jasper.tgz https://github.com/jasper-software/jasper/archive/refs/tags/version-2.0.33.tar.gz
tar xzf jasper.tgz
cmake -S jasper-version-2.0.33 -B jasper-build -DCMAKE_INSTALL_PREFIX="$B/jasper" \
  -DCMAKE_BUILD_TYPE=Release -DJAS_ENABLE_SHARED=false -DJAS_ENABLE_OPENGL=false \
  -DJAS_ENABLE_LIBJPEG=false -DJAS_ENABLE_DOC=false -DJAS_ENABLE_PROGRAMS=false > jasper.log 2>&1
cmake --build jasper-build -j "$NP" >> jasper.log 2>&1
cmake --install jasper-build >> jasper.log 2>&1
export JASPERINC=$B/jasper/include
if [ -d "$B/jasper/lib64" ]; then export JASPERLIB=$B/jasper/lib64; else export JASPERLIB=$B/jasper/lib; fi

# --- WPS ---
echo "=== Building WPS ==="
git clone -q --depth 1 --branch v4.6.0 https://github.com/wrf-model/WPS.git
cd WPS
export WRF_DIR=$B/WRF
printf '1\n' | ./configure > configure.log 2>&1 || { cat configure.log; exit 1; }
./compile > compile.log 2>&1 || true
for e in geogrid ungrib metgrid; do
  if [ ! -e "$e.exe" ]; then
    echo "WPS $e failed"; grep -n -i -E ' error|Error:' compile.log | head -60; tail -60 compile.log; exit 1
  fi
done
cd "$B"

# --- Assemble the reusable kit ---
O=$HOME/wrfbin
rm -rf "$O"; mkdir -p "$O/wps/geogrid" "$O/wps/metgrid" "$O/wps/ungrib"
cp -rL WRF/run "$O/run"
rm -f "$O/run/namelist.input"
cp -L WPS/geogrid.exe WPS/ungrib.exe WPS/metgrid.exe WPS/link_grib.csh "$O/wps/"
cp -L WPS/geogrid/GEOGRID.TBL* "$O/wps/geogrid/"
cp -L WPS/metgrid/METGRID.TBL* "$O/wps/metgrid/"
cp -rL WPS/ungrib/Variable_Tables "$O/wps/ungrib/"
du -sh "$O"
echo "Build OK"
