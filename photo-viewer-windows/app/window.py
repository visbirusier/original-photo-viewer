from __future__ import annotations

from dataclasses import dataclass, field
from fractions import Fraction
from pathlib import Path
from threading import Event
import os

from PySide6.QtCore import QDir, QEasingCurve, QEvent, QParallelAnimationGroup, QPropertyAnimation, QTimer, Qt
from PySide6.QtGui import QAction, QKeySequence, QShortcut
from PySide6.QtWidgets import (
    QAbstractItemView, QComboBox, QFileDialog, QFrame, QGraphicsOpacityEffect, QHBoxLayout, QLabel,
    QMainWindow, QMenuBar, QMessageBox, QPushButton, QSizePolicy, QSlider, QStackedWidget, QVBoxLayout, QWidget,
)

from canvas import PhotoCanvas, Position
from desktop import choose_folders, discard, put_back
from imaging import LOOKS, Look, write_jpeg
from library import arrange, scan
from thumbnails import PhotoList, ThumbnailView


MARKS = {"pick": "保留", "pending": "待定", "reject": "淘汰"}


@dataclass
class Comparison:
    photos: list
    candidates: list
    positions: list = field(default_factory=lambda: [Position(), Position()])
    active: int = 1
    linked: bool = True
    offset: tuple = (0, 0)
    ab: bool = False


@dataclass(frozen=True)
class Export:
    photos: tuple
    folder: Path
    look: Look


class Viewer(QMainWindow):
    def __init__(self, manager, folder, recursive):
        super().__init__()
        self.manager = manager
        self.folder = folder
        self.recursive = recursive
        self.closed = False
        self.request_id = 0
        self.info_id = 0
        self.base = []
        self.visible = []
        self.by_path = {}
        self.active_path = None
        self.checked = set()
        self.anchor = None
        self.comparison = None
        self.grid_mode = False
        self.single_position = Position()
        self.look = Look()
        self.exporting = None
        self.retry_export = None
        self.metadata = {}
        self.was_maximized = False
        self.hidden_chrome = False
        self.animations = None
        self.shortcuts = []
        self.setAcceptDrops(True)
        self.setWindowTitle("原片快览")
        self.setMinimumSize(730, 420)
        self.resize(1160, 770)
        self.build_ui()
        self.single.message = "打开或拖入照片文件夹"
        self.look_timer = QTimer(self, interval=95, singleShot=True)
        self.look_timer.timeout.connect(self.refresh_look)
        self.prefetch_timer = QTimer(self, interval=160, singleShot=True)
        self.prefetch_timer.timeout.connect(self.preload_neighbors)
        self.manager.images.progress.connect(self.export_progress)
        self.update_actions()

    @staticmethod
    def button(text, handler):
        button = QPushButton(text)
        button.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        button.clicked.connect(handler)
        return button

    @staticmethod
    def label(text=""):
        label = QLabel(text)
        label.setTextFormat(Qt.TextFormat.PlainText)
        return label

    def bind(self, key, callback, repeat=False):
        shortcut = QShortcut(QKeySequence(key), self)
        shortcut.setAutoRepeat(repeat)
        shortcut.activated.connect(callback)
        self.shortcuts.append(shortcut)

    def menu_action(self, menu, name, callback, key=None, check=None):
        action = QAction(name, self)
        if key:
            action.setShortcut(QKeySequence(key))
        if check is not None:
            action.setCheckable(True)
            action.setChecked(check)
        action.triggered.connect(callback)
        menu.addAction(action)
        return action

    def build_ui(self):
        root = QWidget()
        body = QVBoxLayout(root)
        body.setContentsMargins(0, 0, 0, 0)
        body.setSpacing(0)
        self.setCentralWidget(root)

        self.header = QFrame()
        self.header.setObjectName("chrome")
        header = QVBoxLayout(self.header)
        header.setSpacing(0)
        header.setContentsMargins(0, 0, 0, 0)
        menus = QMenuBar()
        menus.setNativeMenuBar(False)
        header.addWidget(menus)
        file = menus.addMenu("文件")
        self.menu_action(file, "打开文件夹…", self.open_folder, "Ctrl+O")
        self.menu_action(file, "打开照片…", self.open_photo)
        self.menu_action(file, "刷新当前文件夹", self.refresh_folder, "F5")
        self.menu_action(file, "导出勾选照片…", lambda: self.start_export(False), "Ctrl+Shift+E")
        self.menu_action(file, "导出保留照片…", lambda: self.start_export(True), "Ctrl+Alt+E")
        self.menu_action(file, "重试上次导出失败项", self.retry_failed)
        self.menu_action(file, "关闭当前窗口", self.close, "Ctrl+W")

        view = menus.addMenu("显示")
        self.menu_action(view, "缩略图网格", self.toggle_grid, "Ctrl+G")
        self.menu_action(view, "照片信息", self.toggle_info, "Ctrl+I")
        self.fullscreen_action = self.menu_action(view, "进入全屏", self.toggle_fullscreen, "F")
        self.fullscreen_action.setAutoRepeat(False)
        self.addAction(self.fullscreen_action)
        self.recursive_action = self.menu_action(view, "包含子文件夹", self.set_recursive, check=self.recursive)
        self.pair_action = self.menu_action(view, "合并同拍 RAW＋JPEG", self.refresh_folder, check=False)

        selection = menus.addMenu("选片")
        self.menu_action(selection, "勾选当前筛选列表", self.select_visible, "Ctrl+A")
        self.menu_action(selection, "清除勾选", self.clear_checked, "Ctrl+Shift+A")
        self.menu_action(selection, "撤销选片标记", self.undo_mark, "Ctrl+Z")
        group = selection.addMenu("标记勾选照片")
        for key, label in MARKS.items():
            self.menu_action(group, f"标为{label}", lambda _=False, mark=key: self.set_mark(mark, True))
        self.menu_action(selection, "移到回收站 · 当前照片…", lambda: self.trash(False), "Delete")
        self.menu_action(selection, "移到回收站 · 勾选照片…", lambda: self.trash(True))
        self.menu_action(selection, "放回上次移到回收站的照片", self.restore)

        compare = menus.addMenu("对比")
        self.menu_action(compare, "对比勾选的两张照片", self.toggle_compare, "C")
        self.menu_action(compare, "固定当前为参考", self.pin_reference, "R")
        self.menu_action(compare, "联动／手动对齐", self.toggle_link, "L")
        self.menu_action(compare, "并排／全窗 A/B", self.toggle_ab, "B")
        self.menu_action(compare, "上一候选", lambda: self.candidate_step(-1), "Alt+Left")
        self.menu_action(compare, "下一候选", lambda: self.candidate_step(1), "Alt+Right")

        help_menu = menus.addMenu("帮助")
        self.menu_action(help_menu, "快捷键", self.help_dialog)
        self.menu_action(help_menu, "关于原片快览", lambda: QMessageBox.about(
            self, "原片快览", f"原片快览 {self.manager.application.applicationVersion()} · Windows 64 位",
        ))

        row = QHBoxLayout()
        row.setContentsMargins(10, 5, 10, 8)
        row.setSpacing(7)
        row.addWidget(self.button("打开文件夹", self.open_folder))
        self.filter = QComboBox()
        self.filter.addItem("全部照片", "")
        for key, label in MARKS.items():
            self.filter.addItem(f"仅看{label}", key)
        self.filter.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.filter.currentIndexChanged.connect(self.refresh_visible)
        row.addWidget(self.filter)
        self.order = QComboBox()
        for key, label in (("name", "文件名"), ("time", "拍摄时间"), ("burst", "连拍分组")):
            self.order.addItem(label, key)
        self.order.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.order.currentIndexChanged.connect(self.refresh_folder)
        row.addWidget(self.order)
        row.addStretch()
        row.addWidget(self.button("网格", self.toggle_grid))
        row.addWidget(self.button("滤镜", self.toggle_look))
        row.addWidget(self.button("照片信息", self.toggle_info))
        fullscreen_button = self.button("全屏", self.toggle_fullscreen)
        fullscreen_button.setToolTip("进入或退出全屏（F）")
        row.addWidget(fullscreen_button)
        header.addLayout(row)
        body.addWidget(self.header)

        center = QHBoxLayout()
        center.setSpacing(1)
        self.stack = QStackedWidget()
        self.single = PhotoCanvas()
        self.stack.addWidget(self.single)
        self.model = PhotoList(self)
        self.grid = ThumbnailView(self.model, grid=True)
        self.stack.addWidget(self.grid)
        self.grid.chosen.connect(self.choose_thumb)
        self.grid.opened.connect(self.open_thumb)

        self.compare_panel = QWidget()
        side_by_side = QHBoxLayout(self.compare_panel)
        side_by_side.setContentsMargins(0, 0, 0, 0)
        side_by_side.setSpacing(2)
        self.sides = [PhotoCanvas(), PhotoCanvas()]
        for number, canvas in enumerate(self.sides):
            side_by_side.addWidget(canvas, stretch=1)
            canvas.activated.connect(lambda index=number: self.compare_active(index))
        self.stack.addWidget(self.compare_panel)
        for canvas in [self.single, *self.sides]:
            canvas.sequence = 0
            canvas.photo = None
            canvas.rank = 0
            canvas.full_pending = False
            canvas.moved.connect(self.canvas_moved)
            canvas.toggleZoom.connect(self.toggle_zoom)
        center.addWidget(self.stack, stretch=1)

        self.tools_panel = QWidget()
        self.tools_panel.setFixedWidth(251)
        tools = QVBoxLayout(self.tools_panel)
        tools.setContentsMargins(8, 8, 8, 8)
        tools.setSpacing(8)
        self.look_panel = QFrame()
        self.look_panel.setObjectName("side")
        looks = QVBoxLayout(self.look_panel)
        looks.addWidget(self.label("照片滤镜"))
        self.look_choices = QComboBox()
        for key, (label, _) in LOOKS.items():
            self.look_choices.addItem(label, key)
        self.look_choices.currentIndexChanged.connect(self.look_selected)
        looks.addWidget(self.look_choices)
        strength = QHBoxLayout()
        strength.addWidget(self.label("强度"))
        self.strength = QSlider(Qt.Orientation.Horizontal)
        self.strength.setRange(0, 100)
        self.strength.setEnabled(False)
        self.strength.valueChanged.connect(self.strength_changed)
        strength.addWidget(self.strength, stretch=1)
        self.strength_title = self.label("0%")
        self.strength_title.setMinimumWidth(34)
        strength.addWidget(self.strength_title)
        looks.addLayout(strength)
        looks.addWidget(self.button("导出勾选 JPEG…", lambda: self.start_export(False)))
        tools.addWidget(self.look_panel)
        self.look_panel.hide()
        self.info_panel = QFrame()
        self.info_panel.setObjectName("side")
        info = QVBoxLayout(self.info_panel)
        info.addWidget(self.label("照片信息"))
        self.info_text = self.label()
        self.info_text.setWordWrap(True)
        self.info_text.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        info.addWidget(self.info_text)
        tools.addWidget(self.info_panel)
        self.info_panel.hide()
        tools.addStretch()
        self.tools_panel.hide()
        center.addWidget(self.tools_panel)
        body.addLayout(center, stretch=1)

        self.footer = QFrame()
        self.footer.setObjectName("chrome")
        foot = QVBoxLayout(self.footer)
        foot.setSpacing(0)
        foot.setContentsMargins(0, 0, 0, 0)
        self.strip = ThumbnailView(self.model)
        self.strip.chosen.connect(self.choose_thumb)
        self.strip.opened.connect(self.open_thumb)
        foot.addWidget(self.strip)
        bottom = QHBoxLayout()
        bottom.setContentsMargins(9, 4, 9, 6)
        bottom.setSpacing(6)
        self.status = self.label()
        self.status.setMinimumWidth(100)
        self.status.setSizePolicy(QSizePolicy.Policy.Ignored, QSizePolicy.Policy.Preferred)
        bottom.addWidget(self.status, stretch=1)
        self.compare_button = self.button("对比两张", self.toggle_compare)
        bottom.addWidget(self.compare_button)
        self.export_button = self.button("导出勾选", lambda: self.start_export(False))
        bottom.addWidget(self.export_button)
        self.cancel_button = self.button("取消导出", self.cancel_export)
        self.cancel_button.hide()
        bottom.addWidget(self.cancel_button)
        self.mark_combo = QComboBox()
        for key, label in MARKS.items():
            self.mark_combo.addItem(label, key)
        self.mark_combo.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.mark_combo.activated.connect(lambda _: self.set_mark(self.mark_combo.currentData()))
        bottom.addWidget(self.mark_combo)
        self.trash_button = self.button("回收站…", lambda: self.trash(False))
        bottom.addWidget(self.trash_button)
        self.fit_button = self.button("适屏", lambda: self.set_zoom(0))
        self.actual_button = self.button("100%", lambda: self.set_zoom(1))
        bottom.addWidget(self.fit_button)
        bottom.addWidget(self.actual_button)
        foot.addLayout(bottom)
        body.addWidget(self.footer)

        self.bind("Left", lambda: self.step(-1), True)
        self.bind("Right", lambda: self.step(1), True)
        self.bind("0", lambda: self.set_zoom(0))
        self.bind("1", lambda: self.set_zoom(1))
        self.bind("Space", self.toggle_zoom)
        self.bind("Esc", self.escape)
        for key, mark in (("P", "pick"), ("X", "reject"), ("U", "pending")):
            self.bind(key, lambda value=mark: self.set_mark(value))

    def help_dialog(self):
        QMessageBox.information(
            self, "快捷键",
            "←／→  翻图，或在对比中切换 A／B\n0  适屏　1  100%　空格  切换\n"
            "触控板捏合／Ctrl＋滚轮  缩放　拖动  平移\n"
            "Ctrl＋点按或复选框  加选　Shift＋点按  连选\n"
            "F  进入或退出全屏　Esc  退出全屏或当前视图\n"
            "C  对比　Alt＋←／→  换候选　R  固定参考\nL  位置联动　B  全窗 A/B\n"
            "P  保留　U  待定　X  淘汰　Ctrl＋Z  撤销\n"
            "Ctrl＋Shift＋E  导出勾选　Ctrl＋Alt＋E  导出保留",
        )

    def open_folder(self):
        choose_folders(self, self.folder, self.recursive)

    def open_photo(self):
        names, _ = QFileDialog.getOpenFileNames(self, "打开照片", str(self.folder or Path.home()))
        if names:
            self.manager.open_paths(names, self.recursive)

    def dragEnterEvent(self, event):
        if any(url.isLocalFile() for url in event.mimeData().urls()):
            event.acceptProposedAction()

    def dropEvent(self, event):
        paths = [url.toLocalFile() for url in event.mimeData().urls() if url.isLocalFile()]
        if paths:
            self.manager.open_paths(paths, self.recursive)
            event.acceptProposedAction()

    def set_recursive(self, enabled):
        self.recursive = enabled
        self.refresh_folder()

    def refresh_folder(self, _=None, *, prefer=None):
        if self.folder is None:
            return
        self.recursive_action.setChecked(self.recursive)
        self.request_id += 1
        sequence = self.request_id
        folder, recursive = self.folder, self.recursive
        self.setWindowTitle(f"{folder.name or folder} · 原片快览")
        self.setToolTip(str(folder))
        order, pair = self.order.currentData(), self.pair_action.isChecked()
        self.status.setText("正在读取文件夹…")
        valid = lambda: not self.closed and sequence == self.request_id

        def apply(photos, error):
            if not valid():
                return
            if error:
                self.status.setText("无法打开此文件夹")
                self.single.message = str(error)
                self.single.update()
                return
            self.base = photos
            self.by_path = {photo.path: photo for photo in photos}
            if self.comparison and any(photo.path not in self.by_path for photo in self.comparison.photos):
                self.close_compare()
            preferred = next((photo.path for photo in self.base if prefer in photo.files), prefer) if prefer else None
            self.refresh_visible(prefer=preferred)
            self.remember()

        def load():
            entries = scan(folder, recursive)
            return arrange(entries, order, pair, self.manager.images.metadata)

        self.manager.images.run("files", load, apply, priority=10, needed=valid)

    def refresh_visible(self, _=None, *, prefer=None):
        current = self.active_path
        index = self.model.rows.get(current, 0)
        wanted = self.filter.currentData()
        next_list = [photo for photo in self.base if not wanted or self.manager.store.mark_for(photo) == wanted]
        if next_list != self.visible:
            self.visible = next_list
            self.model.reset(self.visible)
        if not self.comparison:
            self.checked.intersection_update(self.model.rows)
        path = prefer or current
        if path not in self.model.rows:
            path = self.visible[min(index, len(self.visible) - 1)].path if self.visible else None
        self.go_to(path)
        self.model.refresh()

    def go_to(self, path):
        old = self.active_path
        self.active_path = path
        photo = self.by_path.get(path)
        if not self.comparison and photo != self.single.photo:
            self.load_canvas(self.single, photo)
        elif photo is None and not self.comparison:
            self.load_canvas(self.single, None)
        if path in self.model.rows and not self.comparison:
            source = self.model.index(self.model.rows[path])
            self.strip.scrollTo(source, QAbstractItemView.ScrollHint.EnsureVisible)
            if self.grid_mode:
                self.grid.scrollTo(source, QAbstractItemView.ScrollHint.EnsureVisible)
            self.prefetch_timer.start()
        self.model.refresh([old, path])
        if not self.comparison:
            self.update_info()
        self.update_actions()
        self.remember()

    def remember(self):
        if self.folder:
            self.manager.store.data["last"] = {
                "folder": str(self.folder), "photo": str(self.active_path) if self.active_path else "",
                "recursive": self.recursive,
            }

    def step(self, delta):
        if self.comparison:
            self.compare_active(1 if delta > 0 else 0)
            return
        if self.visible:
            row = self.model.rows.get(self.active_path, 0)
            target = min(max(0, row + delta), len(self.visible) - 1)
            if target != row:
                self.go_to(self.visible[target].path)

    def choose_thumb(self, row, toggle, span):
        if not 0 <= row < len(self.visible):
            return
        if self.comparison:
            self.close_compare()
        photo = self.visible[row]
        if span and self.anchor in self.model.rows:
            start, stop = sorted((row, self.model.rows[self.anchor]))
            self.checked.update(item.path for item in self.visible[start:stop + 1])
        elif toggle or span:
            self.checked.symmetric_difference_update({photo.path})
            self.anchor = photo.path
        else:
            self.anchor = photo.path
        if not (toggle or span):
            self.go_to(photo.path)
        self.model.refresh()
        self.update_actions()

    def open_thumb(self, row):
        self.choose_thumb(row, False, False)
        if self.grid_mode:
            self.toggle_grid()

    def select_visible(self):
        if self.comparison:
            self.close_compare()
        self.checked.update(item.path for item in self.visible)
        self.model.refresh()
        self.update_actions()

    def clear_checked(self):
        if self.comparison:
            self.close_compare()
        self.checked.clear()
        self.model.refresh()
        self.update_actions()

    def toggle_grid(self):
        if self.comparison:
            self.close_compare()
        self.grid_mode = not self.grid_mode
        self.stack.setCurrentWidget(self.grid if self.grid_mode else self.single)
        self.strip.setVisible(not self.grid_mode)
        self.sync_fullscreen_controls()

    def toggle_info(self):
        self.info_panel.setVisible(self.info_panel.isHidden())
        self.sync_tools()
        self.update_info()

    def toggle_look(self):
        self.look_panel.setVisible(self.look_panel.isHidden())
        self.sync_tools()

    def sync_tools(self):
        self.tools_panel.setVisible(not (self.info_panel.isHidden() and self.look_panel.isHidden()))
        self.sync_fullscreen_controls()

    def load_canvas(self, canvas, photo, preserve=False):
        canvas.sequence += 1
        canvas.photo = photo
        canvas.rank = 0
        canvas.full_pending = False
        if not preserve:
            canvas.load(None)
        if not photo:
            if self.folder is None:
                canvas.message = "打开或拖入照片文件夹"
            elif self.base:
                canvas.message = "当前筛选中没有照片"
            else:
                canvas.message = "此文件夹没有可查看的照片"
            canvas.update()
            return
        canvas.message = "载入照片…"
        canvas.update()
        if canvas.position.zoom:
            self.request_full(canvas)
        self.request_image(canvas, "quick" if photo.is_raw else "fit")

    def request_image(self, canvas, stage):
        photo = canvas.photo
        if not photo:
            return
        sequence = canvas.sequence
        own_view = canvas is self.single
        look = self.look if own_view else Look()
        valid = lambda: not self.closed and canvas.sequence == sequence

        def show(result, error):
            if not valid():
                return
            if stage == "full":
                canvas.full_pending = False
            if result:
                rank = 3 if result.detail else (2 if result.developed else 1)
                if rank >= canvas.rank:
                    canvas.rank = rank
                    canvas.load(result)
                    canvas.message = ""
                    if not result.developed and photo.is_raw:
                        canvas.message = "机内快览 · 正在显影 RAW"
                    if canvas.position.zoom and not result.detail and canvas.full_pending:
                        canvas.message = "正在载入全尺寸原片…"
                if not result.developed and stage == "quick":
                    QTimer.singleShot(185, lambda: self.finish_preview(canvas, valid))
            elif stage == "quick":
                canvas.message = "正在显影 RAW…"
                self.finish_preview(canvas, valid)
            elif stage == "full" or not canvas.bitmap:
                canvas.message = f"无法载入原片 · {error}"
            else:
                canvas.message = "仅能显示机内快览"
            self.compare_headers()
            canvas.update()
            if canvas is self.active_canvas():
                self.show_info_fields()
                self.update_actions()
            if result and self.comparison and all(side.rank >= 2 for side in self.sides):
                self.prefetch_timer.start()

        self.manager.images.request(photo, stage, look, show, priority=10 if own_view else 15, wanted=valid)

    def finish_preview(self, canvas, valid):
        if valid() and canvas.rank < 2 and not canvas.full_pending:
            self.request_image(canvas, "fit")

    def request_full(self, canvas):
        if canvas.photo and not canvas.full_pending and canvas.rank < 3:
            canvas.full_pending = True
            canvas.message = "正在载入全尺寸原片…"
            canvas.update()
            self.request_image(canvas, "full")

    def preload_neighbors(self):
        if self.closed:
            return
        if self.comparison:
            state = self.comparison
            candidates = self.available_candidates(state)
            if not candidates:
                return
            next_ = self.next_candidate(state, candidates, 1)
            if next_ and next_.path != state.photos[1].path:
                valid = lambda: self.comparison is state and not self.closed
                self.manager.images.request(next_, "quick" if next_.is_raw else "fit", wanted=valid, priority=-3)
                if state.positions[0].zoom and next_.is_raw:
                    self.manager.images.request(next_, "fit", wanted=valid, priority=-8)
            return
        index = self.model.rows.get(self.active_path)
        if index is None:
            return
        current, look = self.active_path, self.look
        valid = lambda: not self.closed and not self.comparison and self.active_path == current and self.look == look
        for row in (index + 1, index - 1, index + 2):
            if 0 <= row < len(self.visible):
                photo = self.visible[row]
                self.manager.images.request(photo, "quick" if photo.is_raw else "fit", look, priority=-2, wanted=valid)

    def active_canvas(self):
        return self.sides[self.comparison.active] if self.comparison else self.single

    def active_photo(self):
        return self.comparison.photos[self.comparison.active] if self.comparison else self.by_path.get(self.active_path)

    def set_zoom(self, zoom):
        if self.grid_mode and not self.comparison:
            self.toggle_grid()
        canvas = self.active_canvas()
        if canvas.photo:
            existing = canvas.position
            canvas.set_position(Position(zoom, existing.x, existing.y))
            self.canvas_moved(canvas, canvas.position)

    def toggle_zoom(self):
        self.set_zoom(0 if self.active_canvas().position.zoom else 1)

    def canvas_moved(self, canvas, position):
        if self.comparison:
            state = self.comparison
            side = self.sides.index(canvas)
            opposite = 1 - side
            state.positions[side] = position
            target = state.positions[opposite]
            if not position.zoom:
                next_position = Position()
                state.offset = (0, 0)
            elif state.linked:
                dx, dy = state.offset
                direction = 1 if side == 0 else -1
                next_position = Position(position.zoom, position.x + direction * dx, position.y + direction * dy)
            else:
                next_position = Position(position.zoom, target.x, target.y)
            other = self.sides[opposite]
            other.set_position(next_position)
            state.positions[opposite] = other.position
            if position.zoom:
                self.request_full(other)
        else:
            self.single_position = position
        if position.zoom:
            self.request_full(canvas)
        self.update_actions()

    def toggle_compare(self):
        if self.comparison:
            self.close_compare()
            return
        photos = self.selected_photos()
        if len(photos) != 2:
            self.show_status("请先在缩略图中勾选两张照片。")
            return
        self.comparison = Comparison(list(photos), self.visible[:])
        self.stack.setCurrentWidget(self.compare_panel)
        for index, canvas in enumerate(self.sides):
            canvas.setVisible(True)
            canvas.set_position(Position())
            self.load_canvas(canvas, photos[index])
        self.compare_active(1)
        self.sync_fullscreen_controls()

    def compare_active(self, index):
        if self.comparison:
            self.comparison.active = index
            self.compare_headers()
            self.update_info()
            self.update_actions()

    def compare_headers(self):
        state = self.comparison
        if not state:
            return
        for index, (canvas, photo) in enumerate(zip(self.sides, state.photos)):
            canvas.active = index == state.active
            canvas.setVisible(not state.ab or canvas.active)
            pixel_label = ""
            if canvas.position.zoom:
                pixel_label = " · 原片" if canvas.rank == 3 else " · 预览"
            mark = MARKS[self.manager.store.mark_for(photo)]
            side = "A · 参考" if index == 0 else "B · 候选"
            canvas.title = f"{side}  /  {photo.path.name}  /  {mark}{pixel_label}"
            canvas.update()

    def available_candidates(self, state):
        reference = state.photos[0]
        group = [photo for photo in self.base if photo.burst and photo.burst == reference.burst]
        return [photo for photo in (group or state.candidates) if photo.path != reference.path and photo.path in self.by_path]

    @staticmethod
    def next_candidate(state, options, delta):
        index = next((row for row, photo in enumerate(options) if photo.path == state.photos[1].path), -1)
        if index < 0:
            return options[0 if delta > 0 else -1]
        return options[(index + delta) % len(options)]

    def candidate_step(self, delta):
        state = self.comparison
        if not state:
            return
        options = self.available_candidates(state)
        if options:
            photo = self.next_candidate(state, options, delta)
            if photo.path != state.photos[1].path:
                state.photos[1] = photo
                self.load_canvas(self.sides[1], photo)
                self.compare_active(1)

    def pin_reference(self):
        state = self.comparison
        if state and state.active == 1:
            state.photos.reverse()
            state.positions.reverse()
            state.offset = tuple(-value for value in state.offset)
            for index, canvas in enumerate(self.sides):
                canvas.set_position(state.positions[index])
                self.load_canvas(canvas, state.photos[index])
            self.compare_active(0)

    def toggle_link(self):
        state = self.comparison
        if state:
            state.linked = not state.linked
            a, b = state.positions
            state.offset = (b.x - a.x, b.y - a.y)
            self.update_actions()

    def toggle_ab(self):
        state = self.comparison
        if state:
            state.ab = not state.ab
            self.compare_headers()
            self.update_actions()

    def close_compare(self):
        if not self.comparison:
            return
        self.comparison = None
        for canvas in self.sides:
            canvas.sequence += 1
            canvas.load(None)
            canvas.photo = None
        self.stack.setCurrentWidget(self.grid if self.grid_mode else self.single)
        self.strip.setVisible(not self.grid_mode)
        self.single.set_position(self.single_position)
        self.refresh_visible()
        self.sync_fullscreen_controls()

    def escape(self):
        if self.isFullScreen():
            self.toggle_fullscreen()
        elif self.comparison:
            self.close_compare()
        elif self.grid_mode:
            self.toggle_grid()
        elif self.active_canvas().position.zoom:
            self.set_zoom(0)

    def toggle_fullscreen(self):
        if self.isFullScreen():
            if self.was_maximized:
                self.showMaximized()
            else:
                self.showNormal()
        else:
            self.was_maximized = self.isMaximized()
            self.showFullScreen()

    def changeEvent(self, event):
        super().changeEvent(event)
        if event.type() == QEvent.Type.WindowStateChange and hasattr(self, "footer"):
            self.sync_fullscreen_controls()

    def sync_fullscreen_controls(self):
        fullscreen = self.isFullScreen()
        self.fullscreen_action.setText("退出全屏" if fullscreen else "进入全屏")
        self.animate_chrome(fullscreen and not self.grid_mode and not self.comparison and self.tools_panel.isHidden())

    def look_selected(self, _):
        name = self.look_choices.currentData()
        self.strength.setEnabled(bool(name))
        self.strength.blockSignals(True)
        self.strength.setValue(LOOKS[name][1])
        self.strength.blockSignals(False)
        self.strength_changed(self.strength.value())

    def strength_changed(self, value):
        self.look = Look(self.look_choices.currentData(), value)
        self.strength_title.setText(f"{value}%")
        self.look_timer.start()

    def refresh_look(self):
        if self.single.photo:
            self.load_canvas(self.single, self.single.photo, preserve=True)

    def update_info(self):
        self.info_id += 1
        self.metadata = {}
        photo = self.active_photo()
        self.show_info_fields()
        if self.info_panel.isHidden() or not photo:
            return
        sequence = self.info_id
        valid = lambda: not self.closed and self.info_id == sequence

        def update(values, error):
            if valid() and values is not None:
                self.metadata = values
                self.show_info_fields()

        self.manager.images.run("meta", lambda: self.manager.images.metadata(photo), update, priority=5, needed=valid)

    def show_info_fields(self):
        if self.info_panel.isHidden():
            return
        photo = self.active_photo()
        if not photo:
            self.info_text.setText("未打开照片")
            return
        data = self.metadata
        bitmap = self.active_canvas().bitmap
        camera = " ".join(dict.fromkeys(part for part in (data.get("make"), data.get("model")) if part))
        date = data.get("taken", "")
        if len(date) >= 10:
            date = date[:10].replace(":", "-") + date[10:]
        shutter = data.get("shutter")
        if shutter and "/" not in shutter:
            try:
                number = float(shutter)
                if 0 < number < 1:
                    shutter = f"1/{round(1 / number)}"
            except ValueError:
                pass

        def number(field):
            try:
                return f"{float(Fraction(data[field])):g}"
            except (KeyError, ValueError, ZeroDivisionError):
                return "—"

        size = f"{bitmap.size[0]} × {bitmap.size[1]} px" if bitmap else "—"
        rows = [
            photo.path.name, "",
            f"{photo.path.suffix[1:].upper()}  ·  {photo.size / 1024**2:.2f} MiB",
            f"像素    {size}", "",
            f"相机    {camera or '—'}", f"镜头    {data.get('lens') or '—'}",
            f"光圈    f/{number('aperture')}", f"快门    {shutter or '—'} s",
            f"ISO    {data.get('iso') or '—'}",
            f"焦距    {number('focal')} mm", f"等效    {number('equivalent')} mm",
            f"补偿    {number('exposure')} EV", f"拍摄    {date or '—'} {data.get('offset', '')}",
        ]
        if photo.companion:
            rows += ["", f"同拍 JPEG    {photo.companion.name}"]
        self.info_text.setText("\n".join(rows))

    def selected_photos(self):
        return tuple(photo for photo in self.visible if photo.path in self.checked)

    def sync_marks(self):
        self.refresh_visible()
        self.compare_headers()

    def set_mark(self, state, selected=False):
        photo = self.active_photo()
        photos = self.selected_photos() if selected else ((photo,) if photo else ())
        if photos:
            try:
                if self.manager.store.set_marks(photos, state):
                    self.manager.marks_changed()
            except OSError as error:
                self.show_status(f"无法保存选片标记 · {error}")

    def undo_mark(self):
        try:
            if self.manager.store.undo_mark():
                self.manager.marks_changed()
        except OSError as error:
            self.show_status(f"无法撤销选片标记 · {error}")

    def start_export(self, kept):
        if self.exporting:
            return
        photos = tuple(photo for photo in self.base if self.manager.store.mark_for(photo) == "pick") if kept else self.selected_photos()
        if not photos:
            self.show_status("文件夹里没有保留照片。" if kept else "请在缩略图中勾选要导出的照片。")
            return
        look = self.look
        label = LOOKS[look.name][0] + (f" · {look.strength}%" if look.name else "")
        dialog = QFileDialog(self, f"导出 {len(photos)} 张全尺寸 JPEG  ·  {label}", str(self.folder or Path.home()))
        dialog.setFileMode(QFileDialog.FileMode.Directory)
        dialog.setOption(QFileDialog.Option.ShowDirsOnly)
        dialog.setAcceptMode(QFileDialog.AcceptMode.AcceptOpen)
        dialog.setLabelText(QFileDialog.DialogLabel.Accept, "导出到此文件夹")
        if dialog.exec() and dialog.selectedFiles():
            self.run_export(Export(photos, Path(dialog.selectedFiles()[0]), look))

    def run_export(self, request):
        if self.exporting:
            return
        control = Event()
        self.exporting = (request, control)
        self.retry_export = None
        self.cancel_button.show()
        self.export_label = f"正在导出 0 / {len(request.photos)}"
        self.update_actions()

        def work():
            completed, failures = [], []
            for index, photo in enumerate(request.photos):
                if control.is_set():
                    break
                try:
                    output = write_jpeg(self.manager.images.pipeline, photo, request.folder, request.look, control)
                    if output is not None:
                        completed.append(output)
                except Exception as error:
                    failures.append((photo, str(error)))
                self.manager.images.progress.emit(self, (index + 1, len(request.photos)))
            return completed, failures, control.is_set()

        def done(report, error):
            self.exporting = None
            if self.closed:
                return
            self.cancel_button.hide()
            self.update_actions()
            if error:
                self.retry_export = request
                self.show_status(f"导出失败 · {error}")
                return
            completed, failures, cancelled = report
            if failures:
                self.retry_export = Export(tuple(photo for photo, _ in failures), request.folder, request.look)
            detail = f"已导出 {len(completed)} 张全尺寸 JPEG"
            if failures:
                detail += f" · {len(failures)} 张失败。可在文件菜单重试。"
            if cancelled:
                detail += " · 已取消"
            self.show_status(detail)
            if failures and self.manager.application.platformName() != "offscreen":
                self.show_report("JPEG 导出完成", detail, [f"{photo.path.name} — {message}" for photo, message in failures])

        self.manager.images.run("export", work, done)

    def export_progress(self, window, values):
        if window is self and not self.closed and self.exporting:
            done, total = values
            self.export_label = f"正在导出 {done} / {total}"
            self.update_actions()

    def cancel_export(self):
        if self.exporting:
            self.exporting[1].set()
            self.show_status("正在停止导出…")

    def retry_failed(self):
        if self.retry_export and not self.exporting:
            self.run_export(self.retry_export)

    def trash(self, selected):
        photo = self.active_photo()
        photos = self.selected_photos() if selected else ((photo,) if photo else ())
        if not photos or self.manager.files_busy:
            return
        paths = tuple(dict.fromkeys(path for item in photos for path in item.files))
        exporting = {
            item.path for window in self.manager.windows if window.exporting
            for item in window.exporting[0].photos
        }
        if exporting.intersection(paths):
            self.show_status("有关照片正在导出，完成后可以移到回收站。")
            return
        confirm = QMessageBox(QMessageBox.Icon.Question, "移到回收站", f"将 {len(paths)} 个文件移到 Windows 回收站？", parent=self)
        confirm.setTextFormat(Qt.TextFormat.PlainText)
        confirm.setInformativeText("\n".join(path.name for path in paths[:5]) + ("\n…" if len(paths) > 5 else ""))
        confirm.setDetailedText("\n".join(str(path) for path in paths))
        proceed = confirm.addButton("移到回收站", QMessageBox.ButtonRole.AcceptRole)
        cancel = confirm.addButton("取消", QMessageBox.ButtonRole.RejectRole)
        confirm.setDefaultButton(cancel)
        confirm.exec()
        if confirm.clickedButton() is proceed:
            self.run_trash(paths)

    def run_trash(self, paths):
        self.manager.files_busy = True
        self.show_status("正在移到回收站…")

        def work():
            moved, errors = [], []
            for path in paths:
                try:
                    moved.append(discard(path))
                except OSError as error:
                    errors.append(f"{path.name} — {error}")
            return moved, errors

        def done(result, error):
            self.manager.files_busy = False
            if error:
                self.show_status(f"回收站操作失败 · {error}")
                return
            moved, errors = result
            if moved:
                self.manager.trash_batch = moved
                self.manager.files_changed()
            message = f"已移到回收站 {len(moved)} 个文件"
            if errors and not self.closed:
                self.show_report("回收站", message, errors)
            self.show_status(message)

        self.manager.images.run("files", work, done, priority=20)

    def restore(self):
        if not self.manager.trash_batch or self.manager.files_busy:
            return
        batch = tuple(self.manager.trash_batch)
        self.manager.files_busy = True

        def work():
            errors, remaining = [], []
            for record in batch:
                try:
                    put_back(record)
                except OSError as error:
                    errors.append(f"{record[0].name} — {error}")
                    remaining.append(record)
            return errors, remaining

        def done(result, error):
            self.manager.files_busy = False
            if error:
                self.show_status(f"恢复失败 · {error}")
                return
            errors, remaining = result
            self.manager.trash_batch = remaining
            self.manager.files_changed()
            message = f"已放回 {len(batch) - len(remaining)} 个文件"
            if errors and not self.closed:
                self.show_report("放回回收站文件", message, errors)
            self.show_status(message)

        self.manager.images.run("files", work, done, priority=20)

    def show_report(self, title, message, details):
        report = QMessageBox(QMessageBox.Icon.Information, title, message, parent=self)
        report.setTextFormat(Qt.TextFormat.PlainText)
        report.setDetailedText("\n".join(details))
        report.exec()

    def show_status(self, text):
        if not self.closed:
            self.status.setText(text)
            self.status.setToolTip(text)

    def update_actions(self):
        photo = self.active_photo()
        zoom = self.active_canvas().position.zoom
        self.fit_button.setEnabled(bool(photo))
        self.actual_button.setEnabled(bool(photo))
        self.mark_combo.setEnabled(bool(photo))
        self.trash_button.setEnabled(bool(photo))
        checked = len(self.checked)
        self.compare_button.setEnabled(checked == 2 or self.comparison is not None)
        self.compare_button.setText("退出对比" if self.comparison else "对比两张")
        self.export_button.setEnabled(bool(checked) and not self.exporting)
        self.export_button.setText(f"导出勾选 {checked}" if checked else "导出勾选")
        if self.exporting:
            status = self.export_label
        elif self.comparison:
            state = self.comparison
            linked = "位置联动" if state.linked else "手动对齐"
            mode = "全窗 A/B" if state.ab else "并排"
            status = f"{mode}  ·  {linked}  ·  {round(zoom * 100) if zoom else '适屏'}{'%' if zoom else ''}"
        elif photo:
            row = self.model.rows.get(photo.path, 0)
            status = f"{row + 1} / {len(self.visible)}  ·  {photo.path.name}  ·  {round(zoom * 100) if zoom else '适屏'}{'%' if zoom else ''}"
        elif self.folder:
            status = "当前列表没有照片"
        else:
            status = "Ctrl＋O 打开文件夹"
        self.status.setText(status)
        self.status.setToolTip(status)
        if photo:
            value = self.mark_combo.findData(self.manager.store.mark_for(photo))
            self.mark_combo.setCurrentIndex(value)

    def animate_chrome(self, hidden):
        if self.hidden_chrome == hidden:
            return
        self.hidden_chrome = hidden
        if self.animations:
            self.animations.stop()
            self.animations.deleteLater()
        group = QParallelAnimationGroup(self)
        self.animations = group
        for panel in (self.header, self.footer):
            effect = panel.graphicsEffect()
            if effect is None:
                effect = QGraphicsOpacityEffect(panel)
                effect.setOpacity(1)
                panel.setGraphicsEffect(effect)
            for target, property_, start, end in (
                (panel, b"maximumHeight", panel.height(), 0 if hidden else panel.sizeHint().height()),
                (effect, b"opacity", effect.opacity(), 0.0 if hidden else 1.0),
            ):
                animation = QPropertyAnimation(target, property_)
                animation.setDuration(230)
                animation.setStartValue(start)
                animation.setEndValue(end)
                animation.setEasingCurve(QEasingCurve.Type.InOutCubic)
                group.addAnimation(animation)

        def finish():
            if not hidden:
                for panel in (self.header, self.footer):
                    panel.setMaximumHeight(16_777_215)
                    panel.setGraphicsEffect(None)

        group.finished.connect(finish)
        group.start()

    def closeEvent(self, event):
        if self.exporting:
            result = QMessageBox.question(self, "关闭窗口", "导出仍在进行。要取消导出并关闭窗口吗？")
            if result != QMessageBox.StandardButton.Yes:
                event.ignore()
                return
            self.exporting[1].set()
        self.closed = True
        self.manager.windows.remove(self)
        try:
            self.manager.store.save()
        except OSError:
            pass
        super().closeEvent(event)
