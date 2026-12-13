"""Tests for tools/wowshots.py. Run from the repo root:
python3 -m unittest discover -s tests
"""

import io
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "tools"))

import wowshots  # noqa: E402

FIXTURE = os.path.join(HERE, "fixtures", "StoryTracker.lua")

ANDRIC_SIDECAR = """---
title: Andric in Goldshire
date: 2026-12-12
alt: "Screenshot of Andric, level 12, in Goldshire, Elwynn Forest."
zone: Elwynn Forest
subzone: Goldshire
coords: "42.3, 67.0"
target: "Kel'Thuzad: \\"Lich\\""
game_time: "07:05"
hud: hidden
character: Andric-CAMWOWUS2Realm1PvE
---
"""

BULLSEYE_SIDECAR = """---
title: Bullseye in Tirisfal Glades
date: 2026-12-12
alt: "Screenshot of Bullseye, level 5, in Tirisfal Glades."
zone: Tirisfal Glades
subzone:
coords: ""
target:
game_time: ""
hud: shown
character: Bullseye-CAMWOWUS2Realm1PvE
---
"""


class LuaParserTest(unittest.TestCase):
    def test_fixture(self):
        data = wowshots.load_savedvariables(FIXTURE)
        db = data["StoryTrackerDB"]
        self.assertEqual(db["version"], 1)
        self.assertIs(db["screenshotSettings"]["hideUI"], False)
        log = db["screenshotLog"]
        self.assertIsInstance(log, list)
        self.assertEqual(len(log), 4)
        self.assertEqual(log[1]["x"], 42.3)
        self.assertEqual(log[1]["y"], 67)
        self.assertEqual(log[1]["target"], 'Kel\'Thuzad: "Lich"')
        char = db["characters"]["Andric-CAMWOWUS2Realm1PvE"]
        self.assertEqual(char["events"][0]["data"]["questName"], 'A "Bundle" of Trouble')
        self.assertIs(char["visitedZones"]["Elwynn Forest"], True)

    def test_syntax(self):
        text = r'''
        -- leading comment
        --[[ long
        comment ]]
        A = { 1, -2.5, 0x10, "a\tb\\c\"d\'", 'single', [[long
string]], nil, true; x = 3, ["k y"] = { }, [20] = "twenty", }
        B = "caf\195\169 \226\128\148"
        '''
        data = wowshots.parse_savedvariables(text)
        a = data["A"]
        self.assertEqual(a[1], 1)
        self.assertEqual(a[2], -2.5)
        self.assertEqual(a[3], 16)
        self.assertEqual(a[4], "a\tb\\c\"d'")
        self.assertEqual(a[5], "single")
        self.assertEqual(a[6], "long\nstring")
        self.assertIsNone(a[7])
        self.assertIs(a[8], True)
        self.assertEqual(a["x"], 3)
        self.assertEqual(a["k y"], [])
        self.assertEqual(a[20], "twenty")
        self.assertEqual(data["B"], "café —")

    def test_utf8_bytes(self):
        data = wowshots.parse_savedvariables('Z = "Thunder Bluff \xe2\x80\x94 Ka\xc3\xa9"')
        self.assertEqual(data["Z"], "Thunder Bluff — Kaé")

    def test_not_code(self):
        # Anything beyond plain data is rejected, never run.
        for bad in ('A = os.execute("x")', 'A = { f() }', 'A = 1 + 2', 'A = { ["k"] }'):
            with self.assertRaises(wowshots.LuaParseError, msg=bad):
                wowshots.parse_savedvariables(bad)


class SidecarTest(unittest.TestCase):
    def setUp(self):
        db = wowshots.load_savedvariables(FIXTURE)["StoryTrackerDB"]
        self.photos = wowshots.photo_entries(db)

    def test_only_photos(self):
        self.assertEqual([p["file"] for p in self.photos],
                         ["WoWScrnShot_121226_201500.jpg", "WoWScrnShot_121226_203059.jpg",
                          "WoWScrnShot_121226_204000.jpg"])

    def test_full_entry(self):
        self.assertEqual(wowshots.sidecar_text(self.photos[0]), ANDRIC_SIDECAR)

    def test_sparse_entry(self):
        self.assertEqual(wowshots.sidecar_text(self.photos[1]), BULLSEYE_SIDECAR)

    def test_yaml_values(self):
        self.assertEqual(wowshots.yaml_value("Elwynn Forest"), "Elwynn Forest")
        self.assertEqual(wowshots.yaml_value("Uther's Tomb"), '"Uther\'s Tomb"')
        self.assertEqual(wowshots.yaml_value("A: B"), '"A: B"')
        self.assertEqual(wowshots.yaml_value("yes"), '"yes"')
        self.assertEqual(wowshots.yaml_value("1234"), '"1234"')
        self.assertEqual(wowshots.yaml_value("-dash"), '"-dash"')
        self.assertEqual(wowshots.yaml_value(""), "")
        self.assertEqual(wowshots.yaml_value(None), "")


class CollectTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.shots = os.path.join(self.tmp.name, "Screenshots")
        self.out = os.path.join(self.tmp.name, "wowshots")
        os.makedirs(self.shots)
        for name, body in (("WoWScrnShot_111226_214916.jpg", b"quest"),   # auto shot
                           ("WoWScrnShot_121226_201500.jpg", b"andric"),  # exact name
                           ("WoWScrnShot_121226_203100.jpg", b"bulls")):  # one second late
            with open(os.path.join(self.shots, name), "wb") as f:
                f.write(body)

    def tearDown(self):
        self.tmp.cleanup()

    def run_collect(self, dry_run=False):
        lines = []
        summary = wowshots.collect(FIXTURE, self.shots, self.out, dry_run=dry_run, log=lines.append)
        wowshots.print_summary(summary, dry_run=dry_run, log=lines.append)
        return summary, "\n".join(lines)

    def listing(self):
        found = []
        for root, _, files in os.walk(self.out):
            for name in files:
                found.append(os.path.relpath(os.path.join(root, name), self.out))
        return sorted(found)

    def test_dry_run_changes_nothing(self):
        summary, text = self.run_collect(dry_run=True)
        self.assertFalse(os.path.exists(self.out))
        self.assertEqual(summary["copied"], {"Andric": 1, "Bullseye": 1})
        self.assertIn("would copy 2 new", text)

    def test_copy_and_idempotent(self):
        summary, text = self.run_collect()
        self.assertEqual(self.listing(), [
            "Andric/WoWScrnShot_121226_201500.jpg",
            "Andric/WoWScrnShot_121226_201500.jpg.md",
            "Bullseye/WoWScrnShot_121226_203100.jpg",
            "Bullseye/WoWScrnShot_121226_203100.jpg.md",
        ])
        self.assertEqual(sorted(summary["new_folders"]), ["Andric", "Bullseye"])
        self.assertEqual(summary["missing"], ["WoWScrnShot_121226_204000.jpg"])
        self.assertIn("copied 2 new", text)
        self.assertIn("Andric: 1 new", text)
        self.assertIn("New character folders: Andric, Bullseye", text)
        with open(os.path.join(self.out, "Andric", "WoWScrnShot_121226_201500.jpg.md")) as f:
            self.assertEqual(f.read(), ANDRIC_SIDECAR)
        # Sources untouched (copied, not moved).
        self.assertEqual(len(os.listdir(self.shots)), 3)

        # Second run: nothing new; an edited sidecar is left alone.
        sidecar = os.path.join(self.out, "Andric", "WoWScrnShot_121226_201500.jpg.md")
        with open(sidecar, "w") as f:
            f.write("edited by hand\n")
        summary, text = self.run_collect()
        self.assertEqual(summary["copied"], {})
        self.assertEqual(summary["sidecars"], 0)
        self.assertEqual(summary["new_folders"], [])
        self.assertIn("copied 0 new", text)
        with open(sidecar) as f:
            self.assertEqual(f.read(), "edited by hand\n")

    def test_missing_sidecar_rewritten_image_not_recopied(self):
        self.run_collect()
        sidecar = os.path.join(self.out, "Bullseye", "WoWScrnShot_121226_203100.jpg.md")
        os.remove(sidecar)
        summary, _ = self.run_collect()
        self.assertEqual(summary["copied"], {})
        self.assertEqual(summary["sidecars"], 1)
        self.assertTrue(os.path.exists(sidecar))

    def test_cli(self):
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = wowshots.main(["--savedvars", FIXTURE, "--screenshots", self.shots,
                                  "--out", self.out, "--dry-run"])
        self.assertEqual(code, 0)
        self.assertIn("3 photos in the log; would copy 2 new.", buf.getvalue())
        self.assertFalse(os.path.exists(self.out))


if __name__ == "__main__":
    unittest.main()
