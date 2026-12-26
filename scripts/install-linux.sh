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
unit_tmp=""
was_stopped=0

pi_dc_bridge_user="${pi_dc_bridge_user:-pi_dc_bridge}"
pi_dc_bridge_group="${pi_dc_bridge_group:-${pi_dc_bridge_user}}"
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
Must run as root (sudo strips environment variables, so pass overrides
with sudo env, e.g. sudo env pi_dc_bridge_user=svc scripts/install-linux.sh).
--no-start stops an active service before updating files and leaves it
stopped; start it afterwards with: systemctl start pi_dc_bridge

Options:
  --release DIR   Built release directory
                  (default: _build/prod/rel/pi_dc_bridge)
  --config PATH   Source config.json, installed only if the target
                  config is missing (default: config.json)
  --no-start      Install/enable only; stops an active service before
                  updating files and leaves it stopped
  -h, --help      Show this help

Both --flag VALUE and --flag=VALUE forms work; flag values must not
start with '-'.

Environment (all overridable):
  pi_dc_bridge_user       Service user (default: pi_dc_bridge)
  pi_dc_bridge_group      Service group (default: \$pi_dc_bridge_user)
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
  MIX_ENV=prod mix release pi_dc_bridge --overwrite
  sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json
  sudo env pi_dc_bridge_user=svc scripts/install-linux.sh
  sudo scripts/install-linux.sh --release=_build/prod/rel/pi_dc_bridge --no-start
EOF
}

# Failure handling: clean up the unit temp file on EXIT, preserve the
# original exit status, and if installation fails after stopping an
# active service (and --no-start was not given) try to start it again.
on_exit() {
	_status=$?
	if [ -n "$unit_tmp" ]; then
		rm -f "$unit_tmp"
	fi
	if [ "$_status" -ne 0 ] && [ "$was_stopped" -eq 1 ] && [ "$no_start" -eq 0 ]; then
		echo "error: installation failed; attempting to restart pi_dc_bridge" >&2
		if ! systemctl start pi_dc_bridge; then
			echo "error: failed to restart pi_dc_bridge; recover with: systemctl start pi_dc_bridge" >&2
		fi
	fi
	exit "$_status"
}
trap 'on_exit' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

group_exists() {
	if command -v getent >/dev/null 2>&1; then
		if getent group "$pi_dc_bridge_group" >/dev/null 2>&1; then
			return 0
		else
			return 1
		fi
	fi
	if [ -f /etc/group ] && grep -q "^${pi_dc_bridge_group}:" /etc/group 2>/dev/null; then
		return 0
	fi
	return 1
}

user_exists() {
	if command -v getent >/dev/null 2>&1; then
		if getent passwd "$pi_dc_bridge_user" >/dev/null 2>&1; then
			return 0
		else
			return 1
		fi
	fi
	if [ -f /etc/passwd ] && grep -q "^${pi_dc_bridge_user}:" /etc/passwd 2>/dev/null; then
		return 0
	fi
	return 1
}

has_whitespace() {
	printf '%s' "$1" | grep -q '[[:space:]]'
}

has_unsafe_chars() {
	case "$1" in
	*\\*) return 0 ;;
	esac
	printf '%s' "$1" | grep -q '[[:space:]%"]'
}

validate_account_name() {
	case "$2" in
	"")
		echo "error: $1 must not be empty" >&2
		exit 1
		;;
	-*)
		echo "error: $1 must not start with '-': $2" >&2
		exit 1
		;;
	*[!A-Za-z0-9_.-]*)
		echo "error: $1 contains invalid characters: $2" >&2
		exit 1
		;;
	esac
	if has_unsafe_chars "$2"; then
		echo "error: $1 contains whitespace or unsafe characters: $2" >&2
		exit 1
	fi
}

validate_absolute_path() {
	case "$2" in
	"")
		echo "error: $1 must not be empty" >&2
		exit 1
		;;
	/*) ;;
	*)
		echo "error: $1 must be an absolute path: $2" >&2
		exit 1
		;;
	esac
	if has_unsafe_chars "$2"; then
		echo "error: $1 contains whitespace/control/%/\"/\\ characters: $2" >&2
		exit 1
	fi
}

strip_trailing_slashes() {
	_stripped="$1"
	while [ "$_stripped" != "/" ] && [ "${_stripped%/}" != "$_stripped" ]; do
		_stripped="${_stripped%/}"
	done
	printf '%s' "$_stripped"
}

validate_not_reserved() {
	_reserved_path="$(strip_trailing_slashes "$2")"
	case "$_reserved_path" in
	/|/etc|/var|/var/log|/var/lib|/usr|/usr/local|/opt|/srv|/home|/tmp|/run|/root|/bin|/sbin|/lib|/lib64|/boot|/mnt|/media|/dev|/proc|/sys)
		echo "error: $1 must not be a reserved system directory: $2" >&2
		exit 1
		;;
	esac
	if has_unsafe_chars "$2"; then
		echo "error: $1 contains whitespace/control/%/\"/\\ characters: $2" >&2
		exit 1
	fi
}

canonical_path() {
	_cp_path="$1"
	while [ "$_cp_path" != "/" ] && [ "${_cp_path%/}" != "$_cp_path" ]; do
		_cp_path="${_cp_path%/}"
	done
	if [ -d "$_cp_path" ]; then
		(cd "$_cp_path" && pwd -P)
	else
		_cp_parent="$(dirname -- "$_cp_path")"
		_cp_base="$(basename -- "$_cp_path")"
		if [ -d "$_cp_parent" ]; then
			_cp_parent_canonical="$(cd "$_cp_parent" && pwd -P)"
			if [ "$_cp_parent_canonical" = "/" ]; then
				printf '/%s\n' "$_cp_base"
			else
				printf '%s/%s\n' "$_cp_parent_canonical" "$_cp_base"
			fi
		else
			printf '%s\n' "$_cp_path"
		fi
	fi
}

ensure_dir() {
	if [ -e "$1" ] && [ ! -d "$1" ]; then
		echo "error: expected a directory but found a non-directory: $1" >&2
		exit 1
	fi
	if [ ! -d "$1" ]; then
		install -d -m "$2" -o "$3" -g "$4" "$1"
	fi
}

validate_cookie_file() {
	_cookie_file="$1"
	_last_line="$(grep '^RELEASE_COOKIE=' "$_cookie_file" 2>/dev/null | tail -n 1 || true)"
	case "$_last_line" in
	RELEASE_COOKIE=*) _cookie_value="${_last_line#RELEASE_COOKIE=}" ;;
	*) _cookie_value="" ;;
	esac
	if [ -z "$_cookie_value" ]; then
		echo "error: missing or empty RELEASE_COOKIE in ${_cookie_file} (last RELEASE_COOKIE assignment)" >&2
		echo "error: add RELEASE_COOKIE=<value> as the last assignment in ${_cookie_file} or remove the file and re-run to generate a new cookie" >&2
		exit 1
	fi
	if has_whitespace "$_cookie_value"; then
		echo "error: RELEASE_COOKIE in ${_cookie_file} (last RELEASE_COOKIE assignment) must not contain whitespace" >&2
		echo "error: add RELEASE_COOKIE=<value> as the last assignment in ${_cookie_file} or remove the file and re-run to generate a new cookie" >&2
		exit 1
	fi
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
		case "$2" in
		-*)
			echo "error: --release requires a value not starting with '-': $2" >&2
			usage >&2
			exit 2
			;;
		esac
		release_dir="$2"
		shift 2
		;;
	--release=*)
		release_dir="${1#--release=}"
		case "$release_dir" in
		""|-*)
			echo "error: --release requires a value not starting with '-'" >&2
			usage >&2
			exit 2
			;;
		esac
		shift
		;;
	--config)
		if [ $# -lt 2 ]; then
			echo "error: --config requires a value" >&2
			usage >&2
			exit 2
		fi
		case "$2" in
		-*)
			echo "error: --config requires a value not starting with '-': $2" >&2
			usage >&2
			exit 2
			;;
		esac
		config_source="$2"
		shift 2
		;;
	--config=*)
		config_source="${1#--config=}"
		case "$config_source" in
		""|-*)
			echo "error: --config requires a value not starting with '-'" >&2
			usage >&2
			exit 2
			;;
		esac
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

# Preflight: must run as root, systemd must be running, paths/names safe.
[ "$(id -u)" -eq 0 ] || { echo "error: this installer must run as root (try sudo)" >&2; exit 1; }
[ -d "${pi_dc_bridge_systemd_dir:-/run/systemd/system}" ] || { echo "error: systemd does not appear to be running (/run/systemd/system missing)" >&2; exit 1; }
if ! command -v systemctl >/dev/null 2>&1; then
	echo "error: systemctl not found; this installer requires systemd" >&2
	exit 1
fi

validate_account_name "pi_dc_bridge_user" "$pi_dc_bridge_user"
validate_account_name "pi_dc_bridge_group" "$pi_dc_bridge_group"
validate_absolute_path "pi_dc_bridge_dir" "$pi_dc_bridge_dir"
validate_absolute_path "pi_dc_bridge_config" "$pi_dc_bridge_config"
validate_absolute_path "pi_dc_bridge_env_file" "$pi_dc_bridge_env_file"
validate_absolute_path "pi_dc_bridge_log" "$pi_dc_bridge_log"
validate_absolute_path "pi_dc_bridge_unit_dir" "$pi_dc_bridge_unit_dir"
validate_absolute_path "pi_dc_bridge_home" "$pi_dc_bridge_home"

config_dir="$(dirname -- "${pi_dc_bridge_config}")"
env_dir="$(dirname -- "${pi_dc_bridge_env_file}")"
log_dir="$(dirname -- "${pi_dc_bridge_log}")"

validate_not_reserved "pi_dc_bridge_dir" "$pi_dc_bridge_dir"
validate_not_reserved "config dir" "$config_dir"
validate_not_reserved "env dir" "$env_dir"
validate_not_reserved "log dir" "$log_dir"
validate_not_reserved "pi_dc_bridge_unit_dir" "$pi_dc_bridge_unit_dir"
validate_not_reserved "pi_dc_bridge_home" "$pi_dc_bridge_home"

if has_unsafe_chars "$release_dir"; then
	echo "error: --release contains whitespace/control/%/\"/\\ characters: $release_dir" >&2
	exit 1
fi
if has_unsafe_chars "$config_source"; then
	echo "error: --config contains whitespace/control/%/\"/\\ characters: $config_source" >&2
	exit 1
fi

if [ ! -f "${release_dir}/bin/pi_dc_bridge" ]; then
	echo "error: release not found: ${release_dir}/bin/pi_dc_bridge" >&2
	echo "error: build it first: MIX_ENV=prod mix release pi_dc_bridge --overwrite" >&2
	exit 1
fi
if [ ! -f "${release_dir}/etc/systemd/system/pi_dc_bridge.service" ]; then
	echo "error: release systemd unit not found: ${release_dir}/etc/systemd/system/pi_dc_bridge.service" >&2
	echo "error: build it first: MIX_ENV=prod mix release pi_dc_bridge --overwrite" >&2
	exit 1
fi

# Refuse to copy the release onto/inside itself.
release_canonical="$(canonical_path "$release_dir")"
install_canonical="$(canonical_path "$pi_dc_bridge_dir")"
case "$release_canonical" in
"$install_canonical"|"$install_canonical"/*)
	echo "error: release directory must not equal or be inside the install directory: ${release_dir} -> ${pi_dc_bridge_dir}" >&2
	exit 1
	;;
esac

# Refuse an existing non-empty install dir that is not a release dir.
if [ -e "$pi_dc_bridge_dir" ] && [ ! -d "$pi_dc_bridge_dir" ]; then
	echo "error: install directory exists and is not a directory: $pi_dc_bridge_dir" >&2
	exit 1
fi
if [ -d "$pi_dc_bridge_dir" ]; then
	if [ -n "$(ls -A "$pi_dc_bridge_dir" 2>/dev/null)" ] && [ ! -f "${pi_dc_bridge_dir}/bin/pi_dc_bridge" ]; then
		echo "error: refusing to use non-empty install directory that is not a pi_dc_bridge release (no bin/pi_dc_bridge): $pi_dc_bridge_dir" >&2
		exit 1
	fi
fi

if [ ! -f "${pi_dc_bridge_config}" ] && [ ! -f "${config_source}" ]; then
	echo "error: no config to install: target ${pi_dc_bridge_config} is missing" >&2
	echo "error: and no source config at ${config_source}; pass --config <path>" >&2
	exit 1
fi
if [ -f "${pi_dc_bridge_env_file}" ]; then
	validate_cookie_file "${pi_dc_bridge_env_file}"
elif ! command -v openssl >/dev/null 2>&1; then
	echo "error: openssl not found; needed to generate RELEASE_COOKIE for ${pi_dc_bridge_env_file}" >&2
	exit 1
fi

# Account tools are only required when the account is actually missing.
if ! group_exists && ! command -v groupadd >/dev/null 2>&1; then
	echo "error: groupadd not found; needed to create missing group $pi_dc_bridge_group" >&2
	exit 1
fi
if ! user_exists && ! command -v useradd >/dev/null 2>&1; then
	echo "error: useradd not found; needed to create missing user $pi_dc_bridge_user" >&2
	exit 1
fi

# Service group/user (idempotent; existing accounts and homes are left
# alone and are not repaired).
if ! group_exists; then
	groupadd --system "$pi_dc_bridge_group"
fi
if ! user_exists; then
	nologin="$(command -v nologin 2>/dev/null || true)"
	if [ -z "$nologin" ]; then
		if [ -x /sbin/nologin ]; then
			nologin=/sbin/nologin
		else
			nologin=/bin/false
		fi
	fi
	useradd --system --gid "$pi_dc_bridge_group" --create-home --home-dir "$pi_dc_bridge_home" --shell "$nologin" "$pi_dc_bridge_user"
	if [ -d "$pi_dc_bridge_home" ]; then
		chmod 700 "$pi_dc_bridge_home"
	fi
fi

# Stop an active service before changing any files. With --no-start the
# service is stopped for the update and left stopped.
was_stopped=0
if systemctl is-active --quiet pi_dc_bridge 2>/dev/null; then
	if [ "$no_start" -eq 1 ]; then
		echo "Note: --no-start: stopping active pi_dc_bridge service before updating files; it will be left stopped"
	fi
	systemctl stop pi_dc_bridge
	was_stopped=1
fi

# Directories: create only missing dirs (ensure_dir leaves existing
# dirs alone). Config/env dir is root-owned 0750 root:$group when
# created; release, log, accounts and data dirs are 0700 service-owned
# when created. The unit dir is created 0755 only if missing.
ensure_dir "$pi_dc_bridge_dir" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"
ensure_dir "${pi_dc_bridge_dir}/accounts" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"
ensure_dir "${pi_dc_bridge_dir}/data" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"
ensure_dir "$config_dir" 0750 root "$pi_dc_bridge_group"
if [ "$env_dir" != "$config_dir" ]; then
	ensure_dir "$env_dir" 0750 root "$pi_dc_bridge_group"
fi
ensure_dir "$log_dir" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"
ensure_dir "$pi_dc_bridge_unit_dir" 0755 root root

# Release copy (updates binaries; never deletes the destination, so
# accounts/ and data/ are preserved).
cp -Rp "${release_dir}/." "${pi_dc_bridge_dir}/"
ensure_dir "${pi_dc_bridge_dir}/accounts" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"
ensure_dir "${pi_dc_bridge_dir}/data" 0700 "$pi_dc_bridge_user" "$pi_dc_bridge_group"

# Config: install only when missing; never overwrite an existing one.
# The file is service-owned 0600 even though its (root-owned) parent
# directory is only traversable by root and the service group.
if [ ! -f "${pi_dc_bridge_config}" ]; then
	install -m 600 -o "$pi_dc_bridge_user" -g "$pi_dc_bridge_group" "${config_source}" "${pi_dc_bridge_config}"
	echo "Installed config: ${pi_dc_bridge_config}"
else
	echo "Keeping existing config: ${pi_dc_bridge_config}"
fi

# Cookie env file: create only when missing; never overwrite it. It
# stays root:root-owned (systemd reads it as root before dropping
# privileges) in the root-owned config/env dir; never chown it away.
if [ ! -f "${pi_dc_bridge_env_file}" ]; then
	cookie="$(openssl rand -hex 32)"
	[ -n "$cookie" ] || { echo "error: failed to generate RELEASE_COOKIE" >&2; exit 1; }
	if has_whitespace "$cookie"; then
		echo "error: generated RELEASE_COOKIE contains whitespace" >&2
		exit 1
	fi
	(umask 077; printf 'RELEASE_COOKIE=%s\n' "$cookie" > "${pi_dc_bridge_env_file}")
	chmod 600 "${pi_dc_bridge_env_file}"
	echo "Created cookie env file: ${pi_dc_bridge_env_file}"
else
	echo "Keeping existing cookie env file: ${pi_dc_bridge_env_file}"
fi
validate_cookie_file "${pi_dc_bridge_env_file}"

# Log file: dedicated service-owned log dir (0700, created above);
# create the file 0600 before handing it to the service user below.
if [ ! -e "${pi_dc_bridge_log}" ]; then
	install -m 600 /dev/null "${pi_dc_bridge_log}"
fi

# Installed unit: template the unit shipped in the release copy with
# the configured values. Values were validated above to reject
# whitespace/control/%/"/\ so no escaping is needed here. Line-by-line
# rewrite via case/printf avoids sed replacement escaping problems.
template_unit="${pi_dc_bridge_dir}/etc/systemd/system/pi_dc_bridge.service"
unit_tmp="${pi_dc_bridge_unit_dir}/.pi_dc_bridge.service.$$.tmp"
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
unit_tmp=""

# Ownership and permissions. The install dir was validated as a release
# dir above and again after the copy before any chown -R. Only the
# service's own files (config, log, release COOKIE) are chown/chmod'ed;
# pre-existing directories (config/env/unit/home) are left alone, and
# the cookie env file remains root-owned (only chmod 600 below).
if [ ! -f "${pi_dc_bridge_dir}/bin/pi_dc_bridge" ]; then
	echo "error: install directory is not a pi_dc_bridge release (no bin/pi_dc_bridge): $pi_dc_bridge_dir" >&2
	exit 1
fi
chown -R "$pi_dc_bridge_user:$pi_dc_bridge_group" "$pi_dc_bridge_dir"
chown "$pi_dc_bridge_user:$pi_dc_bridge_group" "${pi_dc_bridge_config}" "${pi_dc_bridge_log}"
if [ -f "${pi_dc_bridge_dir}/releases/COOKIE" ]; then
	chown "$pi_dc_bridge_user:$pi_dc_bridge_group" "${pi_dc_bridge_dir}/releases/COOKIE"
	chmod 600 "${pi_dc_bridge_dir}/releases/COOKIE"
fi
chmod 700 "$pi_dc_bridge_dir" "${pi_dc_bridge_dir}/accounts" "${pi_dc_bridge_dir}/data"
chmod 600 "${pi_dc_bridge_config}" "${pi_dc_bridge_env_file}" "${pi_dc_bridge_log}"

systemctl daemon-reload
systemctl enable pi_dc_bridge

if [ "$no_start" -eq 1 ]; then
	echo "Not starting service (--no-start); start it with: systemctl start pi_dc_bridge"
	if [ "$was_stopped" -eq 1 ]; then
		echo "Note: pi_dc_bridge was active and was left stopped for this update (--no-start); start it with: systemctl start pi_dc_bridge"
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
  - Follow the log: sudo tail -f ${pi_dc_bridge_log}
  - pi, Node and deltachat-rpc-server are not installed by this script.
    If they live under the service user's home (e.g. ~/.local/bin),
    put that directory first on PATH in ${pi_dc_bridge_env_file} and restart:
      systemctl restart pi_dc_bridge
EOF
