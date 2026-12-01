from dataclasses import dataclass
from math import exp, isclose

from PySide6.QtCore import QEvent, QPointF, QRectF, QSize, Qt, Signal
from PySide6.QtGui import QColor, QFont, QPainter
from PySide6.QtWidgets import QWidget


@dataclass(frozen=True)
class Position:
    zoom: float = 0
    x: float = 0.5
    y: float = 0.5


def clamp(value, low, high):
    return max(low, min(high, value))


class PhotoCanvas(QWidget):
    moved = Signal(object, object)
    activated = Signal()
    toggleZoom = Signal()

    def __init__(self):
        super().__init__()
        self.setMinimumSize(120, 120)
        self.setMouseTracking(True)
        self.setAttribute(Qt.WidgetAttribute.WA_OpaquePaintEvent)
        self.grabGesture(Qt.GestureType.PinchGesture)
        self.bitmap = None
        self.position = Position()
        self.message = ""
        self.title = ""
        self.active = False
        self.pointer = None

    def sizeHint(self):
        return QSize(700, 480)

    def load(self, bitmap):
        self.bitmap = bitmap
        self.update()

    def set_position(self, position, emit=False):
        if not position.zoom:
            position = Position()
        else:
            position = Position(clamp(position.zoom, 0.01, 4), clamp(position.x, 0, 1), clamp(position.y, 0, 1))
        if position != self.position:
            self.position = position
            self.update()
            if emit:
                self.moved.emit(self, position)

    def fit_scale(self):
        if not self.bitmap:
            return 1.0
        w, h = self.photo_size()
        return min(self.width() * self.devicePixelRatioF() / w, self.height() * self.devicePixelRatioF() / h, 1.0)

    def photo_size(self):
        if not self.bitmap.developed:
            # Embedded previews may have a different crop than the sensor.
            return self.bitmap.image.width(), self.bitmap.image.height()
        return self.bitmap.size

    def rect_for(self, position=None):
        position = position or self.position
        if not self.bitmap:
            return QRectF()
        dpr = self.devicePixelRatioF()
        scale = (position.zoom or self.fit_scale()) / dpr
        native_w, native_h = self.photo_size()
        w, h = native_w * scale, native_h * scale

        def start(span, extent, center):
            if extent <= span:
                return (span - extent) / 2
            return clamp(span / 2 - center * extent, span - extent, 0)

        return QRectF(
            round(start(self.width(), w, position.x) * dpr) / dpr,
            round(start(self.height(), h, position.y) * dpr) / dpr, w, h,
        )

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.fillRect(self.rect(), QColor("#0f1012"))
        if self.bitmap:
            smooth = not (self.bitmap.detail and isclose(self.position.zoom, 1.0))
            painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform, smooth)
            painter.drawImage(self.rect_for(), self.bitmap.image)
        if self.title:
            height = 32
            painter.fillRect(0, 0, self.width(), height, QColor(14, 15, 18, 230))
            painter.setPen(QColor("#f0f2f5"))
            font = QFont(painter.font())
            font.setBold(self.active)
            painter.setFont(font)
            label = painter.fontMetrics().elidedText(self.title, Qt.TextElideMode.ElideMiddle, max(25, self.width() - 22))
            painter.drawText(11, 0, self.width() - 22, height, Qt.AlignmentFlag.AlignVCenter, label)
            if self.active:
                painter.fillRect(0, 0, self.width(), 2, QColor("#72aeff"))
        if self.message:
            painter.setPen(QColor("#eef1f7"))
            if self.bitmap:
                painter.fillRect(0, self.height() - 26, self.width(), 26, QColor(14, 15, 18, 220))
                painter.drawText(0, self.height() - 26, self.width(), 26, Qt.AlignmentFlag.AlignCenter, self.message)
            else:
                painter.drawText(self.rect().adjusted(28, 35, -28, -20), Qt.AlignmentFlag.AlignCenter | Qt.TextFlag.TextWordWrap, self.message)
        painter.end()

    def pan(self, delta):
        if not self.bitmap or not self.position.zoom:
            return
        rect = self.rect_for()
        vw, vh = self.width(), self.height()
        x = (vw / 2 - rect.left() - delta.x()) / rect.width() if rect.width() > vw else self.position.x
        y = (vh / 2 - rect.top() - delta.y()) / rect.height() if rect.height() > vh else self.position.y
        if rect.width() > vw:
            x = clamp(x, vw / (2 * rect.width()), 1 - vw / (2 * rect.width()))
        if rect.height() > vh:
            y = clamp(y, vh / (2 * rect.height()), 1 - vh / (2 * rect.height()))
        self.set_position(Position(self.position.zoom, x, y), emit=True)

    def zoom_by(self, multiplier, anchor):
        if not self.bitmap:
            return
        fit = self.fit_scale()
        old = self.rect_for()
        zoom = clamp((self.position.zoom or fit) * multiplier, min(fit, self.position.zoom or fit), 4.0)
        if multiplier < 1 and zoom <= fit * 1.025:
            self.set_position(Position(), emit=True)
            return
        w, h = self.photo_size()
        scale = zoom / self.devicePixelRatioF()
        x = clamp((anchor.x() - old.left()) / old.width(), 0, 1) + (self.width() / 2 - anchor.x()) / (w * scale)
        y = clamp((anchor.y() - old.top()) / old.height(), 0, 1) + (self.height() / 2 - anchor.y()) / (h * scale)
        self.set_position(Position(zoom, x, y), emit=True)

    def mousePressEvent(self, event):
        if event.button() == Qt.MouseButton.LeftButton:
            self.activated.emit()
            self.pointer = event.position()
            if self.position.zoom and self.bitmap:
                self.setCursor(Qt.CursorShape.ClosedHandCursor)
            event.accept()

    def mouseMoveEvent(self, event):
        if self.pointer is not None and event.buttons() & Qt.MouseButton.LeftButton:
            delta = event.position() - self.pointer
            self.pointer = event.position()
            self.pan(delta)

    def mouseReleaseEvent(self, event):
        self.pointer = None
        self.unsetCursor()

    def mouseDoubleClickEvent(self, event):
        if event.button() == Qt.MouseButton.LeftButton:
            self.toggleZoom.emit()
            event.accept()

    def wheelEvent(self, event):
        if event.modifiers() & Qt.KeyboardModifier.ControlModifier:
            delta = event.angleDelta().y() or event.pixelDelta().y() * 3
            self.zoom_by(exp(delta / 500), event.position())
            event.accept()
        elif self.position.zoom:
            delta = event.pixelDelta()
            self.pan(QPointF(delta) if not delta.isNull() else QPointF(event.angleDelta()) / 3)
            event.accept()
        else:
            event.ignore()

    def event(self, event):
        if event.type() == QEvent.Type.NativeGesture and event.gestureType() == Qt.NativeGestureType.ZoomNativeGesture:
            self.zoom_by(exp(event.value()), event.position())
            return True
        if event.type() == QEvent.Type.Gesture:
            pinch = event.gesture(Qt.GestureType.PinchGesture)
            if pinch and pinch.lastScaleFactor() > 0:
                self.zoom_by(pinch.scaleFactor() / pinch.lastScaleFactor(), pinch.centerPoint())
                return True
        return super().event(event)
