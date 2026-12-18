#!/usr/bin/env bats

load 'lib/migrate-data.sh'

setup() {
  export PIPELINE_DIR
  PIPELINE_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  box="$BATS_TEST_TMPDIR/box"
  shared="$BATS_TEST_TMPDIR/data"
  mkdir -p "$box/etc/ceralive" "$box/nm" "$box/opt/ceralive" "$shared"
}

# The kernel refuses writes beyond the limit, including in child copy processes.
# Only the fixture is affected. A retry runs with the ordinary limit.
write_limited() (
  trap '' XFSZ
  ulimit -f 8
  bash "$1"
)

limited_migrate() { migrate "$box" "$shared" write_limited; }

@test "a failed legacy config copy leaves the source and no published partial config" {
  local src="$box/etc/ceralive/config.json" dest="$shared/ceralive/config.json"
  printf '{"padding":"%32768s"}\n' '' >"$src"
  cp "$src" "$box/expected"
  run limited_migrate
  [ "$status" -ne 0 ]
  [ -f "$src" ]
  [ ! -e "$dest" ]
  migrate "$box" "$shared"
  cmp "$box/expected" "$dest"
  [ ! -e "$src" ]
}

@test "an interrupted working-dir seed retries from the next slot" {
  printf '{"padding":"%32768s"}\n' '' >"$box/opt/ceralive/setup.json"
  run limited_migrate
  [ "$status" -ne 0 ]
  [ ! -e "$shared/ceralive/setup.json" ]
  printf '{}\n' >"$box/opt/ceralive/setup.json"
  migrate "$box" "$shared"
  cmp "$box/opt/ceralive/setup.json" "$shared/ceralive/setup.json"
}

@test "a failed hostname seed cannot discard the slot copy on retry" {
  local src="$box/etc/ceralive/hostname_consumers_pending"
  printf '%32768s\n' pending >"$src"
  cp "$src" "$box/expected"
  run limited_migrate
  [ "$status" -ne 0 ]
  [ ! -e "$shared/ceralive/hostname_consumers_pending" ]
  migrate "$box" "$shared"
  [ -L "$src" ]
  cmp "$box/expected" "$src"
}

@test "both slot directions preserve saved profiles and import missing keyfiles privately" {
  local standby="$BATS_TEST_TMPDIR/standby" profile=wifi.nmconnection
  mkdir -p "$standby/nm"
  printf 'old slot\n' >"$box/nm/$profile"
  printf 'new slot\n' >"$standby/nm/$profile"
  printf 'additional\n' >"$standby/nm/extra.nmconnection"
  chmod 600 "$box/nm/$profile" "$standby/nm/"*.nmconnection
  migrate "$box" "$shared"
  local saved="$shared/nm/system-connections"
  cmp "$box/nm/$profile" "$saved/$profile"
  printf 'saved choice\n' >"$saved/$profile"
  migrate "$standby" "$shared"
  [ "$(cat "$saved/$profile")" = 'saved choice' ]
  cmp "$standby/nm/extra.nmconnection" "$saved/extra.nmconnection"
  migrate "$box" "$shared"
  [ "$(cat "$saved/$profile")" = 'saved choice' ]
  [ "$(stat -c %a "$saved")" = 700 ]
  [ "$(stat -c %a "$saved/extra.nmconnection")" = 600 ]
}

@test "a failed profile seed keeps other state available and retries the missing file" {
  local profile=wifi.nmconnection
  printf '[connection]\nid=fixture\n#%32768s\n' '' >"$box/nm/$profile"
  chmod 600 "$box/nm/$profile"
  limited_migrate
  [ -f "$shared/ceralive/update.conf" ]
  [ ! -e "$shared/nm/system-connections/$profile" ]
  grep -qi 'warn.*profile' "$box/migrate.log"
  migrate "$box" "$shared"
  cmp "$box/nm/$profile" "$shared/nm/system-connections/$profile"
}

@test "an unusable persistent hostname entry preserves the recoverable slot file" {
  local src="$box/etc/ceralive/host_index"
  mkdir -p "$shared/ceralive"
  ln -s absent "$shared/ceralive/host_index"
  printf '3\n' >"$src"
  migrate "$box" "$shared"
  [ ! -L "$src" ]
  [ "$(cat "$src")" = 3 ]
  [ "$(readlink "$shared/ceralive/host_index")" = absent ]
}

@test "unavailable ACLs or xattrs do not block new files or overwrite saved profiles" {
  mkdir -p "$shared/nm/system-connections"
  rsync() {
    if [[ "$1" == *A* || "$1" == *X* ]]; then
      # rsync can report a metadata error before or after publishing the file.
      if [[ "$*" == *host_index* ]]; then command rsync "$@" || return $?; fi
      return 23
    fi
    command rsync "$@"
  }
  export -f rsync
  printf 'legacy\n' >"$box/etc/ceralive/config.json"
  printf '3\n' >"$box/etc/ceralive/host_index"
  printf 'setup\n' >"$box/opt/ceralive/setup.json"
  ln -s /missing-frontend "$box/opt/ceralive/public"
  printf 'old\n' >"$box/nm/saved.nmconnection"
  printf 'operator\n' >"$shared/nm/system-connections/saved.nmconnection"
  printf 'new\n' >"$box/nm/new.nmconnection"
  chmod 0600 "$box/etc/ceralive/config.json" "$box/nm/"*.nmconnection
  migrate "$box" "$shared"
  [ "$(cat "$shared/ceralive/config.json")" = legacy ]
  [ "$(stat -c %a "$shared/ceralive/config.json")" = 600 ]
  [ ! -e "$box/etc/ceralive/config.json" ]
  [ -L "$box/etc/ceralive/host_index" ]
  [ "$(cat "$box/etc/ceralive/host_index")" = 3 ]
  cmp "$box/opt/ceralive/setup.json" "$shared/ceralive/setup.json"
  [ "$(readlink "$shared/ceralive/public")" = /missing-frontend ]
  [ "$(cat "$shared/nm/system-connections/saved.nmconnection")" = operator ]
  cmp "$box/nm/new.nmconnection" "$shared/nm/system-connections/new.nmconnection"
  [ "$(stat -c %a "$shared/nm/system-connections/new.nmconnection")" = 600 ]
  [ "$(stat -c %a "$shared/nm/system-connections")" = 700 ]
}

@test "a partial-transfer error after publication cannot discard the only intact source" {
  rsync() {
    if [[ "$*" == *config.json* && "$1" == *X* ]]; then
      printf 'other\n' >"${!#}/config.json"
      return 23
    fi
    command rsync "$@"
  }
  export -f rsync
  printf 'saved\n' >"$box/etc/ceralive/config.json"
  run migrate "$box" "$shared"
  [ "$status" -ne 0 ]
  [ "$(cat "$box/etc/ceralive/config.json")" = saved ]
  [ "$(cat "$shared/ceralive/config.json")" = other ]
}

# Ownership needs a second user id, which the fixtures above do not have. This
# runs a function as root inside its own directory, in a namespace where the host
# can map a range of ids and through sudo otherwise.
as_root() { # function
  local dir="$BATS_TEST_TMPDIR/rooted" run=()
  if [ "$(id -u)" = 0 ]; then run=(env)
  elif unshare --map-root-user --map-auto true 2>/dev/null; then run=(unshare --map-root-user --map-auto)
  elif sudo -n true 2>/dev/null; then run=(sudo -n)
  elif [ "${CERALIVE_RUN_SSH_GUARD_NAMESPACE_CONTRACT:-}" = required ]; then
    echo "the ownership runs need root or a mapped range of user ids" >&2; return 1
  else skip "needs root or a mapped range of user ids"
  fi
  "${run[@]}" bash -c "$(declare -f migrate "$1")
    set -euo pipefail
    PIPELINE_DIR='$PIPELINE_DIR' dir='$dir'
    trap 'rm -rf \"\$dir\"' EXIT
    src=\$dir/box/etc/ceralive/config.json dest=\$dir/data/ceralive/config.json
    mkdir -p \"\$dir/box/etc/ceralive\" \"\$dir/box/opt/ceralive\"
    printf '{\"password\":\"x\"}\n' >\"\$src\"
    chown 1000:1000 \"\$src\"; chmod 0644 \"\$src\"
    $1"
}

@test "the migrated legacy config is root's and keeps its mode" {
  owned_by_root() {
    migrate "$dir/box" "$dir/data"
    [ "$(stat -c '%u:%g %a' "$dest")" = '0:0 644' ]
    [ "$(cat "$dest")" = '{"password":"x"}' ]
    [ ! -e "$src" ]
  }
  as_root owned_by_root
}

@test "a reset right after the legacy config is published leaves it root's" {
  cut_at_publication() {
    # Stop the script the moment the file has its final name.
    rsync() {
      command rsync "$@" || return $?
      if [ -e "$DATA/ceralive/config.json" ]; then kill -KILL "$$"; fi
    }
    export -f rsync
    local rc=0
    migrate "$dir/box" "$dir/data" || rc=$?
    [ "$rc" -eq 137 ]
    [ -e "$src" ]
    [ -e "$dest" ]
    unset -f rsync
    # The next boot finds the destination and leaves it alone.
    migrate "$dir/box" "$dir/data"
    local now; now="$(stat -c '%u:%g %a' "$dest")"
    [ "$now" = '0:0 644' ] || { echo "owner and mode after the retry: $now"; return 1; }
    [ "$(cat "$dest")" = '{"password":"x"}' ]
  }
  as_root cut_at_publication
}

@test "the retry without ACLs and xattrs publishes the legacy config as root's too" {
  without_acls() {
    rsync() {
      if [[ "$1" == *A* ]]; then return 23; fi
      command rsync "$@"
    }
    export -f rsync
    migrate "$dir/box" "$dir/data"
    [ "$(stat -c '%u:%g %a' "$dest")" = '0:0 644' ]
    [ ! -e "$src" ]
  }
  as_root without_acls
}

@test "a saved config or link on /data is never replaced by the legacy config" {
  mkdir -p "$shared/ceralive"
  printf 'saved\n' >"$shared/ceralive/config.json"
  printf 'legacy\n' >"$box/etc/ceralive/config.json"
  migrate "$box" "$shared"
  [ "$(cat "$shared/ceralive/config.json")" = saved ]
  rm "$shared/ceralive/config.json"
  ln -s absent "$shared/ceralive/config.json"
  migrate "$box" "$shared"
  [ "$(readlink "$shared/ceralive/config.json")" = absent ]
  [ "$(cat "$box/etc/ceralive/config.json")" = legacy ]
}

@test "a chown that fails cannot stop the migration of the legacy config" {
  chown() { return 1; }
  export -f chown
  printf 'legacy\n' >"$box/etc/ceralive/config.json"
  migrate "$box" "$shared"
  [ "$(cat "$shared/ceralive/config.json")" = legacy ]
  [ ! -e "$box/etc/ceralive/config.json" ]
}
