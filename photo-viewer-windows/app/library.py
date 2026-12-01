from __future__ import annotations

from dataclasses import dataclass, replace
from datetime import datetime
from io import BytesIO
from pathlib import Path
import json
import logging
import os
import re
import tempfile

import exifread


RAW = frozenset(".3fr .arw .cr2 .cr3 .crw .dcr .dng .erf .fff .iiq .kdc .mef .mos .mrw .nef .nrw .orf .pef .raf .raw .rw2 .rwl .sr2 .srf .srw .x3f".split())
HEIF = frozenset({".heic", ".heif", ".hif"})
FORMATS = RAW | HEIF | frozenset(".avif .bmp .gif .jpeg .jpg .png .psb .psd .tif .tiff .webp".split())
NUMBER = re.compile(r"(\d+)")
EXIF_FIELDS = {
    "make": ("Image Make", 271),
    "model": ("Image Model", 272),
    "lens": ("EXIF LensModel", 42036),
    "aperture": ("EXIF FNumber", 33437),
    "shutter": ("EXIF ExposureTime", 33434),
    "iso": ("EXIF ISOSpeedRatings", 34855),
    "focal": ("EXIF FocalLength", 37386),
    "equivalent": ("EXIF FocalLengthIn35mmFilm", 41989),
    "exposure": ("EXIF ExposureBiasValue", 37380),
    "taken": ("EXIF DateTimeOriginal", 36867),
    "offset": ("EXIF OffsetTimeOriginal", 36881),
    "subseconds": ("EXIF SubSecTimeOriginal", 37521),
}
logging.getLogger("exifread").setLevel(logging.ERROR)


def natural_key(value: str):
    return [int(part) if part.isdecimal() else part.casefold() for part in NUMBER.split(value)]


@dataclass(frozen=True, slots=True)
class Photo:
    path: Path
    size: int
    modified: int
    companion: Path | None = None
    burst: str = ""

    @property
    def is_raw(self):
        return self.path.suffix.lower() in RAW

    @property
    def files(self):
        return (self.path, self.companion) if self.companion else (self.path,)


def scan(folder: Path, recursive=False) -> list[Photo]:
    def collect(entries):
        for entry in entries:
            path = Path(entry.path)
            if path.suffix.lower() not in FORMATS or path.name.startswith("."):
                continue
            try:
                if entry.is_file(follow_symlinks=False):
                    stat = entry.stat(follow_symlinks=False)
                    yield Photo(path, stat.st_size, stat.st_mtime_ns)
            except OSError:
                continue

    pending = [folder]
    photos = []
    while pending:
        directory = pending.pop()
        try:
            with os.scandir(directory) as entries:
                entries = list(entries)
        except OSError:
            if directory == folder:
                raise
            continue
        photos.extend(collect(entries))
        if recursive:
            for entry in entries:
                try:
                    if not entry.name.startswith(".") and entry.is_dir(follow_symlinks=False):
                        pending.append(Path(entry.path))
                except OSError:
                    continue
    return sorted(photos, key=lambda photo: (natural_key(photo.path.name), natural_key(str(photo.path.parent))))


def read_exif(path: Path) -> dict:
    tags = {}
    try:
        with path.open("rb") as stream:
            tags = exifread.process_file(stream, details=False, extract_thumbnail=False)
    except (OSError, ValueError, IndexError, TypeError, KeyError, OverflowError):
        pass
    if path.suffix.lower() in RAW and ("Image Model" not in tags or "EXIF DateTimeOriginal" not in tags):
        import rawpy

        try:
            with rawpy.imread(str(path)) as source:
                thumbnail = source.extract_thumb()
            if thumbnail.format == rawpy.ThumbFormat.JPEG:
                embedded = exifread.process_file(BytesIO(thumbnail.data), details=False, extract_thumbnail=False)
                tags = embedded | tags
        except (OSError, ValueError, IndexError, TypeError, KeyError, OverflowError, rawpy.LibRawError):
            pass
    return tags


def camera_fields(photo: Photo) -> dict:
    tags = read_exif(photo.path)
    result = {}
    for name, (tag, _) in EXIF_FIELDS.items():
        value = tags.get(tag)
        if value:
            result[name] = str(value).strip()
    for key, names in (
        ("width", ("EXIF ExifImageWidth", "Image ImageWidth")),
        ("height", ("EXIF ExifImageLength", "Image ImageLength")),
    ):
        result[key] = next((str(tags[name]) for name in names if name in tags), "")
    if photo.is_raw and not all(result.get(k) for k in ("taken", "lens", "iso", "aperture", "focal", "shutter")):
        import rawpy

        try:
            with rawpy.imread(str(photo.path)) as raw:
                other = raw.other
                for key, value in (
                    ("lens", raw.lens.model), ("iso", round(other.iso_speed)), ("aperture", round(other.aperture, 2)),
                    ("shutter", f"{other.shutter_speed:.6g}"), ("focal", round(other.focal_length, 1)),
                    ("taken", other.timestamp.strftime("%Y:%m:%d %H:%M:%S") if other.timestamp and other.timestamp.year > 1970 else ""),
                ):
                    if value and not result.get(key):
                        result[key] = str(value)
        except (OSError, ValueError, rawpy.LibRawError):
            pass
    return result


def capture_time(photo: Photo, fields: dict) -> tuple[float, bool]:
    try:
        value = datetime.strptime(fields["taken"][:19], "%Y:%m:%d %H:%M:%S")
        fraction = fields.get("subseconds", "")
        return (value - datetime(1970, 1, 1)).total_seconds() + (float("0." + fraction) if fraction.isdigit() else 0), True
    except (KeyError, ValueError):
        return photo.modified / 1e9, False


def arrange(photos: list[Photo], order: str, pair: bool, metadata) -> list[Photo]:
    if order == "name" and not pair:
        return photos
    fields = {photo.path: metadata(photo) for photo in photos}
    times = {photo.path: capture_time(photo, fields[photo.path]) for photo in photos}

    def camera(photo):
        data = fields[photo.path]
        return data.get("make", "").casefold(), data.get("model", "").casefold()

    if pair:
        jpegs = {}
        for photo in photos:
            if photo.path.suffix.lower() in {".jpg", ".jpeg"}:
                group = (photo.path.parent, photo.path.stem.casefold())
                jpegs.setdefault(group, []).append(photo)
        pairs = {}
        used = set()
        for photo in photos:
            timestamp, known = times[photo.path]
            if not photo.is_raw or not known or not camera(photo)[1]:
                continue
            for jpeg in jpegs.get((photo.path.parent, photo.path.stem.casefold()), ()):
                jpeg_time, jpeg_known = times[jpeg.path]
                if jpeg.path not in used and jpeg_known and abs(jpeg_time - timestamp) <= 1 and camera(jpeg) == camera(photo):
                    pairs[photo.path] = jpeg.path
                    used.add(jpeg.path)
                    break
        photos = [
            replace(photo, companion=pairs[photo.path]) if photo.path in pairs else photo
            for photo in photos if photo.path not in used
        ]
    if order == "name":
        return photos
    photos = sorted(photos, key=lambda photo: (times[photo.path][0], natural_key(photo.path.name)))
    if order != "burst":
        return photos
    by_camera = {}
    for photo in photos:
        if not times[photo.path][1] or not camera(photo)[1]:
            continue
        by_camera.setdefault((photo.path.parent, camera(photo)), []).append(photo)
    with_burst = {}
    for candidates in by_camera.values():
        group = []
        for photo in candidates:
            if group and times[photo.path][0] - times[group[-1].path][0] > 1:
                if len(group) > 1:
                    with_burst.update((item.path, str(group[0].path)) for item in group)
                group = []
            group.append(photo)
        if len(group) > 1:
            with_burst.update((item.path, str(group[0].path)) for item in group)
    bursts = {}
    for photo in photos:
        if photo.path in with_burst:
            bursts.setdefault(with_burst[photo.path], []).append(photo)
    ordered = []
    for photo in photos:
        key = with_burst.get(photo.path)
        if not key:
            ordered.append(photo)
        elif key in bursts:
            ordered.extend(replace(item, burst=key) for item in bursts.pop(key))
    return ordered


class SessionStore:
    def __init__(self, path: Path):
        self.path = path
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            self.data = data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            self.data = {}
        if not isinstance(self.data.get("marks"), dict):
            self.data["marks"] = {}
        self.undo = []

    @staticmethod
    def key(path):
        return os.path.normcase(str(path))

    def mark_for(self, photo: Photo) -> str:
        marks = self.data["marks"]
        for path in photo.files:
            value = marks.get(self.key(path))
            if value in ("pick", "reject"):
                return value
        return "pending"

    def set_marks(self, photos, state):
        marks = self.data["marks"]
        keys = {self.key(path) for photo in photos for path in photo.files}
        previous = {key: marks.get(key) for key in keys}
        changed = {key: value for key, value in previous.items() if value != (None if state == "pending" else state)}
        if not changed:
            return False
        self._replace_marks({key: None if state == "pending" else state for key in changed})
        self.undo.append(changed)
        self.undo = self.undo[-100:]
        return True

    def undo_mark(self):
        if not self.undo:
            return False
        self._replace_marks(self.undo[-1])
        self.undo.pop()
        return True

    def _replace_marks(self, changes):
        current = self.data["marks"]
        self.data["marks"] = {key: value for key, value in (current | changes).items() if value is not None}
        try:
            self.save()
        except OSError:
            self.data["marks"] = current
            raise

    def save(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        file = tempfile.NamedTemporaryFile(mode="w", dir=self.path.parent, delete=False, encoding="utf-8")
        try:
            with file:
                json.dump(self.data, file, ensure_ascii=False, separators=(",", ":"))
            os.replace(file.name, self.path)
        finally:
            Path(file.name).unlink(missing_ok=True)
