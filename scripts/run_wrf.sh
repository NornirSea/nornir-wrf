#!/usr/bin/env bash
2


# Run WPS + WRF for one Hobart day, starting from the GFS 12Z run the evening before
3
# (12Z = 11pm Hobart in summer). Usage: run_wrf.sh YYYY-MM-DD [run_hours] [gfs|ecmwf]
4
set -euo pipefail
5
DAY=$1
6
RH=${2:-30}
7
SRC=${3:-gfs}
8
CFG=$GITHUB_WORKSPACE/config
9
R=$HOME/run
10
rm -rf "$R"; mkdir -p "$R/gfs" "$R/wps" "$R/wrf"
11

12
# --- Times (start = previous day 12Z UTC) ---
13
eval "$(python3 - "$DAY" "$RH" <<'EOF'
14
import sys, datetime as dt
15
day = dt.date.fromisoformat(sys.argv[1]); rh = int(sys.argv[2])
16
s = dt.datetime(day.year, day.month, day.day, 12) - dt.timedelta(days=1)
17
e = s + dt.timedelta(hours=rh)
18
f = "%Y-%m-%d_%H:%M:%S"
19
print(f"START={s.strftime(f)}; END={e.strftime(f)}; GDATE={s:%Y%m%d}; GCYC={s:%H}")
20
print(f"SY={s:%Y}; SM={s:%m}; SD={s:%d}; SH={s:%H}; EY={e:%Y}; EM={e:%m}; ED={e:%d}; EH={e:%H}")
21
EOF
22
)"
23
echo "WRF run $START -> $END, starting from ${SRC^^} $GDATE ${GCYC}Z"
24

25
# --- WPS ---
26
cd "$R/wps"
27
cp -r "$HOME/wrfbin/wps/"* .
28
cp "$HOME/geo/"geo_em.d0*.nc .
29
sed -e "s|__GEOG__|unused|" -e "s|__S__|$START|g" -e "s|__E__|$END|g" \
30
    "$CFG/namelist.wps.template" > namelist.wps
31

32
if [ "$SRC" = "ecmwf" ]; then
33
  # ECMWF IFS open data -> WPS intermediate files directly (no ungrib)
34
  python "$GITHUB_WORKSPACE/scripts/ecmwf_to_wps.py" "${GDATE}${GCYC}" "$RH" "$R/wps" 0p25 > ecmwf.log 2>&1 \
35
    || { tail -40 ecmwf.log; exit 1; }
36
  tail -3 ecmwf.log
37
  rm -rf "$R/wps/ecmwf_grib"
38
else
39
  # GFS 0.25 deg from the NOAA open-data bucket (keeps years of archive)
40
  cd "$R/gfs"
41
  for ((f=0; f<=RH; f+=3)); do
42
    F=$(printf '%03d' $f)
43
    URL="https://noaa-gfs-bdp-pds.s3.amazonaws.com/gfs.${GDATE}/${GCYC}/atmos/gfs.t${GCYC}z.pgrb2.0p25.f${F}"
44
    curl -fsS --retry 5 --retry-delay 10 -o "gfs.f${F}" "$URL" || { echo "GFS download failed: $URL"; exit 1; }
45
  done
46
  ls -lh "$R/gfs" | tail -3
47
  cd "$R/wps"
48
  ./link_grib.csh "$R/gfs/gfs.f"*
49
  ln -sf ungrib/Variable_Tables/Vtable.GFS Vtable
50
  ./ungrib.exe > ungrib.log 2>&1 || true
51
  tail -3 ungrib.log
52
  grep -q "Successful completion of ungrib" ungrib.log || { tail -40 ungrib.log; exit 1; }
53
  rm -rf "$R/gfs" GRIBFILE.*
54
fi
55

56
ls FILE:* | head -3 || true
57
./metgrid.exe > metgrid.log 2>&1 || true
58
tail -3 metgrid.log
59
grep -q "Successful completion of metgrid" metgrid.log || { tail -40 metgrid.log; exit 1; }
60
rm -f FILE:*
61

62
# --- WRF ---
63
cd "$R/wrf"
64
cp -r "$HOME/wrfbin/run/"* .
65
ln -sf "$R/wps/"met_em.d0* .
66
# (no early-exiting pipes anywhere below: with pipefail they can kill the script silently)
67
M1=$(ls met_em.d01.* 2>/dev/null | sort | sed -n 1p)
68
[ -n "$M1" ] || { echo "No met_em files for WRF"; exit 1; }
69
HDR=$(ncdump -h "$M1")
70
NML=$(printf '%s\n' "$HDR" | awk '/num_metgrid_levels =/ && !n {print $3; n=1}')
71
NSL=$(printf '%s\n' "$HDR" | awk -F'= ' '/NUM_METGRID_SOIL_LEVELS/ && !n {gsub(/[^0-9]/,"",$2); print $2; n=1}')
72
[ -n "$NML" ] || { echo "Couldn't read the number of levels from $M1"; exit 1; }
73
NSL=${NSL:-4}
74
echo "metgrid levels: $NML, soil levels: $NSL"
75
sed -e "s|__RH__|$RH|" -e "s|__NML__|$NML|" -e "s|__NSL__|$NSL|" \
76
    -e "s|__SY__|$SY|g" -e "s|__SM__|$SM|g" -e "s|__SD__|$SD|g" -e "s|__SH__|$SH|g" \
77
    -e "s|__EY__|$EY|g" -e "s|__EM__|$EM|g" -e "s|__ED__|$ED|g" -e "s|__EH__|$EH|g" \
78
    "$CFG/namelist.input.template" > namelist.input
79

80
NP=$(nproc)
81
# Use the MPI launcher that matches the MPI library wrf.exe was linked with.
82
# (The runner has both MPICH and Open MPI; the wrong launcher starts separate
83
#  single-core copies that overwrite each other's files.)
84
LIBS=$(ldd ./wrf.exe 2>&1 || true)
85
echo "--- MPI libraries wrf.exe uses:"; printf '%s\n' "$LIBS" | grep -i -E "mpi|open-pal|open-rte" || true
86
echo "--- launchers on this machine:"; ls -l /usr/bin/mpirun* /usr/bin/mpiexec* 2>/dev/null || true
87
case "$LIBS" in
88
  *libmpich*|*libmpi.so.12*) KIND=mpich ;;
89
  *libmpi.so.4*|*open-pal*|*open-rte*) KIND=openmpi ;;
90
  *) echo "Can't tell which MPI wrf.exe uses:"; printf '%s\n' "$LIBS"; exit 1 ;;
91
esac
92
MPIRUN=""
93
if [ "$KIND" = mpich ]; then
94
  for c in mpiexec.mpich mpirun.mpich mpiexec.hydra; do
95
    if command -v $c >/dev/null 2>&1; then MPIRUN="$(command -v $c) -np $NP"; break; fi
96
  done
97
else
98
  for c in mpirun.openmpi mpiexec.openmpi orterun; do
99
    if command -v $c >/dev/null 2>&1; then MPIRUN="$(command -v $c) --oversubscribe -np $NP"; break; fi
100
  done
101
fi
102
if [ -z "$MPIRUN" ]; then
103
  echo "No $KIND launcher found - falling back to plain mpirun"
104
  MPIRUN="$(command -v mpirun) -np $NP"
105
fi
106
echo "wrf.exe was built with: $KIND"
107
echo "MPI launcher: $MPIRUN"
108
rm -f rsl.*
109
$MPIRUN ./real.exe > real.out 2>&1 || true
110
cat real.out | tail -20
111
[ -f rsl.error.0000 ] || { echo "real.exe wrote no rsl files - the launcher didn't start it (see above)"; exit 1; }
112
grep -m1 "Ntasks in X" rsl.error.0000 || true
113
grep -q "SUCCESS COMPLETE REAL_EM" rsl.error.0000 || { tail -40 rsl.error.0000; exit 1; }
114
cp rsl.error.0000 real.rsl
115

116
T0=$(date +%s)
117
rm -f rsl.*
118
$MPIRUN ./wrf.exe &
119
WPID=$!
120
# Fail fast if WRF did not split the work across the cores
121
sleep 90
122
if grep -q "Ntasks in X *1 *, *ntasks in Y *1" rsl.error.0000 2>/dev/null && [ "$NP" -gt 1 ]; then
123
  echo "WRF is running on 1 core only - stopping so we don't waste hours"; kill $WPID; sleep 5; exit 1
124
fi
125
grep -m1 "Ntasks in X" rsl.error.0000 || true
126
wait $WPID || true
127
echo "wrf.exe took $(( ($(date +%s)-T0)/60 )) min on $NP cores"
128
grep -q "SUCCESS COMPLETE WRF" rsl.error.0000 || { tail -60 rsl.error.0000; exit 1; }
129
ls -lh wrfout_d03_* | tail -3
130
