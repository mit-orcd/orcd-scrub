#!/usr/bin/env bash
# Test: ZFS parameters are set while a scrub of ours runs and put back at every
# end of the run. Uses the mock zpool, a fake clock and a directory that stands
# in for /sys/module/zfs/parameters.
#   tests/tunables.sh            run all cases
#   tests/tunables.sh -v         also print the output of every run
#   env: SIM_SCRIPT=path         script under test (default ../orcd-scrub.sh)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
VERBOSE=0; [[ ${1:-} == -v ]] && VERBOSE=1
SCRIPT=${SIM_SCRIPT:-$HERE/../orcd-scrub.sh}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
P=$W/params
export TZ=${TZ:-America/New_York} MOCK_POOLS="data1 data2"
export MOCK_ZPOOL_STATE=$W/mock.json ORCD_TEST_CLOCK=$W/clock
export ORCD_SCRUB_CONF=$W/conf ORCD_ZFS_PARAM_DIR=$P ORCD_BOOT_ID_FILE=$W/boot_id
export ZPOOL=$W/zpool W P HERE

NAMES="zfs_scan_vdev_limit zfs_vdev_scrub_max_active zfs_vdev_scrub_min_active zfs_vdev_nia_credit zfs_vdev_nia_delay zfs_scrub_min_time_ms"
HOST="16777216 3 1 5 20 1000"        # this host: scrubs tuned down for the users
FAST="134217728 8 1 5 5 1000"        # SCRUB_TUNABLES defaults

# zpool wrapper: logs the parameters at every scrub command of a real pool and
# runs $W/hook.sh once, at the first status call after a scrub (re)started.
cat > "$W/zpool" <<'EOF'
#!/usr/bin/env bash
vals() { local n o=""; for n in zfs_scan_vdev_limit zfs_vdev_scrub_max_active zfs_vdev_scrub_min_active zfs_vdev_nia_credit zfs_vdev_nia_delay zfs_scrub_min_time_ms; do o+="${o:+ }$(cat "$P/$n" 2>/dev/null || echo -)"; done; echo "$o"; }
pool=${*: -1}
if [[ $1 == scrub && $pool == data[12] ]]; then
    echo "$* | $(vals)" >> "$W/zpool.log"
    case $2 in -p|-s) ;; *)
        [[ -e $W/fail-start ]] && { echo "mock: cannot start scrub" >&2; exit 1; }
        : > "$W/started" ;;
    esac
fi
if [[ $1 == status && -e $W/hook.sh && -e $W/started ]]; then
    mv "$W/hook.sh" "$W/hook.run"; echo "$(vals)" > "$W/at-hook"; bash "$W/hook.run"
fi
exec python3 "$HERE/zpool" "$@"
EOF
chmod +x "$W/zpool"

pass=0; fail=0
ok()   { pass=$((pass+1)); echo "  ok    $*"; }
bad()  { fail=$((fail+1)); echo "  FAIL  $*"; }
vals() { local n o=""; for n in $NAMES; do o+="${o:+ }$(cat "$P/$n")"; done; echo "$o"; }
is()   { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }
has()  { if grep -qE -- "$2" "$W/out"; then ok "$1"; else bad "$1: no /$2/ in output"; sed 's/^/        /' "$W/out"; fi; }
hasnt(){ if grep -qE -- "$2" "$W/out"; then bad "$1: unexpected /$2/"; else ok "$1"; fi; }
at()   { date -d "$1" +%s > "$W/clock"; }
later(){ echo $(( $(cat "$W/clock") + $1 )) > "$W/clock"; }
S()    { bash "$SCRIPT" "$@" > "$W/out" 2>&1; local rc=$?; (( VERBOSE )) && sed 's/^/      | /' "$W/out"; return $rc; }
# run with the pid in $W/pid, so a hook can signal the monitor
R()    { ( bash -c 'echo $$ > "$W/pid"; exec bash "$0" "$@"' "$SCRIPT" "$@" > "$W/out" 2>&1; exit $? ) 2>/dev/null; local rc=$?
         (( VERBOSE )) && sed 's/^/      | /' "$W/out"
         local i p     # after a SIGKILL its children may hold the pool lock a moment longer
         for p in data1 data2; do
             for i in 1 2 3 4 5 6 7 8 9 10; do flock -n "$W/state/$p.lock" true 2>/dev/null && break; sleep 0.3; done
         done
         return $rc; }
scrub_vals() { grep -E "^scrub ($1)" "$W/zpool.log" | tail -1 | sed 's/.* | //'; }

fresh() {   # [conf lines...]   new host, pools data1 + data2 initialised
    rm -rf "$W/state" "$W"/mock.json* "$W/zpool.log" "$W/started" "$W"/hook.* "$W/fail-start" "$P"
    mkdir -p "$P"
    local n i=0 h; read -r -a h <<<"$HOST"
    for n in $NAMES; do echo "${h[$i]}" > "$P/$n"; i=$((i+1)); done
    echo boot-1 > "$W/boot_id"
    { echo "STATE_DIR=$W/state"; echo "POLL_INTERVAL=1800"; printf '%s\n' "$@"; } > "$W/conf"
    at '2026-10-23 10:00'
    S init data1 --baseline 2026-09-01 --start-now
    S init data2 --baseline 2026-09-01 --start-now
    at '2026-10-24 02:00'
}

echo "1. window fits: fast during the scrub, host values after"
export MOCK_SEC_PER_DAY=300
fresh
S plan data1;            has "plan shows the change" 'zfs_scan_vdev_limit 16777216->134217728'
S run --dry-run data1;   is  "dry run changes nothing" "$(vals)" "$HOST"
R run data1;             is  "exit status" $? 0
is  "parameters when the scrub was started" "$(scrub_vals -S)" "$FAST"
is  "parameters after the run"              "$(vals)" "$HOST"
has "log: set"      'ZFS parameters set for this run: zfs_scan_vdev_limit=134217728 \(was 16777216\)'
has "log: put back" 'ZFS parameters put back: .*zfs_scan_vdev_limit=16777216 \(was 134217728\)'
has "completed"     'completed in'
[[ ! -e $W/state/.tunables && ! -e $W/state/data1.tuned ]] && ok "no saved values or marker left" || bad "leftovers: $(ls -A "$W/state")"

echo "2. not due: nothing is touched"
later 86400; S run data1; has "not due" 'not due'; hasnt "no parameter message" 'ZFS parameters'
is "parameters" "$(vals)" "$HOST"

echo "3. too slow -> paused at MAX_RUNTIME: put back; set again for the resume"
export MOCK_SEC_PER_DAY=3000
fresh "ON_TOO_SLOW=pause" "ETA_CUT=no"
R run data1; has "paused" 'scrub PAUSED'
is "at the pause the scrub still had the fast values" "$(scrub_vals -p)" "$FAST"
is "parameters while paused" "$(vals)" "$HOST"
later $((7*86400)); R run data1; has "resumed" 'resuming paused scrub'
is "parameters at the resume" "$(scrub_vals data1)" "$FAST"
has "completed" 'completed in'; is "parameters after the run" "$(vals)" "$HOST"

echo "4. too slow -> stopped and window halved: put back"
fresh "ON_TOO_SLOW=halve"
R run data1; has "halved" 'window cut to'; is "parameters after the cut" "$(vals)" "$HOST"

echo "5. scrub does not start: put back"
export MOCK_SEC_PER_DAY=300
fresh; : > "$W/fail-start"
R run data1; is "exit status" $? 1; has "error" 'failed to start'
is "parameters" "$(vals)" "$HOST"; rm -f "$W/fail-start"
[[ ! -e $W/state/.tunables && ! -e $W/state/data1.tuned ]] && ok "no leftovers" || bad "leftovers: $(ls -A "$W/state")"

echo "6. service stopped (SIGTERM): scrub paused, parameters put back"
fresh; echo 'kill -TERM "$(cat "$W/pid")"' > "$W/hook.sh"
R run data1; has "paused on stop" 'terminated - scrub paused'
is "parameters during the run" "$(cat "$W/at-hook")" "$FAST"
is "parameters after the stop" "$(vals)" "$HOST"

echo "7. monitor killed (SIGKILL / reattach): stay fast, originals survive the re-attach"
fresh; echo 'kill -KILL "$(cat "$W/pid")"' > "$W/hook.sh"
R run data1
is "parameters after the kill (scrub runs on)" "$(vals)" "$FAST"
S status data1; has "status names the run" 'zfs parameters : set for the run of data1'
later 600; R run data1; has "re-attached" 're-attaching to running scrub'
has "nothing to set" 'already at the values for a run'; has "completed" 'completed in'
is "parameters after the run: the values from before the first start" "$(vals)" "$HOST"

echo "8. monitor killed, scrub finished unattended: put back by the next timer run"
fresh; echo 'kill -KILL "$(cat "$W/pid")"' > "$W/hook.sh"
R run data1; is "parameters after the kill" "$(vals)" "$FAST"
later $((3*86400)); R run data1; has "credited" 'finished unattended'
is "parameters" "$(vals)" "$HOST"

echo "9. monitor killed, scrub cancelled by hand: put back by the next timer run"
fresh; echo 'kill -KILL "$(cat "$W/pid")"' > "$W/hook.sh"
R run data1; "$W/zpool" scrub -s data1
S status data1; has "status says so" 'still set .* by a run that was killed'
later 86400; R run data1; has "not due" 'not due'; is "parameters" "$(vals)" "$HOST"

echo "10. reboot after a kill: saved values are dropped, not put back"
fresh; echo 'kill -KILL "$(cat "$W/pid")"' > "$W/hook.sh"
R run data1; echo boot-2 > "$W/boot_id"
echo 4194304 > "$P/zfs_scan_vdev_limit"; echo 2 > "$P/zfs_vdev_scrub_max_active"      # modprobe.d after the reboot
echo 1 > "$P/zfs_vdev_scrub_min_active"; echo 5 > "$P/zfs_vdev_nia_credit"; echo 5 > "$P/zfs_vdev_nia_delay"
later 600; R run data1; has "dropped" 'dropping ZFS parameter values saved before the last reboot'
has "completed" 'completed in'
is "parameters after the run: the values of this boot" "$(vals)" "4194304 2 1 5 5 1000"

echo "11. two pools at once (SERIALIZE_POOLS=no): put back when the last one ends"
fresh "SERIALIZE_POOLS=no"; echo 'kill -KILL "$(cat "$W/pid")"' > "$W/hook.sh"
MOCK_SEC_PER_DAY=1200 R run data2            # data2 scrubs on, unmonitored, ~18 h of work
R run data1; has "data1 completed" 'completed in'
has "stay set" 'ZFS parameters stay set: still used by the scrub of data2'
is "parameters while data2 still scrubs" "$(vals)" "$FAST"
R run data2; has "data2 completed" 'completed in'
is "parameters after the last run" "$(vals)" "$HOST"

echo "12. a value changed by hand during the run is left alone"
fresh; echo 'echo 4194304 > "$P/zfs_scan_vdev_limit"' > "$W/hook.sh"
R run data1; has "warning" 'zfs_scan_vdev_limit is 4194304, not the 134217728 set for the run'
is "parameters: hand-set value kept, the rest put back" "$(vals)" "4194304 3 1 5 20 1000"

echo "13. tunables --restore during a run: normal values now, nothing more at the end"
fresh; echo "bash '$SCRIPT'"' tunables --restore > "$W/restore.out" 2>&1; cat "$P/zfs_scan_vdev_limit" > "$W/after-restore"' > "$W/hook.sh"
R run data1; has "completed" 'completed in'
is "value right after --restore" "$(cat "$W/after-restore")" 16777216
is "parameters after the run" "$(vals)" "$HOST"
grep -q 'keeps running with these values' "$W/restore.out" && ok "restore names the running scrub" || bad "restore output: $(cat "$W/restore.out")"

echo "14. SCRUB_TUNE=no: parameters are not managed"
fresh "SCRUB_TUNE=no"
R run data1; has "completed" 'completed in'; hasnt "no parameter message" 'ZFS parameters'
is "parameters at the start" "$(scrub_vals -S)" "$HOST"

echo "15. parameter missing in this OpenZFS, bad entry, read-only parameter"
fresh 'SCRUB_TUNABLES="zfs_scan_vdev_limit=134217728 zfs_not_there=1 bogus zfs_vdev_scrub_max_active=8"'
chmod 444 "$P/zfs_vdev_scrub_max_active"
R run data1; has "completed" 'completed in'
has "bad entry reported" "ignoring 'bogus'"
if (( EUID )); then has "failed write reported" 'could not set zfs_vdev_scrub_max_active=8'; fi
is "limit set for the scrub" "$(scrub_vals -S | cut -d' ' -f1)" 134217728
chmod 644 "$P/zfs_vdev_scrub_max_active"; is "parameters after the run" "$(vals)" "$HOST"

echo "16. set / config / tunables"
fresh
S set --check scrub-tune yes; is "set --check: default is yes" $? 0
S set --check scrub-tune False; is "set --check: differs" $? 1
S set scrub-tune False; S config; has "scrub-tune no (Salt's False)" '^SCRUB_TUNE +no$'
S set scrub-tune yes scrub-tunables "zfs_scan_vdev_limit=67108864  zfs_vdev_scrub_max_active=6"
S set --check scrub-tunables "zfs_scan_vdev_limit=67108864 zfs_vdev_scrub_max_active=6"; is "set --check after set" $? 0
S set scrub-tunables "zfs_scan_vdev_limit=fast"; is "bad value refused" $? 1
S tunables; has "tunables table" 'zfs_scan_vdev_limit +16777216 +67108864 +-'; has "tunables state" 'state: normal; a run would change: zfs_scan_vdev_limit 16777216->67108864'
R run data1; is "values from the config used" "$(scrub_vals -S | cut -d' ' -f1,2)" "67108864 6"
is "parameters after the run" "$(vals)" "$HOST"
S tunables --restore; has "nothing to restore" 'nothing to put back'

echo; echo "passed $pass, failed $fail"
(( fail == 0 ))
