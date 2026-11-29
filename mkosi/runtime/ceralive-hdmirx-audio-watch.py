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
10-ceralive-headless.conf. It polls the receiver's DV timings (one ioctl,
every POLL_S seconds) and, at most MAX_ATTEMPTS times per signal episode,
asks ceralive-audio-reprobe to re-enumerate the card when PipeWire still lists
it without an input profile. A card that already has an input profile, or no
HDMI-RX card at all, is left alone until the signal drops and returns.

It never touches other cards, never runs pw-dump without a locked signal,
and never re-probes while the card has an input profile (so a node that is in
use is never removed).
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
    """'ok', 'stuck' or 'unknown' for the PipeWire device of one ALSA card."""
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
    seen_alsa = False
    for obj in objects:
        if not isinstance(obj, dict) or obj.get("type") != "PipeWire:Interface:Device":
            continue
        info = obj.get("info") or {}
        props = info.get("props") or {}
        if props.get("device.api") != "alsa" and "api.alsa.card" not in props:
            continue
        seen_alsa = True
        if str(props.get("api.alsa.card")) != str(card_number):
            continue
        profiles = (info.get("params") or {}).get("EnumProfile") or []
        names = {p.get("name") for p in profiles if isinstance(p, dict)}
        return "stuck" if names <= set(NON_INPUT_PROFILES) else "ok"
    # WirePlumber publishes the ALSA devices together; with none at all it is
    # still starting. With others present, this card was dropped: re-probe.
    return "stuck" if seen_alsa else "unknown"


def reprobe(card_id):
    try:
        res = subprocess.run(
            [REPROBE, card_id], capture_output=True, text=True, timeout=10
        )
    except (OSError, subprocess.SubprocessError) as exc:
        log(f"reprobe of {card_id} could not run: {exc}")
        return False
    if res.returncode != 0:
        log(f"reprobe of {card_id} refused: {(res.stderr or res.stdout).strip()}")
        return False
    return True


class Watcher:
    """One decision per tick; probes are injected so tests can drive it."""

    def __init__(self, probes):
        self.p = probes
        self.episode = None

    def tick(self, now):
        card = self.p.find_card()
        node = self.p.find_video_node()
        if card is None or node is None:
            self.episode = None
            return "absent"
        if not self.p.signal_locked(node):
            if self.episode is not None:
                log("receiver lost its signal")
            self.episode = None
            return "no-signal"
        ep = self.episode
        if ep is None:
            ep = self.episode = {"next": now + SETTLE_S, "attempts": 0, "done": False}
            log("receiver locked a signal")
        if ep["done"] or now < ep["next"]:
            return "wait"
        card_id, card_number = card
        state = self.p.card_state(card_number)
        if state == "ok":
            if ep["attempts"]:
                log(f"{card_id} has an input profile after {ep['attempts']} re-probe(s)")
            ep["done"] = True
            return "ok"
        if state == "unknown":
            ep["next"] = now + UNKNOWN_RETRY_S
            return "unknown"
        if ep["attempts"] >= MAX_ATTEMPTS:
            log(
                f"{card_id} still has no input profile after {MAX_ATTEMPTS} "
                "re-probes; the source may send no audio"
            )
            ep["done"] = True
            return "gave-up"
        ep["attempts"] += 1
        log(f"{card_id} has no input profile with a signal present; re-probe {ep['attempts']}")
        self.p.reprobe(card_id)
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
