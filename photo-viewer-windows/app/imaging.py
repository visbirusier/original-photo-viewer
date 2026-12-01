from __future__ import annotations

from collections import OrderedDict
from dataclasses import dataclass
from functools import lru_cache
from io import BytesIO
from pathlib import Path
from threading import Event, Lock
import hashlib
import os
import tempfile

os.environ.setdefault("OMP_NUM_THREADS", "2")

from PIL import Image, ImageCms, ImageFile, ImageFilter, ImageOps, TiffImagePlugin
import pillow_heif
import rawpy

from library import EXIF_FIELDS, Photo, read_exif


FIT_EDGE = 2560
THUMB_EDGE = 244
MAX_PIXELS = 112_000_000
RAW_MAX_PIXELS = 85_000_000
SRGB = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB"))
SRGB_BYTES = SRGB.tobytes()
LUT_PATH = Path(__file__).resolve().parent / "luts"
pillow_heif.register_heif_opener()


LOOKS = {
    "": ("原始色彩", 0),
    "soft-veil": ("柔光 · Soft Veil", 50),
    "kodak-portra-160": ("Portra 160 风格", 50),
    "fuji-pro400h": ("Pro 400H 风格", 50),
    "mono-classic": ("中性黑白 · Mono Classic", 100),
    "fuji-astia-100f": ("Astia 100F 风格", 55),
    "film-cream": ("奶油负片 · Cream Negative", 45),
    "fuji-classic-chrome": ("Classic Chrome 风格", 45),
    "ricoh-positive": ("GR 正片风格", 35),
}
RAW_ORIENTATION = {
    1: Image.Transpose.FLIP_LEFT_RIGHT,
    2: Image.Transpose.FLIP_TOP_BOTTOM,
    3: Image.Transpose.ROTATE_180,
    4: Image.Transpose.TRANSPOSE,
    5: Image.Transpose.ROTATE_90,
    6: Image.Transpose.ROTATE_270,
    7: Image.Transpose.TRANSVERSE,
}


@dataclass(frozen=True, slots=True)
class Look:
    name: str = ""
    strength: int = 0


@dataclass(frozen=True, slots=True)
class Frame:
    image: Image.Image
    size: tuple[int, int]
    developed: bool = True


def to_srgb(image):
    profile = image.info.get("icc_profile")
    source = image
    mask = None
    if image.mode in ("LA", "RGBA", "PA") or "transparency" in image.info:
        alpha = image.convert("RGBA")
        mask = alpha.getchannel("A")
        source = alpha.convert("RGB")
    if profile:
        try:
            source = ImageCms.profileToProfile(source, BytesIO(profile), SRGB, outputMode="RGB")
        except (ImageCms.PyCMSError, OSError, ValueError):
            source = source.convert("RGB")
    elif image.mode in ("I;16", "I;16L", "I;16B"):
        source = image.point(lambda sample: sample * (1 / 257)).convert("L").convert("RGB")
    else:
        source = source.convert("RGB")
    if mask is not None:
        white = Image.new("RGB", source.size, "white")
        white.paste(source, mask=mask)
        return white
    return source


def shrink(image: Image.Image, edge: int):
    if max(image.size) <= edge:
        return image
    ratio = edge / max(image.size)
    size = tuple(max(1, int(length * ratio + 0.5)) for length in image.size)
    return image.resize(size, Image.Resampling.LANCZOS, reducing_gap=2.0)


def raw_full(photo: Photo):
    with rawpy.imread(str(photo.path)) as raw:
        sizes = raw.sizes
        if sizes.width * sizes.height > RAW_MAX_PIXELS:
            raise ValueError("这张 RAW 超过全尺寸解码上限。")
        pattern = raw.raw_pattern
        is_xtrans = pattern is not None and pattern.shape == (6, 6)
        pixels = raw.postprocess(
            use_camera_wb=True,
            output_color=rawpy.ColorSpace.sRGB,
            output_bps=8,
            # LibRaw uses its one-pass X-Trans interpolation when quality is PPG.
            demosaic_algorithm=rawpy.DemosaicAlgorithm.PPG if is_xtrans else rawpy.DemosaicAlgorithm.AHD,
            user_flip=0,
        )
        if pixels.ndim == 3 and pixels.shape[2] not in (3,):
            pixels = pixels[:, :, :3].copy()
        image = Image.fromarray(pixels).convert("RGB")
        crop = active_area(sizes)
        if crop and image.size == (sizes.width, sizes.height):
            image = image.crop(crop)
        if sizes.flip in RAW_ORIENTATION:
            image = image.transpose(RAW_ORIENTATION[sizes.flip])
        return Frame(image, image.size)


def active_area(sizes):
    left = sizes.crop_left_margin - sizes.left_margin
    top = sizes.crop_top_margin - sizes.top_margin
    right, bottom = left + sizes.crop_width, top + sizes.crop_height
    if 0 <= left < right <= sizes.width and 0 <= top < bottom <= sizes.height:
        return left, top, right, bottom
    return None


def raw_preview(photo: Photo, edge):
    with rawpy.imread(str(photo.path)) as raw:
        thumbnail = raw.extract_thumb()
        sizes = raw.sizes
        crop = active_area(sizes)
        dimensions = (crop[2] - crop[0], crop[3] - crop[1]) if crop else (sizes.iwidth, sizes.iheight)
        if sizes.flip & 4:
            dimensions = dimensions[::-1]
        operation = RAW_ORIENTATION.get(sizes.flip)
        if thumbnail.format == rawpy.ThumbFormat.JPEG:
            with Image.open(BytesIO(thumbnail.data)) as jpeg:
                jpeg.draft("RGB", (edge, edge))
                if jpeg.getexif().get(274, 1) != 1:
                    image = to_srgb(ImageOps.exif_transpose(jpeg))
                    operation = None
                else:
                    image = to_srgb(jpeg)
        else:
            image = Image.fromarray(thumbnail.data).convert("RGB")
        if operation is not None:
            image = image.transpose(operation)
        return Frame(shrink(image, edge), dimensions, False)


def raster_frame(photo: Photo, edge=None):
    if photo.path.suffix.lower() in {".psd", ".psb"}:
        from psd_tools import PSDImage

        psd = PSDImage.open(photo.path)
        if psd.width * psd.height > MAX_PIXELS:
            raise ValueError("Photoshop 合成图超过解码上限。")
        if not psd.has_preview():
            raise ValueError("此 Photoshop 文件没有合成预览。请在 Photoshop 中启用最大兼容性后保存。")
        image = psd.topil()
        if image is None:
            raise ValueError("无法读取此 Photoshop 文件的合成预览。")
        image = to_srgb(image)
        return Frame(shrink(image, edge) if edge else image, image.size)

    with Image.open(photo.path) as source:
        size = source.size
        orientation = source.getexif().get(274, 1)
        if orientation in (5, 6, 7, 8):
            size = size[::-1]
        if edge and source.format == "JPEG":
            ratio = min(1.0, edge / max(source.size))
            source.draft("RGB", tuple(max(1, int(n * ratio)) for n in source.size))
        if source.width * source.height > MAX_PIXELS:
            raise ValueError("这张照片超过解码上限。")
        image = to_srgb(ImageOps.exif_transpose(source))
        return Frame(shrink(image, edge) if edge else image, size)


@lru_cache(maxsize=8)
def load_lut(name):
    size = None
    entries = []
    for line in (LUT_PATH / f"{name}.cube").read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if not parts or parts[0].startswith("#"):
            continue
        if parts[0] == "LUT_3D_SIZE":
            size = int(parts[1])
        elif parts[0][0].isdigit() or parts[0][0] in ".-+":
            entries.extend(float(value) for value in parts)
    if not size:
        raise ValueError("滤镜文件缺少颜色表。")
    return ImageFilter.Color3DLUT(size, entries)


def apply_look(image, look: Look):
    if not look.name or look.strength <= 0:
        return image
    changed = image.filter(load_lut(look.name))
    if look.strength >= 100:
        return changed
    return Image.blend(image, changed, look.strength / 100)


class ImageCache:
    def __init__(self, budget):
        self.budget = budget
        self.used = 0
        self.entries = OrderedDict()
        self.lock = Lock()

    def get(self, key):
        with self.lock:
            result = self.entries.get(key)
            if result:
                self.entries.move_to_end(key)
                return result[0]
        return None

    def put(self, key, frame):
        weight = frame.image.width * frame.image.height * 4
        if weight > self.budget:
            return
        with self.lock:
            existing = self.entries.pop(key, None)
            if existing:
                self.used -= existing[1]
            self.entries[key] = (frame, weight)
            self.used += weight
            while self.used > self.budget:
                _, (_, old_weight) = self.entries.popitem(last=False)
                self.used -= old_weight


class Pipeline:
    def __init__(self, disk: Path):
        self.disk = disk
        self.full_cache = ImageCache(480 * 1024**2)
        self.preview_cache = ImageCache(176 * 1024**2)

    def prune(self, budget=1024**3):
        try:
            files = sorted(((path.stat().st_mtime, path.stat().st_size, path) for path in self.disk.glob("*.webp")), reverse=True)
            total = 0
            for _, size, path in files:
                total += size
                if total > budget:
                    path.unlink(missing_ok=True)
        except OSError:
            pass

    def full(self, photo):
        token = (photo.path, photo.size, photo.modified)
        result = self.full_cache.get(token)
        if result is None:
            result = raw_full(photo) if photo.is_raw else raster_frame(photo)
            self.full_cache.put(token, result)
        return result

    def _disk_path(self, photo):
        token = f"v3\0{rawpy.libraw_version}\0{photo.path}\0{photo.size}\0{photo.modified}"
        return self.disk / (hashlib.sha256(token.encode("utf-8", "surrogatepass")).hexdigest() + ".webp")

    def _read_disk(self, photo):
        path = self._disk_path(photo)
        try:
            with Image.open(path) as image:
                # The EXIF image dimensions describe the full source, not the cached bitmap.
                tags = image.getexif()
                size = (tags.get(256, image.width), tags.get(257, image.height))
                return Frame(image.convert("RGB"), size)
        except (OSError, ValueError, SyntaxError):
            return None

    def _save_disk(self, photo, frame):
        temp = None
        try:
            self.disk.mkdir(parents=True, exist_ok=True)
            tags = Image.Exif()
            tags[256], tags[257] = frame.size
            with tempfile.NamedTemporaryFile(dir=self.disk, delete=False) as file:
                temp = Path(file.name)
                frame.image.save(file, "WEBP", lossless=True, method=0, exif=tags)
            os.replace(temp, self._disk_path(photo))
        except (OSError, ValueError):
            pass
        finally:
            if temp:
                temp.unlink(missing_ok=True)

    def frame(self, photo: Photo, stage: str, look=Look()):
        if stage == "full":
            base = self.full(photo)
        else:
            token = (photo.path, photo.size, photo.modified)
            cache = self.preview_cache
            key = (*token, stage)
            base = cache.get(key)
            if base is None:
                fit = cache.get((*token, "fit"))
                if fit is None:
                    fit = self._read_disk(photo)
                if stage == "thumb" and fit:
                    base = Frame(shrink(fit.image, THUMB_EDGE), fit.size, fit.developed)
                elif fit:
                    base = fit
                elif stage == "thumb":
                    base = raw_preview(photo, THUMB_EDGE) if photo.is_raw else raster_frame(photo, THUMB_EDGE)
                elif stage == "quick" and photo.is_raw:
                    base = raw_preview(photo, FIT_EDGE)
                elif photo.is_raw:
                    full = self.full(photo)
                    base = Frame(shrink(full.image, FIT_EDGE), full.size)
                else:
                    base = raster_frame(photo, FIT_EDGE)
                cache.put(key, base)
                if stage == "fit" and fit is None:
                    self._save_disk(photo, base)
            if stage == "quick" and not base.developed:
                base = cache.get((*token, "fit")) or base
        return Frame(apply_look(base.image, look), base.size) if look.name and look.strength and base.developed else base


def export_tags(photo, size):
    tags = read_exif(photo.path)
    root = Image.Exif()
    camera = {}
    for key, (tag, number) in EXIF_FIELDS.items():
        if tag not in tags:
            continue
        value = tags[tag].values
        if isinstance(value, list):
            value = value[0] if value else None
        if hasattr(value, "num") and hasattr(value, "den") and value.den:
            value = TiffImagePlugin.IFDRational(value.num, value.den)
        if isinstance(value, (int, str, TiffImagePlugin.IFDRational)) and value != "":
            (root if key in {"make", "model"} else camera)[number] = value
    root[274] = 1
    camera.update({40961: 1, 40962: size[0], 40963: size[1]})
    root[34665] = camera
    return root


def write_jpeg(pipeline: Pipeline, photo: Photo, folder: Path, look: Look, cancel: Event):
    frame = pipeline.frame(photo, "full", look)
    if cancel.is_set():
        return None
    temp = None
    try:
        with tempfile.NamedTemporaryFile(dir=folder, prefix=".original-photo-", delete=False) as file:
            temp = Path(file.name)
            frame.image.save(
                file, "JPEG", quality=95, subsampling=0,
                icc_profile=SRGB_BYTES, exif=export_tags(photo, frame.size),
            )
        if cancel.is_set():
            return None
        for number in range(1, 10_001):
            suffix = "" if number == 1 else f" ({number})"
            output = folder / f"{photo.path.stem}{suffix}.jpg"
            try:
                if os.name == "nt":
                    os.rename(temp, output)
                else:
                    os.link(temp, output)
                return output
            except FileExistsError:
                continue
        raise OSError("同名文件过多。")
    finally:
        if temp:
            temp.unlink(missing_ok=True)
