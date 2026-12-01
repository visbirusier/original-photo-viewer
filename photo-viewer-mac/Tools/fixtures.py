import ctypes
import json
import os
import sys
from pathlib import Path


workspace = Path(sys.argv[1])
cache = Path(sys.argv[2])


def camera_fixtures(raw_folder):
    heic_folder = (workspace / "photography-planning" / "projects" / "2026-10-12_xiamen-portrait-reference-library"
                   / "references" / "coast" / "69d4d622000000001a025b0f" / "images")
    heic_files = list(heic_folder.glob("*.heic"))
    if not heic_files:
        raise SystemExit(f"No workspace HEIC samples in {heic_folder}")
    largest_heic = max(heic_files, key=lambda path: path.stat().st_size)
    samples = [{"format": "HEIC", "path": str(largest_heic)}]
    switching = [{"name": "HEIC", "path": str(heic_folder), "firstPassPauseMilliseconds": 0}]
    raw_extensions = {"3fr", "arw", "cr2", "cr3", "dng", "erf", "iiq", "nef", "nrw", "orf", "pef",
                      "raf", "raw", "rwl", "rw2", "srw", "x3f"}
    raws = [path for path in sorted(raw_folder.rglob("*")) if path.suffix[1:].lower() in raw_extensions
            and path.is_file() and not path.is_symlink()]
    if not raws:
        print(f"No RAW samples in {raw_folder}; running the HEIC measurements.", file=sys.stderr)
    samples.extend({"format": path.suffix[1:].upper(), "path": str(path)} for path in raws)
    if len(raws) > 1:
        switching.append({"name": "RAW", "path": str(raw_folder), "firstPassPauseMilliseconds": 0})
    return {"samples": samples, "switchingFolders": switching, "cacheDirectory": str(cache)}


if len(sys.argv) > 3:
    print(json.dumps(camera_fixtures(Path(sys.argv[3]).expanduser().resolve())))
    raise SystemExit

groups = [
    workspace / "car-show-camera-raw",
    workspace / "luminar-test",
    workspace / "darkroom-local" / "data",
    workspace / "photo-workflow",
]
formats = {
    "JPEG": {".jpg", ".jpeg"},
    "PNG": {".png"},
    "TIFF": {".tiff", ".tif"},
    "PSD": {".psd"},
    "PSB": {".psb"},
}
largest = {}
for directory in groups:
    for file in directory.rglob("*"):
        extension = file.suffix.lower()
        if file.is_file() and not file.is_symlink():
            for kind, extensions in formats.items():
                if extension in extensions and (kind not in largest or file.stat().st_size > largest[kind].stat().st_size):
                    largest[kind] = file
                    break

scale_folder = cache.parent / "large-folder"
scale_folder.mkdir()
clonefile = ctypes.CDLL(None, use_errno=True).clonefile
clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int]
clonefile.restype = ctypes.c_int
originals = [file for kind, file in largest.items() if kind != "PSB"]
if not originals:
    raise SystemExit("No workspace samples found")
for index in range(1000):
    source = originals[index % len(originals)]
    destination = scale_folder / f"{index:04d}{source.suffix.lower()}"
    if clonefile(os.fsencode(source), os.fsencode(destination), 0):
        print("Skipping the 1,000-file pass because this volume does not support APFS clones.", file=sys.stderr)
        scale_folder = None
        break

print(json.dumps({
    "samples": [{"format": kind, "path": str(largest[kind])} for kind in formats if kind in largest],
    "switchingFolders": [{"name": "JPEG/TIFF", "path": str(workspace / "luminar-test" / "2026-11-10-kikyo" / "cleaned"),
                          "firstPassPauseMilliseconds": 300}],
    "burstFolder": str(workspace / "luminar-test"),
    "cacheDirectory": str(cache),
    "largeFolder": str(scale_folder) if scale_folder is not None else None,
}))
