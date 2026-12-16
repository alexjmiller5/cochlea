"""Validate real compiled actions when Cherri is available."""
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from build_shortcut import add_descriptors


@unittest.skipUnless(shutil.which("cherri"), "requires Cherri")
class ShortcutTests(unittest.TestCase):
    def test_playback_branches(self):
        with tempfile.TemporaryDirectory() as scratch:
            source = shutil.copy(Path(__file__).with_name("Cochlea.cherri"), scratch)
            subprocess.run(["cherri", source, "--skip-sign"], cwd=scratch, check=True)
            unsigned, = Path(scratch).glob("*_unsigned.shortcut")
            workflow = plistlib.loads(unsigned.read_bytes())
        add_descriptors(workflow)
        actions = workflow["WFWorkflowActions"]
        stack = []
        routes = []
        for action in actions:
            name = action["WFWorkflowActionIdentifier"].split(".")[-1]
            params = action.get("WFWorkflowActionParameters", {})
            if name == "conditional":
                mode = params["WFControlFlowMode"]
                if mode == 0:
                    if not stack:
                        self.assertEqual(params["WFConditionalActionString"], "system")
                        self.assertEqual(params["WFCondition"], 4)
                    else:
                        self.assertEqual(params["WFCondition"], 100)
                    stack.append(True)
                elif mode == 1:
                    stack[-1] = False
                else:
                    stack.pop()
            elif name.endswith("Intent") or name == "shazamMedia":
                routes.append((name, tuple(stack)))
                if name.endswith("Intent"):
                    self.assertEqual(params["AppIntentDescriptor"]["AppIntentIdentifier"], name)
                if name == "CaptureSongIntent":
                    self.assertIs(params["recordAudioOnly"], True)
                    self.assertFalse(params.get("allowShazamFallback", False))
        self.assertFalse(stack)
        self.assertEqual(routes, [
            ("CheckPlaybackIntent", ()), ("shazamMedia", (True,)),
            ("SaveShazamMatchIntent", (True, True)), ("CaptureSongIntent", (False,)),
        ])
