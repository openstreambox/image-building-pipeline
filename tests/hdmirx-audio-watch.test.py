#!/usr/bin/env python3
"""HDMI-RX audio watcher: decisions per signal episode, sysfs and pw-dump parsing."""

import importlib.util
import json
import os
import stat
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "mkosi/runtime/ceralive-hdmirx-audio-watch.py"


def load(env=None):
    old = dict(os.environ)
    os.environ.update(env or {})
    try:
        spec = importlib.util.spec_from_file_location("hdmirx_audio_watch", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mod.log = lambda msg: None  # keep the suite output to the verdict
        return mod
    finally:
        os.environ.clear()
        os.environ.update(old)


class FakeProbes:
    def __init__(self):
        self.card = ("HDMIIN", 3)
        self.node = "/dev/hdmirx"
        self.locked = False
        self.states = []
        self.reprobes = []

    def find_card(self):
        return self.card

    def find_video_node(self):
        return self.node

    def signal_locked(self, node):
        return self.locked

    def card_state(self, number):
        assert number == 3
        return self.states.pop(0) if self.states else "stuck"

    def reprobe(self, card_id):
        self.reprobes.append(card_id)
        return True


class WatcherDecisions(unittest.TestCase):
    def setUp(self):
        self.w = load()
        self.p = FakeProbes()
        self.watch = self.w.Watcher(self.p)

    def test_no_signal_never_reads_pipewire_or_reprobes(self):
        self.p.states = ["ok"]
        for t in range(100):
            self.assertEqual(self.watch.tick(float(t)), "no-signal")
        self.assertEqual(self.p.states, ["ok"])
        self.assertEqual(self.p.reprobes, [])

    def test_locked_card_with_input_profile_is_left_alone(self):
        self.p.locked = True
        self.p.states = ["ok"]
        self.assertEqual(self.watch.tick(0.0), "wait")
        self.assertEqual(self.watch.tick(self.w.SETTLE_S), "ok")
        for t in range(10, 200):
            self.assertEqual(self.watch.tick(float(t)), "wait")
        self.assertEqual(self.p.reprobes, [])

    def test_stuck_card_is_reprobed_after_settle_then_recovers(self):
        self.p.locked = True
        self.p.states = ["stuck", "ok"]
        self.watch.tick(0.0)
        self.assertEqual(self.watch.tick(self.w.SETTLE_S - 0.1), "wait")
        self.assertEqual(self.watch.tick(self.w.SETTLE_S), "reprobe")
        self.assertEqual(self.p.reprobes, ["HDMIIN"])
        # The next decision honours the helper's 30 s throttle.
        self.assertGreaterEqual(self.w.RETRY_S, 30)
        self.assertEqual(self.watch.tick(self.w.SETTLE_S + 29), "wait")
        self.assertEqual(self.watch.tick(self.w.SETTLE_S + self.w.RETRY_S), "ok")
        self.assertEqual(self.p.reprobes, ["HDMIIN"])

    def test_attempts_are_bounded_per_episode(self):
        self.p.locked = True
        self.watch.tick(0.0)
        results = [self.watch.tick(float(t)) for t in range(1, 1000)]
        self.assertEqual(len(self.p.reprobes), self.w.MAX_ATTEMPTS)
        self.assertEqual(results.count("gave-up"), 1)

    def test_a_new_signal_episode_starts_a_new_budget(self):
        self.p.locked = True
        self.watch.tick(0.0)
        for t in range(1, 1000):
            self.watch.tick(float(t))
        self.p.locked = False
        self.assertEqual(self.watch.tick(1000.0), "no-signal")
        self.p.locked = True
        for t in range(1001, 2000):
            self.watch.tick(float(t))
        self.assertEqual(len(self.p.reprobes), 2 * self.w.MAX_ATTEMPTS)

    def test_unknown_pipewire_state_retries_without_spending_attempts(self):
        self.p.locked = True
        self.p.states = ["unknown"] * 5 + ["ok"]
        self.watch.tick(0.0)
        for t in range(1, 60):
            self.watch.tick(float(t))
        self.assertEqual(self.p.reprobes, [])
        self.assertTrue(self.watch.episode["done"])

    def test_board_without_receiver_card_does_nothing(self):
        self.p.card = None
        self.p.locked = True
        for t in range(50):
            self.assertEqual(self.watch.tick(float(t)), "absent")
        self.assertEqual(self.p.reprobes, [])


def write_exec(path, body):
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class SystemProbes(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.sound = self.tmp / "sound"
        self.v4l = self.tmp / "v4l"
        self.dev = self.tmp / "dev"
        for d in (self.sound, self.v4l, self.dev):
            d.mkdir()
        for name, cid in (("card0", "rk3588es8316"), ("card3", "HDMIIN"), ("controlC3", None)):
            (self.sound / name).mkdir()
            if cid:
                (self.sound / name / "id").write_text(cid + "\n")
        self.dump = self.tmp / "pw-dump"
        self.reprobe_log = self.tmp / "reprobe.log"
        self.reprobe = self.tmp / "reprobe"
        write_exec(self.reprobe, f'#!/bin/sh\necho "$@" >>"{self.reprobe_log}"\nexit "${{REPROBE_RC:-0}}"\n')

    def mod(self, devices=None, raw=None):
        payload = raw if raw is not None else json.dumps(devices)
        (self.tmp / "dump.json").write_text(payload)
        write_exec(self.dump, f'#!/bin/sh\ncat "{self.tmp}/dump.json"\n')
        return load({
            "CERALIVE_AUDIO_SYSFS_ROOT": str(self.sound),
            "CERALIVE_V4L_SYSFS_ROOT": str(self.v4l),
            "CERALIVE_DEV_ROOT": str(self.dev),
            "CERALIVE_PW_DUMP": str(self.dump),
            "CERALIVE_AUDIO_REPROBE": str(self.reprobe),
        })

    @staticmethod
    def device(card, profiles):
        return {
            "type": "PipeWire:Interface:Device",
            "info": {
                "props": {"device.api": "alsa", "api.alsa.card": str(card)},
                "params": {"EnumProfile": [{"name": n} for n in profiles]},
            },
        }

    def test_finds_receiver_card_by_exact_id(self):
        self.assertEqual(self.mod([]).find_card(), ("HDMIIN", 3))

    def test_other_cards_are_not_the_receiver(self):
        (self.sound / "card3" / "id").write_text("HDMIIN2\n")
        self.assertIsNone(self.mod([]).find_card())

    def test_video_node_prefers_dev_hdmirx_then_sysfs_name(self):
        m = self.mod([])
        self.assertIsNone(m.find_video_node())
        (self.v4l / "video4").mkdir()
        (self.v4l / "video4" / "name").write_text("stream_hdmirx\n")
        self.assertEqual(m.find_video_node(), str(self.dev / "video4"))
        (self.dev / "hdmirx").write_text("")
        self.assertEqual(m.find_video_node(), str(self.dev / "hdmirx"))

    def test_non_v4l_or_missing_node_is_no_signal(self):
        m = self.mod([])
        (self.dev / "hdmirx").write_text("")
        self.assertFalse(m.signal_locked(str(self.dev / "hdmirx")))
        self.assertFalse(m.signal_locked(str(self.dev / "missing")))

    def test_card_with_only_off_and_pro_audio_is_stuck(self):
        m = self.mod([self.device(0, ["off", "input:stereo-fallback"]),
                      self.device(3, ["off", "pro-audio"])])
        self.assertEqual(m.card_state(3), "stuck")

    def test_card_with_an_input_profile_is_ok(self):
        m = self.mod([self.device(3, ["off", "input:stereo-fallback", "pro-audio"])])
        self.assertEqual(m.card_state(3), "ok")

    def test_card_missing_while_other_alsa_cards_exist_is_stuck(self):
        m = self.mod([self.device(0, ["off", "input:stereo-fallback"])])
        self.assertEqual(m.card_state(3), "stuck")

    def test_no_alsa_devices_or_bad_dump_is_unknown(self):
        self.assertEqual(self.mod([]).card_state(3), "unknown")
        bluez = {"type": "PipeWire:Interface:Device",
                 "info": {"props": {"device.api": "bluez5"}, "params": {}}}
        self.assertEqual(self.mod([bluez]).card_state(3), "unknown")
        self.assertEqual(self.mod(raw="not json").card_state(3), "unknown")
        self.assertEqual(self.mod(raw="{}").card_state(3), "unknown")

    def test_reprobe_passes_only_the_card_id_and_reports_refusal(self):
        m = self.mod([])
        self.assertTrue(m.reprobe("HDMIIN"))
        self.assertEqual(self.reprobe_log.read_text(), "HDMIIN\n")
        os.environ["REPROBE_RC"] = "1"
        try:
            self.assertFalse(m.reprobe("HDMIIN"))
        finally:
            del os.environ["REPROBE_RC"]

    def test_ioctl_number_matches_query_dv_timings(self):
        m = self.mod([])
        # _IOR('V', 99, 132-byte packed struct v4l2_dv_timings)
        self.assertEqual(m.VIDIOC_QUERY_DV_TIMINGS, (2 << 30) | (132 << 16) | (ord("V") << 8) | 99)


if __name__ == "__main__":
    unittest.main(verbosity=1)
