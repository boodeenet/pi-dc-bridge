#!/bin/sh
# Idempotent Linux (systemd) installer for the pi_dc_bridge release.
#
# Installs (or updates) the release, service user/group, config, cookie
# environment file, log file and systemd unit. Re-running is safe: an
# existing config and cookie env file are never overwritten, and
# accounts/ and data/ under the release dir are preserved.
#
# This script does not install Node, pi or deltachat-rpc-server, and
# does not assume any distribution packages; see docs/linux.md.

set -eu

release_dir="_build/prod/rel/pi_dc_bridge"
config_source="config.json"
no_start=0

pi_dc_bridge_user="${pi_dc_bridge_user:-pi_dc_bridge}"
pi_dc_bridge_group="${pi_dc_bridge_group:-pi_dc_bridge}"
pi_dc_bridge_dir="${pi_dc_bridge_dir:-/usr/local/pi_dc_bridge}"
pi_dc_bridge_config="${pi_dc_bridge_config:-/etc/pi_dc_bridge/config.json}"
pi_dc_bridge_env_file="${pi_dc_bridge_env_file:-/etc/pi_dc_bridge/pi_dc_bridge.env}"
pi_dc_bridge_log="${pi_dc_bridge_log:-/var/log/pi_dc_bridge/bridge.log}"
pi_dc_bridge_unit_dir="${pi_dc_bridge_unit_dir:-/etc/systemd/system}"
pi_dc_bridge_home="${pi_dc_bridge_home:-/var/lib/pi_dc_bridge}"

usage() {
	cat <<EOF
Usage: ${0##*/} [--release DIR] [--config PATH] [--no-start]

Install or update the pi_dc_bridge release on a systemd Linux system.

Options:
  --release DIR   Built release directory
                  (default: _build/prod/rel/pi_dc_bridge)
  --config PATH   Source config.json, installed only if the target
                  config is missing (default: ./config.json)
  --no-start      Install/enable only; do not start the service
  -h, --help      Show this help

Environment (all overridable):
  pi_dc_bridge_user       Service user (default: pi_dc_bridge)
  pi_dc_bridge_group      Service group (default: pi_dc_bridge)
  pi_dc_bridge_dir        Release dir (default: /usr/local/pi_dc_bridge)
  pi_dc_bridge_config     Config path
                          (default: /etc/pi_dc_bridge/config.json)
  pi_dc_bridge_env_file   Cookie env file path
                          (default: /etc/pi_dc_bridge/pi_dc_bridge.env)
  pi_dc_bridge_log        Log path
                          (default: /var/log/pi_dc_bridge/bridge.log)
  pi_dc_bridge_unit_dir   systemd unit dir
                          (default: /etc/systemd/system)
  pi_dc_bridge_home       Service user home
                          (default: /var/lib/pi_dc_bridge)

Examples:
  MIX_ENV=prod mix release pi_dc_bridge
  sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json
  sudo scripts/install-linux.sh --release=_build/prod/rel/pi_dc_bridge --no-start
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
		if [ -z "$release_dir" ]; then
			echo "error: --release requires a value" >&2
			usage >&2
			exit 2
		fi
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
		if [ -z "$config_source" ]; then
			echo "error: --config requires a value" >&2
			usage >&2
			exit 2
		fi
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

# Validate everything before changing anything.
if ! command -v systemctl >/dev/null 2>&1; then
	echo "error: systemctl not found; this installer requires systemd" >&2
	exit 1
fi
if [ ! -f "${release_dir}/bin/pi_dc_bridge" ]; then
	echo "error: release not found: ${release_dir}/bin/pi_dc_bridge" >&2
	echo "error: build it first: MIX_ENV=prod mix release pi_dc_bridge" >&2
	exit 1
fi
if [ ! -f "${release_dir}/etc/systemd/system/pi_dc_bridge.service" ]; then
	echo "error: release systemd unit not found: ${release_dir}/etc/systemd/system/pi_dc_bridge.service" >&2
	echo "error: build it first: MIX_ENV=prod mix release pi_dc_bridge" >&2
	exit 1
fi
if [ ! -f "${pi_dc_bridge_config}" ] && [ ! -f "${config_source}" ]; then
	echo "error: no config to install: target ${pi_dc_bridge_config} is missing" >&2
	echo "error: and no source config at ${config_source}; pass --config <path>" >&2
	exit 1
fi
if [ -f "${pi_dc_bridge_env_file}" ]; then
	if ! grep -q '^RELEASE_COOKIE=.' "${pi_dc_bridge_env_file}"; then
		echo "error: missing or empty RELEASE_COOKIE in ${pi_dc_bridge_env_file}" >&2
		exit 1
	fi
elif ! command -v openssl >/dev/null 2>&1; then
	echo "error: openssl not found; needed to generate RELEASE_COOKIE for ${pi_dc_bridge_env_file}" >&2
	exit 1
fi

config_dir="$(dirname -- "${pi_dc_bridge_config}")"
env_dir="$(dirname -- "${pi_dc_bridge_env_file}")"
log_dir="$(dirname -- "${pi_dc_bridge_log}")"

nologin="$(command -v nologin 2>/dev/null || true)"
if [ -z "$nologin" ]; then
	if [ -x /sbin/nologin ]; then
		nologin=/sbin/nologin
	else
		nologin=/bin/false
	fi
fi

# Service group/user (idempotent; existing accounts are left alone,
# including their homes).
id -g "$pi_dc_bridge_group" >/dev/null 2>&1 || groupadd --system "$pi_dc_bridge_group"
id -u "$pi_dc_bridge_user" >/dev/null 2>&1 || useradd --system --gid "$pi_dc_bridge_group" --create-home --home-dir "$pi_dc_bridge_home" --shell "$nologin" "$pi_dc_bridge_user"

# Stop an active service before changing any files.
was_stopped=0
if systemctl is-active --quiet pi_dc_bridge 2>/dev/null; then
	was_stopped=1
	systemctl stop pi_dc_bridge
fi

# Directories. The unit dir keeps its usual 0755; everything holding
# release state, config or logs is 0700.
install -d -m 0700 -o "$pi_dc_bridge_user" -g "$pi_dc_bridge_group" "$pi_dc_bridge_dir" "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data" "$config_dir" "$env_dir" "$log_dir"
install -d -m 0755 "$pi_dc_bridge_unit_dir"

# Release copy (updates binaries; never deletes the destination, so
# accounts/ and data/ are preserved).
cp -a "${release_dir}/." "${pi_dc_bridge_dir}/"
install -d -m 0700 -o "$pi_dc_bridge_user" -g "$pi_dc_bridge_group" "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data"

# Config: install only when missing; never overwrite an existing one.
if [ ! -f "${pi_dc_bridge_config}" ]; then
	install -m 600 -o "$pi_dc_bridge_user" -g "$pi_dc_bridge_group" "${config_source}" "${pi_dc_bridge_config}"
	echo "Installed config: ${pi_dc_bridge_config}"
else
	echo "Keeping existing config: ${pi_dc_bridge_config}"
fi

# Cookie env file: create only when missing; never overwrite it. It
# stays root-owned (systemd reads it before dropping privileges).
if [ ! -f "${pi_dc_bridge_env_file}" ]; then
	cookie="$(openssl rand -hex 32)"
	[ -n "$cookie" ] || { echo "error: failed to generate RELEASE_COOKIE" >&2; exit 1; }
	(umask 077; printf 'RELEASE_COOKIE=%s\n' "$cookie" > "${pi_dc_bridge_env_file}")
	chmod 600 "${pi_dc_bridge_env_file}"
	echo "Created cookie env file: ${pi_dc_bridge_env_file}"
else
	echo "Keeping existing cookie env file: ${pi_dc_bridge_env_file}"
fi
if ! grep -q '^RELEASE_COOKIE=.' "${pi_dc_bridge_env_file}"; then
	echo "error: missing or empty RELEASE_COOKIE in ${pi_dc_bridge_env_file}" >&2
	exit 1
fi

# Log file.
touch "${pi_dc_bridge_log}"

# Installed unit: template the unit shipped in the release copy with
# the configured values. Line-by-line rewrite via case/printf avoids
# sed replacement escaping problems with paths containing / or &.
template_unit="${pi_dc_bridge_dir}/etc/systemd/system/pi_dc_bridge.service"
unit_tmp="${pi_dc_bridge_unit_dir}/.pi_dc_bridge.service.$$.tmp"
trap 'rm -f "$unit_tmp"' EXIT INT TERM HUP
: > "$unit_tmp"
while IFS= read -r line || [ -n "$line" ]; do
	case "$line" in
	User=*)
		printf 'User=%s\n' "$pi_dc_bridge_user"
		;;
	Group=*)
		printf 'Group=%s\n' "$pi_dc_bridge_group"
		;;
	WorkingDirectory=*)
		printf 'WorkingDirectory=%s\n' "$pi_dc_bridge_dir"
		;;
	Environment=PI_DC_CONFIG=*)
		printf 'Environment=PI_DC_CONFIG=%s\n' "$pi_dc_bridge_config"
		;;
	Environment=LOG_FILE=*)
		printf 'Environment=LOG_FILE=%s\n' "$pi_dc_bridge_log"
		;;
	EnvironmentFile=*)
		printf 'EnvironmentFile=%s\n' "$pi_dc_bridge_env_file"
		;;
	ExecStart=*)
		printf 'ExecStart=%s/bin/pi_dc_bridge start\n' "$pi_dc_bridge_dir"
		;;
	ExecStop=*)
		printf 'ExecStop=-%s/bin/pi_dc_bridge stop\n' "$pi_dc_bridge_dir"
		;;
	*)
		printf '%s\n' "$line"
		;;
	esac
done < "$template_unit" > "$unit_tmp"
install -m 644 "$unit_tmp" "${pi_dc_bridge_unit_dir}/pi_dc_bridge.service"
rm -f "$unit_tmp"

# Ownership and permissions. Only the service's own paths are touched.
# The cookie env file deliberately keeps its root ownership; it is
# only chmod'ed to 600 below.
chown -R "$pi_dc_bridge_user:$pi_dc_bridge_group" "$pi_dc_bridge_dir"
chown "$pi_dc_bridge_user:$pi_dc_bridge_group" "${pi_dc_bridge_config}" "${pi_dc_bridge_log}"
if [ -f "${pi_dc_bridge_dir}/releases/COOKIE" ]; then
	chown "$pi_dc_bridge_user:$pi_dc_bridge_group" "${pi_dc_bridge_dir}/releases/COOKIE"
	chmod 600 "${pi_dc_bridge_dir}/releases/COOKIE"
fi
chmod 700 "$pi_dc_bridge_dir" "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data" "$config_dir" "$env_dir" "$log_dir"
chmod 600 "${pi_dc_bridge_config}" "${pi_dc_bridge_env_file}" "${pi_dc_bridge_log}"

systemctl daemon-reload
systemctl enable pi_dc_bridge

if [ "$no_start" -eq 1 ]; then
	echo "Not starting service (--no-start); start it with: systemctl start pi_dc_bridge"
	if [ "$was_stopped" -eq 1 ]; then
		echo "Note: pi_dc_bridge was active and was left stopped for this update; start it with: systemctl start pi_dc_bridge"
	fi
else
	systemctl start pi_dc_bridge
fi

cat <<EOF

pi_dc_bridge installed:
  user:        ${pi_dc_bridge_user}
  group:       ${pi_dc_bridge_group}
  dir:         ${pi_dc_bridge_dir}
  config:      ${pi_dc_bridge_config}
  env file:    ${pi_dc_bridge_env_file}
  log:         ${pi_dc_bridge_log}
  unit:        ${pi_dc_bridge_unit_dir}/pi_dc_bridge.service

Next steps:
  - Check the service: systemctl status pi_dc_bridge
  - Follow the journal: journalctl -u pi_dc_bridge -f
  - Follow the log: tail -f ${pi_dc_bridge_log}
  - pi, Node and deltachat-rpc-server are not installed by this script.
    If they live under the service user's home (e.g. ~/.local/bin),
    put that directory first on PATH in ${pi_dc_bridge_env_file} and restart:
      systemctl restart pi_dc_bridge
EOF
