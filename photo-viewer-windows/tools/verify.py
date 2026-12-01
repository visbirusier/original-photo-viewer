from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter, sleep
import json
import os
import platform
import sys

import numpy as np
from PIL import Image
from PySide6.QtCore import QEvent, QPoint, QPointF, Qt
from PySide6.QtGui import QKeyEvent, QMouseEvent, QWheelEvent
from PySide6.QtWidgets import QApplication
import pillow_heif
import rawpy

from canvas import Position
from desktop import Desktop, discard, put_back
from imaging import LOOKS, Look, shrink
from library import SessionStore, arrange, scan
from main import application
from window import Export


def wait(predicate, description, deadline=60):
    until = perf_counter() + deadline
    while perf_counter() < until:
        QApplication.processEvents()
        if predicate():
            return
        sleep(0.005)
    raise AssertionError(description)


def ms():
    return 1000 * perf_counter()


def first_image(window):
    return window.single.bitmap is not None


def physical_pixel(canvas, zoom=1):
    rect = canvas.rect_for()
    assert abs(rect.width() * canvas.devicePixelRatioF() - canvas.bitmap.size[0] * zoom) < 0.1
    assert abs(rect.height() * canvas.devicePixelRatioF() - canvas.bitmap.size[1] * zoom) < 0.1


def cropped_difference(reduced, from_full):
    # Average small patches after aligning image size, to measure color rather than edges.
    a = np.asarray(reduced.resize((32, 32), Image.Resampling.BOX)).astype(np.float32)
    b = np.asarray(from_full.resize((32, 32), Image.Resampling.BOX)).astype(np.float32)
    return round(float(np.abs(a - b).mean()), 3)


def verify_fullscreen(view, other):
    def press(key, modifiers=Qt.KeyboardModifier.NoModifier):
        for event in (QEvent.Type.KeyPress, QEvent.Type.KeyRelease):
            QApplication.sendEvent(view.single, QKeyEvent(event, key, modifiers))

    def move_pointer():
        point = QPointF(75, 75)
        event = QMouseEvent(QEvent.Type.MouseMove, point, view.single.mapToGlobal(point),
                            Qt.MouseButton.NoButton, Qt.MouseButton.NoButton, Qt.KeyboardModifier.NoModifier)
        QApplication.sendEvent(view.single, event)

    def visible():
        return not view.hidden_chrome and view.header.height() > 0 and view.footer.height() > 0

    def immersed():
        return (view.isFullScreen() and view.hidden_chrome and view.header.height() == view.footer.height() == 0
                and view.single.size() == view.centralWidget().size())

    view.activateWindow()
    wait(view.isActiveWindow, "The photo window did not accept keyboard shortcuts")
    elapsed = perf_counter() + 3.3
    wait(lambda: perf_counter() >= elapsed, "Couldn't complete the windowed idle interval", deadline=5)
    assert not view.isFullScreen() and visible(), "Windowed controls changed while idle"
    move_pointer()
    assert visible()

    view.set_zoom(1)
    wait(lambda: view.single.rank == 3, "The original RAW wasn't ready for fullscreen")
    view.single.pan(QPointF(-90, -42))
    position = view.single.position
    press(Qt.Key.Key_F)
    wait(immersed, "F did not open fullscreen and hide the controls", deadline=4)
    assert not other.isFullScreen() and not other.hidden_chrome
    assert view.single.position == position
    physical_pixel(view.single)
    move_pointer()
    elapsed = perf_counter() + 3.3
    wait(lambda: perf_counter() >= elapsed, "Couldn't complete the fullscreen idle interval", deadline=5)
    assert immersed(), "Mouse movement or idle time changed the fullscreen layout"

    press(Qt.Key.Key_F)
    wait(lambda: not view.isFullScreen() and visible(), "F did not restore the windowed controls", deadline=4)
    assert view.single.position == position
    physical_pixel(view.single)

    view.showMaximized()
    press(Qt.Key.Key_F)
    wait(immersed, "F did not open fullscreen from a maximized window", deadline=4)
    press(Qt.Key.Key_I, Qt.KeyboardModifier.ControlModifier)
    wait(lambda: visible() and not view.info_panel.isHidden(), "Fullscreen photo information was inaccessible", deadline=4)
    press(Qt.Key.Key_I, Qt.KeyboardModifier.ControlModifier)
    wait(immersed, "Closing photo information did not restore the fullscreen layout", deadline=4)
    press(Qt.Key.Key_Escape)
    wait(lambda: view.isMaximized() and visible(), "Escape did not restore the maximized window", deadline=4)
    view.showNormal()
    view.set_zoom(0)


def run(app, root, raw_folder, heic_path):
    report = {
        "os": platform.platform(), "qpa": app.platformName(), "libraw": rawpy.libraw_version,
        "libheif": pillow_heif.libheif_version(), "openmp": rawpy.flags["OPENMP"],
    }
    desktop = Desktop(app, root / "state.json", root / "cache")
    app.setQuitOnLastWindowClosed(False)
    filed = root / "中文照片"
    filed.mkdir()
    verify_path = filed / "样片.heic"
    os.link(heic_path, verify_path) if os.name != "nt" else verify_path.write_bytes(heic_path.read_bytes())
    photos = scan(raw_folder)
    assert len(photos) >= 7 and all(photo.is_raw for photo in photos)
    sony = next(photo for photo in photos if photo.path.stem.endswith("6865"))
    started = ms()
    view = desktop.open_paths([sony.path])[0]
    wait(lambda: first_image(view), f"RAW initial image missing: {view.single.message}")
    view.single.grab()
    report["sony_first_painted_ms"] = round(ms() - started, 1)
    assert view.active_path == sony.path
    started = ms()
    view.set_zoom(1)
    wait(lambda: view.single.rank == 3, "RAW original didn't draw")
    view.single.grab()
    physical_pixel(view.single)
    report["sony_100_percent_painted_ms"] = round(ms() - started, 1)
    report["sony_pixels"] = view.single.bitmap.size
    report["qt_dpr"] = view.single.devicePixelRatioF()
    assert view.single.bitmap.size == (7008, 4672) and view.single.bitmap.detail

    start = ms()
    second = desktop.open_paths([verify_path])[0]
    wait(lambda: first_image(second), "HEIC initial image missing")
    second.single.grab()
    report["heic_first_painted_ms"] = round(ms() - start, 1)
    assert second is not view and len(desktop.windows) == 2 and second.active_path == verify_path
    assert view.active_path == sony.path and view.single.position.zoom == 1
    second.set_zoom(1)
    wait(lambda: second.single.rank == 3, "HEIC original didn't draw")
    physical_pixel(second.single)
    report["heic_pixels"] = second.single.bitmap.size
    report["multi_windows"] = True

    view.toggle_info()
    wait(lambda: view.metadata.get("model"), "EXIF didn't appear")
    assert "ILCE-7CM2" in view.info_text.text()
    assert view.metadata.get("shutter") and view.metadata.get("iso")
    view.toggle_info()

    view.set_zoom(0)
    observed = []
    for reverse in (False, True):
        ordered = list(reversed(photos)) if reverse else photos
        view.go_to(ordered[0].path)
        wait(lambda: first_image(view), "Couldn't reset the RAW sequence")
        for photo in ordered[1:]:
            began = ms()
            view.step(-1 if reverse else 1)
            assert view.active_path == photo.path, (view.active_path, photo.path)
            wait(lambda: first_image(view), f"RAW initial frame missing for {photo.path.name}")
            view.single.grab()
            observed.append(ms() - began)
    report["arrow_switch_median_ms"] = round(median(observed), 1)
    report["arrow_switch_max_ms"] = round(max(observed), 1)

    # Use two genuine exposures of the same camera for synchronized detail.
    pair = [photo for photo in photos if "Sony" in photo.path.name][:2]
    view.choose_thumb(view.model.rows[pair[0].path], True, False)
    view.choose_thumb(view.model.rows[pair[1].path], True, False)
    assert list(view.selected_photos()) == pair
    view.toggle_compare()
    assert view.comparison and view.comparison.photos == pair
    began = ms()
    view.set_zoom(1)
    wait(lambda: all(side.rank == 3 for side in view.sides), "Both RAW detail frames must draw")
    for side in view.sides:
        side.grab()
        physical_pixel(side)
    report["compare_100_percent_painted_ms"] = round(ms() - began, 1)
    view.sides[0].pan(QPointF(-100, -70))
    assert view.sides[0].position == view.sides[1].position
    view.toggle_link()
    left = view.sides[0].position
    view.sides[1].pan(QPointF(90, 0))
    assert view.sides[0].position == left
    view.toggle_link()
    view.toggle_ab()
    view.compare_active(0)
    assert view.sides[0].isVisible() and not view.sides[1].isVisible()
    previous = view.comparison.photos[1]
    view.candidate_step(1)
    assert view.comparison.photos[0] == pair[0] and view.comparison.photos[1] != previous
    view.close_compare()
    assert list(view.selected_photos()) == pair
    report["compare_sync_ab_candidate"] = True

    view.go_to(sony.path)
    view.set_mark("pick")
    assert SessionStore(root / "state.json").mark_for(sony) == "pick"
    view.undo_mark()
    assert SessionStore(root / "state.json").mark_for(sony) == "pending"
    view.set_mark("pick", selected=True)
    assert all(SessionStore(root / "state.json").mark_for(photo) == "pick" for photo in pair)
    view.filter.setCurrentIndex(view.filter.findData("pick"))
    assert view.visible == pair
    view.filter.setCurrentIndex(0)

    view.set_zoom(1)
    wait(lambda: view.single.rank == 3, "Single canvas detail missing")
    origin = QPointF(view.single.width() / 2, view.single.height() / 2)
    wheel = QWheelEvent(origin, origin, QPoint(), QPoint(0, 120), Qt.MouseButton.NoButton,
                        Qt.KeyboardModifier.ControlModifier, Qt.ScrollPhase.NoScrollPhase, False)
    QApplication.sendEvent(view.single, wheel)
    assert view.single.position.zoom > 1.0
    verify_fullscreen(view, second)
    report["wheel_zoom_and_fullscreen_shortcuts"] = True

    pipeline = desktop.images.pipeline
    from_full = pipeline.full(sony)
    assert from_full.image.size == (7008, 4672)
    filtered = {}
    for key, (_, strength) in LOOKS.items():
        if not key:
            continue
        look = Look(key, strength)
        preview = pipeline.frame(sony, "fit", look)
        full = pipeline.frame(sony, "full", look)
        diff = cropped_difference(preview.image, shrink(full.image, 2560))
        assert diff < 1.5, (key, diff)
        filtered[key] = diff
    report["filter_fit_full_rgb_mae"] = filtered

    folder = root / "JPEG 导出"
    folder.mkdir()
    sentinel = folder / f"{pair[0].path.stem}.jpg"
    sentinel.write_bytes(b"existing")
    look = Look("fuji-classic-chrome", 45)
    began = ms()
    view.run_export(Export(view.selected_photos(), folder, look))
    view.look = Look("mono-classic", 100)
    wait(lambda: view.exporting is None, "JPEG export did not finish", deadline=100)
    report["selected_export_ms"] = round(ms() - began, 1)
    assert sentinel.read_bytes() == b"existing"
    exported = sorted(path for path in folder.glob("*.jpg") if path != sentinel)
    assert len(exported) == 2 and view.retry_export is None
    for path in exported:
        with Image.open(path) as image:
            assert image.size == (7008, 4672)
            assert image.info.get("icc_profile") and image.getexif().get(272) == "ILCE-7CM2"
            assert image.getexif().get_ifd(34665).get(36867)
            target = next(photo for photo in pair if path.stem.startswith(photo.path.stem))
            assert cropped_difference(image, pipeline.frame(target, "full", look).image) < 1
    report["selected_full_size_exif_export"] = [path.name for path in exported]

    tests = {}
    for photo in photos:
        started = ms()
        result = pipeline.full(photo)
        assert result.image.width >= 3000 and result.image.height >= 3000
        fields = desktop.images.metadata(photo)
        assert fields.get("model") and fields.get("taken"), fields
        tests[photo.path.suffix.lstrip(".") + "-" + photo.path.stem.split("-")[-1]] = {
            "pixels": result.size, "decoded_ms": round(ms() - started, 1), "camera": fields["model"],
        }
    report["raw_samples"] = tests
    report["time_sort_total"] = len(arrange(photos, "time", True, desktop.images.metadata))

    if os.name == "nt" and root.drive == "C:":
        copy = root / "回收站验证.jpg"
        copy.write_bytes(b"recycle scratch")
        try:
            record = discard(copy)
            assert not copy.exists()
            if record[1]:
                put_back(record)
                assert copy.read_bytes() == b"recycle scratch"
                report["windows_recycle_restore"] = True
            else:
                report["windows_recycle_restore"] = "Compatibility layer did not return the recycled item."
        except OSError as error:
            report["windows_recycle_restore"] = str(error)
    return report


if __name__ == "__main__":
    raw_dir, heic, report = map(Path, sys.argv[1:4])
    os.environ["QT_SCALE_FACTOR"] = os.environ.get("PHOTO_VIEWER_VERIFY_SCALE", "2")
    app = application(["verify", "-platform", "offscreen"])
    assert app.platformName() == "offscreen"
    with TemporaryDirectory(prefix="workflow-", dir=report.parent) as work:
        results = run(app, Path(work), raw_dir, heic)
    report.write_text(json.dumps(results, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps(results, indent=2, ensure_ascii=False))
