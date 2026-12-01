#!/usr/bin/env bash
# Compile WRF 4.6.1 (smpar = OpenMP threads, gfortran, basic nesting) and WPS 4.6.0 on Ubuntu 24.04.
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

# --- JasPer (GRIB2 decoding for WPS ungrib), static ---
echo "=== Building JasPer ==="
curl -fsSL -o jasper.tgz https://github.com/jasper-software/jasper/archive/refs/tags/version-2.0.33.tar.gz
tar xzf jasper.tgz
cmake -S jasper-version-2.0.33 -B jasper-build -DCMAKE_INSTALL_PREFIX="$B/jasper" \
  -DCMAKE_BUILD_TYPE=Release -DJAS_ENABLE_SHARED=false -DJAS_ENABLE_OPENGL=false \
  -DJAS_ENABLE_LIBJPEG=false -DJAS_ENABLE_DOC=false -DJAS_ENABLE_PROGRAMS=false \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 > jasper.log 2>&1 || { tail -40 jasper.log; exit 1; }
cmake --build jasper-build -j "$NP" >> jasper.log 2>&1 || { tail -40 jasper.log; exit 1; }
cmake --install jasper-build >> jasper.log 2>&1 || { tail -40 jasper.log; exit 1; }
echo "JasPer OK"
export JASPERINC=$B/jasper/include
if [ -d "$B/jasper/lib64" ]; then export JASPERLIB=$B/jasper/lib64; else export JASPERLIB=$B/jasper/lib; fi

# --- WRF ---
echo "=== Building WRF (about 25 min) ==="
git clone -q --depth 1 --branch v4.6.1 --recurse-submodules https://github.com/wrf-model/WRF.git
cd WRF
# 33 = smpar (shared memory, OpenMP) with gfortran; 1 = basic nesting (the default for
# smpar is NO nesting, which would break our 3 domains). No MPI: on the GitHub runner
# MPI kept starting separate single-core copies.
printf '33\n1\n' | ./configure > configure.log 2>&1 || { cat configure.log; exit 1; }
grep -q "Nesting option: 1" configure.wrf || { echo "configure didn't switch on nesting"; exit 1; }
grep -q -- "-fopenmp" configure.wrf || { echo "configure didn't switch on OpenMP"; exit 1; }
# Ubuntu's compilers can switch on link-time optimisation (-flto), which breaks WRF's
# static libraries ("undefined reference to __module_optional_input..."). Turn it off.
sed -i -E 's/^(DM_FC[[:space:]]*=.*)$/\1 -fno-lto/; s/^(DM_CC[[:space:]]*=.*)$/\1 -fno-lto/; s/^(SFC[[:space:]]*=.*)$/\1 -fno-lto/; s/^(SCC[[:space:]]*=.*)$/\1 -fno-lto/; s/^(CCOMP[[:space:]]*=.*)$/\1 -fno-lto/' configure.wrf
grep -E '^(DM_FC|DM_CC|SFC|SCC|CCOMP)[[:space:]]*=' configure.wrf
./compile -j "$NP" em_real > compile.log 2>&1 || true
if [ ! -x main/wrf.exe ] || [ ! -x main/real.exe ]; then
  echo "WRF build failed"; grep -n -E 'Error:|undefined reference|error:' compile.log | head -40; exit 1
fi
cd "$B"

# --- WPS ---
echo "=== Building WPS ==="
git clone -q --depth 1 --branch v4.6.0 https://github.com/wrf-model/WPS.git
cd WPS
export WRF_DIR=$B/WRF
printf '1\n' | ./configure > configure.log 2>&1 || { cat configure.log; exit 1; }
# WPS links WRF's I/O libraries, which were compiled with OpenMP
sed -i -E 's/^(LDFLAGS[[:space:]]*=.*)$/\1 -fopenmp/' configure.wps
grep -E '^LDFLAGS' configure.wps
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
