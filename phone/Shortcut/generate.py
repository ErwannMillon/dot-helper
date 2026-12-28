#!/usr/bin/env python3
"""Build Dot Note + Screenshot and Dot Screenshot from the device build's App Intents metadata."""
import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4

HERE = Path(__file__).resolve().parent
APP = HERE.parent / ".build/DerivedData/Build/Products/Debug-iphoneos/DotPhone.app"
NAME = "Dot Note + Screenshot"
# The Back Tap Shortcut: a screenshot for the note being recorded, and nothing otherwise.
GATED = "Dot Screenshot"
CONDITIONAL = "is.workflow.actions.conditional"


def app_details():
    info = plistlib.loads((APP / "Info.plist").read_bytes())
    bundle = info["CFBundleIdentifier"]
    actions = json.loads((APP / "Metadata.appintents/extract.actionsdata").read_bytes())["actions"]
    toggle = actions["ToggleDotNoteIntent"]
    attach = actions["AttachScreenshotIntent"]
    gate = actions["ScreenshotGateIntent"]
    image, note = attach["parameters"]
    if not (
        toggle["identifier"] == "ToggleDotNoteIntent"
        and attach["identifier"] == "AttachScreenshotIntent"
        and all(a["openAppWhenRun"] is False and a["supportedModes"] == 1
                and a["isDiscoverable"] for a in (toggle, attach, gate))
        and not toggle["parameters"]
        # The gate has no parameters and returns the note id as text, or nothing.
        and gate["identifier"] == "ScreenshotGateIntent" and not gate["parameters"]
        and gate["outputType"]["primitive"]["wrapper"]["typeIdentifier"] == 0
        # The toggle returns the new note's id as text, and nothing on the stop press.
        and toggle["outputType"]["primitive"]["wrapper"]["typeIdentifier"] == 0
        and note["name"] == "noteID" and note["isOptional"] and image["isOptional"]
        and note["valueType"]["primitive"]["wrapper"]["typeIdentifier"] == 0
        and image["name"] == "image"
        and image["valueType"]["intents"]["wrapper"]["typeIdentifier"] == 12
        and "public.image" in json.dumps(image["typeSpecificMetadata"])
    ):
        raise SystemExit("Dot Phone's App Intent contract changed. Review the workflow before signing.")

    signature = subprocess.run(["codesign", "-dv", str(APP)], capture_output=True, text=True)
    team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", signature.stderr, re.M)
    if not team:
        config = HERE.parent / "signing.env"
        team = re.search(r"^DOT_TEAM_ID=[\"']?([A-Z0-9]{10})\b", config.read_text() if config.exists() else "", re.M)
        print("No signing team in the build. Using DOT_TEAM_ID from signing.env.")
    if not team:
        raise SystemExit("Cannot determine the Dot Phone team ID.")
    descriptor = dict(BundleIdentifier=bundle, Name=info["CFBundleDisplayName"],
                      TeamIdentifier=team[1], ActionRequiresAppInstallation=True)
    return descriptor, toggle, attach, image["name"], note["name"], gate


def uid():
    return str(uuid4()).upper()


def action(identifier, **parameters):
    return dict(WFWorkflowActionIdentifier=identifier, WFWorkflowActionParameters=parameters)


def output(source, name):
    return dict(WFSerializationType="WFTextTokenAttachment",
                Value=dict(Type="ActionOutput", OutputUUID=source, OutputName=name))


def text(source, name):
    return dict(WFSerializationType="WFTextTokenString",
                Value=dict(string="\ufffc", attachmentsByRange={
                    "{0, 1}": dict(Type="ActionOutput", OutputUUID=source, OutputName=name)}))


def workflow(name):
    """`name` picks the first action: Toggle Dot Note (NAME) or Dot Screenshot Wanted (GATED).
    Everything after it is the same: If it returned a note id, screenshot and attach."""
    descriptor, toggle, attach, field, note, gate = app_details()
    if name == GATED:
        toggle = gate

    def intent(metadata, **parameters):
        identifier = metadata["identifier"]
        return action(descriptor["BundleIdentifier"] + "." + identifier,
                      AppIntentDescriptor=dict(descriptor, AppIntentIdentifier=identifier),
                      ShowWhenRun=False, UUID=uid(), **parameters)

    first = intent(toggle)
    started = first["WFWorkflowActionParameters"]["UUID"], toggle["title"]["key"]
    result = output(*started)
    group, screenshot = uid(), uid()
    # WFCondition 100 is "has any value": a press that wants no screenshot returns nothing.
    actions = [
        first,
        action(CONDITIONAL, GroupingIdentifier=group, WFControlFlowMode=0, WFCondition=100,
               WFInput=dict(Type="Variable", Variable=result)),
        action("is.workflow.actions.takescreenshot", UUID=screenshot),
        intent(attach, **{field: output(screenshot, "Screenshot"), note: text(*started)}),
        action(CONDITIONAL, GroupingIdentifier=group, WFControlFlowMode=2, UUID=uid()),
    ]
    return dict(WFWorkflowName=name, WFWorkflowActions=actions,
                WFWorkflowClientVersion="5037.0.19", WFWorkflowMinimumClientVersion=900,
                WFWorkflowMinimumClientVersionString="900",
                WFWorkflowIcon=dict(WFWorkflowIconGlyphNumber=61440, WFWorkflowIconStartColor=4274264319),
                WFWorkflowHasOutputFallback=False, WFWorkflowHasShortcutInputVariables=False,
                WFQuickActionSurfaces=[], WFWorkflowTypes=[], WFWorkflowImportQuestions=[],
                WFWorkflowInputContentItemClasses=[], WFWorkflowOutputContentItemClasses=[])


def verify(signed, source):
    """Check this Mac's signed archive format, without importing or running it."""
    archive = signed.read_bytes()
    if archive[:4] != b"AEA1":
        raise SystemExit("Expected an Apple Encrypted Archive.")
    end = 12 + int.from_bytes(archive[8:12], "little")
    leaf = plistlib.loads(archive[12:end])["SigningCertificateChain"][0]
    pem = subprocess.check_output(["openssl", "x509", "-inform", "der", "-pubkey", "-noout"],
                                  input=leaf)
    der = subprocess.check_output(["openssl", "pkey", "-pubin", "-outform", "der"], input=pem)
    # aea expects the uncompressed P-256 public point from the leaf certificate.
    payload = subprocess.check_output(["aea", "decrypt", "-i", signed,
                                       "-sign-pub-value", "hex:" + der[-65:].hex()])
    entries = subprocess.check_output(["aa", "list"], input=payload).strip()
    if entries != b"Shortcut.wflow":
        raise SystemExit("Unexpected archive contents.")
    actual = plistlib.loads(payload[payload.index(b"bplist00"):])
    # Shortcuts uses the filename for the name and strips WFWorkflowName.
    if actual["WFWorkflowActions"] != source["WFWorkflowActions"]:
        raise SystemExit("Signed actions differ from the unsigned file.")
    print(f"{signed.stem}: archive signature matches embedded key. "
          f"All {len(actual['WFWorkflowActions'])} actions match.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--sign", action="store_true", help="also sign for anyone using Apple Shortcuts")
    mode.add_argument("--verify", action="store_true", help="compare the existing signed and unsigned files")
    args = parser.parse_args()
    for name in (NAME, GATED):
        plist = HERE / "unsigned" / (name + ".shortcut")
        signed = HERE / (name + ".shortcut")
        if args.verify:
            verify(signed, plistlib.loads(plist.read_bytes()))
            continue
        data = workflow(name)
        plist.parent.mkdir(exist_ok=True)
        plist.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY))
        subprocess.run(["plutil", "-lint", plist], check=True)
        if plistlib.loads(plist.read_bytes()) != data:
            raise SystemExit("Workflow failed the plist round trip.")
        if args.sign:
            with TemporaryDirectory(dir=HERE) as folder:
                candidate = Path(folder) / signed.name
                subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", plist,
                                "--output", candidate], check=True)
                verify(candidate, data)
                candidate.replace(signed)
            print(f"{signed.name} ({signed.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
