from __future__ import annotations

from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile
import argparse
import hashlib
import json
import os
import shutil
import struct
import subprocess
import urllib.request


ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
VERSION = "0.11.1"
NAME = f"OriginalPhotoViewer-{VERSION}-win-x64"
PYTHON_FILE = "python-3.13.17-embed-amd64.zip"
PYTHON_SHA256 = "9e35319bffedab8b36ad44d8f377cb4f1733bcec257a0b6d04d94f01486ddb38"
QT_VERSION = "6.10.3"
QT_MODULES = {"Core", "Gui", "Widgets", "Network"}


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def keep(name):
    if name.startswith("PySide6/"):
        relative = name[len("PySide6/"):]
        if relative.startswith("plugins/"):
            return relative in {"plugins/platforms/qwindows.dll", "plugins/platforms/qoffscreen.dll"}
        if relative.startswith("Qt"):
            return relative in {f"Qt6{module}.dll" for module in QT_MODULES} | {f"Qt{module}.pyd" for module in QT_MODULES}
        if relative.lower().endswith(".dll"):
            return relative in {"pyside6.abi3.dll", "concrt140.dll", "vcomp140.dll"} or relative.startswith(("msvcp140", "vcruntime140"))
        return relative.endswith(".py") and ("/" not in relative or relative.startswith("support/"))
    if ".dist-info/" in name:
        return not name.endswith("/RECORD")
    if ".data/" in name:
        return ".data/platlib/" in name or ".data/purelib/" in name
    if "/tests/" in name or name.endswith((".pyi", ".h", ".hpp", ".lib", ".pdb")):
        return False
    return True


def unpack(embed, path, selection=None):
    with ZipFile(embed) as archive:
        names = [item for item in archive.infolist() if not item.is_dir() and (not selection or selection(item.filename))]
        for item in names:
            relative = item.filename.replace(".data/purelib/", ".data/platlib/").split(".data/platlib/")[-1]
            output = path / relative
            if not output.resolve().is_relative_to(path.resolve()):
                raise ValueError(f"Invalid ZIP path: {item.filename}")
            output.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(item) as source, output.open("wb") as file:
                shutil.copyfileobj(source, file)


def artwork(path):
    from PIL import Image, ImageDraw

    icon = Image.new("RGBA", (512, 512))
    draw = ImageDraw.Draw(icon)
    draw.rounded_rectangle((18, 18, 494, 494), radius=88, fill="#18212c", outline="#3a536f", width=7)
    draw.rounded_rectangle((105, 124, 407, 388), radius=35, outline="#81b9ff", width=22)
    draw.polygon(((128, 355), (219, 237), (279, 308), (320, 261), (384, 354)), fill="#81b9ff")
    draw.ellipse((302, 172, 351, 221), fill="#e7f2ff")
    icon = icon.resize((256, 256), Image.Resampling.LANCZOS)
    icon.save(path / "icon.png", optimize=True)
    icon.save(BUILD / "icon.ico")


def licenses(path):
    path.mkdir()
    for filename in ("LGPL-3.0-only.txt", "GPL-3.0-only.txt"):
        cached = BUILD / "downloads" / filename
        if not cached.is_file():
            url = f"https://raw.githubusercontent.com/qt/qtbase/v{QT_VERSION}/LICENSES/{filename}"
            with urllib.request.urlopen(url, timeout=20) as response:
                contents = response.read()
            cached.write_bytes(contents)
        shutil.copy2(cached, path)
    shutil.copy2(ROOT / "tools" / "THIRD-PARTY.txt", path)


def launcher(zig, folder):
    resources = BUILD / "launcher.res"
    ico = (BUILD / "icon.ico").read_bytes()
    _, icon_type, count = struct.unpack_from("<HHH", ico)
    group = bytearray(struct.pack("<HHH", 0, icon_type, count))

    def resource(kind, number, data):
        return struct.pack("<IIHHHHIHHII", len(data), 32, 0xFFFF, kind, 0xFFFF, number, 0, 0x1030, 0, 0, 0) + data + bytes((-len(data)) % 4)

    parts = [resource(0, 0, b"")]
    for index in range(count):
        start = 6 + 16 * index
        length, offset = struct.unpack_from("<II", ico, start + 8)
        parts.append(resource(3, index + 1, ico[offset:offset + length]))
        group += ico[start:start + 12] + struct.pack("<H", index + 1)
    parts.append(resource(14, 1, group))
    resources.write_bytes(b"".join(parts))
    settings = os.environ | {
        "ZIG_GLOBAL_CACHE_DIR": str(BUILD / "zig-cache"),
        "ZIG_LOCAL_CACHE_DIR": str(BUILD / "zig-local"),
    }
    subprocess.run([
        zig, "cc", "-target", "x86_64-windows-gnu", "-municode", "-O2", "-s", "-Wl,--subsystem,windows",
        str(ROOT / "tools" / "launcher.c"), str(resources), "-luser32",
        "-o", str(folder / "OriginalPhotoViewer.exe"),
    ], check=True, cwd=BUILD, env=settings)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zig", type=Path, default=BUILD / "toolchain" / "ziglang" / "zig")
    arguments = parser.parse_args()
    wheels = sorted((BUILD / "win-wheels").glob("*.whl"))
    expected = (ROOT / "requirements.lock").read_text(encoding="utf-8").splitlines()
    if len(wheels) != len(expected):
        raise SystemExit("Download the locked Windows wheels before packaging.")
    embed = BUILD / "downloads" / PYTHON_FILE
    if digest(embed) != PYTHON_SHA256:
        raise SystemExit("The CPython archive failed its SHA-256 check.")

    folder = BUILD / "package" / NAME
    if folder.exists():
        shutil.rmtree(folder)
    runtime = folder / "runtime"
    site = runtime / "site-packages"
    runtime.mkdir(parents=True)
    site.mkdir()
    unpack(embed, runtime)
    (runtime / "python313._pth").write_text("python313.zip\n.\nsite-packages\n..\\app\n", encoding="ascii")
    (runtime / "license.txt").rename(runtime / "PYTHON-LICENSE.txt")
    for wheel in wheels:
        unpack(wheel, site, keep)
    for dll in (site / "PySide6").glob("*.dll"):
        if dll.name.startswith(("msvcp140", "concrt140", "vcomp140")):
            shutil.copy2(dll, runtime)
    app = folder / "app"
    shutil.copytree(ROOT / "app", app, ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".DS_Store"))
    artwork(app)
    licenses(folder / "licenses")
    launcher(str(arguments.zig.resolve()), folder)
    text = (ROOT / "README.md").read_text(encoding="utf-8")
    (folder / "README.txt").write_text(text, encoding="utf-8-sig")
    record = {
        "target": "windows-x64", "version": VERSION,
        "runtime": {path.name: digest(path) for path in (embed, *wheels)},
    }
    (BUILD / "package-inputs.json").write_text(json.dumps(record, indent=2), encoding="utf-8")
    output = ROOT / "dist" / (NAME + ".zip")
    partial = output.with_suffix(".zip.tmp")
    output.parent.mkdir(exist_ok=True)
    with ZipFile(partial, "w", compression=ZIP_DEFLATED, compresslevel=6) as archive:
        for path in sorted(folder.rglob("*")):
            if path.is_file():
                archive.write(path, path.relative_to(folder.parent))
    with ZipFile(partial) as archive:
        failed = archive.testzip()
        if failed:
            raise RuntimeError(f"Invalid compressed member: {failed}")
    os.replace(partial, output)
    print(output)
    print(f"{output.stat().st_size} bytes · sha256 {digest(output)}")


if __name__ == "__main__":
    main()
