# Linux deployment

Platform-specific notes for running `pi_dc_bridge` on Linux with the bundled
systemd unit. See [README.md](../README.md) for general setup, configuration
and usage, and [docs/freebsd.md](freebsd.md) for the FreeBSD rc.d/`daemon(8)`
equivalent.

This guide assumes a systemd-based system and a prebuilt Elixir/Erlang
toolchain. It does not install `deltachat-rpc-server`, `pi` or Node, and it
does not assume any particular distribution packages; install those
prerequisites with whatever mechanism your system uses before following
these steps.

It assumes shadow-utils tools (`useradd`/`groupadd`), coreutils (`install`),
and `openssl` for cookie generation. On a non-systemd or non-shadow-utils
system, use your distribution's equivalents for creating the service
user/group and directories, or choose an existing `User=` (with matching
`Group=`) that already has `pi`/Node configured and skip user creation.

Paths and names below are neutral defaults matching the bundled unit:
service user/group `pi_dc_bridge`, release directory
`/usr/local/pi_dc_bridge`, config `/etc/pi_dc_bridge/config.json`, cookie
environment file `/etc/pi_dc_bridge/pi_dc_bridge.env`, and log
`/var/log/pi_dc_bridge/bridge.log`.

## Install or update with the script

The primary install and update path on Linux is the idempotent installer
`scripts/install-linux.sh`. Build the release from the repository root, then
run the script as root:

```sh
MIX_ENV=prod mix release pi_dc_bridge --overwrite
sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json
```

(`--overwrite` replaces an existing release directory, so rebuilds are
idempotent.)

On Linux amd64 the archive is
`_build/prod/pi_dc_bridge-<version>-linux-amd64.tar.gz` (built with the host's
ERTS, so build on the platform you plan to deploy to); set `RELEASE_TARGET` to
override the detected label. The unpacked release directory remains
`_build/prod/rel/pi_dc_bridge`.

Run it as root. `sudo` strips environment variables, so pass overrides
with `sudo env` (e.g. `sudo env pi_dc_bridge_user=svc_user scripts/install-linux.sh --config ~/pi-dc-bridge-config.json`)
or run the script from a root shell. Run it from the repository root.
`--config` points at your config (e.g. `~/pi-dc-bridge-config.json` as
created in the README; the unquoted `~` is expanded by your shell before
`sudo` runs) and `--release` defaults to `_build/prod/rel/pi_dc_bridge`.

The script creates the service group/user and home only when they are
missing; existing accounts and homes are untouched (it cannot repair a pre-existing missing home —
create/fix that home manually, or choose an existing user). When created, the config/env directory is root-owned
`0750` (`root:$group`) holding the service-owned config file `0600` and
the root-only `root:root` env file `0600`; release, log, `accounts/` and
`data/` directories are `0700` and service-owned. It copies the release
without deleting `accounts/` or `data/`, installs the config and the
cookie environment file only when they are missing (an existing config
and cookie are never overwritten; an existing cookie's last assignment
is validated before anything changes), templates the bundled systemd
unit from the release copy with the configured paths/user/group,
reloads systemd, enables the service, and starts it. To install or
update without starting the service (for example to review the unit
first), pass `--no-start`; that stops an active service before updating
files and leaves it stopped, so start it afterwards with
`systemctl start pi_dc_bridge`.

Flags (both `--flag VALUE` and `--flag=VALUE` forms work; flag values
must not start with `-`):

| Flag | Default | Meaning |
| --- | --- | --- |
| `--release DIR` | `_build/prod/rel/pi_dc_bridge` | Built release directory |
| `--config PATH` | `config.json` | Source config, installed only if the target config is missing |
| `--no-start` | | Install/enable only; stops an active service before updating and leaves it stopped |
| `-h`, `--help` | | Show usage |

All paths and the service identity can be overridden in the environment
(pass them via `sudo env pi_dc_bridge_user=svc_user scripts/install-linux.sh`
because plain `sudo VAR=value …` does not keep the variables):

| Variable | Default | Meaning |
| --- | --- | --- |
| `pi_dc_bridge_user` | `pi_dc_bridge` | Service user |
| `pi_dc_bridge_group` | `$pi_dc_bridge_user` (`pi_dc_bridge` by default) | Service group |
| `pi_dc_bridge_dir` | `/usr/local/pi_dc_bridge` | Release directory |
| `pi_dc_bridge_config` | `/etc/pi_dc_bridge/config.json` | Config path |
| `pi_dc_bridge_env_file` | `/etc/pi_dc_bridge/pi_dc_bridge.env` | Root-only cookie env file path |
| `pi_dc_bridge_log` | `/var/log/pi_dc_bridge/bridge.log` | Log path |
| `pi_dc_bridge_unit_dir` | `/etc/systemd/system` | Directory for the installed unit |
| `pi_dc_bridge_home` | `/var/lib/pi_dc_bridge` | Home for a newly created service user |

## Release

Build the release from the repository root:

```sh
MIX_ENV=prod mix release pi_dc_bridge --overwrite
```

The archive is `_build/prod/pi_dc_bridge-<version>-linux-amd64.tar.gz` on Linux
amd64; set `RELEASE_TARGET` to override the detected label.

The release includes `bin/pi_dc_bridge`, `rel/env.sh.eex` defaults for a
named node (`RELEASE_NODE`/`RELEASE_DISTRIBUTION=name`; `rel/env.sh.eex`
only falls back to `releases/COOKIE` for `RELEASE_COOKIE` when
`RELEASE_COOKIE` is unset), and the systemd unit at
`_build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service`
(overlay source: `rel/overlays/etc/systemd/system/pi_dc_bridge.service`).
For the systemd service, `/etc/pi_dc_bridge/pi_dc_bridge.env` is
authoritative for `RELEASE_COOKIE` (and any `PATH`/`RELEASE_DISTRIBUTION`/
`RELEASE_TMP` overrides) and takes precedence over the release fallback.

## Check status, logs and health

```sh
systemctl status pi_dc_bridge
journalctl -u pi_dc_bridge -n 100 --no-pager
sudo tail -f /var/log/pi_dc_bridge/bridge.log
curl -sS http://127.0.0.1:4567/health
```

Adjust the port in the health check to `send_control_port` from your config
if you changed it. `bridge.log` is the primary app log (Logger file output
selected by `LOG_FILE` in the unit) for normal application logs. The journal
additionally captures stdout/stderr, including early VM/boot output and
crashes: startup validation errors (for example a missing `pi`/
`deltachat-rpc-server` executable or a bad config path, raised while the
release boots) go to the journal/stderr, not to `bridge.log`, so check
`journalctl -u pi_dc_bridge` first for startup validation failures and use
`bridge.log` for normal app logs.

## Update

Update by building a new release and re-running the installer; there is no
separate update procedure. On an update the script stops an active service
(`systemctl stop pi_dc_bridge`) before copying the new release files over the
installation (`cp -Rp _build/prod/rel/pi_dc_bridge/. /usr/local/pi_dc_bridge/`),
so the running node is not replaced under a live VM, and starts a fresh
service (restarts a previously stopped service) with
`systemctl start pi_dc_bridge` unless `--no-start` was passed. It preserves
`accounts/` and `data/`, and leaves the existing
`/etc/pi_dc_bridge/config.json` and the `RELEASE_COOKIE` in
`/etc/pi_dc_bridge/pi_dc_bridge.env` untouched: never overwrite existing
config or cookie on update.

```sh
MIX_ENV=prod mix release pi_dc_bridge --overwrite
sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json
```

With `--no-start` an update stops a previously running service and leaves
it stopped (it does not restart a previously stopped service either);
start it with `systemctl start pi_dc_bridge` when ready. Then re-check
status, logs and `/health` as above. Do not re-run manual config or cookie
install steps on update: the script's guarded config install leaves an
existing config in place, and an existing cookie is validated, never
regenerated.

## The systemd unit

The bundled unit runs `bin/pi_dc_bridge start` in the foreground
(`Type=simple`) so systemd tracks the BEAM VM directly, stops it with
`bin/pi_dc_bridge stop` (`ExecStop=-/usr/local/pi_dc_bridge/bin/pi_dc_bridge stop`;
the leading `-` makes the stop tolerant of an already-dead or stopped node,
so a `systemctl stop` after a failed/dead start does not report a spurious
failure), and restarts it on failure (`Restart=on-failure`,
`RestartSec=5`). Graceful stop is bounded by `TimeoutStopSec=30` with
`KillMode=mixed`. It sets `UMask=0077` (new files/directories are not
world-readable by default), `RuntimeDirectory=pi_dc_bridge` with
`RuntimeDirectoryMode=0700` and `Environment=RELEASE_TMP=/run/pi_dc_bridge`
for runtime
state, `PI_DC_CONFIG`, `LOG_FILE` and
`RELEASE_NODE=pi_dc_bridge@127.0.0.1`, and reads
`/etc/pi_dc_bridge/pi_dc_bridge.env` via `EnvironmentFile` for
`RELEASE_COOKIE` and optional overrides. `WorkingDirectory` is the stable
release directory `/usr/local/pi_dc_bridge`; `deltachat-rpc-server` stores
its account database in `accounts/` under that directory, so keep it stable.

Manage it with `systemctl start|stop|restart|status pi_dc_bridge` as root.

Size-based log rotation is handled by the bridge itself, not by systemd:
rotated archives (`bridge.log.0`, `bridge.log.1`, …) are created in the same
directory as the log file (`/var/log/pi_dc_bridge` by default). Rotation is
bounded by `log_max_no_bytes`/`log_max_no_files` from the bridge config
(defaults `5242880` bytes / `5` archives), or `LOG_MAX_NO_BYTES`/
`LOG_MAX_NO_FILES` set in `/etc/pi_dc_bridge/pi_dc_bridge.env` or as unit
`Environment=` entries.

## Local `pi`, Node, and service user

The unit runs as `User=pi_dc_bridge`/`Group=pi_dc_bridge` by default. This
deployment does not install `deltachat-rpc-server`, `pi` or Node, and it does
not modify any other user's home directory. `pi` is commonly a Node program
installed for one user (e.g. under `/home/<user>/.local/bin`), so the service
must run as a user that can execute it, reach its home/config, and access the
project (`default_cwd`) it works in:

- Choose a suitable `User=` (and matching `Group=`): either keep
  `pi_dc_bridge` (created by the script with home `/var/lib/pi_dc_bridge`;
  install `pi`/Node for that user or on a shared path) or use an existing
  user that owns the local `pi`/Node install (and has `pi` configured
  under its home). Prefer the `pi_dc_bridge_user`/`pi_dc_bridge_group`
  environment variables for the script (`sudo env pi_dc_bridge_user=…
  scripts/install-linux.sh`) or a systemd drop-in (`systemctl edit
  pi_dc_bridge`) over editing the installed unit directly: manual edits
  to the installed unit are overwritten on the next script rerun. If you
  do edit the unit, do not rerun the script until you have passed the
  same values as environment variables. Set `SERVICE_USER`/`SERVICE_GROUP`
  in the manual snippets below (or `pi_dc_bridge_user`/`pi_dc_bridge_group`
  for the script) to the same values, then `systemctl daemon-reload`.
  Make sure that
  user can traverse and read/write `/usr/local/pi_dc_bridge` (including
  `accounts/` and `data/`), `/etc/pi_dc_bridge/config.json`,
  `/var/log/pi_dc_bridge`, and the project directory.
- Put user-local tool directories first on `PATH` via
  `/etc/pi_dc_bridge/pi_dc_bridge.env`, e.g.
  `PATH=/home/<user>/.local/bin:/usr/local/bin:/usr/bin:/bin` (adjust the
  home directory to the service user). systemd starts services with a
  minimal `PATH`, so this entry overrides it and propagates to the child
  `pi`/`deltachat-rpc-server` processes. Alternatively set absolute
  `PI_BIN`/`DC_SERVER` paths in the config or the same env file.
- Restart after changing these: `systemctl restart pi_dc_bridge`.

If executable validation fails, check `journalctl -u pi_dc_bridge` (the
journal, where startup validation errors on stderr appear — not
`bridge.log`) for a
`bad path: <label> executable not found or not executable: <path>` message.
"Executable not found" under systemd is usually a `PATH`/service-user
problem (a `PATH` without the tool's directory in `pi_dc_bridge.env`, or a
service user that cannot traverse the install/home), not a missing release
binary.

## Erlang distribution and epmd

The release defaults to a named Erlang node (`RELEASE_DISTRIBUTION=name` via
`rel/env.sh.eex`, `RELEASE_NODE=pi_dc_bridge@127.0.0.1` in the unit).
Starting the release therefore starts `epmd` (the Erlang Port Mapper
Daemon, TCP port 4369). It is used by `bin/pi_dc_bridge remote`,
`bin/pi_dc_bridge stop` (the unit's `ExecStop`), `bin/pi_dc_bridge pid`, and
remote `:observer`. Under systemd `epmd` may stay running after the bridge
stops or be reaped with the service cgroup; either way it is not a health
indicator — use `systemctl status pi_dc_bridge` and the `/health` endpoint
to tell whether the bridge itself is running.

The default unit keeps distribution enabled and the RPC `ExecStop` so
`systemctl stop` can ask the node to stop gracefully via
`bin/pi_dc_bridge stop` (tolerated with the `-` prefix if the node is
already gone). If remote introspection and RPC-based stop are not needed,
set `RELEASE_DISTRIBUTION=none` in `/etc/pi_dc_bridge/pi_dc_bridge.env` to
avoid starting `epmd`, and add a systemd drop-in that disables the RPC
`ExecStop` — with distribution off there is no node for `bin/pi_dc_bridge stop`
to reach, and systemd's SIGTERM to the main BEAM process (within
`TimeoutStopSec`) should stop it instead:

```sh
systemctl edit pi_dc_bridge
```

In the editor, add a `[Service]` section with an empty `ExecStop=` to reset
the inherited stop command:

```ini
[Service]
ExecStop=
```

Then apply it and restart/stop as usual:

```sh
systemctl daemon-reload
systemctl restart pi_dc_bridge
```

With that drop-in in place, `systemctl stop|restart pi_dc_bridge` sends
SIGTERM to the BEAM within `TimeoutStopSec` rather than relying on
`bin/pi_dc_bridge stop` reaching a distributed node.

## Manual reference

The steps below are the manual equivalents of what `scripts/install-linux.sh`
does, kept as a reference for non-standard setups. Run as root.

Define the service user/group variables used throughout the snippets below.
They must match the unit's `User=`/`Group=`; if you change them here, edit
`User=`/`Group=` in the installed unit to the same values (and the home
directory below) and run `systemctl daemon-reload`:

```sh
SERVICE_USER=pi_dc_bridge
SERVICE_GROUP=pi_dc_bridge
NOLOGIN="$(command -v nologin || echo /bin/false)"
```

Create the service group/user with a real home directory
`/var/lib/pi_dc_bridge`, so a default service user has a usable `HOME` for
`pi`/Node config and caches. The `getent … || groupadd/useradd` guards
(with `/etc/group`/`/etc/passwd` grep fallbacks) only skip creation when
the account already exists; real failures are not swallowed, and an
existing account/home is left untouched (a pre-existing missing home is
not repaired). Alternatively, skip creation and choose an existing user
that already has `pi`/Node configured, setting `SERVICE_USER`/
`SERVICE_GROUP` (and the unit's `User=`/`Group=`) to that user/group:

```sh
group_exists() { getent group "$SERVICE_GROUP" >/dev/null 2>&1 || grep -q "^${SERVICE_GROUP}:" /etc/group; }
user_exists() { getent passwd "$SERVICE_USER" >/dev/null 2>&1 || grep -q "^${SERVICE_USER}:" /etc/passwd; }
if ! group_exists; then groupadd --system "$SERVICE_GROUP"; fi
if ! user_exists; then
  useradd --system --gid "$SERVICE_GROUP" --create-home \
    --home-dir /var/lib/pi_dc_bridge --shell "$NOLOGIN" "$SERVICE_USER"
  chmod 700 /var/lib/pi_dc_bridge
fi
```

Create the directories: the config/env directory is root-owned `0750`
(`root:$SERVICE_GROUP`, so the service user — via its group — can
traverse it without the directory itself being service-writable),
while the release, log and state directories are mode `0700` owned by
the service user. `accounts/` holds the Delta Chat account database and
`data/` holds bridge state such as `account.id`; if they were world-readable
(or group/other-readable), other local users could read a database that
contains account secrets/keys, so keep them `0700`:

```sh
install -d -m 750 -o root -g "$SERVICE_GROUP" /etc/pi_dc_bridge
install -d -m 700 -o "$SERVICE_USER" -g "$SERVICE_GROUP" \
  /usr/local/pi_dc_bridge /var/log/pi_dc_bridge
install -d -m 700 -o "$SERVICE_USER" -g "$SERVICE_GROUP" \
  /usr/local/pi_dc_bridge/accounts /usr/local/pi_dc_bridge/data
```

Copy the release into place. Do not delete the destination first:
`accounts/` (the Delta Chat account database, relative to the stable
`WorkingDirectory`) and `data/` under `/usr/local/pi_dc_bridge` must be
preserved across updates, and `cp -Rp` of the release contents over the
existing directory leaves them in place:

```sh
cp -Rp _build/prod/rel/pi_dc_bridge/. /usr/local/pi_dc_bridge/
chown -R "$SERVICE_USER:$SERVICE_GROUP" /usr/local/pi_dc_bridge
chmod 700 /usr/local/pi_dc_bridge/accounts /usr/local/pi_dc_bridge/data
```

Write the config (see [README.md](../README.md) for the format; keep it
mode `0600` because it may contain secrets). Point `CONFIG_SOURCE` at your
config, e.g. `~/pi-dc-bridge-config.json` as created in the README (use the
`"$HOME/…"` form below so the shell expands it). The guarded install never
overwrites an existing `/etc/pi_dc_bridge/config.json` on a rerun — edit the
installed file (or remove it deliberately) to change it:

```sh
CONFIG_SOURCE="$HOME/pi-dc-bridge-config.json"
if [ ! -f /etc/pi_dc_bridge/config.json ]; then install -m 600 -o "$SERVICE_USER" -g "$SERVICE_GROUP" "$CONFIG_SOURCE" /etc/pi_dc_bridge/config.json; fi
```

Write `/etc/pi_dc_bridge/pi_dc_bridge.env` with the release cookie. systemd
reads the `EnvironmentFile` as root before dropping privileges, so this file
can and must be root-only mode `0600`. It must exist before the service is
started — the unit deliberately uses a plain path (no `-` prefix), so a
missing file fails fast instead of starting without the cookie. Generate a
cookie if you do not already have one, and never overwrite an existing
cookie on update (the running node and `bin/pi_dc_bridge stop` must keep
using the same cookie). An existing file is validated by its last
`RELEASE_COOKIE=` assignment, which must be non-empty and contain no
whitespace, so a missing/empty cookie (which would silently fall back to
the release `releases/COOKIE` and change across updates) fails the install:

```sh
# Only if the file does not exist yet — never overwrite an existing cookie:
if [ ! -f /etc/pi_dc_bridge/pi_dc_bridge.env ]; then
  COOKIE="$(openssl rand -hex 32)"
  [ -n "$COOKIE" ] || { echo "failed to generate RELEASE_COOKIE" >&2; exit 1; }
  ( umask 077; printf 'RELEASE_COOKIE=%s\n' "$COOKIE" > /etc/pi_dc_bridge/pi_dc_bridge.env )
fi
chmod 600 /etc/pi_dc_bridge/pi_dc_bridge.env
LAST_COOKIE="$(grep '^RELEASE_COOKIE=' /etc/pi_dc_bridge/pi_dc_bridge.env | tail -n 1 || true)"
case "$LAST_COOKIE" in RELEASE_COOKIE=*) COOKIE_VALUE="${LAST_COOKIE#RELEASE_COOKIE=}" ;; *) COOKIE_VALUE="" ;; esac
if [ -z "$COOKIE_VALUE" ] || printf '%s' "$COOKIE_VALUE" | grep -q '[[:space:]]'; then
  echo "missing or empty RELEASE_COOKIE in /etc/pi_dc_bridge/pi_dc_bridge.env: add RELEASE_COOKIE=<value> as the last assignment or remove the file" >&2; exit 1
fi
```

The environment file is plain `KEY=VALUE` lines (no `export`, no shell
quoting). It holds `RELEASE_COOKIE=...` and any optional overrides such as
`PATH=...` (see "Local `pi`, Node, and service user" above).

Install the bundled unit and enable/start the service (manual unit edits
are overwritten if you later rerun `scripts/install-linux.sh`; use the
script's `pi_dc_bridge_user`/`pi_dc_bridge_group` env vars or a
`systemctl edit pi_dc_bridge` drop-in for lasting changes instead):

```sh
install -m 644 \
  _build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service \
  /etc/systemd/system/pi_dc_bridge.service
systemctl daemon-reload && systemctl enable --now pi_dc_bridge
```

### Manual update equivalent

Build a new release, then **stop the service before copying new release
files** over the installation, so the running node is not replaced under a
live VM. Preserve `accounts/` and `data/`, and leave the existing
`/etc/pi_dc_bridge/config.json` and the `RELEASE_COOKIE` in
`/etc/pi_dc_bridge/pi_dc_bridge.env` untouched (never overwrite existing
config or cookie on update). Refresh the unit if it changed, reload, and
start:

```sh
SERVICE_USER=pi_dc_bridge
SERVICE_GROUP=pi_dc_bridge
MIX_ENV=prod mix release pi_dc_bridge --overwrite
systemctl stop pi_dc_bridge
cp -Rp _build/prod/rel/pi_dc_bridge/. /usr/local/pi_dc_bridge/
install -d -m 700 -o "$SERVICE_USER" -g "$SERVICE_GROUP" \
  /usr/local/pi_dc_bridge/accounts /usr/local/pi_dc_bridge/data \
  /var/log/pi_dc_bridge
chown -R "$SERVICE_USER:$SERVICE_GROUP" /usr/local/pi_dc_bridge
chmod 700 /usr/local/pi_dc_bridge/accounts /usr/local/pi_dc_bridge/data \
  /var/log/pi_dc_bridge
LAST_COOKIE="$(grep '^RELEASE_COOKIE=' /etc/pi_dc_bridge/pi_dc_bridge.env | tail -n 1 || true)"
case "$LAST_COOKIE" in RELEASE_COOKIE=*) COOKIE_VALUE="${LAST_COOKIE#RELEASE_COOKIE=}" ;; *) COOKIE_VALUE="" ;; esac
if [ -z "$COOKIE_VALUE" ] || printf '%s' "$COOKIE_VALUE" | grep -q '[[:space:]]'; then
  echo "missing or empty RELEASE_COOKIE in /etc/pi_dc_bridge/pi_dc_bridge.env: add RELEASE_COOKIE=<value> as the last assignment or remove the file" >&2; exit 1
fi
install -m 644 \
  _build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service \
  /etc/systemd/system/pi_dc_bridge.service
systemctl daemon-reload
systemctl start pi_dc_bridge
systemctl status pi_dc_bridge
```

Then re-check status, logs and `/health` as above. Do not re-run the config
or cookie install steps above on update: the guarded config install
(`if [ ! -f /etc/pi_dc_bridge/config.json ] …`) leaves an existing config in
place, and an existing cookie is validated, never regenerated.

## Manual equivalent

Without systemd, run the shell as root (so the root-only env file can be
read), load the env file into the shell, fail if the cookie is empty,
then run the bridge as the service user (not as root) from the stable
release directory, e.g. via `runuser` (or `su -s /bin/sh <user> -c …`):

```sh
SERVICE_USER=pi_dc_bridge
set -a; . /etc/pi_dc_bridge/pi_dc_bridge.env; set +a
[ -n "${RELEASE_COOKIE:-}" ] || { echo "RELEASE_COOKIE is empty" >&2; exit 1; }
cd /usr/local/pi_dc_bridge
runuser -u "$SERVICE_USER" -- env \
  RELEASE_COOKIE="$RELEASE_COOKIE" \
  PI_DC_CONFIG=/etc/pi_dc_bridge/config.json \
  LOG_FILE=/var/log/pi_dc_bridge/bridge.log \
  HOME=/var/lib/pi_dc_bridge \
  bin/pi_dc_bridge start
```
