"""Verify the resolved official playback pins and retain an auditable summary."""
import json
from pathlib import Path
import sys


def verify(resolved, declared):
    pins = {pin["identity"].lower(): pin for pin in resolved["pins"]}
    if "ffmpegbuild" in pins:
        raise ValueError("Obsolete FFmpegBuild package identity remains resolved")
    result = []
    for name, identity in [("AetherEngine", "aetherengine"), ("FFmpegBuild", "ffmpegbuild-spm"), ("LibDovi", "libdovi")]:
        expected, actual = declared[name], pins[identity]
        for field in ["version", "revision"]:
            if actual["state"][field] != expected[field]:
                raise ValueError(f"Resolved {identity} {field} does not match Dependencies.json")
        if actual["location"].removesuffix(".git").lower() != expected["repository"].removesuffix(".git").lower():
            raise ValueError(f"Unexpected official repository for {identity}")
        result.append(actual)
    return {"pins": result, "aetherConfiguredOptionalTraits": declared["AetherEngine"]["traits"],
            "note": "Configured default traits; actual built/embedded products also require build and Mach-O evidence."}


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[1]
    result = verify(json.loads(Path(sys.argv[1]).read_text()), json.loads((root / "Playback/Dependencies.json").read_text()))
    print(json.dumps(result, indent=2))
