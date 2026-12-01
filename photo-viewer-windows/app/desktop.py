from pathlib import Path
import ctypes
import os

from PySide6.QtCore import QFile, QObject, QStandardPaths
from PySide6.QtWidgets import QAbstractItemView, QFileDialog, QListView, QTreeView

from jobs import ImageService
from library import FORMATS, SessionStore


def choose_folders(parent, directory, recursive):
    dialog = QFileDialog(parent, "打开照片文件夹", str(directory or Path.home()))
    dialog.setOption(QFileDialog.Option.DontUseNativeDialog)
    dialog.setOption(QFileDialog.Option.ShowDirsOnly)
    dialog.setFileMode(QFileDialog.FileMode.Directory)
    dialog.setLabelText(QFileDialog.DialogLabel.FileName, "文件夹（按 Ctrl 多选）")
    for view in dialog.findChildren(QListView):
        if view.objectName() == "listView":
            view.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
    for view in dialog.findChildren(QTreeView):
        if view.objectName() == "treeView":
            view.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
    if dialog.exec():
        parent.manager.open_paths(dialog.selectedFiles(), recursive)


def discard(path: Path):
    if not path.is_file() or path.is_symlink():
        raise OSError("原文件已移动，或者该项是链接。")
    if os.name == "nt":
        # Limit recycling to fixed local volumes and honor an explicit disabled setting.
        import winreg

        kernel = ctypes.windll.kernel32
        if not path.anchor or kernel.GetDriveTypeW(ctypes.c_wchar_p(path.anchor)) != 3:
            raise OSError("此磁盘不支持可恢复的回收站操作。")
        with_key = r"Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket"
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, with_key) as key:
                if winreg.QueryValueEx(key, "NukeOnDelete")[0]:
                    raise OSError("Windows 已关闭回收站。")
        except FileNotFoundError:
            pass
    file = QFile(str(path))
    if not file.moveToTrash():
        raise OSError(file.errorString())
    location = Path(file.fileName())
    return (path, location if location != path and location.is_file() else None)


def put_back(record):
    original, trash = record
    if original.exists():
        raise OSError("原目录已有同名文件。")
    if not trash or not trash.is_file():
        raise OSError("请在系统回收站中查看此文件。")
    if not original.parent.is_dir():
        raise OSError("原目录已移动。")
    source = QFile(str(trash))
    if not source.rename(str(original)):
        raise OSError(source.errorString())


class Desktop(QObject):
    def __init__(self, application, settings=None, cache=None):
        super().__init__(application)
        self.application = application
        data = Path(QStandardPaths.writableLocation(QStandardPaths.StandardLocation.AppLocalDataLocation))
        disk = Path(QStandardPaths.writableLocation(QStandardPaths.StandardLocation.CacheLocation))
        self.store = SessionStore(settings or data / "session.json")
        self.images = ImageService(cache or disk / "previews")
        self.windows = []
        self.trash_batch = []
        self.files_busy = False

    def new_window(self, folder=None, photo=None, recursive=False):
        from window import Viewer

        window = Viewer(self, folder, recursive)
        if self.windows and folder:
            screen = self.windows[-1].screen().availableGeometry()
            if screen.width() >= 1536:
                width = screen.width() // 2
                self.windows[-1].setGeometry(screen.x(), screen.y(), width, screen.height())
                window.setGeometry(screen.x() + width, screen.y(), screen.width() - width, screen.height())
        self.windows.append(window)
        window.show()
        if folder:
            window.refresh_folder(prefer=photo)
        return window

    def open_paths(self, inputs, recursive=False):
        groups = {}
        for value in inputs:
            try:
                path = Path(value).resolve(strict=True)
            except (OSError, ValueError):
                continue
            if path.is_dir():
                groups.setdefault(path, None)
            elif path.is_file() and path.suffix.lower() in FORMATS:
                groups.setdefault(path.parent, path)
                if groups[path.parent] is None:
                    groups[path.parent] = path
        opened = []
        for folder, photo in groups.items():
            existing = next((window for window in self.windows if window.folder == folder and window.recursive == recursive), None)
            if existing:
                if photo:
                    existing.go_to(photo)
                existing.showNormal() if existing.isMinimized() else existing.show()
                if self.application.platformName() != "offscreen":
                    existing.raise_()
                    existing.activateWindow()
                opened.append(existing)
            else:
                blank = next((window for window in self.windows if window.folder is None), None)
                if blank:
                    blank.folder, blank.recursive = folder, recursive
                    blank.refresh_folder(prefer=photo)
                    opened.append(blank)
                else:
                    opened.append(self.new_window(folder, photo, recursive))
        return opened

    def marks_changed(self):
        for window in self.windows[:]:
            window.sync_marks()

    def files_changed(self):
        for window in self.windows[:]:
            if window.folder:
                window.refresh_folder()
