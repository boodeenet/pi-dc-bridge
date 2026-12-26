#!/bin/sh
# Build (if needed) a cached Dialyzer PLT and analyze the compiled beams.
# Usage:
#   mix dialyzer [-- --rebuild-plt]
#   scripts/dialyzer.sh [--rebuild-plt]
#
# The PLT is cached under _build/dialyzer/ with the Elixir and OTP/ERTS versions
# in its filename, so a toolchain upgrade selects a fresh PLT automatically.
# Analysis warnings are printed in full and the exit status is propagated.

set -eu

rebuild_plt=0

usage() {
	cat <<EOF
Usage: scripts/dialyzer.sh [--rebuild-plt]
       mix dialyzer [-- --rebuild-plt]

Build a cached Dialyzer PLT under _build/dialyzer/ if needed and analyze
the compiled pi_dc_bridge beams (_build/\${MIX_ENV:-dev}/lib/pi_dc_bridge/ebin).

Options:
  --rebuild-plt   Force rebuilding the PLT instead of reusing the cached one
  -h, --help      Show this help
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	-h|--help)
		usage
		exit 0
		;;
	--rebuild-plt)
		rebuild_plt=1
		shift
		;;
	--)
		shift
		;;
	*)
		echo "error: unknown argument: $1" >&2
		usage >&2
		exit 64
		;;
	esac
done

for tool in elixir erl dialyzer; do
	if ! command -v "${tool}" >/dev/null 2>&1; then
		echo "error: ${tool} not found on PATH; install Erlang/OTP and Elixir first" >&2
		exit 1
	fi
done

elixir_app_dir="$(elixir -e 'IO.puts(:code.lib_dir(:elixir))')"
elixir_libs_dir="$(dirname -- "${elixir_app_dir}")"
elixir_version="$(elixir -e 'IO.puts(System.version())')"
otp_version="$(erl -noshell -eval 'io:format("~s~n", [erlang:system_info(otp_release)]), halt().')"
erts_version="$(erl -noshell -eval 'io:format("~s~n", [erlang:system_info(version)]), halt().')"

# Make the Elixir OTP applications (elixir, logger, compiler, ...) visible
# to Dialyzer's --apps lookup, which only searches the OTP lib dir by default.
export ERL_LIBS="${elixir_libs_dir}${ERL_LIBS:+:${ERL_LIBS}}"

plt_dir="_build/dialyzer"
plt_file="${plt_dir}/pi_dc_bridge_elixir-${elixir_version}_otp-${otp_version}_erts-${erts_version}.plt"

mkdir -p "${plt_dir}"

tmp_plt=""

cleanup_tmp_plt() {
	if [ -n "${tmp_plt:-}" ] && [ -f "${tmp_plt}" ]; then
		rm -f -- "${tmp_plt}"
	fi
}
trap cleanup_tmp_plt 0
trap 'cleanup_tmp_plt; exit 130' INT
trap 'cleanup_tmp_plt; exit 143' TERM
trap 'cleanup_tmp_plt; exit 129' HUP

# Prune PLTs built for older toolchains (and stale temp PLTs from
# interrupted builds) so _build/dialyzer does not grow unboundedly;
# the current PLT (and any non-regular files) are left alone. A temp
# PLT is removed only when its owning PID (the numeric suffix after
# `.tmp.`) is not alive; a concurrent build may be writing it. This
# is called only after a successful analysis (see below), never
# before a build that may fail.
prune_old_plts() {
	for old_plt in "${plt_dir}"/pi_dc_bridge_elixir-*.plt; do
		[ -f "${old_plt}" ] || continue
		if [ "${old_plt}" != "${plt_file}" ]; then
			rm -f -- "${old_plt}"
		fi
	done
	for stale_tmp in "${plt_dir}"/pi_dc_bridge_elixir-*.plt.tmp.*; do
		[ -f "${stale_tmp}" ] || continue
		tmp_pid="${stale_tmp##*.tmp.}"
		case "${tmp_pid}" in
			''|*[!0-9]*)
				continue
				;;
		esac
		if kill -0 "${tmp_pid}" 2>/dev/null; then
			continue
		fi
		# kill -0 can fail with EPERM for another user's live process;
		# ps still sees it, so treat a successful ps as live too.
		if ps -p "${tmp_pid}" >/dev/null 2>&1; then
			continue
		fi
		rm -f -- "${stale_tmp}"
	done
}

if [ "${rebuild_plt}" -eq 1 ] || [ ! -s "${plt_file}" ]; then
	tmp_plt="${plt_file}.tmp.$$"
	rm -f "${tmp_plt}"
	echo "Building Dialyzer PLT: ${plt_file}"
	set +e
	dialyzer --build_plt --output_plt "${tmp_plt}" \
		--apps erts kernel stdlib crypto elixir logger compiler syntax_tools
	build_status=$?
	set -e
	# Tolerate only success (0) or warnings (2) when a usable PLT was built;
	# status 1 (errors) or any other status fails even if a partial PLT exists.
	if [ -s "${tmp_plt}" ] && { [ "${build_status}" -eq 0 ] || [ "${build_status}" -eq 2 ]; }; then
		mv "${tmp_plt}" "${plt_file}"
		tmp_plt=""
	elif [ "${build_status}" -ne 0 ]; then
		echo "error: failed to build Dialyzer PLT ${plt_file} (dialyzer exited ${build_status})" >&2
		rm -f "${tmp_plt}"
		exit "${build_status}"
	else
		echo "error: failed to build Dialyzer PLT ${plt_file}: no PLT produced" >&2
		rm -f "${tmp_plt}"
		exit 1
	fi
fi

ebin="_build/${MIX_ENV:-dev}/lib/pi_dc_bridge/ebin"
if [ ! -d "${ebin}" ]; then
	echo "error: beam directory not found: ${ebin} (compile first, e.g. mix compile or mix dialyzer)" >&2
	exit 1
fi

# Require at least one beam file.
set -- "${ebin}"/*.beam
if [ ! -e "$1" ]; then
	echo "error: no beam files in ${ebin} (compile first, e.g. mix compile or mix dialyzer)" >&2
	exit 1
fi

set +e
dialyzer --plt "${plt_file}" "${ebin}"
status=$?
set -e

# Prune only after analysis completed successfully (0, or 2 = warnings
# only); a failed analysis (or a failed PLT build above) leaves old
# PLTs untouched.
if [ "${status}" -eq 0 ] || [ "${status}" -eq 2 ]; then
	prune_old_plts
fi

exit "${status}"
