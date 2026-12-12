#!/bin/bash
# Copy/verify only. The caller owns mounts, locks, receipts and slot eligibility.

dpkg_verify_filtered() {
  local root="$1" out line path keep prune
  out="$("${DPKG_BIN}" --root="${root}" --verify 2>&1)" || {
    local rc=$?
    printf 'dpkg --verify exited %s: %.200s\n' "${rc}" "${out%%$'\n'*}" >&2
    return "${rc}"
  }
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    path="${line##* }"
    keep=1
    if [[ -r "${PRUNE_PATHS_FILE}" ]]; then
      while IFS= read -r prune; do
        [[ -n "${prune}" ]] || continue
        case "${prune}" in \#*) continue ;; esac
        # shellcheck disable=SC2254 # the manifest entries are deliberately globs
        case "${path}" in ${prune}) keep=0; break ;; esac
      done <"${PRUNE_PATHS_FILE}"
    fi
    [[ "${keep}" -eq 1 ]] && printf '%s\n' "${line}"
  done <<<"${out}"
  return 0
}

slot_mirror_copy_verify() {
  local rc source_verify target_verify
  set -m
  "${RSYNC_BIN}" "$@" "${SOURCE_MNT}/" "${TARGET_MNT}/" &
  WORKER_PID=$!
  set +m
  wait "${WORKER_PID}"
  rc=$?
  WORKER_PID=""
  [[ "${rc}" -eq 0 ]] || die "rsync mirror failed (rc=${rc})"
  "${SYNC_BIN}" || die "mirror sync failed"
  source_verify="$(dpkg_verify_filtered "${SOURCE_MNT}" | LC_ALL=C sort)" ||
    die "dpkg --verify could not verify source"
  target_verify="$(dpkg_verify_filtered "${TARGET_MNT}" | LC_ALL=C sort)" ||
    die "dpkg --verify could not verify target"
  if [[ "${source_verify}" != "${target_verify}" ]]; then
    # Cap journal output at 24 diff lines, including file and hunk headers.
    diff -U0 --label source --label target \
      <(if [[ -n "${source_verify}" ]]; then printf '%s\n' "${source_verify}"; fi) \
      <(if [[ -n "${target_verify}" ]]; then printf '%s\n' "${target_verify}"; fi) |
      head -n 24 >&2
    die "dpkg --verify mismatch between source and target"
  fi
}
