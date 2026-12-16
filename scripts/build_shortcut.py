"""Build the credential-free iPhone shortcut with Cherri and Apple's signer."""
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path


def prepare_workflow(workflow):
    # Cherri adds Nothing after each branch. No downstream action consumes
    # the If result, so both terminators are redundant here.
    workflow["WFWorkflowActions"] = [
        action for action in workflow["WFWorkflowActions"]
        if action["WFWorkflowActionIdentifier"] != "is.workflow.actions.nothing"
    ]
    # Cherri serializes inline dictionaries as Shortcuts variables. App Intents
    # require a plain descriptor next to the action's own parameters.
    for action in workflow["WFWorkflowActions"]:
        bundle, _, intent = action["WFWorkflowActionIdentifier"].rpartition(".")
        if intent in {"CheckPlaybackIntent", "CaptureSongIntent", "SaveShazamMatchIntent"}:
            action["WFWorkflowActionParameters"]["AppIntentDescriptor"] = {
                "BundleIdentifier": bundle, "Name": "Cochlea", "AppIntentIdentifier": intent,
            }


if __name__ == "__main__":
    output = Path("build/Cochlea Compact.shortcut").resolve()
    output.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory() as scratch:
        source = shutil.copy(Path(__file__).with_name("Cochlea.cherri"), scratch)
        subprocess.run(["cherri", source, "--skip-sign"], cwd=scratch, check=True)
        unsigned, = Path(scratch).glob("*_unsigned.shortcut")
        workflow = plistlib.loads(unsigned.read_bytes())
        prepare_workflow(workflow)
        unsigned.write_bytes(plistlib.dumps(workflow, fmt=plistlib.FMT_BINARY))
        subprocess.run(["shortcuts", "sign", "--mode", "anyone", "-i", unsigned, "-o", output], check=True)
    print(output)
