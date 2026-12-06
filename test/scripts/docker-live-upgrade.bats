#!/usr/bin/env bats
#
# This script decides which containers to leave alone, which processes to signal, and in what order to
# start things, so those decisions are what is tested: a restored container is never touched, an
# orphan is always stopped before its container is started, a reused PID is never signalled, tiers and
# batches run in order, and every outcome maps to its exit code.
#
# Docker is a stateful double reached through DOCKER_BIN: containers live as one line each under
# $FAKE/state, in the same '|'-separated shape the script's inspect template produces, and the wrapped
# "upgrade" is a script that rewrites them. Container processes live under a fake PROC_ROOT, and kill
# is a double reached through KILL_BIN that removes them. KILL_BIN is set for every test and the fake
# PIDs are above any real pid_max, so no test can signal a real process. Every double logs to
# STUB_CALLS, and order assertions read line numbers from that log.

load ../test_helper

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/system/docker-live-upgrade/docker-live-upgrade.sh"
  FAKE="$BATS_TEST_TMPDIR/fake"
  PROC="$BATS_TEST_TMPDIR/proc"
  mkdir -p "$FAKE/state" "$PROC"
  export FAKE PROC
  CONF="$BATS_TEST_TMPDIR/docker-live-upgrade.conf"
  printf 'POLL_INTERVAL=1\n' > "$CONF"
  printf 'true' > "$FAKE/live-restore"
  printf '# no change\n' > "$FAKE/upgrade.sh"
  write_docker_double
  write_kill_double
  write_stat_double
  write_daemon_doubles
  write_tier_command
  pick_timeout
  # Every run asks the TIER_COMMAND double, which gives a container the tier `container` filed for it
  # and nothing, so DEFAULT_TIER, otherwise.
  printf 'TIER_COMMAND=%q\n' "$BATS_TEST_TMPDIR/tier-command" >> "$CONF"
}

########################################
# Writes the TIER_COMMAND double. It logs its argument and answers from $FAKE/tiers/<name>: the file's
# contents are printed, a $FAKE/tiers/<name>.fail holds an exit status, and a $FAKE/tiers/<name>.sleep
# holds seconds to hang first, ignoring SIGTERM as well when $FAKE/tiers/<name>.stubborn exists. With
# $FAKE/tiers/<name>.reads it saves whatever stdin holds to $FAKE/tiers/<name>.got. A name with no file
# prints nothing and succeeds.
########################################
write_tier_command() {
  mkdir -p "$FAKE/tiers"
  cat > "$BATS_TEST_TMPDIR/tier-command" <<'DOUBLE'
#!/usr/bin/env bash
printf 'tier-command %s\n' "$*" >> "$STUB_CALLS"
f="$FAKE/tiers/$1"
[[ -e "$f.reads" ]] && cat > "$f.got"
[[ -e "$f.stubborn" ]] && trap '' TERM
[[ -e "$f.sleep" ]] && sleep "$(cat "$f.sleep")"
[[ -e "$f" ]] && cat "$f"
[[ -e "$f.fail" ]] && exit "$(cat "$f.fail")"
exit 0
DOUBLE
  chmod +x "$BATS_TEST_TMPDIR/tier-command"
}

########################################
# Sets TIMEOUT_BIN to a real GNU timeout when one is installed, which the tool requires on the Debian
# hosts it targets. Where there is none, as on the macOS runners, it is a double that drops the
# --kill-after option and the duration and runs the command with no time limit, and REAL_TIMEOUT stays empty so the test of the limit itself can skip.
########################################
pick_timeout() {
  REAL_TIMEOUT=""
  local candidate
  for candidate in timeout gtimeout; do
    if "$candidate" --version 2>/dev/null | grep -q 'GNU coreutils'; then
      REAL_TIMEOUT=$(command -v "$candidate")
      break
    fi
  done
  if [[ -n "$REAL_TIMEOUT" ]]; then
    TIMEOUT_BIN="$REAL_TIMEOUT"
  else
    printf '#!/usr/bin/env bash\nshift 2\nexec "$@"\n' > "$BATS_TEST_TMPDIR/timeout-double"
    chmod +x "$BATS_TEST_TMPDIR/timeout-double"
    TIMEOUT_BIN="$BATS_TEST_TMPDIR/timeout-double"
  fi
}

########################################
# Writes the doubles for changing the daemon's configuration. `dockerd --validate` accepts any file
# unless $FAKE/dockerd-rejects exists. `systemctl reload docker` makes the running daemon (the docker
# double's $FAKE/live-restore) take live-restore from $FAKE/daemon.json, unless $FAKE/reload-ignored
# exists; a missing file or key means off.
########################################
write_daemon_doubles() {
  cat > "$BATS_TEST_TMPDIR/dockerd-double" <<'DOUBLE'
#!/usr/bin/env bash
printf 'dockerd %s\n' "$*" >> "$STUB_CALLS"
[[ -e "$FAKE/dockerd-rejects" ]] && exit 1
exit 0
DOUBLE
  cat > "$BATS_TEST_TMPDIR/systemctl-double" <<'DOUBLE'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$STUB_CALLS"
[[ -e "$FAKE/reload-ignored" ]] && exit 0
if [[ -e "$FAKE/daemon.json" ]]; then
  jq -j '."live-restore" // false | tostring' "$FAKE/daemon.json" > "$FAKE/live-restore"
else
  printf 'false' > "$FAKE/live-restore"
fi
DOUBLE
  chmod +x "$BATS_TEST_TMPDIR/dockerd-double" "$BATS_TEST_TMPDIR/systemctl-double"
}

########################################
# Writes the stat double. It describes a path from $FAKE/stat/<path with / as _>, which holds what
# `stat -L -c '%F %d:%i'` would print (e.g. "socket 26:100"), and fails for a path with no fixture.
########################################
write_stat_double() {
  mkdir -p "$FAKE/stat"
  cat > "$BATS_TEST_TMPDIR/stat-double" <<'DOUBLE'
#!/usr/bin/env bash
printf 'stat %s\n' "$*" >> "$STUB_CALLS"
f="$FAKE/stat/$(printf '%s' "${*: -1}" | tr / _)"
[[ -e "$f" ]] || exit 1
cat "$f"
DOUBLE
  chmod +x "$BATS_TEST_TMPDIR/stat-double"
}

########################################
# Describes a path to the stat double.
# Arguments:
#   The path.
#   What stat prints for it, e.g. "socket 26:100".
########################################
host_path() {
  printf '%s\n' "$2" > "$FAKE/stat/$(printf '%s' "$1" | tr / _)"
}

########################################
# Writes the docker double. It answers exactly the calls the script makes: info, ps, inspect (by ID or
# by name), start and restart. start and restart give the container a new start time, a new PID and a healthy status,
# unless a fixture under $FAKE says the start fails, the container exits, or it never becomes healthy.
# inspect reports a container as starting while $FAKE/starting-<id> counts down, logging when it ends.
# ps fails when $FAKE/ps-fails exists.
########################################
write_docker_double() {
  cat > "$BATS_TEST_TMPDIR/docker-double" <<'DOUBLE'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
case "$1" in
  info)
    [[ -e "$FAKE/daemon-down" ]] && exit 1
    if [[ "$*" == *LiveRestoreEnabled* ]]; then cat "$FAKE/live-restore"; else echo ID; fi
    ;;
  ps)
    [[ -e "$FAKE/ps-fails" ]] && exit 1
    for f in "$FAKE/state"/*; do
      [[ -e "$f" ]] || continue
      IFS='|' read -r id _ status _ <"$f"
      [[ "$status" == running ]] && echo "$id"
    done
    ;;
  inspect)
    id="${*: -1}" f="$FAKE/state/${*: -1}"
    # Like Docker, a name finds the container that carries it.
    if [[ ! -e "$f" ]]; then
      for g in "$FAKE/state"/*; do
        [[ -e "$g" ]] || continue
        IFS='|' read -r gid gname _ <"$g"
        if [[ "$gname" == "/$id" ]]; then
          id="$gid" f="$g"
          break
        fi
      done
    fi
    [[ -e "$f" ]] || exit 1
    # $FAKE/crash-after-<id> holds how many more lookups find the container running before it exits.
    if [[ -e "$FAKE/crash-after-$id" ]]; then
      n=$(cat "$FAKE/crash-after-$id")
      if (( n > 0 )); then
        echo $(( n - 1 )) > "$FAKE/crash-after-$id"
      else
        rm "$FAKE/crash-after-$id"
        IFS='|' read -r a b c rest <"$f"
        printf '%s|%s|exited|%s\n' "$a" "$b" "$rest" > "$f"
      fi
    fi
    # $FAKE/restarting-<id> holds "<skip> <count>": after <skip> ordinary lookups, the next <count>
    # report the container as restarting.
    if [[ -e "$FAKE/restarting-$id" ]]; then
      read -r skip n <"$FAKE/restarting-$id"
      if (( skip > 0 )); then
        echo "$(( skip - 1 )) $n" > "$FAKE/restarting-$id"
      elif (( n > 0 )); then
        echo "0 $(( n - 1 ))" > "$FAKE/restarting-$id"
        IFS='|' read -r a b _ rest <"$f"
        printf '%s|%s|restarting|%s\n' "$a" "$b" "$rest"
        printf 'docker-restarting %s\n' "$id" >> "$STUB_CALLS"
        exit 0
      else
        rm "$FAKE/restarting-$id"
      fi
    fi
    # $FAKE/starting-<id> holds how many more lookups report the container as still starting.
    if [[ -e "$FAKE/starting-$id" ]]; then
      n=$(cat "$FAKE/starting-$id")
      if (( n > 0 )); then
        echo $(( n - 1 )) > "$FAKE/starting-$id"
        IFS='|' read -r a b c d e _ rest <"$f"
        printf '%s|%s|%s|%s|%s|starting|%s\n' "$a" "$b" "$c" "$d" "$e" "$rest"
        exit 0
      fi
      rm "$FAKE/starting-$id"
      printf 'docker-healthy %s\n' "$id" >> "$STUB_CALLS"
    fi
    cat "$f"
    ;;
  start | restart)
    id="$2" f="$FAKE/state/$2"
    [[ -e "$FAKE/fail-start-$id" ]] && exit 1
    IFS='|' read -r id name _ _ _ health label parent stop compose <"$f"
    if [[ -e "$FAKE/unhealthy-$id" ]]; then health=unhealthy; elif [[ "$health" != none ]]; then health=healthy; fi
    state=running
    [[ -e "$FAKE/exits-$id" ]] && state=exited
    printf '%s|%s|%s|restarted|9999800|%s|%s|%s|%s|%s\n' "$id" "$name" "$state" "$health" "$label" "$parent" "$stop" "${compose:-<no value>|<no value>|<no value>}" >"$f"
    echo "$id"
    ;;
esac
exit 0
DOUBLE
  chmod +x "$BATS_TEST_TMPDIR/docker-double"
}

########################################
# Writes the kill double: SIGTERM removes the fake process unless $FAKE/ignores-term-<pid> exists, and
# SIGKILL removes it unless $FAKE/unkillable-<pid> exists.
########################################
write_kill_double() {
  cat > "$BATS_TEST_TMPDIR/kill-double" <<'DOUBLE'
#!/usr/bin/env bash
printf 'kill %s\n' "$*" >> "$STUB_CALLS"
pid="$2"
case "$1" in
  -TERM) [[ -e "$FAKE/ignores-term-$pid" ]] || rm -rf "${PROC:?}/$pid" ;;
  -KILL) [[ -e "$FAKE/unkillable-$pid" ]] || rm -rf "${PROC:?}/$pid" ;;
esac
DOUBLE
  chmod +x "$BATS_TEST_TMPDIR/kill-double"
}

########################################
# Writes a container's current state.
# Arguments:
#   id, name, status, started, pid, then optionally health (default healthy), tier, cgroup parent,
#   stop timeout, Compose project, Compose service, Compose depends_on, network mode (default bridge),
#   bind sources (each followed by ';'). A numeric tier is what the TIER_COMMAND double answers for the
#   container's name; "set" instead marks it as carrying the docker-live-upgrade.tier label, which
#   the inspect template reports as "set" or nothing. An absent Compose label or stop timeout reads
#   "<no value>", as real Docker prints it.
########################################
container() {
  local label=""
  case "${7:-}" in
    "") ;;
    set) label=set ;;
    *) printf '%s\n' "$7" > "$FAKE/tiers/$2" ;;
  esac
  printf '%s|/%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" "${6:-healthy}" "$label" "${8:-}" "${9:-<no value>}" "${10:-<no value>}" "${11:-<no value>}" "${12:-<no value>}" "${13:-bridge}" "${14:-}" > "$FAKE/state/$1"
}

########################################
# Marks a container as lost by the daemon: exited, keeping every other field, as the wrapped upgrade.
# Arguments:
#   Container IDs.
########################################
lost_in_upgrade() {
  local id
  for id in "$@"; do
    printf 'IFS="|" read -r id n s st p h rest <"$FAKE/state/%s"; printf "%%s|%%s|exited|%%s|0|%%s|%%s\\n" "$id" "$n" "$st" "$h" "$rest" >"$FAKE/state/%s"\n' "$id" "$id"
  done > "$FAKE/upgrade.sh"
}

########################################
# Makes a fake process alive under PROC_ROOT, belonging to the named container.
# Arguments:
#   pid, container id.
########################################
process() {
  mkdir -p "$PROC/$1"
  printf '0::/system.slice/docker-%s.scope\n' "$2" > "$PROC/$1/cgroup"
}

########################################
# Sets what the wrapped upgrade does, as a bash snippet run when the script runs its command. The
# helpers above are not available inside it, so it writes state lines directly.
# Arguments:
#   The snippet.
########################################
upgrade_does() {
  printf '%s\n' "$1" > "$FAKE/upgrade.sh"
}

########################################
# Runs main as though root, with the doubles and the fixture config.
#
# EUID is not assignable, so require_root is replaced for the run; the refusal is asserted
# separately, unpatched. Extra arguments go before the command.
########################################
dlu_run() {
  CONFIG_FILE="$CONF" TIMEOUT_BIN="$TIMEOUT_BIN" DOCKER_BIN="$BATS_TEST_TMPDIR/docker-double" KILL_BIN="$BATS_TEST_TMPDIR/kill-double" STAT_BIN="$BATS_TEST_TMPDIR/stat-double" DAEMON_JSON="$FAKE/daemon.json" DOCKERD_BIN="$BATS_TEST_TMPDIR/dockerd-double" SYSTEMCTL_BIN="$BATS_TEST_TMPDIR/systemctl-double" PROC_ROOT="$PROC" KILL_GRACE=1 run_snippet "$SCRIPT" "
    require_root() { :; }
    main $* -- bash \"\$FAKE/upgrade.sh\"
  "
}

########################################
# Prints the line number of the first call-log entry matching a basic regular expression.
# Arguments:
#   The pattern.
########################################
call_line() {
  grep -n -- "$1" "$STUB_CALLS" | head -1 | cut -d: -f1
}

########################################
# Prints how many call-log entries match a basic regular expression.
#
# Negative assertions are written as a count compared with zero, never as a negated grep: bats runs
# tests under errexit, and a negated command is exempt from it, so it fails a test only as its last
# line and passes silently anywhere else.
# Arguments:
#   The pattern.
########################################
count_calls() {
  grep -c -- "$1" "$STUB_CALLS" || true
}

########################################
# Skips the calling test when running as root, for the assertions about refusing non-root.
########################################
require_non_root() {
  [ "${EUID:-$(id -u)}" -ne 0 ] || skip "asserts the non-root refusal; this run is root"
}

# --- Usage and refusals ------------------------------------------------------------------------

@test "-h prints the usage and succeeds" {
  run_script "$SCRIPT" -h
  [ "$status" -eq 0 ]
  [[ "$output" == *"-- <command>"* ]]
}

@test "no command is a usage error" {
  run_script "$SCRIPT" --
  [ "$status" -eq 1 ]
  [[ "$output" == *"No command given"* ]]
}

@test "a command without '--' is a usage error" {
  run_script "$SCRIPT" apt upgrade
  [ "$status" -eq 1 ]
  [[ "$output" == *"Put the command after '--'"* ]]
}

@test "an unknown option is a usage error" {
  run_script "$SCRIPT" --nope -- true
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown option"* ]]
}

@test "refuses to run as a non-root user" {
  require_non_root
  DOCKER_BIN="$BATS_TEST_TMPDIR/docker-double" run_script "$SCRIPT" -- touch "$FAKE/ran"
  [ "$status" -eq 1 ]
  [[ "$output" == *"must run as root"* ]]
  [ ! -e "$FAKE/ran" ]
}

@test "an unreachable daemon stops the run before the command" {
  touch "$FAKE/daemon-down"
  upgrade_does 'touch "$FAKE/ran"'
  dlu_run
  [ "$status" -eq 1 ]
  [[ "$output" == *"not reachable"* ]]
  [ ! -e "$FAKE/ran" ]
}

# --- Live-restore for the length of the run ------------------------------------------------------

@test "live-restore that is off is on during the command and put back afterwards" {
  printf '{"log-driver": "json-file", "live-restore": false}\n' > "$FAKE/daemon.json"
  printf 'false' > "$FAKE/live-restore"
  container a1 web running t 9999901
  upgrade_does 'cat "$FAKE/live-restore" > "$FAKE/during"; jq -c . "$FAKE/daemon.json" > "$FAKE/file-during"'
  dlu_run
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/during")" = "true" ]
  [ "$(cat "$FAKE/file-during")" = '{"log-driver":"json-file","live-restore":true}' ]
  [ "$(jq -c . "$FAKE/daemon.json")" = '{"log-driver":"json-file","live-restore":false}' ]
  [ "$(cat "$FAKE/live-restore")" = "false" ]
  [[ "$output" == *"turned live-restore on for this run"* ]]
  [[ "$output" == *"turned live-restore back off"* ]]
}

@test "a live-restore key that was absent is removed again, keeping the rest of the file" {
  printf '{"log-driver": "json-file"}\n' > "$FAKE/daemon.json"
  printf 'false' > "$FAKE/live-restore"
  dlu_run
  [ "$status" -eq 0 ]
  [ "$(jq -c . "$FAKE/daemon.json")" = '{"log-driver":"json-file"}' ]
}

@test "a daemon.json the run had to create is removed again" {
  printf 'false' > "$FAKE/live-restore"
  upgrade_does 'test -e "$FAKE/daemon.json" && touch "$FAKE/existed-during"'
  dlu_run
  [ "$status" -eq 0 ]
  [ -e "$FAKE/existed-during" ]
  [ ! -e "$FAKE/daemon.json" ]
}

@test "live-restore that is already on leaves the configuration alone" {
  printf '{"live-restore": true}\n' > "$FAKE/daemon.json"
  dlu_run
  [ "$status" -eq 0 ]
  [ "$(count_calls '^systemctl ')" -eq 0 ]
  [ "$(count_calls '^dockerd ')" -eq 0 ]
}

@test "a configuration the daemon rejects stops the run before the command, file unchanged" {
  printf '{"log-driver": "json-file"}\n' > "$FAKE/daemon.json"
  printf 'false' > "$FAKE/live-restore"
  touch "$FAKE/dockerd-rejects"
  upgrade_does 'touch "$FAKE/ran"'
  dlu_run
  [ "$status" -eq 1 ]
  [ ! -e "$FAKE/ran" ]
  [ "$(jq -c . "$FAKE/daemon.json")" = '{"log-driver":"json-file"}' ]
  [ "$(count_calls '^systemctl ')" -eq 0 ]
}

@test "a reload that does not turn live-restore on is undone and stops the run" {
  printf '{"log-driver": "json-file"}\n' > "$FAKE/daemon.json"
  printf 'false' > "$FAKE/live-restore"
  touch "$FAKE/reload-ignored"
  upgrade_does 'touch "$FAKE/ran"'
  dlu_run
  [ "$status" -eq 1 ]
  [ ! -e "$FAKE/ran" ]
  [ "$(jq -c . "$FAKE/daemon.json")" = '{"log-driver":"json-file"}' ]
}

@test "a daemon.json that is not a JSON object is refused" {
  printf '[1, 2]\n' > "$FAKE/daemon.json"
  printf 'false' > "$FAKE/live-restore"
  dlu_run
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not a JSON object"* ]]
  [ "$(cat "$FAKE/daemon.json")" = '[1, 2]' ]
}

@test "live-restore is put back even when the run fails" {
  printf 'DAEMON_TIMEOUT=1\n' >> "$CONF"
  printf '{"log-driver": "json-file"}\n' > "$FAKE/daemon.json"
  printf 'false' > "$FAKE/live-restore"
  container a1 web running t 9999901
  upgrade_does 'touch "$FAKE/daemon-down"'
  dlu_run
  [ "$status" -eq 3 ]
  [ "$(jq -c . "$FAKE/daemon.json")" = '{"log-driver":"json-file"}' ]
}

@test "live-restore is put back when the run stops early" {
  printf '{"log-driver": "json-file"}\n' > "$FAKE/daemon.json"
  printf 'false' > "$FAKE/live-restore"
  touch "$FAKE/ps-fails"
  dlu_run
  [ "$status" -eq 1 ]
  [ "$(jq -c . "$FAKE/daemon.json")" = '{"log-driver":"json-file"}' ]
}

@test "a container listing Docker refuses stops the run before the command and both hooks" {
  printf 'PRE_HOOK='\''touch "$FAKE/pre"'\''\nPOST_HOOK='\''touch "$FAKE/post"'\''\n' >> "$CONF"
  touch "$FAKE/ps-fails"
  upgrade_does 'touch "$FAKE/ran"'
  dlu_run
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not list the running containers"* ]]
  [ ! -e "$FAKE/ran" ]
  [ ! -e "$FAKE/pre" ]
  [ ! -e "$FAKE/post" ]
}

@test "--debug reports how many containers were recorded" {
  container aaa web running t1 9999901
  dlu_run --debug
  [ "$status" -eq 0 ]
  [[ "$output" == *"recorded 1 running containers"* ]]
}

# The config is sourced, so a setting the tool no longer reads would otherwise be ignored silently and
# change the repair order.
@test "a leftover CGROUP_PARENT_TIERS or TIER_LABEL is refused before the command, pointing at the migration" {
  local setting
  for setting in 'CGROUP_PARENT_TIERS=(system-crit.slice=10)' 'TIER_LABEL=docker-live-upgrade.tier'; do
    printf '%s\n' "$setting" > "$CONF"
    upgrade_does 'touch "$FAKE/ran"'
    dlu_run
    [ "$status" -eq 1 ] || { echo "accepted: $setting" >&2; return 1; }
    [[ "$output" == *"${setting%%=*} is no longer supported; set TIER_COMMAND instead"*"Migrating to TIER_COMMAND"* ]]
    [ ! -e "$FAKE/ran" ]
  done
}

@test "a command found on PATH is accepted as TIER_COMMAND, builtin names included" {
  printf 'TIER_COMMAND=true\n' > "$CONF"
  dlu_run
  [ "$status" -eq 0 ]
  [[ "$output" != *"is not an executable command"* ]]
}

@test "a TIER_COMMAND without GNU timeout to run it under is refused before the command" {
  upgrade_does 'touch "$FAKE/ran"'
  TIMEOUT_BIN="$BATS_TEST_TMPDIR/no-such-timeout" dlu_run
  [ "$status" -eq 1 ]
  [[ "$output" == *"no-such-timeout' was not found; TIER_COMMAND runs under it"* ]]
  [ ! -e "$FAKE/ran" ]
}

# Only the configuration can set a retired setting: a variable of the same name inherited from the
# environment is not mistaken for one.
@test "a retired setting inherited from the environment is not refused" {
  TIER_LABEL=anything dlu_run
  [ "$status" -eq 0 ]
}

@test "a TIER_COMMAND that is not an executable command is refused before the command" {
  local bad
  for bad in "$BATS_TEST_TMPDIR/absent" "no-such-tier-command" "$BATS_TEST_TMPDIR"; do
    printf 'TIER_COMMAND=%q\n' "$bad" > "$CONF"
    upgrade_does 'touch "$FAKE/ran"'
    dlu_run
    [ "$status" -eq 1 ] || { echo "accepted: $bad" >&2; return 1; }
    [[ "$output" == *"is not an executable command"* ]]
    [ ! -e "$FAKE/ran" ]
  done
}

@test "a non-integer TIER_TIMEOUT is rejected" {
  printf 'TIER_TIMEOUT=soon\n' >> "$CONF"
  dlu_run
  [ "$status" -eq 1 ]
  [[ "$output" == *"TIER_TIMEOUT must be a positive integer"* ]]
}

@test "a non-integer timeout is rejected" {
  printf 'HEALTH_TIMEOUT=soon\n' >> "$CONF"
  dlu_run
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEALTH_TIMEOUT must be a positive integer"* ]]
}

# --- Restored containers -----------------------------------------------------------------------

@test "containers live-restored are left alone and the run succeeds" {
  container aaa web running t1 9999901
  container bbb db running t2 9999902
  upgrade_does 'true'
  dlu_run
  [ "$status" -eq 0 ]
  [[ "$output" == *"[INFO]: All 2 containers are running: 2 live-restored."* ]]
  [ "$(count_calls '^docker \(start\|restart\)\|^kill ')" -eq 0 ]
}

@test "containers not running before the command are not checked or started" {
  container aaa web running t1 9999901
  container ccc old exited t0 0
  dlu_run
  [ "$status" -eq 0 ]
  [[ "$output" == *"All 1 containers are running: 1 live-restored."* ]]
  [ "$(count_calls '^docker start ')" -eq 0 ]
}

@test "the command's failure is reported with exit 4 when every container is fine" {
  container aaa web running t1 9999901
  upgrade_does 'exit 7'
  dlu_run
  [ "$status" -eq 4 ]
  [[ "$output" == *"[WARN]: 'bash"*"' exited with status 7; checking the containers anyway."* ]]
  [[ "$output" == *"[WARN]: All 1 containers are running: 1 live-restored. 'bash"*"' exited with status 7."* ]]
  [[ "$output" != *"[ERROR]"* ]]
}

@test "Ctrl-C during the command still checks and repairs the containers" {
  container aaa web running t1 9999901
  # A terminal's Ctrl-C signals the whole foreground group: the script, and the command, which dies of it.
  upgrade_does 'printf "aaa|/web|exited|t1|0|none|<no value>||<no value>\n" > "$FAKE/state/aaa"
kill -INT "$PPID"; kill -INT $$'
  # SIGINT_DEFAULT: a parallel runner starts jobs with SIGINT ignored, which no shell can undo.
  SIGINT_DEFAULT=1 dlu_run
  [ "$status" -eq 4 ]
  [[ "$output" == *"interrupted; checking the containers anyway"* ]]
  stub_called 'docker start aaa'
}

# --- Lost containers ---------------------------------------------------------------------------

@test "a container the daemon restarted itself is reported, not touched" {
  container aaa web running t1 9999901
  upgrade_does 'printf "aaa|/web|running|t9|9999950|healthy|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"restarted by the daemon: web"* ]]
  [ "$(count_calls '^docker \(start\|restart\)\|^kill ')" -eq 0 ]
}

@test "a container lost by the daemon is started and the run reports a repair" {
  container aaa web running t1 9999901
  upgrade_does 'printf "aaa|/web|exited|t1|0|none|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 2 ]
  stub_called 'docker start aaa'
  [[ "$output" == *"[INFO]: All 1 containers are running: 0 live-restored, 1 started after being lost."* ]]
}

@test "an orphaned process is stopped before its container is started" {
  container aaa db running t1 9999901
  process 9999901 aaa
  upgrade_does 'printf "aaa|/db|exited|t1|0|none|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^kill -TERM 9999901')" -lt "$(call_line '^docker start aaa')" ]
  [ ! -e "$PROC/9999901" ]
}

@test "a second instance beside an orphan is restarted once the orphan is gone" {
  container aaa db running t1 9999901
  process 9999901 aaa
  upgrade_does 'printf "aaa|/db|running|t9|9999950|starting|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^kill -TERM 9999901')" -lt "$(call_line '^docker restart aaa')" ]
  [[ "$output" != *"restarted by the daemon"* ]]
}

@test "a reused PID belonging to something else is never signalled" {
  container aaa db running t1 9999901
  mkdir -p "$PROC/9999901"
  printf '0::/user.slice/session-1.scope\n' > "$PROC/9999901/cgroup"
  upgrade_does 'printf "aaa|/db|exited|t1|0|none|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(count_calls '^kill ')" -eq 0 ]
  stub_called 'docker start aaa'
}

@test "an orphan that ignores SIGTERM gets SIGKILL after the container's stop timeout" {
  container aaa db running t1 9999901 healthy "" "" 1
  process 9999901 aaa
  touch "$FAKE/ignores-term-9999901"
  upgrade_does 'printf "aaa|/db|exited|t1|0|none|||1\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^kill -TERM 9999901')" -lt "$(call_line '^kill -KILL 9999901')" ]
  [ "$(call_line '^kill -KILL 9999901')" -lt "$(call_line '^docker start aaa')" ]
}

@test "a container whose orphan survives SIGKILL is not started, and the run fails" {
  container aaa db running t1 9999901 healthy "" "" 1
  container bbb web running t2 9999902
  process 9999901 aaa
  touch "$FAKE/ignores-term-9999901" "$FAKE/unkillable-9999901"
  upgrade_does 'printf "aaa|/db|exited|t1|0|none|||1\n" > "$FAKE/state/aaa"
printf "bbb|/web|exited|t2|0|none|<no value>||<no value>\n" > "$FAKE/state/bbb"'
  dlu_run
  [ "$status" -eq 3 ]
  [ "$(count_calls '^docker start aaa')" -eq 0 ]
  stub_called 'docker start bbb'
  [[ "$output" == *"[ERROR]: 1 of 2 containers need attention: db. Of the rest: 0 live-restored, 1 started after being lost."* ]]
}

# --- Order ------------------------------------------------------------------------------------

@test "containers are started by the tier TIER_COMMAND gives them, then the default" {
  printf '90\n' > "$FAKE/tiers/bulky"
  printf '10\n' > "$FAKE/tiers/critical"
  container a1 bulky running t 9999901
  container a2 plain running t 9999902
  container a3 critical running t 9999903
  upgrade_does 'for f in "$FAKE"/state/*; do IFS="|" read -r id name s st p h l c t <"$f"
printf "%s|%s|exited|%s|0|none|%s|%s|%s\n" "$id" "$name" "$st" "$l" "$c" "$t" >"$f"; done'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker start a3')" -lt "$(call_line '^docker start a2')" ]
  [ "$(call_line '^docker start a2')" -lt "$(call_line '^docker start a1')" ]
  stub_called 'tier-command bulky'
  stub_called 'tier-command plain'
}

# The docker-live-upgrade.tier label gives no tier. A container carrying it is placed by TIER_COMMAND like
# any other, and the label is called out so that it does not look as if it counted.
@test "a container still carrying the retired tier label is warned about and placed by TIER_COMMAND" {
  printf '90\n' > "$FAKE/tiers/labelled"
  container a1 labelled running t 9999901 healthy set
  container a2 plain running t 9999902
  upgrade_does 'for f in "$FAKE"/state/*; do IFS="|" read -r id name s st p h l c t <"$f"
printf "%s|%s|exited|%s|0|none|%s|%s|%s\n" "$id" "$name" "$st" "$l" "$c" "$t" >"$f"; done'
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"labelled carries a docker-live-upgrade.tier label, which is ignored; its tier comes from TIER_COMMAND."* ]]
  [[ "$output" != *"plain carries"* ]]
  [ "$(call_line '^docker start a2')" -lt "$(call_line '^docker start a1')" ]
}

@test "with no TIER_COMMAND every container has DEFAULT_TIER, and nothing is run for it" {
  run_snippet "$SCRIPT" 'TIER_COMMAND="" DEFAULT_TIER=50; resolve_tier web'
  [ "$status" -eq 0 ]
  [ "$output" = "50" ]
}

########################################
# Runs resolve_tier for "web" with the TIER_COMMAND double and DEFAULT_TIER 50.
# Arguments:
#   TIER_TIMEOUT, defaulting to 5.
########################################
tier_of_web() {
  TIMEOUT_BIN="$TIMEOUT_BIN" run_snippet "$SCRIPT" "
    TIER_COMMAND='$BATS_TEST_TMPDIR/tier-command' TIER_TIMEOUT=${1:-5} DEFAULT_TIER=50
    resolve_tier web
  "
}

@test "TIER_COMMAND's output may carry surrounding whitespace" {
  printf '  40\n\n' > "$FAKE/tiers/web"
  tier_of_web
  [ "$status" -eq 0 ]
  [ "$output" = "40" ]
}

@test "a TIER_COMMAND that fails or prints a non-integer falls back with a warning" {
  printf '1\n' > "$FAKE/tiers/web.fail"
  tier_of_web
  [ "$status" -eq 0 ]
  [[ "$output" == *"web: TIER_COMMAND exited with status 1; using DEFAULT_TIER (50)."* ]]
  [[ "$output" == *"50" ]]

  rm "$FAKE/tiers/web.fail"
  local bad
  for bad in high 0 -3 4.5 "1 2" 010 $'10\n20' 1234567890; do
    printf '%s\n' "$bad" > "$FAKE/tiers/web"
    tier_of_web
    [[ "$output" == *"not a positive integer of at most 9 digits; using DEFAULT_TIER (50)."* ]] || { echo "accepted: $bad" >&2; return 1; }
    [[ "$output" == *"50" ]]
  done
}

@test "a tier of nine digits is accepted" {
  printf '123456789\n' > "$FAKE/tiers/web"
  tier_of_web
  [ "$output" = "123456789" ]
}

# The answer is printed with %b on a terminal, so it is shown without control characters or backslashes.
@test "a non-integer answer is shown without control characters or backslashes" {
  printf 'a\\nb\tc\n' > "$FAKE/tiers/web"
  tier_of_web
  [[ "$output" == *"printed 'a?nb?c', not a positive integer"* ]]
}

@test "a TIER_COMMAND that exits 124 itself is reported as exiting, not as timing out" {
  printf '124\n' > "$FAKE/tiers/web.fail"
  tier_of_web
  [[ "$output" == *"web: TIER_COMMAND exited with status 124; using DEFAULT_TIER (50)."* ]]
}

# The wrapped command is often an interactive apt upgrade, whose answers the hook must not take.
@test "TIER_COMMAND reads nothing of the run's stdin" {
  touch "$FAKE/tiers/web.reads"
  printf '10\n' > "$FAKE/tiers/web"
  TIMEOUT_BIN="$TIMEOUT_BIN" run_snippet "$SCRIPT" "
    TIER_COMMAND='$BATS_TEST_TMPDIR/tier-command' TIER_TIMEOUT=5 DEFAULT_TIER=50
    resolve_tier web <<< 'y'
  "
  [ "$output" = "10" ]
  [ -e "$FAKE/tiers/web.got" ]
  [ ! -s "$FAKE/tiers/web.got" ]
}

@test "a hook that ignores SIGTERM is killed soon after TIER_TIMEOUT" {
  [[ -n "$REAL_TIMEOUT" ]] || skip "needs GNU timeout, which the Debian hosts this tool targets have"
  touch "$FAKE/tiers/web.stubborn"
  printf '30\n' > "$FAKE/tiers/web.sleep"
  local before=$SECONDS
  tier_of_web 1
  [ $(( SECONDS - before )) -lt 10 ]
  [[ "$output" == *"web: TIER_COMMAND timed out after 1s"* ]]
}

# The debug line about a missing tier must not end up in the tier, which the run reads from stdout.
@test "--debug with a container TIER_COMMAND gives no tier still repairs it" {
  container aaa web running t1 9999901
  lost_in_upgrade aaa
  dlu_run -d
  [ "$status" -eq 2 ]
  [[ "$output" == *"web: TIER_COMMAND gave no tier; using DEFAULT_TIER (50)."* ]]
  [[ "$output" == *"starting web (1 of 1, tier 50)."* ]]
  stub_called 'docker start aaa'
}

# Printing nothing is how a hook that knows only some containers says it has no tier for this one.
@test "a TIER_COMMAND that prints nothing falls back quietly" {
  tier_of_web
  [ "$status" -eq 0 ]
  [ "$output" = "50" ]
}

@test "a TIER_COMMAND that hangs is stopped after TIER_TIMEOUT and falls back" {
  [[ -n "$REAL_TIMEOUT" ]] || skip "needs GNU timeout, which the Debian hosts this tool targets have"
  printf '30\n' > "$FAKE/tiers/web.sleep"
  printf '10\n' > "$FAKE/tiers/web"
  local before=$SECONDS
  tier_of_web 1
  [ $(( SECONDS - before )) -lt 10 ]
  [[ "$output" == *"web: TIER_COMMAND timed out after 1s; using DEFAULT_TIER (50)."* ]]
  [[ "$output" == *"50" ]]
}

# A hook that cannot place every container still lets the run repair them all.
@test "a failing TIER_COMMAND does not stop the run" {
  printf '2\n' > "$FAKE/tiers/web.fail"
  container aaa web running t1 9999901
  lost_in_upgrade aaa
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"web: TIER_COMMAND exited with status 2"* ]]
  stub_called 'docker start aaa'
}

@test "a batch is waited on before the next batch in the same tier starts" {
  printf 'BATCH_SIZE=2\n' >> "$CONF"
  # Within a tier containers start in name order, so the names fix the batches: [a b], then [c].
  container a1 a running t 9999901
  container a2 b running t 9999902
  container a3 c running t 9999903
  upgrade_does 'for f in "$FAKE"/state/*; do IFS="|" read -r id name rest <"$f"
printf "%s|%s|exited|t|0|healthy|<no value>||<no value>\n" "$id" "$name" >"$f"; done'
  dlu_run
  [ "$status" -eq 2 ]
  local start3 last_wait
  start3=$(call_line '^docker start a3')
  last_wait=$(grep -n '^docker inspect .* a2$' "$STUB_CALLS" | tail -1 | cut -d: -f1)
  [ "$(call_line '^docker start a2')" -lt "$start3" ]
  [ "$last_wait" -lt "$start3" ]
}

# --- Dependencies -----------------------------------------------------------------------------

@test "a container waits for its dependency even when its own tier is earlier, and that is warned about" {
  container n1 db running t 9999901 healthy 90 "" "" shop db
  container e1 api running t 9999902 healthy 50 "" "" shop api "db:service_healthy:false"
  lost_in_upgrade n1 e1
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"api (tier 50) depends on db (tier 90)"* ]]
  local ready
  ready=$(grep -n '^docker inspect .* n1$' "$STUB_CALLS" | tail -1 | cut -d: -f1)
  [ "$(call_line '^docker start n1')" -lt "$(call_line '^docker start e1')" ]
  [ "$ready" -lt "$(call_line '^docker start e1')" ]
}

@test "a container waiting on a dependency does not hold back ready containers in later tiers" {
  container n1 db running t 9999901 healthy 90 "" "" shop db
  container e1 api running t 9999902 healthy 50 "" "" shop api "db:service_healthy:false"
  container w1 web running t 9999903 healthy 60
  lost_in_upgrade n1 e1 w1
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker start w1')" -lt "$(call_line '^docker start n1')" ]
  [ "$(call_line '^docker start n1')" -lt "$(call_line '^docker start e1')" ]
}

@test "a container whose dependency could not be started is not started either" {
  container d1 db running t 9999901 healthy 50 "" "" app db
  container a1 api running t 9999902 healthy 50 "" "" app api "db:service_healthy:false"
  touch "$FAKE/fail-start-d1"
  lost_in_upgrade d1 a1
  dlu_run
  [ "$status" -eq 3 ]
  [ "$(count_calls '^docker start a1')" -eq 0 ]
  [[ "$output" == *"not starting api: its dependency db could not be brought back"* ]]
}

@test "containers whose dependencies form a cycle are reported, not started, and the run ends" {
  container x1 one running t 9999901 healthy 50 "" "" loop one "two:service_started:false"
  container x2 two running t 9999902 healthy 50 "" "" loop two "one:service_started:false"
  lost_in_upgrade x1 x2
  dlu_run
  [ "$status" -eq 3 ]
  [ "$(count_calls '^docker start ')" -eq 0 ]
  [[ "$output" == *"its dependencies form a cycle"* ]]
}

@test "a live-restored dependency does not delay its dependent" {
  container n1 db running t 9999901 healthy 90 "" "" shop db
  container e1 api running t 9999902 healthy 50 "" "" shop api "db:service_healthy:false"
  container w1 web running t 9999903 healthy 60
  lost_in_upgrade e1 w1
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(count_calls '^docker start n1')" -eq 0 ]
  [ "$(call_line '^docker start e1')" -lt "$(call_line '^docker start w1')" ]
}

@test "a dependency is the named service in the same Compose project only" {
  # The other project's db sorts last, so a lookup by service name alone would land on it.
  container b1 db running t 9999902 healthy 90 "" "" beta db
  container b2 app running t 9999903 healthy 10 "" "" beta app "db:service_healthy:false"
  container z1 db running t 9999901 healthy 90 "" "" alpha db
  lost_in_upgrade z1 b2
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker start b2')" -lt "$(call_line '^docker start z1')" ]
}

# --- Ties: restart: true and shared network namespaces ------------------------------------------

########################################
# Marks a container as restarted by the daemon itself: running, with a new start time and PID.
# Arguments:
#   Container ID.
########################################
restarted_by_daemon() {
  printf 'IFS="|" read -r id n s st p h rest <"$FAKE/state/%s"; printf "%%s|%%s|running|daemon|9999700|%%s|%%s\\n" "$id" "$n" "$h" "$rest" >"$FAKE/state/%s"\n' "$1" "$1" >> "$FAKE/upgrade.sh"
}

@test "a live-restored dependent with restart: true is restarted once its repaired dependency is ready" {
  container d1 db running t 9999901 healthy 50 "" "" shop db
  container a1 api running t 9999902 healthy 50 "" "" shop api "db:service_healthy:true"
  lost_in_upgrade d1
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"api is tied to db, which was restarted; restarting it after"* ]]
  [ "$(call_line '^docker start d1')" -lt "$(call_line '^docker restart a1')" ]
  [[ "$output" == *"All 2 containers are running: 0 live-restored, 1 started after being lost, 1 restarted with a container they are tied to."* ]]
}

@test "a live-restored dependent without restart: true is left alone" {
  container d1 db running t 9999901 healthy 50 "" "" shop db
  container a1 api running t 9999902 healthy 50 "" "" shop api "db:service_healthy:false"
  lost_in_upgrade d1
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(count_calls '^docker restart a1')" -eq 0 ]
  [[ "$output" == *"All 2 containers are running: 1 live-restored, 1 started after being lost."* ]]
}

@test "a live-restored container sharing a repaired container's network, named by ID, is restarted after it" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  lost_in_upgrade o1
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker start o1')" -lt "$(call_line '^docker restart s1')" ]
}

@test "a network namespace owner named by container name is resolved too" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:vpn
  lost_in_upgrade o1
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker start o1')" -lt "$(call_line '^docker restart s1')" ]
}

@test "a container tied to one the daemon restarted is restarted, and the daemon's restart is left alone" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon o1
  dlu_run
  [ "$status" -eq 2 ]
  stub_called 'docker restart s1'
  [ "$(count_calls '^docker \(start\|restart\) o1')" -eq 0 ]
  [[ "$output" == *"restarted by the daemon: vpn"* ]]
}

@test "a follower of a container the daemon restarted waits until that container is healthy" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon o1
  printf 'echo 2 > "$FAKE/starting-o1"\n' >> "$FAKE/upgrade.sh"
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker-healthy o1')" -lt "$(call_line '^docker restart s1')" ]
}

@test "waiting on a container the daemon restarted holds back only what is tied to it" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  container d1 dns running t 9999903 healthy 10
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon o1
  printf 'echo 3 > "$FAKE/starting-o1"\n' >> "$FAKE/upgrade.sh"
  printf 'printf "d1|/dns|exited|t|0|healthy|10||<no value>|<no value>|<no value>|<no value>|bridge\\n" > "$FAKE/state/d1"\n' >> "$FAKE/upgrade.sh"
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker start d1')" -lt "$(call_line '^docker-healthy o1')" ]
  [ "$(call_line '^docker-healthy o1')" -lt "$(call_line '^docker restart s1')" ]
}

@test "a follower is not restarted when the container the daemon restarted never becomes healthy" {
  printf 'HEALTH_TIMEOUT=1\n' >> "$CONF"
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon o1
  printf 'echo 99 > "$FAKE/starting-o1"\n' >> "$FAKE/upgrade.sh"
  dlu_run
  [ "$status" -eq 3 ]
  [ "$(count_calls '^docker restart s1')" -eq 0 ]
  [[ "$output" == *"vpn, restarted by the daemon, is not running and healthy"* ]]
  [[ "$output" == *"2 of 2 containers need attention: vpn, client. Of the rest: 0 live-restored."* ]]
  # The summary, not the early report made before the wait, must not list it as restarted.
  [[ "$output" != *"; restarted by the daemon: vpn"* ]]
}

@test "a container the daemon restarted that then exits fails its followers without waiting out the timeout" {
  printf 'HEALTH_TIMEOUT=60\n' >> "$CONF"
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon o1
  printf 'echo 1 > "$FAKE/crash-after-o1"; echo 99 > "$FAKE/starting-o1"\n' >> "$FAKE/upgrade.sh"
  local before=$SECONDS
  dlu_run
  [ "$status" -eq 3 ]
  [ $(( SECONDS - before )) -lt 30 ]
  [ "$(count_calls '^docker restart s1')" -eq 0 ]
  [[ "$output" == *"vpn, restarted by the daemon, exited."* ]]
}

@test "a container the daemon restarted that is briefly restarting still gets its followers restarted" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon o1
  # Running at the verification, then restarting for two checks while its policy backs off.
  printf 'echo "1 2" > "$FAKE/restarting-o1"\n' >> "$FAKE/upgrade.sh"
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(count_calls '^docker-restarting o1')" -eq 2 ]
  stub_called 'docker restart s1'
}

@test "a container tied to one removed during the command is reported as failed, not restored" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 50 "" "" "" "" "" container:o1
  upgrade_does 'rm "$FAKE/state/o1"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"client is tied to vpn, which no longer exists"* ]]
  [[ "$output" == *"2 of 2 containers need attention: vpn, client. Of the rest: 0 live-restored."* ]]
}

@test "a depends_on label with a field after restart still yields the tie" {
  container d1 db running t 9999901 healthy 50 "" "" shop db
  container a1 api running t 9999902 healthy 50 "" "" shop api "db:service_healthy:true:extra"
  lost_in_upgrade d1
  dlu_run
  [ "$status" -eq 2 ]
  stub_called 'docker restart a1'
}

@test "ties are followed transitively, each restart waiting for the one before" {
  container c1 base running t 9999901 healthy 50 "" "" app base
  container b1 mid running t 9999902 healthy 50 "" "" app mid "base:service_healthy:true"
  container a1 top running t 9999903 healthy 50 "" "" app top "mid:service_healthy:true"
  lost_in_upgrade c1
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker start c1')" -lt "$(call_line '^docker restart b1')" ]
  [ "$(call_line '^docker restart b1')" -lt "$(call_line '^docker restart a1')" ]
}

@test "a container tied to a dependency that could not be brought back is left running and reported" {
  container d1 db running t 9999901 healthy 50 "" "" shop db
  container a1 api running t 9999902 healthy 50 "" "" shop api "db:service_healthy:true"
  touch "$FAKE/fail-start-d1"
  lost_in_upgrade d1
  dlu_run
  [ "$status" -eq 3 ]
  [ "$(count_calls '^docker restart a1')" -eq 0 ]
  [[ "$output" == *"not restarting api: db, which it is tied to, could not be brought back; it is still running"* ]]
}

@test "a lost container sharing a network starts after the owner, whatever its tier" {
  container o1 vpn running t 9999901 healthy 50
  container s1 client running t 9999902 healthy 10 "" "" "" "" "" container:o1
  lost_in_upgrade o1 s1
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"client (tier 10) depends on vpn (tier 50)"* ]]
  [ "$(call_line '^docker start o1')" -lt "$(call_line '^docker start s1')" ]
}

# --- Replaced sockets -------------------------------------------------------------------------

@test "a restored container that bind-mounts a replaced socket is restarted onto the new one" {
  host_path /var/run/docker.sock "socket 26:100"
  container a1 dash running t 9999901 healthy "" "" "" "" "" "" bridge "/opt/dash;/var/run/docker.sock;"
  container b1 web running t 9999902
  upgrade_does 'printf "socket 26:200\n" > "$FAKE/stat/_var_run_docker.sock"'
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"[INFO]: dash bind-mounts /var/run/docker.sock, which the command replaced; restarting it."* ]]
  stub_called 'docker restart a1'
  [ "$(count_calls '^docker \(start\|restart\) b1')" -eq 0 ]
  [[ "$output" == *"All 2 containers are running: 1 live-restored, 1 restarted onto a new socket."* ]]
}

@test "a socket that was not replaced leaves its containers alone" {
  host_path /var/run/docker.sock "socket 26:100"
  container a1 dash running t 9999901 healthy "" "" "" "" "" "" bridge "/var/run/docker.sock;"
  dlu_run
  [ "$status" -eq 0 ]
  [ "$(count_calls '^docker restart')" -eq 0 ]
}

@test "a replaced ordinary file does not restart the containers mounting it" {
  host_path /etc/localtime "regular file 2049:100"
  container a1 web running t 9999901 healthy "" "" "" "" "" "" bridge "/etc/localtime;"
  upgrade_does 'printf "regular file 2049:200\n" > "$FAKE/stat/_etc_localtime"'
  dlu_run
  [ "$status" -eq 0 ]
  [ "$(count_calls '^docker restart')" -eq 0 ]
}

@test "a container whose socket is gone is reported as failed, not restarted" {
  host_path /run/app.sock "socket 26:100"
  container a1 client running t 9999901 healthy "" "" "" "" "" "" bridge "/run/app.sock;"
  upgrade_does 'rm "$FAKE/stat/_run_app.sock"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"client bind-mounts /run/app.sock, which no longer exists"* ]]
  [ "$(count_calls '^docker restart a1')" -eq 0 ]
}

@test "a container the daemon restarted already has the new socket and is not restarted again" {
  host_path /var/run/docker.sock "socket 26:100"
  container a1 healer running t 9999901 healthy "" "" "" "" "" "" bridge "/var/run/docker.sock;"
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon a1
  printf 'printf "socket 26:200\\n" > "$FAKE/stat/_var_run_docker.sock"\n' >> "$FAKE/upgrade.sh"
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(count_calls '^docker restart a1')" -eq 0 ]
  [[ "$output" == *"restarted by the daemon: healer"* ]]
}

@test "a container tied to one restarted onto a replaced socket follows it" {
  host_path /var/run/docker.sock "socket 26:100"
  container o1 proxy running t 9999901 healthy "" "" "" "" "" "" bridge "/var/run/docker.sock;"
  container s1 client running t 9999902 healthy "" "" "" "" "" "" container:o1
  upgrade_does 'printf "socket 26:200\n" > "$FAKE/stat/_var_run_docker.sock"'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(call_line '^docker restart o1')" -lt "$(call_line '^docker restart s1')" ]
}

# --- Reporting ---------------------------------------------------------------------------------

@test "containers sharing a replaced socket are reported in one line" {
  host_path /var/run/docker.sock "socket 26:100"
  container a1 alpha running t 9999901 healthy "" "" "" "" "" "" bridge "/var/run/docker.sock;"
  container b1 beta running t 9999902 healthy "" "" "" "" "" "" bridge "/var/run/docker.sock;"
  upgrade_does 'printf "socket 26:200\n" > "$FAKE/stat/_var_run_docker.sock"'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(grep -c 'bind-mount' <<<"$output")" -eq 1 ]
  [[ "$output" == *"[INFO]: 2 containers bind-mount /var/run/docker.sock, which the command replaced; restarting them: alpha, beta."* ]]
}

@test "each restart says how far through the repair it is" {
  container a1 one running t 9999901
  container b1 two running t 9999902
  lost_in_upgrade a1 b1
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" == *"starting one (1 of 2, tier 50)."* ]]
  [[ "$output" == *"starting two (2 of 2, tier 50)."* ]]
}

@test "a repaired run that brought every container back reports no warning or error" {
  container a1 web running t 9999901
  lost_in_upgrade a1
  dlu_run
  [ "$status" -eq 2 ]
  [[ "$output" != *"[WARN]"* ]]
  [[ "$output" != *"[ERROR]"* ]]
}

@test "the summary accounts for every container, by how it got there" {
  host_path /var/run/docker.sock "socket 26:100"
  container r1 kept running t 9999901
  container l1 lost running t 9999902
  container d1 daemoned running t 9999903
  container s1 socketed running t 9999904 healthy "" "" "" "" "" "" bridge "/var/run/docker.sock;"
  container o1 orphaned running t 9999905
  process 9999905 o1
  container g1 gone running t 9999906
  : > "$FAKE/upgrade.sh"
  restarted_by_daemon d1
  printf 'printf "socket 26:200\\n" > "$FAKE/stat/_var_run_docker.sock"\n' >> "$FAKE/upgrade.sh"
  printf 'IFS="|" read -r id n s st p h rest <"$FAKE/state/l1"; printf "%%s|%%s|exited|%%s|0|%%s|%%s\\n" "$id" "$n" "$st" "$h" "$rest" >"$FAKE/state/l1"\n' >> "$FAKE/upgrade.sh"
  printf 'IFS="|" read -r id n s st p h rest <"$FAKE/state/o1"; printf "%%s|%%s|exited|%%s|0|%%s|%%s\\n" "$id" "$n" "$st" "$h" "$rest" >"$FAKE/state/o1"\n' >> "$FAKE/upgrade.sh"
  printf 'rm "$FAKE/state/g1"\n' >> "$FAKE/upgrade.sh"
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"[ERROR]: 1 of 6 containers need attention: gone. Of the rest: 1 live-restored, 1 restarted by the daemon, 1 started after being lost, 1 restarted after an orphaned process was stopped, 1 restarted onto a new socket."* ]]
}

# --- Failures ---------------------------------------------------------------------------------

@test "a container that never becomes healthy fails the run" {
  printf 'HEALTH_TIMEOUT=1\n' >> "$CONF"
  container aaa web running t1 9999901
  touch "$FAKE/unhealthy-aaa"
  upgrade_does 'printf "aaa|/web|exited|t1|0|healthy|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"not running and healthy after 1s"* ]]
}

@test "a started container that exits fails without waiting out the health timeout" {
  printf 'HEALTH_TIMEOUT=60\n' >> "$CONF"
  container aaa web running t1 9999901
  touch "$FAKE/exits-aaa"
  upgrade_does 'printf "aaa|/web|exited|t1|0|healthy|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  local before=$SECONDS
  dlu_run
  [ "$status" -eq 3 ]
  [ $(( SECONDS - before )) -lt 30 ]
}

@test "a failed start fails the run but the other containers are still started" {
  container aaa web running t1 9999901
  container bbb db running t2 9999902
  touch "$FAKE/fail-start-aaa"
  upgrade_does 'printf "aaa|/web|exited|t1|0|none|<no value>||<no value>\n" > "$FAKE/state/aaa"
printf "bbb|/db|exited|t2|0|none|<no value>||<no value>\n" > "$FAKE/state/bbb"'
  dlu_run
  [ "$status" -eq 3 ]
  stub_called 'docker start bbb'
  [[ "$output" == *"1 of 2 containers need attention: web. Of the rest: 0 live-restored, 1 started after being lost."* ]]
}

@test "a container removed during the command is reported as failed" {
  container aaa web running t1 9999901
  upgrade_does 'rm "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"web no longer exists"* ]]
}

# A deploy alongside the command (`docker compose up -d`) removes the container and creates a new one
# under the same name, which the snapshot never saw.
@test "a container replaced during the run by one that is running is reported, not failed" {
  container aaa web running t1 9999901
  container ccc db running t3 9999903
  upgrade_does 'rm "$FAKE/state/aaa"; printf "bbb|/web|running|t9|9999950|healthy|<no value>||<no value>\n" > "$FAKE/state/bbb"'
  dlu_run
  [ "$status" -eq 0 ]
  [[ "$output" == *"web was replaced during the run, and the new container is running."* ]]
  [[ "$output" == *"All 2 containers are running: 1 live-restored, 1 replaced during the run (web)."* ]]
  [[ "$output" != *"[ERROR]"* ]]
  [ "$(count_calls '^docker start\|^docker restart')" -eq 0 ]
}

@test "a replacement that has exited fails the run" {
  container aaa web running t1 9999901
  upgrade_does 'rm "$FAKE/state/aaa"; printf "bbb|/web|exited|t9|0|none|<no value>||<no value>\n" > "$FAKE/state/bbb"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"web was replaced during the run, but the new container is not running and healthy"* ]]
  [[ "$output" == *"1 of 1 containers need attention: web."* ]]
}

@test "a replacement that never becomes healthy fails the run" {
  printf 'HEALTH_TIMEOUT=1\n' >> "$CONF"
  container aaa web running t1 9999901
  upgrade_does 'rm "$FAKE/state/aaa"; printf "bbb|/web|running|t9|9999950|unhealthy|<no value>||<no value>\n" > "$FAKE/state/bbb"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"not running and healthy after 1s"* ]]
}

@test "a replaced container whose old process lives on is a failure, and the process is not signalled" {
  container aaa web running t1 9999901
  process 9999901 aaa
  upgrade_does 'rm "$FAKE/state/aaa"; printf "bbb|/web|running|t9|9999950|healthy|<no value>||<no value>\n" > "$FAKE/state/bbb"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"web was replaced during the run, but its old process 9999901 is still running outside Docker's control."* ]]
  [ "$(count_calls '^kill ')" -eq 0 ]
}

@test "the process of a container removed during the command is named, not signalled" {
  container aaa web running t1 9999901
  process 9999901 aaa
  upgrade_does 'rm "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"process 9999901 is still running outside Docker's control"* ]]
  [ "$(count_calls '^kill ')" -eq 0 ]
}

@test "a failed container outranks a failed command in the exit code" {
  container aaa web running t1 9999901
  upgrade_does 'rm "$FAKE/state/aaa"; exit 7'
  dlu_run
  [ "$status" -eq 3 ]
}

@test "a daemon that does not come back fails the run and tells the post-hook" {
  printf 'DAEMON_TIMEOUT=1\nPOST_HOOK='\''echo "$DOCKER_LIVE_UPGRADE_RESULT" > "$FAKE/post"'\''\n' >> "$CONF"
  container aaa web running t1 9999901
  upgrade_does 'touch "$FAKE/daemon-down"'
  dlu_run
  [ "$status" -eq 3 ]
  [[ "$output" == *"did not come back"* ]]
  [ "$(cat "$FAKE/post")" = "failed" ]
}

# --- Hooks ------------------------------------------------------------------------------------

@test "the pre-hook runs before the command and the post-hook gets the outcome" {
  printf 'PRE_HOOK='\''echo pre >> "$FAKE/order"'\''\n' >> "$CONF"
  printf 'POST_HOOK='\''echo "$DOCKER_LIVE_UPGRADE_RESULT|$DOCKER_LIVE_UPGRADE_SUMMARY" >> "$FAKE/order"'\''\n' >> "$CONF"
  container aaa web running t1 9999901
  upgrade_does 'echo upgrade >> "$FAKE/order"; printf "aaa|/web|exited|t1|0|none|<no value>||<no value>\n" > "$FAKE/state/aaa"'
  dlu_run
  [ "$status" -eq 2 ]
  [ "$(sed -n 1p "$FAKE/order")" = "pre" ]
  [ "$(sed -n 2p "$FAKE/order")" = "upgrade" ]
  [ "$(sed -n 3p "$FAKE/order")" = "repaired|All 1 containers are running: 0 live-restored, 1 started after being lost." ]
}

@test "a failing pre-hook is reported and the run continues" {
  printf 'PRE_HOOK=false\n' >> "$CONF"
  container aaa web running t1 9999901
  upgrade_does 'touch "$FAKE/ran"'
  dlu_run
  [ "$status" -eq 0 ]
  [[ "$output" == *"PRE_HOOK failed; continuing"* ]]
  [ -e "$FAKE/ran" ]
}
