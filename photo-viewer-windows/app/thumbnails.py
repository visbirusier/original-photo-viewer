from collections import OrderedDict

from PySide6.QtCore import QAbstractListModel, QModelIndex, QRect, QRectF, QSize, Qt, Signal
from PySide6.QtGui import QColor, QPainter, QPen
from PySide6.QtWidgets import QListView, QStyledItemDelegate


PHOTO_ROLE = Qt.ItemDataRole.UserRole + 1


class PhotoList(QAbstractListModel):
    def __init__(self, window):
        super().__init__(window)
        self.window = window
        self.photos = []
        self.rows = {}
        self.burst_labels = {}
        self.images = OrderedDict()
        self.requested = set()

    def reset(self, photos):
        self.beginResetModel()
        self.photos = photos
        self.rows = {photo.path: row for row, photo in enumerate(photos)}
        self.burst_labels.clear()
        groups = {}
        for photo in photos:
            if photo.burst:
                groups.setdefault(photo.burst, []).append(photo)
        for group in groups.values():
            for index, photo in enumerate(group, start=1):
                self.burst_labels[photo.path] = f"{index}/{len(group)}"
        self.endResetModel()

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.photos)

    def data(self, index, role=Qt.ItemDataRole.DisplayRole):
        if not index.isValid() or not 0 <= index.row() < len(self.photos):
            return None
        photo = self.photos[index.row()]
        if role == PHOTO_ROLE:
            return photo
        if role == Qt.ItemDataRole.DisplayRole:
            return photo.path.name
        if role == Qt.ItemDataRole.ToolTipRole:
            return "\n".join(str(path) for path in photo.files)
        return None

    def refresh(self, paths=None):
        if paths is None and self.photos:
            self.dataChanged.emit(self.index(0), self.index(len(self.photos) - 1), [])
        elif paths:
            for path in paths:
                row = self.rows.get(path)
                if row is not None:
                    index = self.index(row)
                    self.dataChanged.emit(index, index, [])

    def thumbnail(self, photo):
        key = photo.path, photo.size, photo.modified
        if key in self.images:
            self.images.move_to_end(key)
            return self.images[key]
        if key not in self.requested:
            self.requested.add(key)

            def ready(result, error):
                self.requested.discard(key)
                if self.window.closed:
                    return
                self.images[key] = result.image if result else None
                if len(self.images) > 360:
                    self.images.popitem(last=False)
                self.refresh([photo.path])

            self.window.manager.images.request(photo, "thumb", callback=ready, wanted=lambda: not self.window.closed)
        return None


class ThumbnailCell(QStyledItemDelegate):
    def __init__(self, view, grid):
        super().__init__(view)
        self.cell = QSize(168, 135) if grid else QSize(115, 92)

    def sizeHint(self, option, index):
        return self.cell

    @staticmethod
    def checkbox(rect):
        return QRect(rect.right() - 24, rect.top() + 8, 17, 17)

    def paint(self, painter, option, index):
        model = index.model()
        photo = index.data(PHOTO_ROLE)
        if not photo:
            return
        window = model.window
        active = window.active_path == photo.path
        checked = photo.path in window.checked
        rect = option.rect.adjusted(3, 3, -3, -3)
        painter.save()
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setPen(QPen(QColor("#77adff" if active else "#444951"), 2 if active else 1))
        painter.setBrush(QColor("#243650" if checked else "#21242a"))
        painter.drawRoundedRect(rect, 5, 5)
        image = model.thumbnail(photo)
        area = rect.adjusted(5, 5, -5, -23)
        if image:
            zoom = min(area.width() / image.width(), area.height() / image.height())
            width, height = image.width() * zoom, image.height() * zoom
            painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform)
            painter.drawImage(QRectF(area.center().x() - width / 2, area.center().y() - height / 2, width, height), image)

        box = self.checkbox(option.rect)
        painter.setPen(QPen(QColor("#a8b5c7"), 1))
        painter.setBrush(QColor("#3f83dc" if checked else "#171a20"))
        painter.drawRoundedRect(box, 3, 3)
        if checked:
            painter.setPen(QPen(QColor("#ffffff"), 2))
            painter.drawLine(box.left() + 4, box.top() + 8, box.left() + 7, box.top() + 11)
            painter.drawLine(box.left() + 7, box.top() + 11, box.left() + 12, box.top() + 5)

        mark = window.manager.store.mark_for(photo)
        if mark != "pending":
            painter.setPen(Qt.PenStyle.NoPen)
            painter.setBrush(QColor("#50bf91" if mark == "pick" else "#e8797d"))
            painter.drawEllipse(rect.left() + 7, rect.top() + 7, 9, 9)
        group = model.burst_labels.get(photo.path) or ("RAW＋" if photo.companion else "")
        if group:
            painter.setPen(QColor("#eff2f8"))
            badge = QRect(rect.left() + 6, area.bottom() - 17, 42, 17)
            painter.fillRect(badge, QColor("#22262f"))
            painter.drawText(badge, Qt.AlignmentFlag.AlignCenter, group)

        painter.setPen(QColor("#e3e7ef"))
        name = painter.fontMetrics().elidedText(photo.path.name, Qt.TextElideMode.ElideMiddle, rect.width() - 10)
        painter.drawText(rect.adjusted(4, rect.height() - 21, -4, -1), Qt.AlignmentFlag.AlignCenter, name)
        painter.restore()


class ThumbnailView(QListView):
    chosen = Signal(int, bool, bool)
    opened = Signal(int)

    def __init__(self, model, grid=False):
        super().__init__()
        self.grid = grid
        self.setModel(model)
        cell = ThumbnailCell(self, grid)
        self.setItemDelegate(cell)
        self.setViewMode(QListView.ViewMode.IconMode)
        self.setMovement(QListView.Movement.Static)
        self.setResizeMode(QListView.ResizeMode.Adjust)
        self.setFlow(QListView.Flow.LeftToRight)
        self.setWrapping(grid)
        self.setGridSize(cell.cell)
        self.setUniformItemSizes(True)
        self.setLayoutMode(QListView.LayoutMode.Batched)
        self.setBatchSize(256)
        self.setSelectionMode(QListView.SelectionMode.NoSelection)
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.setHorizontalScrollMode(QListView.ScrollMode.ScrollPerPixel)
        self.setVerticalScrollMode(QListView.ScrollMode.ScrollPerPixel)
        self.setMouseTracking(True)
        self.viewport().setMouseTracking(True)
        if not grid:
            self.setFixedHeight(108)
            self.setVerticalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)

    def mousePressEvent(self, event):
        index = self.indexAt(event.position().toPoint())
        if event.button() == Qt.MouseButton.LeftButton and index.isValid():
            box = self.itemDelegate().checkbox(self.visualRect(index))
            toggle = bool(event.modifiers() & Qt.KeyboardModifier.ControlModifier) or box.contains(event.position().toPoint())
            span = bool(event.modifiers() & Qt.KeyboardModifier.ShiftModifier)
            self.chosen.emit(index.row(), toggle, span)
            event.accept()
            return
        super().mousePressEvent(event)

    def mouseDoubleClickEvent(self, event):
        index = self.indexAt(event.position().toPoint())
        if event.button() == Qt.MouseButton.LeftButton and index.isValid():
            self.opened.emit(index.row())
            event.accept()
            return
        super().mouseDoubleClickEvent(event)

    def wheelEvent(self, event):
        if not self.grid:
            value = event.pixelDelta().x() or event.pixelDelta().y() or event.angleDelta().x() or event.angleDelta().y()
            bar = self.horizontalScrollBar()
            bar.setValue(bar.value() - value)
            event.accept()
            return
        super().wheelEvent(event)
