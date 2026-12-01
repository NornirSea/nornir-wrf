#!/usr/bin/env bash
# Run WPS + WRF for one Hobart day, starting from the GFS 12Z run the evening before
# (12Z = 11pm Hobart in summer). Usage: run_wrf.sh YYYY-MM-DD [run_hours] [gfs|ecmwf]
set -euo pipefail
DAY=$1
RH=${2:-30}
SRC=${3:-gfs}
CFG=$GITHUB_WORKSPACE/config
R=$HOME/run
rm -rf "$R"; mkdir -p "$R/gfs" "$R/wps" "$R/wrf"

# --- Times (start = previous day 12Z UTC) ---
eval "$(python3 - "$DAY" "$RH" <<'EOF'
import sys, datetime as dt
day = dt.date.fromisoformat(sys.argv[1]); rh = int(sys.argv[2])
s = dt.datetime(day.year, day.month, day.day, 12) - dt.timedelta(days=1)
e = s + dt.timedelta(hours=rh)
f = "%Y-%m-%d_%H:%M:%S"
print(f"START={s.strftime(f)}; END={e.strftime(f)}; GDATE={s:%Y%m%d}; GCYC={s:%H}")
print(f"SY={s:%Y}; SM={s:%m}; SD={s:%d}; SH={s:%H}; EY={e:%Y}; EM={e:%m}; ED={e:%d}; EH={e:%H}")
EOF
)"
echo "WRF run $START -> $END, starting from ${SRC^^} $GDATE ${GCYC}Z"

# --- WPS ---
cd "$R/wps"
cp -r "$HOME/wrfbin/wps/"* .
cp "$HOME/geo/"geo_em.d0*.nc .
sed -e "s|__GEOG__|unused|" -e "s|__S__|$START|g" -e "s|__E__|$END|g" \
    "$CFG/namelist.wps.template" > namelist.wps

if [ "$SRC" = "ecmwf" ]; then
  # ECMWF IFS open data -> WPS intermediate files directly (no ungrib)
  python "$GITHUB_WORKSPACE/scripts/ecmwf_to_wps.py" "${GDATE}${GCYC}" "$RH" "$R/wps" 0p25 > ecmwf.log 2>&1 \
    || { tail -40 ecmwf.log; exit 1; }
  tail -3 ecmwf.log
  rm -rf "$R/wps/ecmwf_grib"
else
  # GFS 0.25 deg from the NOAA open-data bucket (keeps years of archive)
  cd "$R/gfs"
  for ((f=0; f<=RH; f+=3)); do
    F=$(printf '%03d' $f)
    URL="https://noaa-gfs-bdp-pds.s3.amazonaws.com/gfs.${GDATE}/${GCYC}/atmos/gfs.t${GCYC}z.pgrb2.0p25.f${F}"
    curl -fsS --retry 5 --retry-delay 10 -o "gfs.f${F}" "$URL" || { echo "GFS download failed: $URL"; exit 1; }
  done
  ls -lh "$R/gfs" | tail -3
  cd "$R/wps"
  ./link_grib.csh "$R/gfs/gfs.f"*
  ln -sf ungrib/Variable_Tables/Vtable.GFS Vtable
  ./ungrib.exe > ungrib.log 2>&1 || true
  tail -3 ungrib.log
  grep -q "Successful completion of ungrib" ungrib.log || { tail -40 ungrib.log; exit 1; }
  rm -rf "$R/gfs" GRIBFILE.*
fi

ls FILE:* | head -3 || true
./metgrid.exe > metgrid.log 2>&1 || true
tail -3 metgrid.log
grep -q "Successful completion of metgrid" metgrid.log || { tail -40 metgrid.log; exit 1; }
rm -f FILE:*

# --- WRF ---
cd "$R/wrf"
cp -r "$HOME/wrfbin/run/"* .
ln -sf "$R/wps/"met_em.d0* .
# (no early-exiting pipes anywhere below: with pipefail they can kill the script silently)
M1=$(ls met_em.d01.* 2>/dev/null | sort | sed -n 1p)
[ -n "$M1" ] || { echo "No met_em files for WRF"; exit 1; }
HDR=$(ncdump -h "$M1")
NML=$(printf '%s\n' "$HDR" | awk '/num_metgrid_levels =/ && !n {print $3; n=1}')
NSL=$(printf '%s\n' "$HDR" | awk -F'= ' '/NUM_METGRID_SOIL_LEVELS/ && !n {gsub(/[^0-9]/,"",$2); print $2; n=1}')
[ -n "$NML" ] || { echo "Couldn't read the number of levels from $M1"; exit 1; }
NSL=${NSL:-4}
echo "metgrid levels: $NML, soil levels: $NSL"
sed -e "s|__RH__|$RH|" -e "s|__NML__|$NML|" -e "s|__NSL__|$NSL|" \
    -e "s|__SY__|$SY|g" -e "s|__SM__|$SM|g" -e "s|__SD__|$SD|g" -e "s|__SH__|$SH|g" \
    -e "s|__EY__|$EY|g" -e "s|__EM__|$EM|g" -e "s|__ED__|$ED|g" -e "s|__EH__|$EH|g" \
    "$CFG/namelist.input.template" > namelist.input

NP=$(nproc)
# Use the MPI launcher that matches the MPI library wrf.exe was linked with.
# (The runner has both MPICH and Open MPI; the wrong launcher starts separate
#  single-core copies that overwrite each other's files.)
LIBS=$(ldd ./wrf.exe 2>&1 || true)
echo "--- MPI libraries wrf.exe uses:"; printf '%s\n' "$LIBS" | grep -i -E "mpi|open-pal|open-rte" || true
echo "--- launchers on this machine:"; ls -l /usr/bin/mpirun* /usr/bin/mpiexec* 2>/dev/null || true
echo "--- cores: $NP"

# Try each launcher with real.exe (about a minute) and keep the first one that really
# splits the work across all the cores. (Guessing from library names failed twice.)
ntasks() {   # prints X*Y from "Ntasks in X  a , ntasks in Y  b", or 0
  awk '/Ntasks in X/ && !n {gsub(/,/," "); for(i=1;i<=NF;i++){if($i=="X")x=$(i+1); if($i=="Y")y=$(i+1)}; n=1} END{print (x*y)+0}' rsl.error.0000 2>/dev/null || echo 0
}
CANDS=""
for c in mpiexec.mpich mpirun.mpich mpiexec.hydra mpirun.openmpi mpiexec.openmpi mpiexec mpirun; do
  P=$(command -v $c 2>/dev/null || true)
  [ -n "$P" ] || continue
  R_=$(readlink -f "$P"); case " $CANDS " in *" $R_ "*) continue ;; esac   # skip duplicates (symlinks)
  CANDS="$CANDS $R_"
done
echo "--- launchers to try:$CANDS"
MPIRUN=""
for L in $CANDS; do
  case "$L" in *openmpi*|*orterun*) OPT="--oversubscribe" ;; *) OPT="" ;; esac
  rm -f rsl.* wrfinput_d0* wrfbdy_d01
  timeout 900 $L $OPT -np $NP ./real.exe > real.out 2>&1 || true
  N=$(ntasks)
  OK=no; grep -q "SUCCESS COMPLETE REAL_EM" rsl.error.0000 2>/dev/null && OK=yes
  echo "  $L: real.exe ran as $N task(s), finished: $OK"
  if [ "$N" -eq "$NP" ] && [ "$OK" = yes ]; then MPIRUN="$L $OPT -np $NP"; break; fi
  [ "$NP" -eq 1 ] && [ "$OK" = yes ] && { MPIRUN="$L -np 1"; break; }
done
if [ -z "$MPIRUN" ]; then
  echo "No launcher ran real.exe on all $NP cores. Last real.exe output:"; tail -20 real.out
  tail -20 rsl.error.0000 2>/dev/null || true
  exit 1
fi
echo "MPI launcher: $MPIRUN"
cp rsl.error.0000 real.rsl

T0=$(date +%s)
rm -f rsl.*
$MPIRUN ./wrf.exe &
WPID=$!
# Fail fast if WRF did not split the work across the cores
sleep 90
if [ -f rsl.error.0000 ] && [ "$(ntasks)" -ne "$NP" ] && [ "$NP" -gt 1 ]; then
  echo "WRF is running as $(ntasks) task(s), not $NP - stopping so we don't waste hours"; kill $WPID; sleep 5; exit 1
fi
grep -m1 "Ntasks in X" rsl.error.0000 || true
wait $WPID || true
echo "wrf.exe took $(( ($(date +%s)-T0)/60 )) min on $NP cores"
grep -q "SUCCESS COMPLETE WRF" rsl.error.0000 || { tail -60 rsl.error.0000; exit 1; }
ls -lh wrfout_d03_* | tail -3
