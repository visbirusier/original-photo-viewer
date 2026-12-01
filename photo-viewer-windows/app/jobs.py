from collections import OrderedDict
from dataclasses import dataclass

from PySide6.QtCore import QObject, QRunnable, QThreadPool, QTimer, Signal
from PySide6.QtGui import QImage

from imaging import Look, Pipeline
from library import camera_fields


class TaskSignals(QObject):
    result = Signal(object, object, object)


class Task(QRunnable):
    def __init__(self, function, needed):
        super().__init__()
        self.function = function
        self.needed = needed
        self.signals = TaskSignals()

    def run(self):
        value = None
        error = None
        try:
            if not self.needed or self.needed():
                value = self.function()
            else:
                error = Stale()
        except Exception as exception:
            error = exception
        self.signals.result.emit(self, value, error)


class Stale(Exception):
    pass


@dataclass(frozen=True)
class DisplayFrame:
    image: QImage
    size: tuple[int, int]
    developed: bool
    detail: bool


def to_display(frame, stage):
    image = frame.image
    # An aligned stride prevents unaligned reads when Qt paints RGB888.
    stride = ((image.width * 3 + 3) // 4) * 4
    data = image.tobytes("raw", "RGB", stride)
    bitmap = QImage(data, image.width, image.height, stride, QImage.Format.Format_RGB888).copy()
    if bitmap.isNull():
        raise MemoryError("无法分配照片显示内存。")
    return DisplayFrame(bitmap, frame.size, frame.developed, stage == "full")


class ImageService(QObject):
    progress = Signal(object, object)

    def __init__(self, disk):
        super().__init__()
        self.pipeline = Pipeline(disk)
        self.pools = {}
        for key, workers in (("quick", 2), ("detail", 1), ("thumb", 1), ("meta", 2), ("export", 1), ("files", 1)):
            pool = QThreadPool(self)
            pool.setMaxThreadCount(workers)
            self.pools[key] = pool
        self.tasks = {}
        self.pending = {}
        self.display = OrderedDict()
        self.display_bytes = 0
        self.metadata_cache = OrderedDict()
        self.run("files", self.pipeline.prune)

    def run(self, lane, function, callback=None, priority=0, needed=None):
        task = Task(function, needed)
        self.tasks[task] = callback
        task.signals.result.connect(self._finished)
        self.pools[lane].start(task, priority)

    def _finished(self, task, result, error):
        callback = self.tasks.pop(task, None)
        if callback:
            callback(result, error)

    def metadata(self, photo):
        key = (photo.path, photo.size, photo.modified)
        # Metadata callers can use independent worker threads.
        result = self.metadata_cache.get(key)
        if result is None:
            result = camera_fields(photo)
            self.metadata_cache[key] = result
            if len(self.metadata_cache) > 25_000:
                self.metadata_cache.popitem(last=False)
        return result

    def request(self, photo, stage, look=Look(), callback=None, priority=0, wanted=None):
        key = (photo.path, photo.size, photo.modified, stage, look)
        item = (callback, wanted)
        if key in self.display:
            result = self.display[key]
            self.display.move_to_end(key)
            if callback:
                QTimer.singleShot(0, lambda: callback(result, None) if not wanted or wanted() else None)
            return
        if key in self.pending:
            callbacks, old_priority = self.pending[key]
            callbacks.append(item)
            if old_priority < priority:
                self.pending[key] = (callbacks, priority)
            return
        callbacks = [item]
        self.pending[key] = (callbacks, priority)
        if stage == "full" or (stage == "fit" and photo.is_raw):
            lane = "detail"
        else:
            lane = "thumb" if stage == "thumb" else "quick"

        def load():
            try:
                frame = self.pipeline.frame(photo, stage, look)
            except Exception:
                if stage != "thumb" or not photo.is_raw:
                    raise
                frame = self.pipeline.frame(photo, "fit")
            return to_display(frame, stage)

        def done(result, error):
            entries, next_priority = self.pending.pop(key)
            if result and stage != "full" and not (stage == "quick" and not result.developed):
                self.display[key] = result
                self.display_bytes += result.image.sizeInBytes()
                while self.display_bytes > 176 * 1024**2 and self.display:
                    _, old = self.display.popitem(last=False)
                    self.display_bytes -= old.image.sizeInBytes()
            for listener, valid in entries:
                if valid and not valid():
                    continue
                if isinstance(error, Stale):
                    self.request(photo, stage, look, listener, next_priority, valid)
                elif listener:
                    listener(result, error)

        self.run(lane, load, done, priority, lambda: any(not active or active() for _, active in callbacks))
