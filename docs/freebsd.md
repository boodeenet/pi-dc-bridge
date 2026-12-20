# FreeBSD deployment

Platform-specific notes for running `pi_dc_bridge` on FreeBSD with the bundled
rc.d script and `daemon(8)`. See [README.md](../README.md) for general setup,
configuration and usage.

## Release

Build the release:

```sh
MIX_ENV=prod mix release pi_dc_bridge
```

The release includes `bin/pi_dc_bridge`, `rel/env.sh.eex` defaults for a named
node and `RELEASE_COOKIE`, and the rc.d script at
`_build/prod/rel/pi_dc_bridge/etc/rc.d/pi_dc_bridge` (overlay source:
`rel/overlays/etc/rc.d/pi_dc_bridge`).

Install the release and enable the service:

```sh
pw useradd -n _pi_dc_bridge -c "pi_dc_bridge service" -s /sbin/nologin -m
mkdir -p /usr/local/pi_dc_bridge /usr/local/etc/pi_dc_bridge /var/log/pi_dc_bridge
cp -a _build/prod/rel/pi_dc_bridge/. /usr/local/pi_dc_bridge/

install -m 600 config.json /usr/local/etc/pi_dc_bridge/config.json
openssl rand -hex 32 > /usr/local/etc/pi_dc_bridge/cookie
chmod 600 /usr/local/etc/pi_dc_bridge/cookie

mkdir -p /usr/local/pi_dc_bridge/accounts /usr/local/pi_dc_bridge/data
chown -R _pi_dc_bridge /usr/local/pi_dc_bridge
chmod 700 /usr/local/pi_dc_bridge/accounts /usr/local/pi_dc_bridge/data 2>/dev/null || true
chown -R _pi_dc_bridge /usr/local/etc/pi_dc_bridge
chown _pi_dc_bridge /usr/local/etc/pi_dc_bridge/config.json /usr/local/etc/pi_dc_bridge/cookie
chmod 600 /usr/local/etc/pi_dc_bridge/config.json /usr/local/etc/pi_dc_bridge/cookie
chown -R _pi_dc_bridge /var/log/pi_dc_bridge
chmod 700 /var/log/pi_dc_bridge
touch /var/log/pi_dc_bridge/bridge.log
chown _pi_dc_bridge /var/log/pi_dc_bridge/bridge.log
chmod 600 /var/log/pi_dc_bridge/bridge.log

cp /usr/local/pi_dc_bridge/etc/rc.d/pi_dc_bridge /usr/local/etc/rc.d/
sysrc pi_dc_bridge_enable=YES
sysrc pi_dc_bridge_dir=/usr/local/pi_dc_bridge
sysrc pi_dc_bridge_config=/usr/local/etc/pi_dc_bridge/config.json
sysrc pi_dc_bridge_cookie_file=/usr/local/etc/pi_dc_bridge/cookie
sysrc pi_dc_bridge_log=/var/log/pi_dc_bridge/bridge.log
service pi_dc_bridge start
```

The rc.d script runs `bin/pi_dc_bridge start` in the foreground under
`daemon(8)`, exports `RELEASE_COOKIE` from the cookie file, and sets
`PI_DC_CONFIG` and `LOG_FILE` so Logger writes `bridge.log`. It changes
directory to `pi_dc_bridge_dir`; `deltachat-rpc-server` stores its account
database in `accounts/` under that directory, so keep it stable.

Rotated archives (`bridge.log.0`, `bridge.log.1`, …) are created in the same
directory as the log file (`/var/log/pi_dc_bridge` by default, already
owned/writable by `_pi_dc_bridge`). Rotation is size-based and bounded by
`log_max_no_bytes`/`log_max_no_files` from the bridge config (defaults
`5242880` bytes / `5` archives), or `LOG_MAX_NO_BYTES`/`LOG_MAX_NO_FILES` via
`pi_dc_bridge_env`. `pi_dc_bridge_log` still only selects the log path; there
is no new rc.d variable for rotation.

rc.d variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `pi_dc_bridge_enable` | | Set to `YES` to enable |
| `pi_dc_bridge_user` | `_pi_dc_bridge` | User to run the bridge as |
| `pi_dc_bridge_dir` | `/usr/local/pi_dc_bridge` | Release directory |
| `pi_dc_bridge_config` | `/usr/local/etc/pi_dc_bridge/config.json` | Bridge config file |
| `pi_dc_bridge_cookie_file` | `/usr/local/etc/pi_dc_bridge/cookie` | `RELEASE_COOKIE` file |
| `pi_dc_bridge_log` | `/var/log/pi_dc_bridge/bridge.log` | Logger output file |
| `pi_dc_bridge_env` | empty | Extra `KEY=VALUE` pairs passed to the release |

Without the rc.d script, the equivalent manual command is:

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
