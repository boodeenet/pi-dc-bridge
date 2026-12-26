# FreeBSD deployment

Platform-specific notes for running `pi_dc_bridge` on FreeBSD with the bundled
rc.d script and `daemon(8)`. See [README.md](../README.md) for general setup,
configuration and usage.

## Release

Build the release:

```sh
MIX_ENV=prod mix release pi_dc_bridge --overwrite
```

(`--overwrite` replaces an existing release directory, so rebuilds are
idempotent.)

On FreeBSD amd64 the archive is
`_build/prod/pi_dc_bridge-<version>-freebsd-amd64.tar.gz`; build it on the
FreeBSD version and architecture you plan to deploy to because it bundles the
host's ERTS. Set `RELEASE_TARGET` to override the detected label. The unpacked
release directory remains `_build/prod/rel/pi_dc_bridge`.

The release includes `bin/pi_dc_bridge`, `rel/env.sh.eex` defaults for a named
node and `RELEASE_COOKIE`, and the rc.d script at
`_build/prod/rel/pi_dc_bridge/etc/rc.d/pi_dc_bridge` (overlay source:
`rel/overlays/etc/rc.d/pi_dc_bridge`).

Install it with the idempotent install script `scripts/install-freebsd.sh`
(`scripts/freebsd_install.sh` is a symlink to it):

```sh
scripts/install-freebsd.sh [--config config.json] [--release DIR] [--no-start]
```

Run from the repository root. The script, run as root, installs/updates the
release and rc.d script, creates the service user/directories/log file and
`sysrc` variables, installs `config.json` and a random cookie (`0600`) only
if they are missing — existing config, cookie, `accounts/` and `data/` are
never overwritten — tightens the release's own `releases/COOKIE` file (when
present in the copied release) to `0600`. A running service is stopped
before the release files are replaced, so a binary in use is never
overwritten, and the service is (re)started afterwards unless `--no-start`
is given (with `--no-start` an active service is left stopped).
`--release` defaults to `_build/prod/rel/pi_dc_bridge` and `--config` to
`./config.json`. The rc.d variables below can be overridden in the
environment of the script, e.g.
`pi_dc_bridge_user=svc_user scripts/install-freebsd.sh --config config.json`.

## Local `pi`, Node, and service user

The script does not install `deltachat-rpc-server`, `pi` or Node, and it does
not modify any other user's home directory. `pi` is commonly a Node program
installed for one user (e.g. under `/home/svc_user/.local/bin`), so the service
must run as a user that can execute it, reach its home/config, and access the
project (`default_cwd`) it works in:

- Set `pi_dc_bridge_user` to that user (default `_pi_dc_bridge`), either in
  the install script environment or afterwards with
  `sysrc pi_dc_bridge_user=svc_user`.
- Put user-local tool directories first on `PATH` via `pi_dc_bridge_env`,
  e.g. `sysrc pi_dc_bridge_env="PATH=/home/svc_user/.local/bin:/usr/local/bin:/usr/bin:/bin"`
  (adjust the home directory to the service user). Alternatively install
  `pi`/Node for the service user or on a shared path.
- `pi_dc_bridge_env` is a space-separated list of `KEY=VALUE` pairs, expanded
  unquoted on the rc.d command line, so a `PATH=...` entry overrides the
  service `PATH` and propagates to the child `pi`/`deltachat-rpc-server`
  ports. Quote it for `sysrc`/the shell as above; no extra quoting inside
  the value.
- Restart after changing these: `service pi_dc_bridge restart`.

If executable validation fails, the startup error in the log now keeps the
`bad path: <label> executable not found or not executable: <path>` prefix and
adds an actionable hint. For a bare name it says it was not found on `PATH`
and to check `PATH` in the current environment and set
`pi_dc_bridge_env="PATH=..."` for `pi_dc_bridge_user` under the FreeBSD
service; for a path containing `/` it mentions checking the path/permissions
and current environment. Check `bridge.log` (next section) for the message.
"Executable not found" under `service` is usually a `PATH`/service-user
problem (`PATH` via `pi_dc_bridge_env`, or a service user that cannot traverse
the install/home), not a missing repo binary.

## The rc.d script

A symlinked log path is refused: the installer rejects it in preflight
and the rc.d `start` warns and returns 1 if `pi_dc_bridge_log` is a
symlink. The script never creates or chowns the log as root; the log
directory and log file must already exist and the log file must be owned
by the service user (the installer creates both), and `start` fails with
a warning otherwise.

The rc.d script runs `bin/pi_dc_bridge start` in the foreground under
`daemon(8)` (with `-o "${pi_dc_bridge_log}"`, so startup errors before Logger
is configured are appended to `bridge.log` instead of being lost), and
exports `RELEASE_COOKIE` from the cookie file, `RELEASE_NODE`,
`PI_DC_CONFIG` and `LOG_FILE` so Logger writes `bridge.log`. The cookie is
passed through the environment, never as a command-line argument. Extra
pairs are passed through `env`. `pi_dc_bridge_env`
is also applied to the `stop` RPC invocation (alongside `RELEASE_COOKIE` and
`RELEASE_NODE`), so a custom `RELEASE_NODE` set via `pi_dc_bridge_env`
resolves the same node on stop as on start. It changes
directory to `pi_dc_bridge_dir`; `deltachat-rpc-server` stores its account
database in `accounts/` under that directory, so keep it stable.

Rotated archives (`bridge.log.0`, `bridge.log.1`, …) are created in the same
directory as the log file (`/var/log/pi_dc_bridge` by default, already
owned/writable by the service user). Rotation is size-based and bounded by
`log_max_no_bytes`/`log_max_no_files` from the bridge config (defaults
`5242880` bytes / `5` archives), or `LOG_MAX_NO_BYTES`/`LOG_MAX_NO_FILES` via
`pi_dc_bridge_env`. `pi_dc_bridge_log` still only selects the log path; there
is no new rc.d variable for rotation. `daemon(8)`'s `-o` descriptor is opened
at service start and Logger performs the actual size-based rotation; after a
rotation, any late raw `daemon` stdout/stderr follows the renamed archive,
while `-o` exists to capture early startup errors before Logger attaches.

Run `service pi_dc_bridge start|stop|restart` as root. `stop` first asks the
VM to exit gracefully (`bin/pi_dc_bridge stop`, with `pi_dc_bridge_env`
applied as on start), then waits — polling every
0.2s for up to `pi_dc_bridge_stop_timeout` seconds (default 15) — for the pid
to actually die and the pidfile to be cleared before returning, so `restart`
no longer races `daemon(8)`'s pidfile lock ("process already running") or the
still-bound control port. If the process has not exited by then, `stop` sends
`SIGTERM`, waits briefly again, and finally `SIGKILL` as a fallback. A stale
pidfile (dead or invalid pid) is removed on both `stop` and `start`; a live
pidfile is never removed, and a process that survives even `SIGKILL` keeps its
pidfile so `start` refuses to double-start. Check state with
`service pi_dc_bridge status` and `bridge.log` if a stop times out.

rc.d variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `pi_dc_bridge_enable` | | Set to `YES` to enable |
| `pi_dc_bridge_user` | `_pi_dc_bridge` | User to run the bridge as; choose a user that can access the project and any local `pi`/Node install |
| `pi_dc_bridge_dir` | `/usr/local/pi_dc_bridge` | Release directory |
| `pi_dc_bridge_config` | `/usr/local/etc/pi_dc_bridge/config.json` | Bridge config file |
| `pi_dc_bridge_cookie_file` | `/usr/local/etc/pi_dc_bridge/cookie` | `RELEASE_COOKIE` file |
| `pi_dc_bridge_log` | `/var/log/pi_dc_bridge/bridge.log` | Logger output file |
| `pi_dc_bridge_env` | empty | Extra space-separated `KEY=VALUE` pairs passed to the release, e.g. `PATH=/home/<user>/.local/bin:/usr/local/bin:/usr/bin:/bin` |
| `pi_dc_bridge_stop_timeout` | 15 | Seconds to wait for graceful shutdown before SIGTERM/SIGKILL on stop/restart |

Manual equivalent, without the rc.d script:

```sh
cd /usr/local/pi_dc_bridge
RELEASE_COOKIE="$(cat /usr/local/etc/pi_dc_bridge/cookie)" \
PI_DC_CONFIG=/usr/local/etc/pi_dc_bridge/config.json \
LOG_FILE=/var/log/pi_dc_bridge/bridge.log \
LOG_MAX_NO_BYTES=5242880 LOG_MAX_NO_FILES=5 \
bin/pi_dc_bridge start
```

## Erlang distribution and epmd

The release defaults to a named Erlang node (`RELEASE_DISTRIBUTION=name`,
`RELEASE_NODE=pi_dc_bridge@127.0.0.1`). Starting the release therefore starts
`epmd` (the Erlang Port Mapper Daemon, TCP port 4369). It is used by
`bin/pi_dc_bridge remote`, `bin/pi_dc_bridge stop`, `bin/pi_dc_bridge pid`, and
remote `:observer`. `epmd` stays running after the bridge stops; it does not
mean the bridge is running.

If remote introspection and RPC-based stop are not needed, set
`RELEASE_DISTRIBUTION=none` to avoid starting `epmd`; then use the PID file or
`daemon(8)` to stop the bridge.
