#!/usr/bin/env bash
# Test: `orcd-scrub rebase` and the window fields cleared by `init --reinit`.
# Uses the mock zpool (with `zpool history -i`) and a fake clock.
#   tests/rebase.sh            run all cases
#   tests/rebase.sh -v         also print the output of every command
#   env: SIM_SCRIPT=path       script under test (default ../orcd-scrub.sh)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
VERBOSE=0; [[ ${1:-} == -v ]] && VERBOSE=1
SCRIPT=${SIM_SCRIPT:-$HERE/../orcd-scrub.sh}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export TZ=${TZ:-America/New_York}
export MOCK_ZPOOL_STATE=$W/mock.json ORCD_TEST_CLOCK=$W/clock ORCD_SCRUB_CONF=$W/conf
export ORCD_DROPIN_DIR=$W/dropin ORCD_TIMER_UNIT=$HERE/../systemd/orcd-scrub@.timer
export ZPOOL="python3 $HERE/zpool"

pass=0; fail=0
ok()   { pass=$((pass+1)); echo "  ok    $*"; }
bad()  { fail=$((fail+1)); echo "  FAIL  $*"; }
is()   { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }
has()  { if grep -qE -- "$2" "$W/out"; then ok "$1"; else bad "$1: no /$2/ in output"; sed 's/^/        /' "$W/out"; fi; }
hasnt(){ if grep -qE -- "$2" "$W/out"; then bad "$1: unexpected /$2/"; else ok "$1"; fi; }
at()   { date -d "$1" +%s > "$W/clock"; }
later(){ echo $(( $(cat "$W/clock") + $1 )) > "$W/clock"; }
S()    { bash "$SCRIPT" "$@" > "$W/out" 2>&1; local rc=$?; (( VERBOSE )) && sed 's/^/      | /' "$W/out"; return $rc; }
Z()    { $ZPOOL "$@"; }
key()  { sed -n "s/^$1=//p" "$W/state/data1.state"; }
ep()   { date -d "$1" +%s; }
scan() { Z status data1 | sed -n 's/^ *scan: //p'; }

fresh() {   # [conf lines...]
    rm -rf "$W/state" "$W"/mock.json*
    { echo "STATE_DIR=$W/state"; echo "POLL_INTERVAL=1800"; echo "SCRUB_TUNE=no"
      echo "MAX_RUNTIME=\$((4*86400))"; echo "CHECK_AFTER=\$((3*86400))"; printf '%s\n' "$@"; } > "$W/conf"
}
full_scrub() {  # start "YYYY-MM-DD HH:MM": a full `zpool scrub` that runs to completion
    at "$1"; Z scrub data1; later $((10*86400)); Z status data1 >/dev/null
}

echo "1. hstor013 data2: reinit after a halved and a paused run leaves no old window"
export MOCK_SEC_PER_DAY=3900
fresh "ETA_CUT=no"
at '2026-11-23 13:45'; S init data1 --reinit --baseline 2026-10-01 --start-now; S kick data1; S run data1
at '2026-11-25 15:00'; S init data1 --reinit --baseline 2026-07-01 --start-now; S kick data1; S run data1
has "Nov 25 run cut to /4" 'window cut to 1/4 = 37d04h00m'
at '2026-12-10 02:03'
MOCK_SEC_PER_DAY=400000 bash "$SCRIPT" run data1 > "$W/out" 2>&1 & pid=$!
sleep 3; kill -TERM $pid; wait $pid; has "Dec 10 catch-up paused on stop" 'terminated - scrub paused'
at '2026-12-10 05:28'; Z scrub -s data1
at '2026-12-10 05:29'; S init data1 --reinit --baseline '2026-12-01 01:00'
S status data1; has "active window cleared" 'active window  : -$'
is "ACTIVE_ACC cleared" "$(key ACTIVE_ACC)" 0
is "cut reference cleared" "$(key CUT_START) $(key CUT_PROJ)" "-1 0"
has "next start Jan 1" 'next start     : Fri 2027-01-01 02:00 .* - new monthly cycle'
at '2027-01-01 02:03'; S run data1
has "Jan 1 window from the new base" 'scrubbing window 2026-11-30 01:00 \.\. 2027-01-01 02:03'

echo "2. --from-full-scrub after a full scrub, with a window scrub of ours cancelled after it"
export MOCK_SEC_PER_DAY=300
fresh
at '2026-11-01 02:05'; S init data1 --baseline 2026-10-01 --start-now; S run data1
has "window scrub of ours" 'completed in'
full_scrub '2026-12-02 14:10'                         # ~28h of work, done Dec 3
at '2026-12-10 02:03'
sed -i 's/^LAST_RESULT=.*/LAST_RESULT=halved/; s/^WINDOW_LIMIT=.*/WINDOW_LIMIT=3196800/' "$W/state/data1.state"
S kick data1
MOCK_SEC_PER_DAY=400000 bash "$SCRIPT" run data1 > "$W/out" 2>&1 & pid=$!
sleep 3; kill -TERM $pid; wait $pid
at '2026-12-10 05:28'; Z scrub -s data1
at '2026-12-10 05:40'
cp "$W/state/data1.state" "$W/before"
S rebase data1 --from-full-scrub --dry-run; is "dry run exit" $? 0
has "dry run says what it would do" 'would rebase watermark .* -> 2026-12-02 14:10 \(full scrub '
cmp -s "$W/before" "$W/state/data1.state" && ok "dry run changed nothing" || bad "dry run changed the state"
S rebase data1 --from-full-scrub; is "rebase exit" $? 0
has "found the full scrub" 'rebased: watermark -> 2026-12-02 14:10 \(full scrub 2026-12-02 14:10 EST -> 2026-12-03'
has "next start printed" 'next start: Fri 2027-01-01 02:00 .* - new monthly cycle'
is "watermark = full scrub start" "$(key WATERMARK)" "$(ep '2026-12-02 14:10')"
is "cycle end = watermark" "$(key CYCLE_END)" "$(ep '2026-12-02 14:10')"
is "state" "$(key RUN_STATE)/$(key LAST_RESULT)/$(key LAST_CYCLE_MONTH)" "idle/rebased/2026-12"
is "learned limit kept" "$(key WINDOW_LIMIT)" 3196800
S status data1; has "active window cleared" 'active window  : -$'
has "history line" '\|rebased\|2026-12-02 14:10\|2026-12-02 14:10\|full scrub .*; was watermark'
for d in '2026-12-11 02:03' '2026-12-31 02:03'; do at "$d"; S run data1; has "not due $d" 'not due: caught up'; done
at '2027-01-01 02:03'; S run data1
has "Jan 1 window" 'scrubbing window 2026-12-01 14:10 \.\. 2027-01-01 02:03'

echo "3. a resumed window scrub is not a full scrub"
fresh
at '2026-11-01 02:05'; S init data1 --baseline 2026-10-01
Z scrub -S '2026-10-01 00:00' -E '2026-11-01 00:00' data1; later 600; Z scrub -p data1
later 3600; Z scrub data1; later $((5*86400)); Z status data1 >/dev/null
is "mock: that scrub finished" "$(scan | cut -c1-14)" "scrub repaired"
S rebase data1 --from-full-scrub; is "refused" $? 1
has "reason" 'no full scrub ran to completion'

echo "4. cancelled full scrub does not count; the older completed one does"
fresh
at '2026-11-01 02:05'; S init data1 --baseline 2026-10-01
full_scrub '2026-11-10 09:00'
at '2026-12-05 09:00'; Z scrub data1; later 3600; Z scrub -s data1
S rebase data1 --from-full-scrub; is "rebase exit" $? 0
has "uses the completed one" 'watermark -> 2026-11-10 09:00'

echo "5. refusals: scrub running, run active, foreign paused, older base, future, bad args"
fresh
at '2026-11-01 02:05'; S init data1 --baseline '2026-11-20 00:00'
at '2026-12-05 09:00'; Z scrub data1
S rebase data1 --at '2026-12-01 00:00'; is "full scrub still running: exit" $? 1; has "wait" 'is scrubbing - wait until it is done'
Z scrub -p data1
S rebase data1 --at '2026-12-01 00:00'; is "foreign paused scrub: exit" $? 1; has "not ours" 'paused scrub that is not ours'
Z scrub -s data1
flock "$W/state/data1.lock" sleep 3 & sleep 0.5
S rebase data1 --at '2026-12-01 00:00'; is "run active: exit" $? 1; has "stop it first" 'a run is active'
wait
S rebase data1 --at '2026-11-10 00:00'; is "older than the watermark: exit" $? 1; has "nothing to gain" 'nothing to gain'
S rebase data1 --at '2026-11-10 00:00' --force; is "--force: exit" $? 0
is "--force moved it back" "$(key WATERMARK)" "$(ep '2026-11-10 00:00')"
S rebase data1 --at '2026-12-25 00:00'; is "future: exit" $? 1; has "future" 'is in the future'
S rebase data1; is "no source: exit" $? 1
S rebase data1 --from-full-scrub --at '2026-12-01 00:00'; is "two sources: exit" $? 1
S rebase data1 --from-full-scrub; is "no full scrub at all: exit" $? 1

echo "6. a paused scrub of ours is cancelled by rebase"
export MOCK_SEC_PER_DAY=30000
fresh "ON_TOO_SLOW=pause" "ETA_CUT=no" "MAX_RUNTIME=\$((24*3600))" "CHECK_AFTER=\$((12*3600))"
at '2026-11-01 02:05'; S init data1 --baseline 2026-09-01 --start-now; S run data1
has "paused at MAX_RUNTIME" 'scrub PAUSED'
is "ours is paused" "$(key RUN_STATE)" paused
later 3600; S rebase data1 --at '2026-11-01 02:00'
has "cancelled" 'cancelling our paused scrub of 2026-08-31 00:00'
is "pool scan" "$(scan | cut -c1-14)" "scrub canceled"
is "state" "$(key RUN_STATE)/$(key LAST_RESULT)/$(key ACTIVE_START)" "idle/rebased/0"

echo "7. cycle month set ahead is kept; errors in the full scrub"
export MOCK_SEC_PER_DAY=300
fresh
at '2026-11-01 02:05'; S init data1 --baseline 2026-10-01
sed -i 's/^LAST_CYCLE_MONTH=.*/LAST_CYCLE_MONTH=2027-01/' "$W/state/data1.state"
MOCK_FULL_ERRORS=2 full_scrub '2026-12-02 14:10'
at '2026-12-10 06:00'
echo "ADVANCE_ON_ERRORS=no" >> "$W/conf"
S rebase data1 --from-full-scrub; is "errors + ADVANCE_ON_ERRORS=no: exit" $? 1; has "reason" 'reported 2 errors'
sed -i '/^ADVANCE_ON_ERRORS/d' "$W/conf"
S rebase data1 --from-full-scrub; is "errors, default: exit" $? 0; has "warned" 'reported 2 errors'
is "cycle month kept" "$(key LAST_CYCLE_MONTH)" 2027-01
S status data1; has "next start Feb 1" 'next start     : Mon 2027-02-01 02:00'

echo "8. history without internal events"
export MOCK_HISTORY_NO_INTERNAL=1
fresh
at '2026-11-01 02:05'; S init data1 --baseline 2026-10-01
full_scrub '2026-12-02 14:10'
at '2026-12-10 06:00'; S rebase data1 --from-full-scrub; is "full scrub found from commands + status" $? 0
has "watermark" 'watermark -> 2026-12-02 14:10'
fresh
at '2026-11-01 02:05'; S init data1 --baseline 2026-10-01
Z scrub -S '2026-10-01 00:00' -E '2026-11-01 00:00' data1; later 600; Z scrub -p data1
later 3600; Z scrub data1; later $((5*86400)); Z status data1 >/dev/null
S rebase data1 --from-full-scrub; is "resume is not a full scrub: exit" $? 1
unset MOCK_HISTORY_NO_INTERNAL

echo "9. -S before the pool's date->txg history (mintxg 0) is still a window scrub"
export MOCK_FEATURE_SINCE=2026-10-20 MOCK_SEC_PER_DAY=30
fresh
at '2026-11-01 02:05'; S init data1 --baseline 2026-10-01 --start-now; S run data1
has "window scrub ran" 'completed in'
Z history -i data1 > "$W/out"; has "its setup has mintxg=0" 'scan setup func=1 mintxg=0'
S rebase data1 --from-full-scrub; is "not taken as full: exit" $? 1
unset MOCK_FEATURE_SINCE

echo; echo "passed $pass, failed $fail"
(( fail == 0 ))
