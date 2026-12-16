"""Validate real compiled actions when Cherri is available."""
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from build_shortcut import prepare_workflow


@unittest.skipUnless(shutil.which("cherri"), "requires Cherri")
class ShortcutTests(unittest.TestCase):
    def test_playback_branches(self):
        with tempfile.TemporaryDirectory() as scratch:
            source = shutil.copy(Path(__file__).with_name("Cochlea.cherri"), scratch)
            subprocess.run(["cherri", source, "--skip-sign"], cwd=scratch, check=True)
            unsigned, = Path(scratch).glob("*_unsigned.shortcut")
            workflow = plistlib.loads(unsigned.read_bytes())
        prepare_workflow(workflow)
        actions = workflow["WFWorkflowActions"]
        self.assertEqual(len(actions), 7)
        check, branch, shazam, save, otherwise, capture, end = [
            a["WFWorkflowActionParameters"] for a in actions
        ]
        self.assertEqual(branch["WFInput"]["Variable"]["Value"]["OutputUUID"], check["UUID"])
        self.assertEqual(branch["GroupingIdentifier"], otherwise["GroupingIdentifier"])
        self.assertEqual(branch["GroupingIdentifier"], end["GroupingIdentifier"])
        self.assertIs(shazam["WFShazamMediaActionShowWhenRun"], False)
        for field, name in {"songTitle": "Title", "artist": "Artist",
                            "appleMusicID": "Apple Music ID", "shazamURL": "Shazam URL"}.items():
            token, = save[field]["Value"]["attachmentsByRange"].values()
            self.assertEqual(token["OutputUUID"], shazam["UUID"])
            self.assertEqual(token["Aggrandizements"], [
                {"Type": "WFPropertyVariableAggrandizement", "PropertyName": name}
            ])
        self.assertEqual([a["WFWorkflowActionIdentifier"].split(".")[-1] for a in actions], [
            "CheckPlaybackIntent", "conditional", "shazamMedia", "SaveShazamMatchIntent",
            "conditional", "CaptureSongIntent", "conditional",
        ])
        self.assertEqual([p["WFControlFlowMode"] for p in (branch, otherwise, end)], [0, 1, 2])
        self.assertEqual(branch["WFConditionalActionString"], "system")
        self.assertEqual(branch["WFCondition"], 4)
        self.assertIs(capture["recordAudioOnly"], True)
        self.assertFalse(capture.get("allowShazamFallback", False))
        for p, intent in [(check, "CheckPlaybackIntent"), (save, "SaveShazamMatchIntent"),
                          (capture, "CaptureSongIntent")]:
            self.assertEqual(p["AppIntentDescriptor"]["AppIntentIdentifier"], intent)
