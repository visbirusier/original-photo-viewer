from __future__ import annotations

from pathlib import Path
import hashlib
import json
import os
import sys
import traceback

from PySide6.QtCore import QLockFile, QStandardPaths, QTimer
from PySide6.QtGui import QIcon, QPixmap
from PySide6.QtNetwork import QLocalServer, QLocalSocket
from PySide6.QtWidgets import QApplication, QMessageBox

from desktop import Desktop


STYLE = """
QWidget { color: #e9edf4; background: #181a1e; font-size: 13px; }
QFrame#chrome { background: #202329; }
QFrame#side { border: 1px solid #353c47; border-radius: 5px; }
QMenuBar { background: #202329; padding: 2px 5px; }
QMenuBar::item { padding: 4px 9px; background: transparent; }
QMenuBar::item:selected, QMenu::item:selected { background: #365478; }
QMenu { background: #23272f; border: 1px solid #4b5362; }
QMenu::item { padding: 6px 26px; }
QMenu::item:disabled, QPushButton:disabled, QComboBox:disabled { color: #8a95a5; }
QPushButton, QComboBox { background: #2a3039; border: 1px solid #444e5e;
  border-radius: 4px; padding: 5px 10px; min-height: 16px; }
QPushButton:hover, QComboBox:hover { background: #36475f; border-color: #78a7e9; }
QPushButton:focus, QComboBox:focus, QSlider:focus { border-color: #9ac3ff; }
QComboBox { padding-right: 20px; }
QComboBox::drop-down { width: 18px; }
QComboBox QAbstractItemView { selection-background-color: #3c5a81; }
QListView { border: 0; background: #191b20; }
QLineEdit { border: 1px solid #525f72; border-radius: 3px; padding: 4px; }
QScrollBar:horizontal { background: #1b1e24; height: 11px; }
QScrollBar:vertical { background: #1b1e24; width: 11px; }
QScrollBar::handle { background: #575f6e; border-radius: 4px; min-width: 25px; min-height: 25px; }
QScrollBar::add-line, QScrollBar::sub-line { width: 0; height: 0; }
"""


def application(argv):
    app = QApplication(argv)
    app.setOrganizationName("OriginalPhotoTools")
    app.setApplicationName("OriginalPhotoViewer")
    app.setApplicationDisplayName("原片快览")
    app.setApplicationVersion("0.11.1")
    app.setStyle("Fusion")
    app.setStyleSheet(STYLE)
    icon_path = Path(__file__).parent / "icon.png"
    if icon_path.is_file():
        app.setWindowIcon(QIcon(QPixmap(str(icon_path))))
    return app


def wake_existing(name, inputs):
    connection = QLocalSocket()
    connection.connectToServer(name)
    if not connection.waitForConnected(1200):
        return False
    connection.write((json.dumps(inputs, ensure_ascii=False) + "\n").encode("utf-8"))
    connection.flush()
    if connection.bytesToWrite():
        connection.waitForBytesWritten(1000)
    connection.disconnectFromServer()
    return True


def receive(server, desktop):
    while server.hasPendingConnections():
        connection = server.nextPendingConnection()

        def read(socket=connection):
            if socket.bytesAvailable() > 1024**2:
                socket.disconnectFromServer()
                return
            if not socket.canReadLine():
                return
            try:
                paths = json.loads(bytes(socket.readLine()).decode("utf-8"))
                if isinstance(paths, list) and all(isinstance(path, str) for path in paths):
                    if paths:
                        desktop.open_paths(paths)
                    elif desktop.windows:
                        window = desktop.windows[-1]
                        if window.isMinimized():
                            window.showNormal()
                        window.raise_()
                        window.activateWindow()
            except (ValueError, OSError):
                pass
            socket.disconnectFromServer()

        connection.readyRead.connect(read)
        connection.disconnected.connect(connection.deleteLater)
        read()


def startup_check(app, report_path, paths):
    directory = report_path.parent
    desktop = Desktop(app, directory / "test-session.json", directory / "test-previews")
    windows = desktop.open_paths(paths)
    view = windows[0] if windows else desktop.new_window()
    timer = QTimer(app, interval=40)
    app.setQuitOnLastWindowClosed(False)

    def finish(ok):
        timer.stop()
        bitmap = view.single.bitmap
        contents = {"started": ok, "platform": app.platformName(), "windows": len(desktop.windows)}
        if bitmap:
            contents.update({"pixels": bitmap.size, "drew_image": not bitmap.image.isNull()})
        report_path.write_text(json.dumps(contents), encoding="utf-8")
        app.exit(0 if ok else 1)

    timer.timeout.connect(lambda: finish(True) if not paths or view.single.bitmap else None)
    timer.start()
    QTimer.singleShot(30000, lambda: finish(False))
    return app.exec()


def main():
    app = application(sys.argv)
    inputs = [str(Path(value).absolute()) for value in app.arguments()[1:]]
    check = os.environ.get("PHOTO_VIEWER_STARTUP_REPORT")
    if check and app.platformName() == "offscreen":
        return startup_check(app, Path(check), inputs)
    data = Path(QStandardPaths.writableLocation(QStandardPaths.StandardLocation.AppLocalDataLocation))
    data.mkdir(parents=True, exist_ok=True)
    name = "OriginalPhotoViewer-" + hashlib.sha256(str(data).encode()).hexdigest()[:24]
    lock = QLockFile(str(data / "viewer.lock"))
    lock.setStaleLockTime(0)
    if not lock.tryLock():
        if wake_existing(name, inputs):
            return 0
        QMessageBox.information(None, "原片快览", "已有原片快览正在启动。请稍后再试。")
        return 1
    desktop = Desktop(app)
    server = QLocalServer(desktop)
    server.setSocketOptions(QLocalServer.SocketOption.UserAccessOption)
    QLocalServer.removeServer(name)
    if server.listen(name):
        server.newConnection.connect(lambda: receive(server, desktop))

    def log_exception(type_, value, tb):
        with (data / "errors.log").open("a", encoding="utf-8") as log:
            traceback.print_exception(type_, value, tb, file=log)

    sys.excepthook = log_exception
    if not desktop.open_paths(inputs):
        previous = desktop.store.data.get("last")
        if not inputs and isinstance(previous, dict) and previous.get("folder"):
            opened = desktop.open_paths([previous["photo"] or previous["folder"]], previous.get("recursive", False))
            if not opened:
                desktop.open_paths([previous["folder"]], previous.get("recursive", False))
        if not desktop.windows:
            desktop.new_window()
    status = app.exec()
    for pool in desktop.images.pools.values():
        pool.waitForDone()
    return status


if __name__ == "__main__":
    raise SystemExit(main())
