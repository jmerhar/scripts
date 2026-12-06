#!/usr/bin/env bash
#
# docker-live-upgrade.sh — run a command that restarts the Docker daemon, typically a package upgrade,
# and repair whatever live-restore did not carry across it.
#
# With `live-restore` enabled, restarting dockerd leaves containers running and the new daemon
# reattaches to them; the run turns it on for its own length when it is off. Docker guarantees that only across patch releases. When it fails, the daemon
# either loses a container (it reads as stopped, and its restart policy may start a second instance) or
# leaves its process running with nothing managing it. That second case is the dangerous one: a fresh
# instance beside a still-running orphan means two processes on one data directory.
#
# So the order matters. Every running container is recorded before the command runs. Afterwards each
# one is checked: unchanged means it was restored. For the rest, any orphaned process is stopped first,
# identified by its cgroup naming the container rather than by PID alone, since a PID can be reused.
# Only then are the affected containers started or restarted, a few at a time in tier order, each batch
# waiting for its healthchecks before the next, and none before its Compose dependencies are ready.
# A container that was restored but is tied to a restarted one, by `restart: true` or by sharing its
# network namespace, is restarted after it, as is one that bind-mounts a Unix socket the command
# replaced.
#
# Usage:
#   sudo ./docker-live-upgrade.sh -- apt upgrade
#   sudo ./docker-live-upgrade.sh -- apt install --only-upgrade docker-ce containerd.io
#
set -o errexit
set -o nounset
set -o pipefail

# shellcheck source=../../lib/cli.sh
source "$(cd "$(dirname "$0")" && pwd -P)/../../lib/cli.sh"
# @include ../../lib/cli.sh
# shellcheck source=../../lib/core.sh
source "$(cd "$(dirname "$0")" && pwd -P)/../../lib/core.sh"
# @include ../../lib/core.sh
# shellcheck source=../../lib/config.sh
source "$(cd "$(dirname "$0")" && pwd -P)/../../lib/config.sh"
# @include ../../lib/config.sh

# External commands are named through the environment so the suite can drive doubles without
# shadowing the real binaries by name: other tooling in this repository runs docker for real, and a
# double for kill must never be the shell builtin acting on a real PID. Unset, these are the real ones.
: "${DOCKER_BIN:=docker}"
: "${KILL_BIN:=kill}"
: "${PROC_ROOT:=/proc}"
# GNU stat, which reports a bind-mounted socket's type and identity; the suite's double describes files
# that a test cannot create, such as a Unix socket, on any platform.
: "${STAT_BIN:=stat}"
# The daemon's configuration, and the tools that validate and reload it, for turning live-restore on
# for the length of a run.
: "${DAEMON_JSON:=/etc/docker/daemon.json}"
: "${DOCKERD_BIN:=dockerd}"
: "${SYSTEMCTL_BIN:=systemctl}"
# GNU timeout, which bounds TIER_COMMAND: on an overrun it signals the hook's whole process group, and
# sends SIGKILL to one that ignores SIGTERM.
: "${TIMEOUT_BIN:=timeout}"
readonly DOCKER_BIN KILL_BIN PROC_ROOT STAT_BIN DAEMON_JSON DOCKERD_BIN SYSTEMCTL_BIN TIMEOUT_BIN

# Seconds to wait for an orphan to exit after SIGKILL before giving up on it. Overridable for the
# same reason as the commands above: the suite exercises a process that never exits.
: "${KILL_GRACE:=10}"
readonly KILL_GRACE

# Exit codes.
readonly EXIT_RESTORED=0 EXIT_ERROR=1 EXIT_REPAIRED=2 EXIT_FAILED=3 EXIT_COMMAND_FAILED=4

_command=()

# How live-restore was set in DAEMON_JSON before the run turned it on: "file" when there was no file,
# "key" when the file had no live-restore key, "false" when it was set to false, empty when the run did
# not change it.
_live_restore_was=""

# The snapshot, keyed by full container ID.
_ids=()
declare -A _name=() _started=() _pid=() _tier=() _stop=() _project=() _service=() _depends_on=() _network=()
# Each container's bind-mount sources, separated by ';', and the identity ("<device>:<inode>") of every
# one of those sources that was a Unix socket when the snapshot was taken.
declare -A _binds=() _socket_before=()
# Each container's dependencies among the recorded containers, as space-separated IDs.
declare -A _deps=()
# The subset of each container's dependencies it must be restarted with: depends_on entries with
# `restart: true`, and the container whose network namespace it shares.
declare -A _ties=()
# Containers in the repair not yet ready: queued, or started and still being waited on. A dependency in
# here is unsatisfied; one outside it was restored, repaired, or never needed repair.
declare -A _not_ready=()
# Containers the daemon restarted that a follower waits on, checked each round until ready or failed,
# and the time by which they must be ready.
_awaiting=()
_await_deadline=0

# Outcome of the verification and repair, as lists of container IDs.
_restored=()
_daemon_restarted=()
_orphans=()
_to_start=()
_to_restart=()
_repaired=()
_failed=()
# Recorded containers that something else replaced during the run, with a running container of the same
# name.
_replaced=()
# Containers restarted because something they are tied to was restarted; also listed in _to_restart.
_followers=()
# Restored containers restarted because a socket they bind-mount was replaced; also in _to_restart.
_stale=()

########################################
# Print usage information.
########################################
show_usage() {
  cat <<EOF
Usage: sudo $(basename "$0") [options] -- <command> [args...]

Runs a command that restarts the Docker daemon (usually a package upgrade) and repairs any container
that live-restore did not carry across it: orphaned processes are stopped, then affected containers
are started in tier order, a batch at a time, waiting for their healthchecks and their Compose
dependencies. Containers tied to a restarted one, or mounting a socket the command replaced, are
restarted.

Options:
  -d, --debug     enable debug output
  -h, --help      show this help and exit
      --version   show the version and exit

Examples:
  sudo $(basename "$0") -- apt upgrade
  sudo $(basename "$0") -- apt install --only-upgrade docker-ce containerd.io

Exit codes:
  0  every container was live-restored
  1  invalid arguments, not root, Docker unreachable, or live-restore could not be turned on
  2  some containers were restarted, and all are running again
  3  some containers could not be brought back
  4  the command failed, and every container is running
EOF
}

########################################
# Abort unless running as root, which signalling another container's process requires.
########################################
require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    log_error "must run as root (use sudo)."
    exit "${EXIT_ERROR}"
  fi
}

########################################
# Parse the command line.
# Globals:
#   _command
# Arguments:
#   The command line.
########################################
parse_options() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d | --debug) enable_debug_mode; shift ;;
      -h | --help) show_usage; exit 0 ;;
      --version)   show_version; exit 0 ;;
      --) shift; _command=("$@"); break ;;
      -*) die_usage "Unknown option '$1'." ;;
      *) die_usage "Put the command after '--', e.g. $(basename "$0") -- apt upgrade." ;;
    esac
  done
  if (( ${#_command[@]} == 0 )); then
    die_usage "No command given."
  fi
}

########################################
# Load the configuration over the defaults and validate it.
# Globals:
#   DAEMON_TIMEOUT, HEALTH_TIMEOUT, POLL_INTERVAL, BATCH_SIZE, DEFAULT_TIER, TIER_COMMAND, TIER_TIMEOUT,
#   TIMEOUT_BIN, PRE_HOOK, POST_HOOK
# Returns:
#   0 when valid, 1 otherwise (the reason is logged).
########################################
load_settings() {
  # Seeded before the config is read, so a config may override any of them and a missing config
  # leaves them in place. The retired settings are cleared first, so only the config can set them.
  unset CGROUP_PARENT_TIERS TIER_LABEL
  DAEMON_TIMEOUT=300
  HEALTH_TIMEOUT=300
  POLL_INTERVAL=2
  BATCH_SIZE=3
  DEFAULT_TIER=50
  TIER_COMMAND=""
  TIER_TIMEOUT=5
  PRE_HOOK=""
  POST_HOOK=""

  load_optional_config >/dev/null || return 1
  validate_config int:DAEMON_TIMEOUT int:HEALTH_TIMEOUT int:POLL_INTERVAL int:BATCH_SIZE int:DEFAULT_TIER int:TIER_TIMEOUT || return 1

  # The config is sourced, so a setting this version no longer reads would be ignored without a word and
  # change the repair order; it is refused instead.
  local retired
  for retired in CGROUP_PARENT_TIERS TIER_LABEL; do
    if declare -p "${retired}" &>/dev/null; then
      log_error "${retired} is no longer supported; set TIER_COMMAND instead (see the README's 'Migrating to TIER_COMMAND')."
      return 1
    fi
  done

  # A hook that cannot run at all is a configuration mistake, refused once here rather than reported
  # for every container.
  if (( ${#TIER_COMMAND} > 0 )); then
    if ! type -P -- "${TIER_COMMAND}" &>/dev/null; then
      log_error "TIER_COMMAND '${TIER_COMMAND}' is not an executable command."
      return 1
    fi
    if ! command -v "${TIMEOUT_BIN}" &>/dev/null; then
      log_error "'${TIMEOUT_BIN}' was not found; TIER_COMMAND runs under it (it is part of GNU coreutils)."
      return 1
    fi
  fi
}

########################################
# Print one container's state as a single '|'-separated line.
#
# One template for every lookup, so the snapshot and every later check read the same fields the same
# way. '|' cannot appear in a container name, an ID, a status or a timestamp.
#
# The seventh field says whether the container carries the retired docker-live-upgrade.tier label: "set"
# when it does, nothing when it does not. Only its presence is printed, never its value, which could
# hold a '|'.
#
# The template runs against the inspect JSON, where State.Health is absent for a container without a
# healthcheck and Config.StopTimeout is absent when unset. Reaching either with a field access is a
# template error, so both go through `index`, which yields nothing for a missing key; an unset value
# prints as "<no value>", as a missing label does.
#
# Then come the labels Docker Compose records: the project, the service, and depends_on as
# "service:condition:restart" entries separated by commas. Then the network mode, where a container
# sharing another's network namespace reads "container:<id or name>", and last the sources of its bind
# mounts, each followed by ';'.
# Globals:
#   DOCKER_BIN
# Arguments:
#   Container ID.
# Outputs:
#   id|name|status|started|pid|health|retired tier label|cgroup parent|stop timeout|project|service|depends on|
#   network mode|bind sources
# Returns:
#   Non-zero when the container does not exist.
########################################
inspect_container() {
  local format
  format='{{.Id}}|{{.Name}}|{{.State.Status}}|{{.State.StartedAt}}|{{.State.Pid}}|'
  format+='{{with index .State "Health"}}{{.Status}}{{else}}none{{end}}|'
  format+='{{if index .Config.Labels "docker-live-upgrade.tier"}}set{{end}}|{{.HostConfig.CgroupParent}}|{{index .Config "StopTimeout"}}|'
  format+='{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|'
  format+='{{index .Config.Labels "com.docker.compose.depends_on"}}|{{.HostConfig.NetworkMode}}|'
  format+='{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}};{{end}}{{end}}'
  "${DOCKER_BIN}" inspect --format "${format}" "$1" 2>/dev/null
}

########################################
# Ask TIER_COMMAND for a container's tier.
#
# The command gets the container's name as its one argument and prints the tier on stdout. Its stdin is
# /dev/null, so it can neither take input meant for the wrapped command nor stop on a terminal read, and
# its stderr is discarded. It runs under TIER_TIMEOUT, with SIGKILL two seconds later for a hook that
# ignores SIGTERM. Its stdout goes to a file rather than a pipe, so a background process it leaves
# behind cannot hold the run up.
#
# Printing nothing and exiting 0 is how it says it has no tier for that container. A non-zero exit, a
# timeout, or anything but a positive integer of at most nine digits after surrounding whitespace is a
# failure; the digit limit keeps every tier within bash arithmetic.
# Globals:
#   TIER_COMMAND, TIER_TIMEOUT, TIMEOUT_BIN
# Arguments:
#   The container's name.
# Outputs:
#   The tier on stdout, nothing when the command has none, or on failure the reason.
# Returns:
#   0 with a tier or none, 1 with a reason.
########################################
tier_from_command() {
  local name="$1" captured out digits shown status=0 started=${SECONDS}
  captured=$(mktemp "${TMPDIR:-/tmp}/docker-live-upgrade-tier.XXXXXX") || { printf 'could not be run: no temporary file'; return 1; }
  "${TIMEOUT_BIN}" --kill-after=2 "${TIER_TIMEOUT}" "${TIER_COMMAND}" "${name}" < /dev/null > "${captured}" 2>/dev/null || status=$?
  out=$(head -c 64 "${captured}")
  rm -f -- "${captured}"
  out="${out#"${out%%[![:space:]]*}"}"
  out="${out%"${out##*[![:space:]]}"}"

  # 124 is timeout's status for an overrun, and 137 its status after the SIGKILL; a hook that exits with
  # either itself does so well inside the limit.
  if (( (status == 124 || status == 137) && SECONDS - started >= TIER_TIMEOUT )); then
    printf 'timed out after %ss' "${TIER_TIMEOUT}"
    return 1
  fi
  if (( status != 0 )); then
    printf 'exited with status %s' "${status}"
    return 1
  fi
  if (( ${#out} == 0 )); then
    return 0
  fi
  # Tested by length and by case rather than [[ =~ ]], since the output may span lines.
  digits="${out//[0-9]/}"
  case "${out}" in
    [1-9]*) ;;
    *) digits="x" ;;
  esac
  if (( ${#digits} > 0 || ${#out} > 9 )); then
    # Shown printable and backslash-free, since the warning is printed with %b on a terminal.
    shown="${out:0:40}"
    shown="${shown//[^[:print:]]/?}"
    shown="${shown//\\/?}"
    printf "printed '%s', not a positive integer of at most 9 digits" "${shown}"
    return 1
  fi
  printf '%s' "${out}"
}

########################################
# Resolve a container's tier: what TIER_COMMAND prints for it, else DEFAULT_TIER.
#
# A hook with no tier for the container falls back to DEFAULT_TIER quietly; one that fails is warned
# about and falls back too, since a tier only orders the repair and is no reason to stop the run.
# Globals:
#   TIER_COMMAND, DEFAULT_TIER
# Arguments:
#   The container's name.
# Outputs:
#   The tier.
########################################
resolve_tier() {
  local name="$1" answer
  if (( ${#TIER_COMMAND} > 0 )); then
    if ! answer=$(tier_from_command "${name}"); then
      log_warn "${name}: TIER_COMMAND ${answer}; using DEFAULT_TIER (${DEFAULT_TIER})."
    elif (( ${#answer} > 0 )); then
      printf '%s' "${answer}"
      return 0
    else
      # To stderr: this function's stdout is the tier.
      log_debug "${name}: TIER_COMMAND gave no tier; using DEFAULT_TIER (${DEFAULT_TIER})." >&2
    fi
  fi
  printf '%s' "${DEFAULT_TIER}"
}

########################################
# Record every running container, before anything can change.
# Globals:
#   DOCKER_BIN, _ids, _name, _started, _pid, _tier, _stop, _project, _service, _depends_on, _network,
#   _binds
# Returns:
#   Non-zero when Docker cannot list or inspect its containers.
########################################
take_snapshot() {
  local ids id line name status started pid health label stop project service depends_on network binds
  ids=$("${DOCKER_BIN}" ps --quiet --no-trunc) || return 1
  for id in ${ids}; do
    # A container that stopped between the listing and this lookup is simply not running.
    line=$(inspect_container "${id}") || continue
    IFS='|' read -r id name status started pid health label _ stop project service depends_on network binds <<<"${line}"
    [[ "${status}" == "running" ]] || continue
    _ids+=("${id}")
    _name[${id}]="${name#/}"
    _started[${id}]="${started}"
    _pid[${id}]="${pid}"
    _tier[${id}]=$(resolve_tier "${name#/}")
    # The docker-live-upgrade.tier label gives no tier, and a container carrying it should not look as if
    # it did.
    case "${label}" in
      "") ;;
      *) log_warn "${name#/} carries a docker-live-upgrade.tier label, which is ignored; its tier comes from TIER_COMMAND." ;;
    esac
    if [[ "${stop}" =~ ^[0-9]+$ ]]; then
      _stop[${id}]="${stop}"
    else
      _stop[${id}]=10
    fi
    _project[${id}]="${project}"
    _service[${id}]="${service}"
    _depends_on[${id}]="${depends_on}"
    _network[${id}]="${network}"
    _binds[${id}]="${binds}"
  done
  log_debug "recorded ${#_ids[@]} running containers."
}

########################################
# Print a path's identity as "<device>:<inode>" when it is a Unix socket, and nothing otherwise.
# Globals:
#   STAT_BIN
# Arguments:
#   The path.
# Outputs:
#   The identity, or nothing for anything that is not a socket or does not exist.
########################################
socket_identity() {
  local out
  out=$("${STAT_BIN}" -L -c '%F %d:%i' -- "$1" 2>/dev/null) || return 0
  if [[ "${out}" == "socket "* ]]; then
    printf '%s' "${out#socket }"
  fi
}

########################################
# Record the identity of every Unix socket a recorded container bind-mounts.
#
# A bind mount of a single file pins the inode it found, so when the command replaces the file -- a
# package upgrade restarting docker.socket recreates /var/run/docker.sock -- a container that was
# live-restored keeps the old, dead socket. Comparing identities afterwards is how such a container is
# found. Only sockets are tracked: an ordinary file replaced by an upgrade, such as a zoneinfo file
# behind /etc/localtime, does not stop a container working.
# Globals:
#   _ids, _binds, _socket_before
########################################
record_sockets() {
  local id src identity
  local -a sources=()
  for id in "${_ids[@]}"; do
    IFS=';' read -r -a sources <<<"${_binds[${id}]:-}"
    for src in "${sources[@]}"; do
      (( ${#src} > 0 )) || continue
      [[ -z "${_socket_before[${src}]+set}" ]] || continue
      identity=$(socket_identity "${src}")
      if (( ${#identity} > 0 )); then
        _socket_before[${src}]="${identity}"
      fi
    done
  done
}

########################################
# Add to the repair every live-restored container that bind-mounts a socket the command replaced, so
# it is restarted onto the new one. One whose socket no longer exists is reported as failed instead:
# restarting it would make Docker create a directory where the socket was.
# Globals:
#   _restored, _binds, _name, _socket_before, _stale, _to_restart, _failed
########################################
plan_stale_mounts() {
  (( ${#_socket_before[@]} > 0 )) || return 0
  local src id now outcome
  local -A replaced=() gone=()
  for src in "${!_socket_before[@]}"; do
    now=$(socket_identity "${src}")
    if (( ${#now} == 0 )); then
      gone[${src}]=1
    elif [[ "${now}" != "${_socket_before[${src}]}" ]]; then
      replaced[${src}]=1
    fi
  done
  (( ${#replaced[@]} + ${#gone[@]} > 0 )) || return 0
  local -a kept=() sources=()
  local -A stale_by_socket=()
  for id in "${_restored[@]}"; do
    IFS=';' read -r -a sources <<<"${_binds[${id}]:-}"
    outcome=kept
    for src in "${sources[@]}"; do
      (( ${#src} > 0 )) || continue
      if [[ -n "${gone[${src}]:-}" ]]; then
        log_error "${_name[${id}]} bind-mounts ${src}, which no longer exists; it is still running without it."
        outcome=failed
        break
      elif [[ -n "${replaced[${src}]:-}" ]]; then
        stale_by_socket[${src}]+="${stale_by_socket[${src}]:+, }${_name[${id}]}"
        outcome=stale
      fi
    done
    case "${outcome}" in
      failed) _failed+=("${id}") ;;
      stale) _stale+=("${id}"); _to_restart+=("${id}") ;;
      *) kept+=("${id}") ;;
    esac
  done
  _restored=("${kept[@]}")
  local names count
  for src in "${!stale_by_socket[@]}"; do
    names="${stale_by_socket[${src}]}"
    count=$(( $(tr -cd ',' <<<"${names}" | wc -c) + 1 ))
    if (( count == 1 )); then
      log_info "${names} bind-mounts ${src}, which the command replaced; restarting it."
    else
      log_info "${count} containers bind-mount ${src}, which the command replaced; restarting them: ${names}."
    fi
  done
}

########################################
# Work out what each recorded container depends on and what it is tied to, and warn wherever a
# container outranks its own dependency.
#
# Two things make a dependency. A Compose depends_on entry names a service, meaning that service's
# container in the same project; with `restart: true` the dependent is also tied to it, to be restarted
# whenever it is. A shared network namespace ("container:<id or name>") is both a dependency and a tie,
# since the sharer cannot start without the owner and loses its network when the owner restarts. Only
# recorded containers count: one that was not running before the command is not brought back, so
# nothing waits for it.
#
# The warning is about configuration, not this run: a container in an earlier tier than its dependency
# waits for that dependency's tier whenever both need repair, so its tier promises more than the order
# can deliver. Usually the tiers are what is wrong.
# Globals:
#   _ids, _name, _tier, _project, _service, _depends_on, _network, _deps, _ties
########################################
resolve_dependencies() {
  local id other entry service restart owner
  local -A by_service=() by_name=()
  for id in "${_ids[@]}"; do
    by_name[${_name[${id}]}]="${id}"
    if (( ${#_service[${id}]} > 0 )) && [[ "${_service[${id}]}" != "<no value>" ]]; then
      by_service["${_project[${id}]}/${_service[${id}]}"]="${id}"
    fi
  done
  for id in "${_ids[@]}"; do
    _deps[${id}]=""
    _ties[${id}]=""
    if [[ "${_depends_on[${id}]}" != "<no value>" ]]; then
      local -a entries=()
      IFS=',' read -r -a entries <<<"${_depends_on[${id}]}"
      for entry in "${entries[@]}"; do
        IFS=':' read -r service _ restart _ <<<"${entry}"
        other="${by_service["${_project[${id}]}/${service}"]:-}"
        (( ${#other} > 0 )) || continue
        add_dependency "${id}" "${other}"
        if [[ "${restart}" == true ]]; then
          _ties[${id}]+="${_ties[${id}]:+ }${other}"
        fi
      done
    fi
    if [[ "${_network[${id}]}" == container:* ]]; then
      owner="${_network[${id}]#container:}"
      other=""
      # Docker records the owner's full ID, even for `--network container:<name>`; the name is only
      # a fallback, for a daemon that keeps what it was given.
      if [[ -n "${_name[${owner}]+set}" ]]; then
        other="${owner}"
      elif [[ -n "${by_name[${owner}]+set}" ]]; then
        other="${by_name[${owner}]}"
      fi
      if (( ${#other} > 0 )); then
        add_dependency "${id}" "${other}"
        # Word-split on purpose: the value is a space-separated list of IDs.
        # shellcheck disable=SC2086
        contains "${other}" ${_ties[${id}]} || _ties[${id}]+="${_ties[${id}]:+ }${other}"
      fi
    fi
  done
}

########################################
# Record that one container depends on another, once, warning when the dependent's tier is earlier.
# Globals:
#   _deps, _name, _tier
# Arguments:
#   The dependent's ID.
#   The dependency's ID.
########################################
add_dependency() {
  local id="$1" other="$2"
  # Word-split on purpose: the value is a space-separated list of IDs.
  # shellcheck disable=SC2086
  if contains "${other}" ${_deps[${id}]}; then
    return 0
  fi
  _deps[${id}]+="${_deps[${id}]:+ }${other}"
  if (( _tier[${id}] < _tier[${other}] )); then
    log_warn "${_name[${id}]} (tier ${_tier[${id}]}) depends on ${_name[${other}]} (tier ${_tier[${other}]}), so it waits for that tier whenever both are repaired; give it tier ${_tier[${other}]} or later."
  fi
}

########################################
# Add to the repair every container tied to one that is being restarted or was restarted by the
# daemon, transitively, so it is restarted once what it is tied to is ready.
#
# Such a container may itself have been live-restored, but it holds connections to, or the network
# namespace of, an instance that no longer exists. Restarting it is what `restart: true` asks of
# Compose, and the only way a namespace sharer gets a network again. One tied to a container that no
# longer exists cannot be put right by a restart, so it is reported as failed rather than counted as
# restored.
# Globals:
#   _ids, _name, _ties, _restored, _daemon_restarted, _to_start, _to_restart, _followers, _failed
########################################
plan_followers() {
  local id tie added=true
  local -A restarting=()
  for id in "${_to_start[@]}" "${_to_restart[@]}" "${_daemon_restarted[@]}"; do
    restarting[${id}]=1
  done
  # At this point _failed holds only the containers that vanished during the command.
  local -a broken=()
  for id in "${_restored[@]}" "${_daemon_restarted[@]}"; do
    # Word-split on purpose: the value is a space-separated list of IDs.
    # shellcheck disable=SC2086
    for tie in ${_ties[${id}]:-}; do
      if contains "${tie}" "${_failed[@]}"; then
        log_error "${_name[${id}]} is tied to ${_name[${tie}]}, which no longer exists; it is still running without it."
        broken+=("${id}")
        break
      fi
    done
  done
  _failed+=("${broken[@]}")
  while [[ "${added}" == true ]]; do
    added=false
    for id in "${_restored[@]}" "${_daemon_restarted[@]}"; do
      contains "${id}" "${_followers[@]}" "${broken[@]}" && continue
      # Word-split on purpose: the value is a space-separated list of IDs.
      # shellcheck disable=SC2086
      for tie in ${_ties[${id}]:-}; do
        [[ "${tie}" != "${id}" && -n "${restarting[${tie}]:-}" ]] || continue
        log_info "${_name[${id}]} is tied to ${_name[${tie}]}, which was restarted; restarting it after."
        _followers+=("${id}")
        _to_restart+=("${id}")
        restarting[${id}]=1
        added=true
        break
      done
    done
  done
  local -a kept=()
  for id in "${_restored[@]}"; do
    contains "${id}" "${_followers[@]}" "${broken[@]}" || kept+=("${id}")
  done
  _restored=("${kept[@]}")
  kept=()
  for id in "${_daemon_restarted[@]}"; do
    contains "${id}" "${_followers[@]}" "${broken[@]}" || kept+=("${id}")
  done
  _daemon_restarted=("${kept[@]}")
}

########################################
# Report whether live-restore is enabled in the running daemon.
# Globals:
#   DOCKER_BIN
# Returns:
#   0 when enabled.
########################################
live_restore_enabled() {
  [[ "$("${DOCKER_BIN}" info --format '{{.LiveRestoreEnabled}}' 2>/dev/null)" == "true" ]]
}

########################################
# Reload the daemon's configuration and wait for its live-restore setting to read as wanted.
# Globals:
#   SYSTEMCTL_BIN, POLL_INTERVAL
# Arguments:
#   "true" or "false".
# Returns:
#   0 once the daemon reports the setting, 1 if the reload fails or it never does.
########################################
reload_live_restore() {
  local want="$1" _
  "${SYSTEMCTL_BIN}" reload docker >/dev/null 2>&1 || return 1
  for _ in 1 2 3 4 5; do
    if [[ "$("${DOCKER_BIN}" info --format '{{.LiveRestoreEnabled}}' 2>/dev/null)" == "${want}" ]]; then
      return 0
    fi
    sleep "${POLL_INTERVAL}"
  done
  return 1
}

########################################
# Write a JSON document over DAEMON_JSON after the daemon has validated it. Written in place, so the
# file keeps its owner and mode.
# Globals:
#   DAEMON_JSON, DOCKERD_BIN
# Arguments:
#   The document.
# Returns:
#   Non-zero, with DAEMON_JSON untouched, when the daemon rejects the document.
########################################
write_daemon_json() {
  local candidate
  candidate=$(mktemp) || return 1
  printf '%s\n' "$1" > "${candidate}"
  if ! "${DOCKERD_BIN}" --validate --config-file "${candidate}" >/dev/null 2>&1; then
    rm -f "${candidate}"
    return 1
  fi
  cat "${candidate}" > "${DAEMON_JSON}"
  rm -f "${candidate}"
}

########################################
# Turn live-restore on in DAEMON_JSON and in the running daemon for the length of the run, recording
# how it was set so restore_live_restore can put it back.
#
# Live-restore is what keeps containers running across the daemon restart, and it has a cost when left
# on: at host shutdown the daemon leaves its containers to be killed rather than stopping each with its
# own timeout. Turning it on only for the run keeps both.
# Globals:
#   DAEMON_JSON, _live_restore_was
# Returns:
#   0 when live-restore is on, 1 when it could not be turned on (the file is then unchanged).
########################################
enable_live_restore() {
  local current was document
  if [[ ! -e "${DAEMON_JSON}" ]]; then
    was=file current='{}'
  else
    if ! current=$(jq -e 'type == "object"' "${DAEMON_JSON}" >/dev/null 2>&1 && cat "${DAEMON_JSON}"); then
      log_error "${DAEMON_JSON} is not a JSON object; not changing it."
      return 1
    fi
    case "$(jq -r 'if has("live-restore") then (."live-restore" | tostring) else "absent" end' <<<"${current}")" in
      absent) was=key ;;
      *) was=false ;;
    esac
  fi
  document=$(jq '. + {"live-restore": true}' <<<"${current}") || return 1
  if ! write_daemon_json "${document}"; then
    log_error "the daemon rejected ${DAEMON_JSON} with live-restore turned on; not changing it."
    return 1
  fi
  _live_restore_was="${was}"
  if ! reload_live_restore true; then
    log_error "live-restore did not take effect after reloading the daemon."
    restore_live_restore
    return 1
  fi
  log_info "turned live-restore on for this run."
}

########################################
# Put live-restore back as enable_live_restore found it, in DAEMON_JSON and in the running daemon.
# Does nothing when the run did not change it, so it is safe to call more than once.
# Globals:
#   DAEMON_JSON, _live_restore_was
########################################
restore_live_restore() {
  [[ -n "${_live_restore_was}" ]] || return 0
  local was="${_live_restore_was}" document
  _live_restore_was=""
  case "${was}" in
    false) document=$(jq '."live-restore" = false' "${DAEMON_JSON}") ;;
    *) document=$(jq 'del(."live-restore")' "${DAEMON_JSON}") ;;
  esac
  if [[ "${was}" == file && "${document}" == "{}" ]]; then
    rm -f "${DAEMON_JSON}"
  elif ! write_daemon_json "${document}"; then
    log_error "could not put live-restore back in ${DAEMON_JSON}; it is still on."
    return 0
  fi
  if reload_live_restore false; then
    log_info "turned live-restore back off."
  else
    log_warn "live-restore is off in ${DAEMON_JSON} but the running daemon did not pick it up; it will at its next start."
  fi
}

########################################
# Wait for the daemon to answer again.
# Globals:
#   DOCKER_BIN, DAEMON_TIMEOUT, POLL_INTERVAL
# Returns:
#   0 once it answers, 1 on timeout.
########################################
wait_for_daemon() {
  local deadline=$(( SECONDS + DAEMON_TIMEOUT ))
  until "${DOCKER_BIN}" info --format '{{.ID}}' >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      return 1
    fi
    sleep "${POLL_INTERVAL}"
  done
}

########################################
# Run a configured hook, warning rather than stopping when it fails: a maintenance window that could
# not be opened is not a reason to abandon the upgrade or to skip the repair.
# Arguments:
#   What the hook is, for the log.
#   The hook command line (may be empty).
########################################
run_hook() {
  local what="$1" hook="$2"
  (( ${#hook} > 0 )) || return 0
  log_debug "running ${what}: ${hook}"
  if ! bash -c "${hook}"; then
    log_warn "${what} failed; continuing."
  fi
}

########################################
# Report whether a recorded container's process is still alive, outside the daemon's control.
#
# The PID alone is not proof: once the process exits, the kernel may hand the number to anything. The
# process's cgroup names the container ID, which a reused PID would not.
# Globals:
#   PROC_ROOT
# Arguments:
#   Container ID.
#   The PID recorded in the snapshot.
# Returns:
#   0 when that process is alive and belongs to the container.
########################################
is_orphan() {
  local id="$1" pid="$2"
  [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
  [[ -r "${PROC_ROOT}/${pid}/cgroup" ]] || return 1
  grep -qF "${id}" "${PROC_ROOT}/${pid}/cgroup" 2>/dev/null
}

########################################
# Stop an orphaned container process: SIGTERM, the container's stop timeout, then SIGKILL.
# Globals:
#   KILL_BIN, KILL_GRACE, POLL_INTERVAL
# Arguments:
#   Container ID.
#   PID.
#   Seconds to allow after SIGTERM.
# Returns:
#   0 once the process is gone, 1 if it survived SIGKILL.
########################################
terminate_orphan() {
  local id="$1" pid="$2" timeout="$3" deadline signal
  for signal in TERM KILL; do
    "${KILL_BIN}" "-${signal}" "${pid}" 2>/dev/null || true
    deadline=$(( SECONDS + timeout ))
    while is_orphan "${id}" "${pid}"; do
      if (( SECONDS >= deadline )); then
        break
      fi
      sleep "${POLL_INTERVAL}"
    done
    is_orphan "${id}" "${pid}" || return 0
    timeout="${KILL_GRACE}"
  done
  return 1
}

########################################
# Check whether a recorded container that is gone by ID was replaced during the run.
#
# A deploy running alongside the command (`docker compose up -d`) removes a container and creates a new one
# under the same name. Docker names are unique, so a container with the recorded name and a different ID
# was created after the recorded one went. It counts as replaced once it is running and, if it has a
# healthcheck, healthy.
# Globals:
#   _name
# Arguments:
#   The recorded container's ID.
# Returns:
#   0 when a replacement is running, 1 when no container has the name, 2 when the replacement is not
#   running and healthy within HEALTH_TIMEOUT.
########################################
find_replacement() {
  local id="$1" line new_id rest
  line=$(inspect_container "${_name[${id}]}") || return 1
  IFS='|' read -r new_id rest <<<"${line}"
  if [[ "${new_id}" == "${id}" ]]; then
    return 1
  fi
  wait_until_ready "${new_id}" || return 2
}

########################################
# Compare every recorded container with its state now, and sort it into an outcome.
# A container gone by ID is either replaced, when find_replacement finds a running one by its name and
# its old process is not left behind, or failed.
# Globals:
#   _ids, _name, _started, _pid, _restored, _daemon_restarted, _orphans, _to_start, _to_restart,
#   _replaced, _failed, HEALTH_TIMEOUT
########################################
verify_containers() {
  local id line name status started pid health label stop replacement
  for id in "${_ids[@]}"; do
    if ! line=$(inspect_container "${id}"); then
      replacement=0
      find_replacement "${id}" || replacement=$?
      # With no container of its own left, an orphan is never stopped automatically, replaced or not:
      # the process is named for someone to decide about, since it may hold what the new container needs.
      if is_orphan "${id}" "${_pid[${id}]}"; then
        if (( replacement == 0 )); then
          log_error "${_name[${id}]} was replaced during the run, but its old process ${_pid[${id}]} is still running outside Docker's control."
        else
          log_error "${_name[${id}]} no longer exists; it cannot be restored."
          log_error "its process ${_pid[${id}]} is still running outside Docker's control."
        fi
        _failed+=("${id}")
        continue
      fi
      case "${replacement}" in
        0)
          log_info "${_name[${id}]} was replaced during the run, and the new container is running."
          _replaced+=("${id}")
          ;;
        2)
          log_error "${_name[${id}]} was replaced during the run, but the new container is not running and healthy after ${HEALTH_TIMEOUT}s."
          _failed+=("${id}")
          ;;
        *)
          log_error "${_name[${id}]} no longer exists; it cannot be restored."
          _failed+=("${id}")
          ;;
      esac
      continue
    fi
    IFS='|' read -r id name status started pid health label _ stop _ <<<"${line}"

    if [[ "${status}" == "running" && "${started}" == "${_started[${id}]}" ]]; then
      _restored+=("${id}")
      continue
    fi

    local orphaned=false
    if [[ "${pid}" != "${_pid[${id}]}" ]] && is_orphan "${id}" "${_pid[${id}]}"; then
      orphaned=true
      _orphans+=("${id}")
    fi

    if [[ "${status}" == "running" ]]; then
      if [[ "${orphaned}" == true ]]; then
        # A second instance beside the orphan, started by the restart policy. It may have failed to
        # take its ports or data, so it is restarted once the orphan is gone.
        _to_restart+=("${id}")
      else
        _daemon_restarted+=("${id}")
      fi
    else
      _to_start+=("${id}")
    fi
  done
}

########################################
# Wait for a container to be running and, if it has a healthcheck, healthy.
# Globals:
#   HEALTH_TIMEOUT, POLL_INTERVAL
# Arguments:
#   Container ID.
# Returns:
#   0 when ready, 1 when it exited or the timeout passed.
########################################
wait_until_ready() {
  local id="$1" deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  local line name status started pid health label stop
  while true; do
    line=$(inspect_container "${id}") || return 1
    IFS='|' read -r id name status started pid health label _ stop _ <<<"${line}"
    case "${status}" in
      running)
        if [[ "${health}" == "none" || "${health}" == "healthy" ]]; then
          return 0
        fi
        ;;
      exited | dead) return 1 ;;
    esac
    if (( SECONDS >= deadline )); then
      return 1
    fi
    sleep "${POLL_INTERVAL}"
  done
}

########################################
# Report whether an ID is in a list.
# Arguments:
#   The ID.
#   The list.
# Returns:
#   0 when present.
########################################
contains() {
  local needle="$1" item
  shift
  for item in "$@"; do
    [[ "${item}" == "${needle}" ]] && return 0
  done
  return 1
}

########################################
# Stop every orphan, then start or restart the affected containers in tier order, BATCH_SIZE at a
# time, each batch waiting for its containers to be ready before the next begins. A container never
# starts before its Compose dependencies are ready, whatever its tier, and one whose dependency failed,
# or whose dependencies form a cycle, is not started at all.
#
# Orphans go first and all together: until one is gone, starting its container could put two
# processes on one data directory. A container whose orphan survives is not started at all.
# Globals:
#   DOCKER_BIN, BATCH_SIZE, _name, _pid, _stop, _tier, _orphans, _to_start, _to_restart,
#   _repaired, _failed, _not_ready
########################################
repair_containers() {
  local id
  local -a unkillable=()
  for id in "${_orphans[@]}"; do
    log_warn "stopping orphaned process ${_pid[${id}]} of ${_name[${id}]}."
    if ! terminate_orphan "${id}" "${_pid[${id}]}" "${_stop[${id}]}"; then
      log_error "process ${_pid[${id}]} of ${_name[${id}]} survived SIGKILL; leaving the container alone."
      unkillable+=("${id}")
      _failed+=("${id}")
    fi
  done

  # A container the daemon restarted is in no round, so nothing would wait for it, and a follower tied
  # to one would restart at once against a dependency that may still be starting. Each such container
  # counts as not ready until a round's check finds it ready, so only its followers wait for it.
  local tie
  _awaiting=()
  _await_deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  for id in "${_followers[@]}"; do
    # Word-split on purpose: the value is a space-separated list of IDs.
    # shellcheck disable=SC2086
    for tie in ${_ties[${id}]:-}; do
      if contains "${tie}" "${_daemon_restarted[@]}" && ! contains "${tie}" "${_awaiting[@]}"; then
        _awaiting+=("${tie}")
        _not_ready[${tie}]=1
      fi
    done
  done

  # One line per container, "tier name id action", sorted so tiers run in order and a tier runs in a
  # stable order.
  local -a plan=()
  for id in "${_to_start[@]}"; do
    contains "${id}" "${unkillable[@]}" || plan+=("${_tier[${id}]} ${_name[${id}]} ${id} start")
  done
  for id in "${_to_restart[@]}"; do
    contains "${id}" "${unkillable[@]}" || plan+=("${_tier[${id}]} ${_name[${id}]} ${id} restart")
  done
  (( ${#plan[@]} > 0 )) || return 0

  local entry tier name action state
  local -a pending=()
  mapfile -t pending < <(printf '%s\n' "${plan[@]}" | sort -k1,1n -k2,2)
  local planned=${#pending[@]} started=0
  for entry in "${pending[@]}"; do
    read -r tier name id action <<<"${entry}"
    _not_ready[${id}]=1
  done

  # Rounds: each takes, in order, up to BATCH_SIZE containers of one tier whose dependencies are all
  # satisfied, starts them, and waits for them. A container whose dependency is not ready waits for a
  # later round, which is what keeps a dependency and its dependent out of one batch.
  while (( ${#pending[@]} > 0 )); do
    check_awaited
    local -a batch=() remaining=()
    local batch_tier="" progressed=false
    for entry in "${pending[@]}"; do
      read -r tier name id action <<<"${entry}"
      state=$(dependency_state "${id}")
      if [[ "${state}" == failed:* ]]; then
        if contains "${id}" "${_followers[@]}"; then
          log_error "not restarting ${name}: ${state#failed:}, which it is tied to, could not be brought back; it is still running."
        else
          log_error "not ${action}ing ${name}: its dependency ${state#failed:} could not be brought back."
        fi
        _failed+=("${id}")
        unset "_not_ready[${id}]"
        progressed=true
        continue
      fi
      if [[ "${state}" == waiting ]] || (( ${#batch[@]} >= BATCH_SIZE )) || [[ -n "${batch_tier}" && "${tier}" != "${batch_tier}" ]]; then
        remaining+=("${entry}")
        continue
      fi
      batch_tier="${tier}"
      progressed=true
      started=$(( started + 1 ))
      log_info "${action}ing ${name} (${started} of ${planned}, tier ${tier})."
      if "${DOCKER_BIN}" "${action}" "${id}" >/dev/null </dev/null; then
        batch+=("${id}")
      else
        log_error "could not ${action} ${name}."
        _failed+=("${id}")
        unset "_not_ready[${id}]"
      fi
    done
    await_batch "${batch[@]}"
    for id in "${batch[@]}"; do
      unset "_not_ready[${id}]"
    done
    pending=("${remaining[@]}")
    if [[ "${progressed}" == false ]]; then
      if (( ${#_awaiting[@]} > 0 )); then
        # Nothing could start yet, but a container the daemon restarted may still become ready.
        sleep "${POLL_INTERVAL}"
        continue
      fi
      # Everything left waits on something else left: a dependency cycle.
      for entry in "${pending[@]}"; do
        read -r tier name id action <<<"${entry}"
        log_error "not ${action}ing ${name}: its dependencies form a cycle."
        _failed+=("${id}")
      done
      break
    fi
  done

  local -a kept=()
  for id in "${_daemon_restarted[@]}"; do
    contains "${id}" "${_failed[@]}" || kept+=("${id}")
  done
  _daemon_restarted=("${kept[@]}")
}

########################################
# Check, without waiting, each container the daemon restarted that a follower is waiting on. One
# that is running and, if it has a healthcheck, healthy stops counting as not ready. One that exited
# or is gone is recorded as failed at once; anything else, such as `restarting` while its restart
# policy backs off a crash at startup, is checked again until HEALTH_TIMEOUT after the repair began,
# as wait_until_ready does.
# Globals:
#   _awaiting, _await_deadline, _failed, _name, _not_ready, HEALTH_TIMEOUT
########################################
check_awaited() {
  (( ${#_awaiting[@]} > 0 )) || return 0
  local tie line name status started pid health label stop
  local -a still=()
  for tie in "${_awaiting[@]}"; do
    status=gone health=none
    if line=$(inspect_container "${tie}"); then
      IFS='|' read -r _ name status started pid health label _ stop _ <<<"${line}"
    fi
    if [[ "${status}" == running && ( "${health}" == none || "${health}" == healthy ) ]]; then
      unset "_not_ready[${tie}]"
      continue
    fi
    case "${status}" in
      exited | dead | gone)
        log_error "${_name[${tie}]}, restarted by the daemon, ${status/gone/no longer exists}."
        ;;
      *)
        if (( SECONDS < _await_deadline )); then
          still+=("${tie}")
          continue
        fi
        log_error "${_name[${tie}]}, restarted by the daemon, is not running and healthy after ${HEALTH_TIMEOUT}s."
        ;;
    esac
    _failed+=("${tie}")
    unset "_not_ready[${tie}]"
  done
  _awaiting=("${still[@]}")
}

########################################
# Report whether a container's dependencies allow it to start.
# Globals:
#   _deps, _failed, _name, _not_ready
# Arguments:
#   Container ID.
# Outputs:
#   "ready", "waiting", or "failed:<name of the failed dependency>".
########################################
dependency_state() {
  local id="$1" dep
  local -a deps=()
  read -r -a deps <<<"${_deps[${id}]:-}"
  for dep in "${deps[@]}"; do
    if contains "${dep}" "${_failed[@]}"; then
      printf 'failed:%s' "${_name[${dep}]}"
      return 0
    fi
  done
  for dep in "${deps[@]}"; do
    if [[ -n "${_not_ready[${dep}]:-}" ]]; then
      printf 'waiting'
      return 0
    fi
  done
  printf 'ready'
}

########################################
# Wait for every container in a batch to be ready, recording each as repaired or failed.
# Globals:
#   _name, _repaired, _failed
# Arguments:
#   Container IDs (may be none).
########################################
await_batch() {
  local id
  for id in "$@"; do
    if wait_until_ready "${id}"; then
      _repaired+=("${id}")
    else
      log_error "${_name[${id}]} is not running and healthy after ${HEALTH_TIMEOUT}s."
      _failed+=("${id}")
    fi
  done
}

########################################
# Print the names of a list of containers, comma-separated.
# Globals:
#   _name
# Arguments:
#   Container IDs.
# Outputs:
#   The names.
########################################
names_of() {
  local id out=""
  for id in "$@"; do
    out+="${out:+, }${_name[${id}]}"
  done
  printf '%s' "${out}"
}

########################################
# Print the run's one-line outcome: a verdict first, then how every recorded container got there, in
# counts that add up to the total. Failed containers are named; the rest are named in earlier lines.
# Globals:
#   _ids, _restored, _daemon_restarted, _to_start, _orphans, _stale, _followers, _repaired, _replaced,
#   _failed, _name, _command
# Arguments:
#   The command's exit status.
# Outputs:
#   The summary, ending in a full stop.
########################################
summarise() {
  local command_status="$1" id total=${#_ids[@]} failed_names="" line accounting=""
  local lost=0 orphaned=0 socket=0 tied=0 daemon=0
  local -A failed=()
  for id in "${_failed[@]}"; do
    [[ -n "${failed[${id}]:-}" ]] && continue
    failed[${id}]=1
    failed_names+="${failed_names:+, }${_name[${id}]}"
  done
  for id in "${_daemon_restarted[@]}"; do
    [[ -n "${failed[${id}]:-}" ]] || daemon=$(( daemon + 1 ))
  done
  for id in "${_repaired[@]}"; do
    # An orphan first: its container is also in _to_start or _to_restart.
    if contains "${id}" "${_orphans[@]}"; then orphaned=$(( orphaned + 1 ))
    elif contains "${id}" "${_to_start[@]}"; then lost=$(( lost + 1 ))
    elif contains "${id}" "${_stale[@]}"; then socket=$(( socket + 1 ))
    elif contains "${id}" "${_followers[@]}"; then tied=$(( tied + 1 ))
    fi
  done
  accounting="${#_restored[@]} live-restored"
  (( daemon == 0 )) || accounting+=", ${daemon} restarted by the daemon"
  (( lost == 0 )) || accounting+=", ${lost} started after being lost"
  (( orphaned == 0 )) || accounting+=", ${orphaned} restarted after an orphaned process was stopped"
  (( socket == 0 )) || accounting+=", ${socket} restarted onto a new socket"
  (( tied == 0 )) || accounting+=", ${tied} restarted with a container they are tied to"
  (( ${#_replaced[@]} == 0 )) || accounting+=", ${#_replaced[@]} replaced during the run ($(names_of "${_replaced[@]}"))"
  if (( ${#failed[@]} == 0 )); then
    line="All ${total} containers are running: ${accounting}."
  else
    line="${#failed[@]} of ${total} containers need attention: ${failed_names}. Of the rest: ${accounting}."
  fi
  (( command_status == 0 )) || line+=" '${_command[*]}' exited with status ${command_status}."
  printf '%s' "${line}"
}

########################################
# Entry point.
# Globals:
#   _command, _ids, _restored, _daemon_restarted, _repaired, _failed, POST_HOOK, PRE_HOOK
# Arguments:
#   The command line.
########################################
main() {
  parse_options "$@"
  require_root
  load_settings || exit "${EXIT_ERROR}"

  # A durable record of what was repaired, since the run often happens in a terminal nobody keeps. From
  # a working tree default_log_file names nothing, so only an installed copy writes one.
  LOG_FILE="${LOG_FILE:-$(default_log_file)}"

  if ! "${DOCKER_BIN}" info --format '{{.ID}}' >/dev/null 2>&1; then
    log_error "the Docker daemon is not reachable."
    exit "${EXIT_ERROR}"
  fi
  if ! live_restore_enabled; then
    # From here every exit, however it happens, puts live-restore back.
    trap restore_live_restore EXIT
    if ! enable_live_restore; then
      log_error "live-restore is off and could not be turned on, so restarting the daemon would stop every container."
      exit "${EXIT_ERROR}"
    fi
  fi

  # Before the pre-hook, so that no exit between the two hooks can leave a window it opened unclosed.
  if ! take_snapshot; then
    log_error "could not list the running containers."
    exit "${EXIT_ERROR}"
  fi
  resolve_dependencies
  record_sockets

  run_hook "PRE_HOOK" "${PRE_HOOK}"

  # Ctrl-C reaches the whole foreground process group, so without a trap it would end this script along
  # with the command, skipping the check exactly when an interrupted upgrade may already have restarted
  # the daemon. A trap that runs a command is reset to the default in children, so the command itself
  # is still interrupted as usual. The handler only sets a flag: in bash 5.2 a bare `return` in a
  # function called from a handler yields the status from before the trap, here the command's 130, so a
  # logger returning early would end the script under errexit.
  local command_status=0 interrupted=false
  trap 'interrupted=true' INT
  "${_command[@]}" || command_status=$?
  trap - INT
  if [[ "${interrupted}" == true ]]; then
    log_warn "interrupted; checking the containers anyway."
  fi
  if (( command_status != 0 )); then
    # A warning, not an error: the command is the caller's (aborting an apt prompt exits 1), and the
    # containers are what this run answers for.
    log_warn "'${_command[*]}' exited with status ${command_status}; checking the containers anyway."
  fi

  local result summary code
  if ! wait_for_daemon; then
    summary="the Docker daemon did not come back within ${DAEMON_TIMEOUT}s"
    log_error "${summary}."
    export DOCKER_LIVE_UPGRADE_RESULT=failed DOCKER_LIVE_UPGRADE_SUMMARY="${summary}"
    run_hook "POST_HOOK" "${POST_HOOK}"
    exit "${EXIT_FAILED}"
  fi

  verify_containers
  plan_stale_mounts
  plan_followers
  if (( ${#_daemon_restarted[@]} > 0 )); then
    log_info "restarted by the daemon: $(names_of "${_daemon_restarted[@]}")."
  fi
  repair_containers

  summary=$(summarise "${command_status}")

  if (( ${#_failed[@]} > 0 )); then
    result=failed code="${EXIT_FAILED}"
    log_error "${summary}"
  elif (( command_status != 0 )); then
    result=command-failed code="${EXIT_COMMAND_FAILED}"
    log_warn "${summary}"
  elif (( ${#_daemon_restarted[@]} + ${#_repaired[@]} > 0 )); then
    result=repaired code="${EXIT_REPAIRED}"
    log_info "${summary}"
  else
    result=restored code="${EXIT_RESTORED}"
    log_info "${summary}"
  fi

  export DOCKER_LIVE_UPGRADE_RESULT="${result}" DOCKER_LIVE_UPGRADE_SUMMARY="${summary}"
  run_hook "POST_HOOK" "${POST_HOOK}"
  exit "${code}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
