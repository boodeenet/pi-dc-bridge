#!/bin/sh
# Idempotent FreeBSD installer for the pi_dc_bridge release.
#
# Installs (or updates) the release, service user, config, cookie, log
# file, rc.d script and rc.conf variables. Re-running is safe: an
# existing config.json and cookie are never overwritten, and accounts/
# and data/ under the release dir are preserved.
#
# This script does not install Node, pi or deltachat-rpc-server; see
# docs/freebsd.md for pointing PATH at user-local installs.

set -eu

release_dir="_build/prod/rel/pi_dc_bridge"
config_source="config.json"
no_start=0

pi_dc_bridge_user="${pi_dc_bridge_user:-_pi_dc_bridge}"
pi_dc_bridge_dir="${pi_dc_bridge_dir:-/usr/local/pi_dc_bridge}"
pi_dc_bridge_config="${pi_dc_bridge_config:-/usr/local/etc/pi_dc_bridge/config.json}"
pi_dc_bridge_cookie_file="${pi_dc_bridge_cookie_file:-/usr/local/etc/pi_dc_bridge/cookie}"
pi_dc_bridge_log="${pi_dc_bridge_log:-/var/log/pi_dc_bridge/bridge.log}"
pi_dc_bridge_env="${pi_dc_bridge_env:-}"

usage() {
	cat <<EOF
Usage: ${0##*/} [--release DIR] [--config PATH] [--no-start]

Install the pi_dc_bridge release on FreeBSD.

Options:
  --release DIR   Built release directory
                  (default: _build/prod/rel/pi_dc_bridge)
  --config PATH   Source config.json, installed only if the target
                  config is missing (default: ./config.json)
  --no-start      Install/enable only; do not start the service
  -h, --help      Show this help

Environment (mirrors the rc.d variables):
  pi_dc_bridge_user          Service user (default: _pi_dc_bridge)
  pi_dc_bridge_dir           Release dir (default: /usr/local/pi_dc_bridge)
  pi_dc_bridge_config        Config path
                             (default: /usr/local/etc/pi_dc_bridge/config.json)
  pi_dc_bridge_cookie_file   Cookie path
                             (default: /usr/local/etc/pi_dc_bridge/cookie)
  pi_dc_bridge_log           Log path
                             (default: /var/log/pi_dc_bridge/bridge.log)
  pi_dc_bridge_env           Extra KEY=VALUE pairs for the service;
                             for user-local pi/Node installs set e.g.
                             pi_dc_bridge_env="PATH=/home/<user>/.local/bin:/usr/local/bin:/usr/bin:/bin"

Examples:
  MIX_ENV=prod mix release pi_dc_bridge --overwrite
  scripts/install-freebsd.sh --config config.json
  pi_dc_bridge_user=<user> scripts/install-freebsd.sh --no-start
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	-h|--help)
		usage
		exit 0
		;;
	--release)
		if [ $# -lt 2 ]; then
			echo "error: --release requires a value" >&2
			usage >&2
			exit 2
		fi
		release_dir="$2"
		shift 2
		;;
	--release=*)
		release_dir="${1#--release=}"
		shift
		;;
	--config)
		if [ $# -lt 2 ]; then
			echo "error: --config requires a value" >&2
			usage >&2
			exit 2
		fi
		config_source="$2"
		shift 2
		;;
	--config=*)
		config_source="${1#--config=}"
		shift
		;;
	--no-start)
		no_start=1
		shift
		;;
	*)
		echo "error: unknown flag: $1" >&2
		usage >&2
		exit 2
		;;
	esac
done

# Validate before changing anything.
if [ -L "${pi_dc_bridge_log}" ]; then
	echo "error: log path must not be a symlink: ${pi_dc_bridge_log}" >&2
	exit 1
fi
if [ ! -f "${release_dir}/bin/pi_dc_bridge" ]; then
	echo "error: release not found: ${release_dir}/bin/pi_dc_bridge" >&2
	echo "error: build it first: MIX_ENV=prod mix release pi_dc_bridge --overwrite" >&2
	exit 1
fi
if [ ! -f "${release_dir}/etc/rc.d/pi_dc_bridge" ]; then
	echo "error: release rc.d script not found: ${release_dir}/etc/rc.d/pi_dc_bridge" >&2
	exit 1
fi
if [ ! -f "${pi_dc_bridge_config}" ] && [ ! -f "${config_source}" ]; then
	echo "error: no config to install: target ${pi_dc_bridge_config} is missing" >&2
	echo "error: and no source config at ${config_source}; pass --config <path>" >&2
	exit 1
fi

config_dir="$(dirname -- "${pi_dc_bridge_config}")"
cookie_dir="$(dirname -- "${pi_dc_bridge_cookie_file}")"
log_dir="$(dirname -- "${pi_dc_bridge_log}")"

# Service user (idempotent).
if ! id -u "${pi_dc_bridge_user}" >/dev/null 2>&1; then
	pw useradd -n "${pi_dc_bridge_user}" -c "pi_dc_bridge service" -s /sbin/nologin -m
fi

# Directories.
mkdir -p "${pi_dc_bridge_dir}" "${config_dir}" "${cookie_dir}" "${log_dir}" /usr/local/etc/rc.d
mkdir -p "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data"

# Config: install only when missing; never overwrite an existing config.
if [ ! -f "${pi_dc_bridge_config}" ]; then
	install -m 600 "${config_source}" "${pi_dc_bridge_config}"
	echo "Installed config: ${pi_dc_bridge_config}"
else
	echo "Keeping existing config: ${pi_dc_bridge_config}"
fi

# Cookie: create only when missing; never overwrite an existing cookie.
if [ ! -f "${pi_dc_bridge_cookie_file}" ]; then
	(umask 077 && openssl rand -hex 32 > "${pi_dc_bridge_cookie_file}")
	chmod 600 "${pi_dc_bridge_cookie_file}"
	echo "Created cookie: ${pi_dc_bridge_cookie_file}"
else
	echo "Keeping existing cookie: ${pi_dc_bridge_cookie_file}"
fi

# Log file.
touch "${pi_dc_bridge_log}"
chmod 600 "${pi_dc_bridge_log}"

# Release copy (updates binaries; does not delete accounts/ or data/).
cp -a "${release_dir}/." "${pi_dc_bridge_dir}/"
mkdir -p "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data"
if [ -f "${pi_dc_bridge_dir}/releases/COOKIE" ]; then
	chmod 600 "${pi_dc_bridge_dir}/releases/COOKIE"
fi

# rc.d script.
install -m 755 "${pi_dc_bridge_dir}/etc/rc.d/pi_dc_bridge" /usr/local/etc/rc.d/pi_dc_bridge

# Ownership and permissions. Only the service user's own paths are
# touched; other users' homes/installs are never modified.
chown -R "${pi_dc_bridge_user}" "${pi_dc_bridge_dir}"
chown "${pi_dc_bridge_user}" "${config_dir}" "${cookie_dir}" "${log_dir}"
chown "${pi_dc_bridge_user}" "${pi_dc_bridge_config}" "${pi_dc_bridge_cookie_file}" "${pi_dc_bridge_log}"
chmod 700 "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data" "${log_dir}"
chmod 600 "${pi_dc_bridge_config}" "${pi_dc_bridge_cookie_file}" "${pi_dc_bridge_log}"

# rc.conf variables.
sysrc pi_dc_bridge_enable=YES
sysrc "pi_dc_bridge_user=${pi_dc_bridge_user}"
sysrc "pi_dc_bridge_dir=${pi_dc_bridge_dir}"
sysrc "pi_dc_bridge_config=${pi_dc_bridge_config}"
sysrc "pi_dc_bridge_cookie_file=${pi_dc_bridge_cookie_file}"
sysrc "pi_dc_bridge_log=${pi_dc_bridge_log}"
if [ -n "${pi_dc_bridge_env}" ]; then
	sysrc "pi_dc_bridge_env=${pi_dc_bridge_env}"
fi

# Start unless --no-start; skip if already running.
if [ "${no_start}" -eq 1 ]; then
	echo "Not starting service (--no-start); start it with: service pi_dc_bridge start"
elif service pi_dc_bridge status >/dev/null 2>&1; then
	echo "pi_dc_bridge already running; not starting again (restart with: service pi_dc_bridge restart)"
elif [ -f /var/run/pi_dc_bridge.pid ] && kill -0 "$(cat /var/run/pi_dc_bridge.pid)" 2>/dev/null; then
	echo "pi_dc_bridge already running (pidfile); not starting again"
else
	service pi_dc_bridge start
fi

cat <<EOF

pi_dc_bridge installed:
  user:        ${pi_dc_bridge_user}
  dir:         ${pi_dc_bridge_dir}
  config:      ${pi_dc_bridge_config}
  cookie:      ${pi_dc_bridge_cookie_file}
  log:         ${pi_dc_bridge_log}

Next steps:
  - pi, Node and deltachat-rpc-server are not installed by this script.
    If they live under the service user's home (e.g. ~/.local/bin),
    point PATH at them and restart:
      sysrc pi_dc_bridge_user="${pi_dc_bridge_user}"
      sysrc pi_dc_bridge_env="PATH=/home/<user>/.local/bin:/usr/local/bin:/usr/bin:/bin"
      service pi_dc_bridge restart
  - Follow the log: tail -f ${pi_dc_bridge_log}
EOF
