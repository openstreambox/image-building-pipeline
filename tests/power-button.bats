#!/usr/bin/env bats
setup() { ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"; }
@test "power button: taps only show status, including while live" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_taps
  [ "$status" -eq 0 ]
}
@test "power button: double press confirms once and requests are exclusive" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_confirm
  [ "$status" -eq 0 ]
}
@test "power button: bounded double window, timeout and cancellation" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_windows
  [ "$status" -eq 0 ]
}
@test "power button: double tap gap keeps a split press from confirming (recorded traces)" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_double_tap_gap Gestures.test_gap_bounds_in_event_time Gestures.test_press_length_bound_in_event_time Gestures.test_recorded_traces
  [ "$status" -eq 0 ]
}
@test "power button: a short gap counts only between two full presses" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_short_gap_needs_two_full_presses Gestures.test_recorded_clicks_split_by_a_short_opening
  [ "$status" -eq 0 ]
}
@test "power button: a separate long-press key is never a tap" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_long_press_key_is_no_tap
  [ "$status" -eq 0 ]
}
@test "power button: by default no hold of any length powers off; with --hold-poweroff a full hold does on its release" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_hold_switch Replays.test_switch_off_replays Socket.test_observed_hold_switch_off
  [ "$status" -eq 0 ]
}
@test "power button: with --hold-poweroff a full hold powers off on its release, never while the key is down" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_holds Gestures.test_releasable_inhibitor_child Gestures.test_hold_needs_its_release
  [ "$status" -eq 0 ]
}
@test "power button: with --hold-poweroff a single lost release or edge drift is refused; a merged pair still fires (recorded traces, PMIC edge counters)" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_hold_refused_after_a_second_pmic_fall Gestures.test_switch_losing_edges_refuses_holds Replays.test_lost_release_replay Replays.test_merged_presses_before_the_pmic Replays.test_pmic_edges_parser
  [ "$status" -eq 0 ]
}
@test "power button: unconfirmed requests cool down (recorded request loop)" {
  run python3 "$ROOT/tests/power-button-contract.py" Replays.test_takeover_loop_cooldown
  [ "$status" -eq 0 ]
}
@test "power button: a pending request is an attention condition with its own LED pattern" {
  run python3 "$ROOT/tests/power-button-contract.py" Replays.test_request_indication
  [ "$status" -eq 0 ]
  grep -q 'ReadWritePaths=-/run/ceralive/attention' "$ROOT/mkosi/runtime/power-button/ceralive-button.service"
  ! grep -q '^After=.*ceralive-attention' "$ROOT/mkosi/runtime/power-button/ceralive-button.service"
  grep -qx 'd /run/ceralive/attention 0755 root root -' "$ROOT/mkosi/runtime/power-button/ceralive-button.tmpfiles.conf"
}
@test "power button: fake evdev handles partial records, repeats and loss" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_decoder
  [ "$status" -eq 0 ]
}
@test "power button: real local socket ownership, one-shot, TTL and validation" {
  run python3 "$ROOT/tests/power-button-contract.py" Socket.test_socket
  [ "$status" -eq 0 ]
}
@test "power button: both installers, runtime dependency and exclusive hold owner" {
  grep -q 'setup_power_button' "$ROOT/mkosi/customize/services.sh"
  grep -q 'setup_power_button' "$ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  grep -q '^python3 ' "$ROOT/manifests/packages/shared.list"
  grep -q 'HandlePowerKey=ignore' "$ROOT/mkosi/runtime/power-button/60-ceralive-button.conf"
  grep -q 'HandlePowerKeyLongPress=poweroff' "$ROOT/mkosi/runtime/power-button/60-ceralive-button.conf"
  grep -q "'--what=handle-power-key'" "$ROOT/mkosi/runtime/power-button/button.py"
  grep -qx 'ExecStart=/usr/bin/python3 /usr/local/lib/ceralive-button/button.py' "$ROOT/mkosi/runtime/power-button/ceralive-button.service"
  grep -q 'version.*-ge 251' "$ROOT/mkosi/customize/postinst.d/services.sh"
}
@test "power button: installer stages policy and rejects older systemd" {
  run bash -e -c '
    source "$1/mkosi/customize/postinst-lib.sh"
    CERALIVE_RUNTIME_SRC="$1/mkosi/runtime"
    target="$2"
    systemd() { echo "unexpected bare systemd call" >&2; return 127; }
    systemctl() { [ "$1" = --version ] && echo "systemd ${VERSION} (${VERSION}.1-1)"; }
    install() {
      local args=("$@") last=$(($# - 1))
      args[$last]="$target${args[$last]}"
      command install "${args[@]}"
    }
    enable_service() { echo "$1" > "$target/enabled"; }
    VERSION=257 setup_power_button
    cmp "$1/mkosi/runtime/power-button/button.py" "$target/usr/local/lib/ceralive-button/button.py"
    grep -qx ceralive-button.service "$target/enabled"
    cmp "$1/mkosi/runtime/power-button/ceralive-button.tmpfiles.conf" "$target/usr/lib/tmpfiles.d/ceralive-button.conf"
    test "$(stat -c %a "$target/etc/systemd/logind.conf.d/60-ceralive-button.conf")" = 644
    echo "accepted systemd 257"
    VERSION=250 setup_power_button
  ' bash "$ROOT" "$BATS_TEST_TMPDIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"accepted systemd 257"* ]]
  [[ "$output" == *"power button requires systemd >=251"* ]]
  [[ "$output" != *"unexpected bare systemd call"* ]]
}

@test "power button: queued evdev timestamps cannot bypass request or double window" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_queued_events
  [ "$status" -eq 0 ]
}

@test "power button: scheduling pauses, batch boundaries and key-state uncertainty fail closed" {
  run python3 "$ROOT/tests/power-button-contract.py" Socket.test_pause_between_read_and_tick Socket.test_split_batches Socket.test_current_key_released Socket.test_uncertain_key_state Socket.test_observed_hold Socket.test_stall_after_arming
  [ "$status" -eq 0 ]
}
@test "power button: both tap edges follow admission and delivery precedes expiry" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_pre_admission_press Gestures.test_delayed_confirmation Gestures.test_final_confirmation_deadline
  [ "$status" -eq 0 ]
}

@test "power button: persistent query faults hand ownership back and expose failed state" {
  run python3 "$ROOT/tests/power-button-contract.py" Socket.test_persistent_ioctl_failure_relinquishes_ownership
  [ "$status" -eq 0 ]
}

@test "power button: a refused or unanswered power-off is reported and never stops the daemon" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_refused_poweroff_keeps_the_daemon_up Gestures.test_unanswered_poweroff_is_reported_not_raised
  [ "$status" -eq 0 ]
}

@test "power button: a completed hold goes to the power broker; refusal or silence is a failure" {
  run python3 "$ROOT/tests/power-button-contract.py" Gestures.test_hold_is_handed_to_the_power_broker Gestures.test_broker_refusal_or_silence_is_a_reported_failure
  [ "$status" -eq 0 ]
}
