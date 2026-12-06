# docker-live-upgrade

Runs a command that restarts the Docker daemon, usually a package upgrade, and repairs whatever
[live-restore](https://docs.docker.com/engine/daemon/live-restore/) did not carry across it.

With `live-restore` enabled, restarting `dockerd` leaves containers running and the new daemon
reattaches to them, so an upgrade costs seconds rather than a restart of every container at once.
Docker guarantees the reattach only across patch releases. When it fails, a container either reads as
stopped (and its restart policy may start a second instance) or keeps running with nothing managing
it. A second instance beside a still-running orphan puts two processes on one data directory, which
is how a database gets corrupted, so the repair order matters:

1. Record every running container: ID, start time, main process.
2. Run the command.
3. Wait for the daemon, then compare. A container with the same start time was restored.
4. Stop orphaned processes, identified by their cgroup naming the container rather than by PID
   alone, since a PID can be reused. SIGTERM, the container's stop timeout, then SIGKILL.
5. Start or restart the affected containers in tier order, a batch at a time, each batch waiting
   for its healthchecks before the next. A container never starts before its Compose
   dependencies are ready; see [Order](#order).

A container that the daemon itself restarted, with no orphan left behind, is reported but not
touched. A restored container tied to a restarted one is restarted after it; see [Ties](#ties). So is
one that bind-mounts a socket the command replaced; see [Replaced sockets](#replaced-sockets).

Only a container's main process is checked for. That is enough because it is PID 1 of the
container's PID namespace, and when it exits the kernel ends every other process in the namespace; a
container run with `--pid=host` has no namespace of its own, so its other processes are not covered.

### Features

- Repairs only what was not restored; a successful live-restore restarts nothing.
- Never starts a container while its orphaned process is still alive.
- Tier order from a command you supply, `TIER_COMMAND`, so the order can come from wherever a host
  already declares it: labels, compose files or a list of names.
- Respects Compose `depends_on`, read from the labels Compose records on each container, and warns
  when a container's tier is earlier than its dependency's.
- Restarts a live-restored container that bind-mounts a socket the command replaced, such as
  `/var/run/docker.sock` when a Docker upgrade restarts `docker.socket`.
- Restarts a live-restored container tied to a restarted one, by `restart: true` or a shared network
  namespace.
- Hooks before and after, for instance to open and close a monitoring maintenance window; the
  after-hook receives the outcome.
- Turns live-restore on for the length of the run when it is off, and puts it back afterwards; see
  [Live-restore](#live-restore).
- Tells a container that something else replaced during the run, such as a `docker compose up -d`
  deploy, from one that was lost: a running container under the same name is reported as replaced, not
  as a failure.
- Distinct exit codes for restored, repaired, failed and command-failed.

### Requirements

- Docker managed by systemd, so that `systemctl reload docker` applies a configuration change.
- `jq`, to edit `/etc/docker/daemon.json`.
- root, to signal orphaned processes and to edit the daemon's configuration.
- Linux: orphans are identified through `/proc/<pid>/cgroup`.

### Usage

```bash
sudo docker-live-upgrade [options] -- <command> [args...]
```

The command runs in the foreground with the terminal attached, so an interactive `apt upgrade`
still asks for confirmation. Neither its failure nor Ctrl-C skips the check: an upgrade that fails or
is interrupted halfway may still have restarted the daemon. A dropped ssh session ends both, so over
ssh run it inside `tmux` or `screen`. An installed copy also logs to
`<prefix>/var/log/docker-live-upgrade.log`.

The run ends with one line: a verdict, then how every container got there, in counts that add up to
the total. It is an error only when a container could not be brought back; a failed command is a
warning.

```
[INFO]: All 77 containers are running: 68 live-restored, 1 restarted by the daemon, 8 restarted onto a new socket.
[ERROR]: 1 of 77 containers need attention: db. Of the rest: 75 live-restored, 1 started after being lost.
```

### Options

| Option | Description |
|---|---|
| `-d`, `--debug` | Enable debug output. |
| `-h`, `--help` | Show help and exit. |
| `--version` | Show the version and exit. |

### Configuration

All settings are optional; see [`docker-live-upgrade.conf`](docker-live-upgrade.conf).

| Setting | Default | Meaning |
|---|---|---|
| `DAEMON_TIMEOUT` | `300` | Seconds to wait for the daemon after the command. |
| `HEALTH_TIMEOUT` | `300` | Seconds a started container has to be running and healthy. |
| `POLL_INTERVAL` | `2` | Seconds between checks. |
| `BATCH_SIZE` | `3` | Containers started together within a tier. |
| `TIER_COMMAND` | none | Command that prints a container's tier; see [Tiers](#tiers). |
| `TIER_TIMEOUT` | `5` | Seconds each `TIER_COMMAND` call may take. |
| `DEFAULT_TIER` | `50` | Tier for a container `TIER_COMMAND` gives none. |
| `PRE_HOOK`, `POST_HOOK` | none | Command lines run with `bash -c`. |
| `LOG_FILE` | `<prefix>/var/log/docker-live-upgrade.log` when installed | Log file, as well as the terminal. |

`PRE_HOOK` runs just before the command, and once it has run `POST_HOOK`
always runs too. `POST_HOOK` sees `DOCKER_LIVE_UPGRADE_RESULT` (`restored`, `repaired`,
`command-failed` or `failed`) and `DOCKER_LIVE_UPGRADE_SUMMARY` in its environment. A failing hook is
logged and does not stop the run.

### Live-restore

When live-restore is off, the run turns it on in `/etc/docker/daemon.json`, validates the file with
`dockerd --validate`, and reloads the daemon before the command; afterwards, on every exit path, it
puts the setting back as it found it (`false`, an absent key, or no file at all) and reloads again.
Other settings in the file are kept. If live-restore cannot be turned on, the command is not run.

Leaving live-restore off between runs keeps Docker's own shutdown: at host shutdown the daemon stops
each container with its stop timeout, where with live-restore on it leaves them to be killed. On a
host where Docker uses the systemd cgroup driver, that also needs the container scopes ordered before
`docker.service` and a `TimeoutStopSec` on it that covers the longest stop timeout, or systemd stops
the containers itself, in parallel, after 90 seconds.

### Tiers

Tiers set the repair order, lowest first. A container's tier is what `TIER_COMMAND` prints for it, or
`DEFAULT_TIER` when there is no `TIER_COMMAND` or it gives none.

`TIER_COMMAND` is one command, a path or a name on `PATH`, with no arguments of its own. It is run
once for each running container before the command, with the container's name as its only argument,
and prints the tier, a positive integer of at most nine digits, on stdout. Printing nothing and exiting
0 means it has no tier for that container. A non-zero exit, other output, or a call longer than
`TIER_TIMEOUT` is warned about and the container gets `DEFAULT_TIER`; the run goes on. A
`TIER_COMMAND` that is not an executable command stops the run before anything happens. It runs as root,
like the script, with stdin from `/dev/null`, under GNU `timeout` (from coreutils), which sends SIGKILL
two seconds after `TIER_TIMEOUT` to a call that ignores SIGTERM.

A command reading a label of your choosing:

```bash
#!/usr/bin/env bash
# /usr/local/sbin/container-tier
docker inspect --format '{{index .Config.Labels "tier"}}' "$1"
```

or one reading a file of `name tier` lines:

```bash
#!/usr/bin/env bash
awk -v name="$1" '$1 == name { print $2 }' /usr/local/etc/container-tiers
```

### Order

Each round starts up to `BATCH_SIZE` containers of one tier, lowest tier first and by name within a
tier, choosing only containers whose dependencies are ready, then waits for them before the next
round. A container waiting on a dependency does not hold back the rest: ready containers in later
tiers go ahead of it.

Dependencies come from the `com.docker.compose.depends_on` label, resolved to the named service's
container in the same Compose project. A dependency is ready once it is running and, if it has a
healthcheck, healthy; one that was live-restored, or was not running before the command, does not
need waiting for. When a dependency cannot be brought back, its dependents are not started, and
containers whose dependencies form a cycle are reported rather than started.

A container sharing another's network namespace (`network_mode: service:<name>` or
`container:<name>`) depends on that container too, since it cannot start without it.

### Ties

Two kinds of dependency also tie a container to what it depends on: a `depends_on` entry with
`restart: true`, and a shared network namespace. When the container it is tied to is started,
restarted, or was restarted by the daemon, a tied container that was itself live-restored is restarted
after it. Otherwise it would keep connections to an instance that no longer exists, or a network
namespace that is gone. Ties are followed transitively, and a container the daemon restarted is waited
on until it is ready before anything tied to it restarts.

A tied container is not restarted when what it is tied to cannot be brought back, or no longer exists;
it is reported as failed while still running.

### Replaced sockets

A bind mount of a single file keeps the file it found when the container started. When the command
replaces a bind-mounted Unix socket -- a Docker package upgrade restarts `docker.socket`, which
recreates `/var/run/docker.sock` -- a live-restored container mounting it keeps a socket nothing
listens on. Every socket the recorded containers bind-mount is identified by device and inode before
the command and checked afterwards; a live-restored container mounting one that changed is restarted,
along with anything tied to it. One mounting a socket that no longer exists is reported as failed
rather than restarted, since Docker would create a directory in its place. Ordinary files are not
tracked.

A dependency is never moved earlier for the container waiting on it, so a dependent in an earlier
tier than its dependency waits for that tier. Every run warns about such a pair, because usually the
tiers are what is wrong:

```
[WARN]: api (tier 20) depends on db (tier 80), so it waits for that tier whenever both are repaired; give it tier 80 or later.
```

### Example

```bash
sudo docker-live-upgrade -- apt upgrade
sudo docker-live-upgrade -- apt install --only-upgrade docker-ce docker-ce-cli containerd.io
```

```bash
# /usr/local/etc/docker-live-upgrade.conf
TIER_COMMAND=/usr/local/sbin/container-tier
POST_HOOK='curl -fsS -d "$DOCKER_LIVE_UPGRADE_SUMMARY" https://ntfy.example/docker'
```

### Migrating to TIER_COMMAND

Version 2.0.0 reads tiers from `TIER_COMMAND` alone. A configuration still setting `CGROUP_PARENT_TIERS`
or `TIER_LABEL` is refused, and a container still carrying a `docker-live-upgrade.tier` label is warned
about and placed by `TIER_COMMAND` like any other.

- **`TIER_LABEL` or the `docker-live-upgrade.tier` label:** read your labels with a `TIER_COMMAND`
  like the label example under [Tiers](#tiers), and remove `TIER_LABEL` from the configuration. A
  label named `docker-live-upgrade.tier` is warned about on every run, so rename it (for example to
  `tier`) when the containers are next recreated.
- **`CGROUP_PARENT_TIERS`:** move the mapping into a `TIER_COMMAND`. One that keeps the same order
  by reading each container's cgroup parent:

  ```bash
  #!/usr/bin/env bash
  case "$(docker inspect --format '{{.HostConfig.CgroupParent}}' "$1")" in
    system-critical.slice) echo 10 ;;
    system-bulk.slice) echo 90 ;;
  esac
  ```

  Then remove `CGROUP_PARENT_TIERS` from the configuration.

### Exit Codes

| Code | Meaning |
|---|---|
| `0` | Every container was live-restored, or was replaced during the run by one that is running. |
| `1` | Invalid arguments or configuration, not root, Docker unreachable, or live-restore could not be turned on. Nothing was run. |
| `2` | Some containers were restarted, by the daemon or by this script, and all are running again. |
| `3` | Some containers could not be brought back, or the daemon did not return. |
| `4` | The command failed, and every container is running. |
