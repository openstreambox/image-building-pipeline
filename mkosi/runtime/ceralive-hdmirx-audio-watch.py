#!/usr/bin/python3 -I
"""Re-probe the HDMI-RX sound card once the receiver has a signal.

WirePlumber builds a sound card's profile set once, when it first sees the
card. On RK3588 the HDMI-RX card is probed about 0.3 s after
ceralive-hdmirx-edid has written the EDID, before any source has answered the
new hot-plug. The capture PCM then refuses hw_params with ENOLINK, ACP offers
only `off` and `pro-audio`, and the card stays at `off` for the whole uptime
even after the source starts sending audio. No PipeWire node exists, so a start
with `hw:CARD=HDMIIN` fails `audio-device-unavailable`.

This watcher closes that gap without changing the profile policy in
10-ceralive-headless.conf. While the card is not known to be healthy it
queries the receiver's DV timings (one ioctl every POLL_S seconds). With a
signal locked and PipeWire listing the card parked at `off` with no input
profile and no node, it asks ceralive-audio-reprobe to re-enumerate that card,
at most MAX_ATTEMPTS accepted times per signal episode. Once the card is
healthy it stops querying the receiver and only re-reads PipeWire every
SETTLED_CHECK_S seconds.

It touches no other card, runs pw-dump only with a signal locked or while
settled, and never re-probes a card that has an input profile or any node, so
a node that may be in use is never removed.
"""

import errno
import fcntl
import json
import os
import struct
import subprocess
import sys
import time

# _IOR('V', 99, struct v4l2_dv_timings); the struct is packed, 132 bytes.
VIDIOC_QUERY_DV_TIMINGS = 0x80845663
DV_TIMINGS_SIZE = 132

CARD_IDS = ("HDMIIN", "hdmirx", "rockchiphdmiin")
VIDEO_NAMES = ("stream_hdmirx", "snps_hdmirx", "rk_hdmirx")
NON_INPUT_PROFILES = ("off", "pro-audio")

POLL_S = float(os.environ.get("CERALIVE_HDMIRX_AUDIO_POLL_S", "2"))
SETTLE_S = float(os.environ.get("CERALIVE_HDMIRX_AUDIO_SETTLE_S", "3"))
# The helper refuses a second attempt for the same card within 30 s.
RETRY_S = float(os.environ.get("CERALIVE_HDMIRX_AUDIO_RETRY_S", "35"))
UNKNOWN_RETRY_S = float(os.environ.get("CERALIVE_HDMIRX_AUDIO_UNKNOWN_RETRY_S", "5"))
MAX_ATTEMPTS = int(os.environ.get("CERALIVE_HDMIRX_AUDIO_MAX_ATTEMPTS", "3"))
# A card absent from PipeWire is only treated as dropped after this long in a
# signal episode (or after our own re-probe): WirePlumber is Type=simple, so
# unit ordering does not prove it has finished enumerating.
MISSING_GRACE_S = float(os.environ.get("CERALIVE_HDMIRX_AUDIO_MISSING_GRACE_S", "30"))
SETTLED_CHECK_S = float(os.environ.get("CERALIVE_HDMIRX_AUDIO_SETTLED_CHECK_S", "60"))

SYSFS_SOUND = os.environ.get("CERALIVE_AUDIO_SYSFS_ROOT", "/sys/class/sound")
SYSFS_V4L = os.environ.get("CERALIVE_V4L_SYSFS_ROOT", "/sys/class/video4linux")
DEV_ROOT = os.environ.get("CERALIVE_DEV_ROOT", "/dev")
REPROBE = os.environ.get(
    "CERALIVE_AUDIO_REPROBE", "/usr/libexec/ceralive/ceralive-audio-reprobe"
)
PW_DUMP = os.environ.get("CERALIVE_PW_DUMP", "pw-dump")
PW_RUNTIME_DIR = os.environ.get("PIPEWIRE_RUNTIME_DIR", "/run/pipewire")


def log(msg):
    print(f"hdmirx-audio-watch: {msg}", flush=True)


def _read(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return None


def find_card():
    """Return (card_id, card_number) of the HDMI-RX sound card, or None."""
    try:
        names = sorted(os.listdir(SYSFS_SOUND))
    except OSError:
        return None
    for name in names:
        if not (name.startswith("card") and name[4:].isdigit()):
            continue
        card_id = _read(os.path.join(SYSFS_SOUND, name, "id"))
        if card_id in CARD_IDS:
            return card_id, int(name[4:])
    return None


def find_video_node():
    """The receiver's capture node: /dev/hdmirx, else the v4l2 node by name."""
    link = os.path.join(DEV_ROOT, "hdmirx")
    if os.path.exists(link):
        return link
    try:
        names = sorted(os.listdir(SYSFS_V4L))
    except OSError:
        return None
    for name in names:
        if _read(os.path.join(SYSFS_V4L, name, "name")) in VIDEO_NAMES:
            return os.path.join(DEV_ROOT, name)
    return None


def signal_locked(node):
    """True when the receiver reports DV timings, False on no signal."""
    try:
        fd = os.open(node, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError:
        return False
    try:
        fcntl.ioctl(fd, VIDIOC_QUERY_DV_TIMINGS, bytearray(DV_TIMINGS_SIZE))
    except OSError as exc:
        if exc.errno not in (errno.ENOLINK, errno.ENOLCK, errno.ERANGE):
            log(f"query-dv-timings failed: {exc.strerror}")
        return False
    finally:
        os.close(fd)
    return True


def card_state(card_number):
    """'ok', 'stuck', 'missing' or 'unknown' for one ALSA card in PipeWire.

    'stuck' needs positive evidence: the device is listed, its profile list is
    non-empty and holds only off/pro-audio, its active profile is off, and no
    node for the card exists. A card with any node is 'ok' and never touched,
    whatever its profile (a hand-set pro-audio node may be in use). An
    incomplete snapshot is 'unknown'; a device absent while other ALSA devices
    are listed is 'missing', which the watcher acts on only after a grace
    period or its own re-probe.
    """
    env = dict(os.environ, PIPEWIRE_RUNTIME_DIR=PW_RUNTIME_DIR)
    try:
        out = subprocess.run(
            [PW_DUMP], capture_output=True, timeout=10, env=env, check=True
        ).stdout
        objects = json.loads(out)
    except (OSError, subprocess.SubprocessError, ValueError):
        return "unknown"
    if not isinstance(objects, list):
        return "unknown"
    card = str(card_number)
    seen_alsa = False
    device = None
    for obj in objects:
        if not isinstance(obj, dict):
            continue
        info = obj.get("info") or {}
        props = info.get("props") or {}
        if not isinstance(props, dict):
            continue
        kind = obj.get("type")
        if kind == "PipeWire:Interface:Node" and str(props.get("api.alsa.card")) == card:
            return "ok"
        if kind != "PipeWire:Interface:Device":
            continue
        if props.get("device.api") != "alsa" and "api.alsa.card" not in props:
            continue
        seen_alsa = True
        if str(props.get("api.alsa.card")) == card:
            device = info
    if device is None:
        return "missing" if seen_alsa else "unknown"
    params = device.get("params") or {}
    profiles = params.get("EnumProfile")
    active = params.get("Profile")
    if not isinstance(profiles, list) or not isinstance(active, list) or not active:
        return "unknown"
    names = {p.get("name") for p in profiles if isinstance(p, dict)}
    names.discard(None)
    current = active[0].get("name") if isinstance(active[0], dict) else None
    if not names or current is None:
        return "unknown"
    if not names <= set(NON_INPUT_PROFILES):
        return "ok"
    return "stuck" if current == "off" else "unknown"


def reprobe(card_id):
    """'done', 'throttled' (the helper's lock or 30 s limit), 'failed' (the
    helper ran and refused or failed, maybe after its remove) or 'unrun' (it
    could not be started, so nothing was removed)."""
    try:
        res = subprocess.run(
            [REPROBE, card_id], capture_output=True, text=True, timeout=10
        )
    except (OSError, subprocess.SubprocessError) as exc:
        log(f"reprobe of {card_id} could not run: {exc}")
        return "unrun"
    if res.returncode == 0:
        return "done"
    why = (res.stderr or res.stdout).strip()
    log(f"reprobe of {card_id} refused: {why}")
    if "rate limited" in why or "already running" in why:
        return "throttled"
    return "failed"


class Watcher:
    """One decision per tick; probes are injected so tests can drive it.

    While a signal episode is open the receiver is queried every tick. Once
    the card is healthy ('ok') the watcher stops touching the capture node and
    only re-reads PipeWire every SETTLED_CHECK_S, re-opening an episode if the
    card is parked again (for example after a WirePlumber restart). After it
    gives up on a source without audio it keeps querying the receiver every
    tick, so a source switch (signal loss, then a new lock) opens a new episode.
    Audio that starts only after the give-up is not picked up until the signal
    drops and locks again.
    """

    def __init__(self, probes):
        self.p = probes
        self.episode = None
        self.settled_check = None   # next PipeWire check while settled

    def _close(self, why=None):
        if why and self.episode is not None:
            log(why)
        self.episode = None

    def tick(self, now):
        card = self.p.find_card()
        node = self.p.find_video_node()
        if card is None or node is None:
            self._close()
            self.settled_check = None
            return "absent"
        card_id, card_number = card
        if self.settled_check is not None:
            if now < self.settled_check:
                return "settled"
            state = self.p.card_state(card_number)
            if state in ("ok", "unknown"):
                self.settled_check = now + SETTLED_CHECK_S
                return "settled"
            log(f"{card_id} is parked again; watching the receiver")
            self.settled_check = None
        if not self.p.signal_locked(node):
            self._close("receiver lost its signal")
            return "no-signal"
        ep = self.episode
        if ep is None:
            ep = self.episode = {
                "next": now + SETTLE_S, "attempts": 0, "calls": 0,
                "gave_up": False, "missing_since": None, "removal_tried": False,
            }
            log("receiver locked a signal")
        if ep["gave_up"]:
            return "wait"
        if now < ep["next"]:
            return "wait"
        state = self.p.card_state(card_number)
        if state == "ok":
            if ep["attempts"]:
                log(f"{card_id} has an input profile after {ep['attempts']} re-probe(s)")
            self._close()
            self.settled_check = now + SETTLED_CHECK_S
            return "ok"
        if state != "missing":
            ep["missing_since"] = None
        elif not ep["removal_tried"]:
            if ep["missing_since"] is None:
                ep["missing_since"] = now
            if now - ep["missing_since"] < MISSING_GRACE_S:
                state = "unknown"
        if state == "unknown":
            ep["next"] = now + UNKNOWN_RETRY_S
            return "unknown"
        if ep["attempts"] >= MAX_ATTEMPTS or ep["calls"] >= 2 * MAX_ATTEMPTS:
            log(
                f"{card_id} still has no input profile after {ep['attempts']} "
                "re-probes; the source may send no audio"
            )
            ep["gave_up"] = True
            return "gave-up"
        ep["calls"] += 1
        what = "is missing from PipeWire" if state == "missing" else "has no input profile"
        log(f"{card_id} {what} with a signal present; re-probe {ep['attempts'] + 1}")
        result = self.p.reprobe(card_id)
        if result != "throttled":
            ep["attempts"] += 1
        if result in ("done", "failed"):
            ep["removal_tried"] = True
        ep["next"] = now + RETRY_S
        return "reprobe"


class SystemProbes:
    find_card = staticmethod(find_card)
    find_video_node = staticmethod(find_video_node)
    signal_locked = staticmethod(signal_locked)
    card_state = staticmethod(card_state)
    reprobe = staticmethod(reprobe)


def main():
    watcher = Watcher(SystemProbes)
    while True:
        watcher.tick(time.monotonic())
        time.sleep(POLL_S)


if __name__ == "__main__":
    sys.exit(main())
