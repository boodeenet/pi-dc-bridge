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

Paths and names below are neutral defaults matching the bundled unit:
service user/group `pi_dc_bridge`, release directory
`/usr/local/pi_dc_bridge`, config `/etc/pi_dc_bridge/config.json`, cookie
environment file `/etc/pi_dc_bridge/pi_dc_bridge.env`, and log
`/var/log/pi_dc_bridge/bridge.log`.

## Release

Build the release from the repository root:

```sh
MIX_ENV=prod mix release pi_dc_bridge
```

The release includes `bin/pi_dc_bridge`, `rel/env.sh.eex` defaults for a named
node and `RELEASE_COOKIE`, and the systemd unit at
`_build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service`
(overlay source: `rel/overlays/etc/systemd/system/pi_dc_bridge.service`).

## Install

Run as root.

Create the service user/group (skip any step that already exists), and the
release, config and log directories. Adjust the `nologin` path to what your
system provides:

```sh
groupadd --system pi_dc_bridge 2>/dev/null || true
id -u pi_dc_bridge >/dev/null 2>&1 || \
  useradd --system --gid pi_dc_bridge --no-create-home \
    --shell /usr/sbin/nologin pi_dc_bridge
mkdir -p /usr/local/pi_dc_bridge /etc/pi_dc_bridge /var/log/pi_dc_bridge
chown pi_dc_bridge:pi_dc_bridge /usr/local/pi_dc_bridge /var/log/pi_dc_bridge
chmod 700 /var/log/pi_dc_bridge
```

Copy the release into place. Do not delete the destination first:
`accounts/` (the Delta Chat account database, relative to the stable
`WorkingDirectory`) and `data/` under `/usr/local/pi_dc_bridge` must be
preserved across updates, and `cp -a` of the release contents over the
existing directory leaves them in place:

```sh
cp -a _build/prod/rel/pi_dc_bridge/. /usr/local/pi_dc_bridge/
chown -R pi_dc_bridge:pi_dc_bridge /usr/local/pi_dc_bridge
```

Write the config (see [README.md](../README.md) for the format; keep it
mode `0600` because it may contain secrets). The service user must be able
to read it, so own it by the service user or make it group-readable:

```sh
install -m 600 -o pi_dc_bridge -g pi_dc_bridge config.json \
  /etc/pi_dc_bridge/config.json
```

Write `/etc/pi_dc_bridge/pi_dc_bridge.env` with the release cookie. systemd
reads the `EnvironmentFile` as root before dropping privileges, so this file
can and must be root-only mode `0600`. It must exist before the service is
started — the unit deliberately uses a plain path (no `-` prefix), so a
missing file fails fast instead of starting without the cookie. Generate a
cookie if you do not already have one, and never overwrite an existing
cookie on update (the running node and `bin/pi_dc_bridge stop` must keep
using the same cookie):

```sh
# Only if the file does not exist yet — never overwrite an existing cookie:
if [ ! -f /etc/pi_dc_bridge/pi_dc_bridge.env ]; then
  umask 077 && printf 'RELEASE_COOKIE=%s\n' "$(openssl rand -hex 32)" \
    > /etc/pi_dc_bridge/pi_dc_bridge.env
fi
chmod 600 /etc/pi_dc_bridge/pi_dc_bridge.env
```

The environment file is plain `KEY=VALUE` lines (no `export`, no shell
quoting). It holds `RELEASE_COOKIE=...` and any optional overrides such as
`PATH=...` (see "Local `pi`, Node, and service user" below).

Install the bundled unit and enable/start the service:

```sh
install -m 644 \
  _build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service \
  /etc/systemd/system/pi_dc_bridge.service
systemctl daemon-reload && systemctl enable --now pi_dc_bridge
```

## Check status, logs and health

```sh
systemctl status pi_dc_bridge
journalctl -u pi_dc_bridge -n 100 --no-pager
tail -f /var/log/pi_dc_bridge/bridge.log
curl -sS http://127.0.0.1:4567/health
```

Adjust the port in the health check to `send_control_port` from your config
if you changed it. `bridge.log` is the Logger file output selected by
`LOG_FILE` in the unit; the journal additionally captures stdout/stderr.

## The systemd unit

The bundled unit runs `bin/pi_dc_bridge start` in the foreground
(`Type=simple`) so systemd tracks the BEAM VM directly, stops it with
`bin/pi_dc_bridge stop` (`ExecStop`, graceful RPC stop within
`TimeoutStopSec=30`, `KillMode=mixed`), and restarts it on failure
(`Restart=on-failure`, `RestartSec=5`). It sets `PI_DC_CONFIG`, `LOG_FILE`
and `RELEASE_NODE=pi_dc_bridge@127.0.0.1`, and reads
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
  `pi_dc_bridge` and install `pi`/Node for that user or on a shared path, or
  edit `User=`/`Group=` in the installed unit to the user that owns the
  local `pi`/Node install, then `systemctl daemon-reload`. Make sure that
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

If executable validation fails, check `bridge.log` and the journal for a
`bad path: <label> executable not found or not executable: <path>` message.
"Executable not found" under systemd is usually a `PATH`/service-user
problem (a `PATH` without the tool's directory in `pi_dc_bridge.env`, or a
service user that cannot traverse the install/home), not a missing release
binary.

## Update

Build a new release, copy it over the existing installation while preserving
`accounts/` and `data/`, leave the existing
`/etc/pi_dc_bridge/config.json` and the `RELEASE_COOKIE` in
`/etc/pi_dc_bridge/pi_dc_bridge.env` untouched (never overwrite config or
cookie on update), refresh the unit if it changed, and restart:

```sh
MIX_ENV=prod mix release pi_dc_bridge
cp -a _build/prod/rel/pi_dc_bridge/. /usr/local/pi_dc_bridge/
chown -R pi_dc_bridge:pi_dc_bridge /usr/local/pi_dc_bridge
install -m 644 \
  _build/prod/rel/pi_dc_bridge/etc/systemd/system/pi_dc_bridge.service \
  /etc/systemd/system/pi_dc_bridge.service
systemctl daemon-reload
systemctl restart pi_dc_bridge
systemctl status pi_dc_bridge
```

Then re-check status, logs and `/health` as above.

## Erlang distribution and epmd

The release defaults to a named Erlang node (`RELEASE_DISTRIBUTION=name` via
`rel/env.sh.eex`, `RELEASE_NODE=pi_dc_bridge@127.0.0.1` in the unit).
Starting the release therefore starts `epmd` (the Erlang Port Mapper
Daemon, TCP port 4369). It is used by `bin/pi_dc_bridge remote`,
`bin/pi_dc_bridge stop` (the unit's `ExecStop`), `bin/pi_dc_bridge pid`, and
remote `:observer`. `epmd` stays running after the bridge stops; it does not
mean the bridge is running, and systemd may need the node name/cookie from
`pi_dc_bridge.env` for the RPC stop to reach it.

If remote introspection and RPC-based stop are not needed, set
`RELEASE_DISTRIBUTION=none` in `/etc/pi_dc_bridge/pi_dc_bridge.env` to avoid
starting `epmd`; then stop/restart the bridge with
`systemctl stop|restart pi_dc_bridge` (systemd's SIGTERM to the main process
within `TimeoutStopSec`) instead of relying on `bin/pi_dc_bridge stop`.

## Manual equivalent

Without systemd, from the stable release directory:

```sh
cd /usr/local/pi_dc_bridge
RELEASE_COOKIE="$(sed -n 's/^RELEASE_COOKIE=//p' /etc/pi_dc_bridge/pi_dc_bridge.env)" \
PI_DC_CONFIG=/etc/pi_dc_bridge/config.json \
LOG_FILE=/var/log/pi_dc_bridge/bridge.log \
bin/pi_dc_bridge start
```
