# shellcheck shell=bash
# The opt-in real-systemd fixtures (tests/real-*.sh) drive an operator's
# disposable container only through ci/container-engine.py: no terminal, no
# stdin attachment, and the container must already carry --cpus/--memory caps.
# A fixture may be privileged (loop devices for RAUC), so that one opt-in is
# passed; host devices, host namespaces and the host network stay refused, which
# also keeps a container with a passed-through device out of these fixtures.
# Files and scripts go in with `cp`, never on stdin.
#
# The caller sets `container`. Output that reaches a terminal is hidden by the
# engine, so run the fixtures with their output redirected or piped.

_dc_engine="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/ci/container-engine.py"
_dc_seq=0

dc_engine() { python3 "${_dc_engine}" docker --allow-privileged "$@"; }

dc_exec() { dc_engine exec "${container:?}" "$@"; }

# dc_put SOURCE DEST [MODE]: install SOURCE (a host file, or - for stdin) at DEST
# inside the container with MODE (default 0644), creating parent directories.
dc_put() {
  local source="$1" dest="$2" mode="${3:-0644}" staged tmp rc=0
  staged="/var/tmp/.ceralive-fixture.$$.$((_dc_seq += 1))"
  if [[ "${source}" == - ]]; then
    tmp="$(mktemp)"
    cat >"${tmp}"
    source="${tmp}"
  fi
  dc_engine cp "${source}" "${container:?}:${staged}" >/dev/null || rc=$?
  [[ -z "${tmp:-}" ]] || rm -f -- "${tmp}"
  (( rc == 0 )) || return "${rc}"
  dc_exec install -D -m "${mode}" "${staged}" "${dest}" || rc=$?
  dc_exec rm -f -- "${staged}" || true
  return "${rc}"
}

# dc_script [ARG...]: run the bash script read from stdin inside the container
# with ARG... as its positional parameters; returns the script's status.
dc_script() {
  local script="/var/tmp/.ceralive-fixture-script.$$.$((_dc_seq += 1))" rc=0
  dc_put - "${script}" 0700 || return
  dc_exec bash "${script}" "$@" || rc=$?
  dc_exec rm -f -- "${script}" || true
  return "${rc}"
}

# dc_running: true while the container's PID 1 still accepts an exec. A stopped
# container refuses every exec; two refusals a second apart count as stopped.
dc_running() {
  dc_exec true >/dev/null 2>&1 && return 0
  sleep 1
  dc_exec true >/dev/null 2>&1
}
