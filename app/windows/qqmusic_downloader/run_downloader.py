"""§6.5：用音匣指定的下载目录启动随附的 Textual 下载器。

在上游的界面上补了几样音匣这边需要的东西：启动目录走环境变量、Ctrl+V 粘贴 Cookie（传统控制台里
自己读系统剪贴板，Windows Terminal 里整理终端贴进来的文本，两种窗口结果一样）、
键盘选目录、缺省音质 FLAC、搜索结果一键全选；批量下载不因为一首失败就停下，每首没下成的
都说清原因，所选音质没有文件时按开关降一档（原因、汇总和「本次下载结果」窗口都在这个文件里）。
"""

import asyncio
import atexit
from collections.abc import Callable
import ctypes
from ctypes import wintypes
from dataclasses import dataclass
from importlib.resources import files
import logging
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import webbrowser

from qqmusicdownloader.domain import SongRecord
from qqmusicdownloader.infrastructure.crypto import bridge
from qqmusicdownloader.services import DownloadService
from qqmusicdownloader.ui.app import QQMusicApp
from qqmusicdownloader.ui.widgets.actions_panel import ActionsPanel
from qqmusicdownloader.ui.widgets.path_panel import PathPanel
from qqmusicdownloader.ui.widgets.results_panel import ResultsPanel
from textual import events, on
from textual.app import ComposeResult
from textual.binding import Binding
from textual.containers import Horizontal, Vertical, VerticalScroll
from textual.events import MouseScrollDown
from textual.message import Message
from textual.screen import ModalScreen
from textual.widgets import Button, Checkbox, Footer, Header, Input, Label, OptionList, Static
from textual.widgets.option_list import Option


QQ_MUSIC_URL = "https://y.qq.com/"
# 音质编号同上游：1 = M4A 128k，2 = MP3 320k，3 = FLAC。缺省选 FLAC（用户 2026-12-07 定的）。
DEFAULT_QUALITY = "3"
# 所选音质拿不到文件时依次往下试的顺序（只会降，不会升）
QUALITY_NAMES = {3: "FLAC", 2: "320k MP3", 1: "128k M4A"}
QUALITY_SIZE_KEYS = {3: "flac", 2: "320", 1: "128"}
LOWER_QUALITIES = {3: (2, 1), 2: (1,), 1: ()}
LOGGER = logging.getLogger("yinxia.downloader")
COOKIE_HELP_TEXT = """
1. 在 Edge 打开 QQ 音乐网页版（y.qq.com），登录自己的账号。
2. 按 F12，打开「网络（Network）」。刷新网页，再打开一个歌单。
3. 在请求列表里找状态为 200、类型为 xhr 的 QQ 音乐接口，例如 musics.fcg。
4. 点开请求，在「标头 → 请求标头」找到 Cookie。复制冒号后面的整行内容，
   形如「名称=值; 名称=值」。如果这条请求没有 Cookie，换一条接口请求。
5. 点「返回填写」，按 Ctrl+V，再按回车或点「保存 Cookie」。

Cookie 是登录凭证，只在自己的下载器里填写。退出账号或登录过期后，
请重新登录网页并复制新的值。下载器关闭后，再次打开需要粘贴。
""".strip()


@dataclass
class SongOutcome:
    """一首歌在一批下载里的结果。

    status：ok 新下载；exists 之前下过、跳过；downgraded 所选音质没有文件，降级后下载；
    failed 没下载成。reason 是给用户看的一句话，detail 是上游的原始报错（排障用）。
    """

    label: str
    status: str
    quality: int | None = None
    reason: str = ""
    detail: str = ""


class ReasonCatcher(logging.Handler):
    """下载一首歌的这段时间里收下上游打的日志。

    上游把失败原因只写进日志（「musics.fcg 返回空 purl」「下载请求失败: HTTP 403」……），
    交给界面的只有一个 False；日志打到 stderr，在 Textual 画的窗口里看不到。
    """

    def __init__(self) -> None:
        super().__init__(level=logging.INFO)
        self.errors: list[str] = []
        self.notes: list[str] = []

    def emit(self, record: logging.LogRecord) -> None:
        try:
            text = record.getMessage()
        except Exception:  # noqa: BLE001 - 日志参数有问题时不能反过来把下载带崩
            return
        (self.errors if record.levelno >= logging.WARNING else self.notes).append(text)


def quality_missing(song: SongRecord, quality: int) -> bool:
    """搜索结果里带着每种音质的文件大小，为 0 就是服务器上没有这个文件。没有这项信息时当作有。"""
    return (song.get("size") or {}).get(QUALITY_SIZE_KEYS[quality]) == 0


def explain_failure(errors: list[str], song: SongRecord, quality: int) -> tuple[str, str]:
    """把上游这一首歌打的错误日志翻译成原因。返回（类别，一句话）。

    类别只有 missing / denied 表示「这首歌没有这个音质」，可以接着试低一档；
    其余类别（网络、服务器、磁盘）换音质也没用，直接算这一首失败。
    """
    text = "\n".join(errors)
    name = QUALITY_NAMES[quality]
    if "空 purl" in text or "缺少 midurlinfo" in text:
        if quality_missing(song, quality):
            return "missing", f"QQ音乐上没有这首歌的 {name} 文件"
        return "denied", f"账号拿不到这首歌的 {name}（需要会员，或这首歌不允许下载）"
    if "HTTP " in text:
        code = text.rsplit("HTTP", 1)[-1].strip()[:8]
        return "server", f"文件服务器拒绝下载（HTTP {code}），Cookie 可能已过期，或账号没有权限"
    if "content-length" in text:
        return "server", "文件服务器没有返回文件（可能被限制下载）"
    if "musics.fcg 请求失败" in text:
        return "network", "请求 QQ 音乐接口失败（网络不通，或接口暂时不可用）"
    if "解密失败" in text or "无法解析为 JSON" in text:
        return "server", "QQ 音乐接口返回了意料之外的内容（接口可能变了）"
    if "歌曲信息不完整" in text:
        return "io", "歌曲信息不完整，没法确定是哪一首"
    if "下载失败" in text or "下载时出错" in text:
        return "io", "下载文件出错（网络中断，或磁盘写入失败）"
    return "other", "下载失败，上游没有给出具体原因"


def compose_reason(attempts: list[tuple[int, str]], final: int | None) -> str:
    """把逐个音质试过的原因并成一句话。final 是最后改成下载的音质，None 表示都没成。"""
    missing = [QUALITY_NAMES[q] for q, reason in attempts if reason.startswith("QQ音乐上没有")]
    denied = [QUALITY_NAMES[q] for q, reason in attempts if reason.startswith("账号拿不到")]
    parts: list[str] = []
    if missing:
        parts.append(f"QQ音乐上没有这首歌的 {'、'.join(missing)} 文件")
    if denied:
        parts.append(f"账号拿不到这首歌的 {'、'.join(denied)}（需要会员，或这首歌不允许下载）")
    parts += [reason for _, reason in attempts
              if not reason.startswith(("QQ音乐上没有", "账号拿不到"))]
    text = "；".join(parts) or "没有拿到下载地址"
    if final is not None:
        text += f"，已改下 {QUALITY_NAMES[final]}"
    return text


def summarize(outcomes: list[SongOutcome]) -> str:
    """一批下载结束后状态行上的汇总。"""
    done = sum(outcome.status in ("ok", "exists") for outcome in outcomes)
    downgraded = sum(outcome.status == "downgraded" for outcome in outcomes)
    failed = sum(outcome.status == "failed" for outcome in outcomes)
    if not downgraded and not failed:
        return f"✅ 已完成 {len(outcomes)} 首歌曲下载"
    parts = [f"成功 {done}"]
    if downgraded:
        parts.append(f"降级 {downgraded}")
    if failed:
        parts.append(f"失败 {failed}")
    mark = "❌" if failed and not done and not downgraded else ("⚠" if failed else "⬇")
    return f"{mark} 共 {len(outcomes)} 首：{'，'.join(parts)}（按 F9 看详情）"


def result_lines(outcomes: list[SongOutcome]) -> list[str]:
    """「本次下载结果」窗口里的每一行。"""
    done = sum(outcome.status in ("ok", "exists") for outcome in outcomes)
    downgraded = sum(outcome.status == "downgraded" for outcome in outcomes)
    failed = sum(outcome.status == "failed" for outcome in outcomes)
    lines = [f"成功 {done} · 降级 {downgraded} · 失败 {failed}", ""]
    for outcome in outcomes:
        if outcome.status in ("ok", "exists"):
            suffix = "（之前已下载，跳过）" if outcome.status == "exists" else ""
            lines.append(f"✅ {outcome.label}  {QUALITY_NAMES[outcome.quality]}{suffix}")
        elif outcome.status == "downgraded":
            lines.append(f"⬇ {outcome.label}  {outcome.reason}")
        else:
            lines.append(f"❌ {outcome.label}  {outcome.reason}")
            lines.extend(f"     {text}" for text in outcome.detail.splitlines())
    return lines


class ResultScreen(ModalScreen[None]):
    """一批下载结束后列出每首歌的结果：哪几首没下成、原因是什么。"""

    BINDINGS = [("escape", "dismiss", "关闭"), ("enter", "dismiss", "关闭")]
    CSS = """
    ResultScreen {
        align: center middle;
    }
    #result-dialog {
        width: 94%;
        max-width: 110;
        height: 92%;
        max-height: 26;
        background: $surface;
        border: solid $secondary;
        padding: 0 1;
    }
    #result-title {
        height: 1;
        text-style: bold;
    }
    #result-lines {
        height: 1fr;
    }
    #result-hint {
        height: 1;
        color: $text-muted;
    }
    """

    def __init__(self, lines: list[str]) -> None:
        super().__init__()
        self._lines = lines

    def compose(self) -> ComposeResult:
        with Vertical(id="result-dialog"):
            yield Label("本次下载结果", id="result-title")
            # 歌名里可能有方括号，一律不按标记解析
            with VerticalScroll(id="result-lines"):
                for line in self._lines:
                    yield Static(line, markup=False)
            yield Label("回车 / Esc 关闭", id="result-hint")

    def action_dismiss(self) -> None:
        self.dismiss()


def read_windows_clipboard() -> str:
    # Textual 的应用剪贴板与 Edge 使用的系统剪贴板独立。
    user32 = ctypes.WinDLL("user32")
    kernel32 = ctypes.WinDLL("kernel32")
    user32.OpenClipboard.argtypes = (wintypes.HWND,)
    user32.GetClipboardData.argtypes = (wintypes.UINT,)
    user32.GetClipboardData.restype = wintypes.HANDLE
    kernel32.GlobalLock.argtypes = (wintypes.HGLOBAL,)
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalSize.argtypes = (wintypes.HGLOBAL,)
    kernel32.GlobalSize.restype = ctypes.c_size_t
    kernel32.GlobalUnlock.argtypes = (wintypes.HGLOBAL,)
    if not user32.OpenClipboard(None):
        return ""
    try:
        cf_unicode_text = 13
        handle = user32.GetClipboardData(cf_unicode_text)
        if not handle:
            return ""
        length = kernel32.GlobalSize(handle) // ctypes.sizeof(ctypes.c_wchar)
        if not length:
            return ""
        address = kernel32.GlobalLock(handle)
        if not address:
            return ""
        try:
            return ctypes.wstring_at(address, length).partition("\0")[0]
        finally:
            kernel32.GlobalUnlock(handle)
    finally:
        user32.CloseClipboard()


class CookieHelpScreen(ModalScreen[None]):
    BINDINGS = [("escape", "dismiss", "返回")]
    CSS = """
    CookieHelpScreen {
        align: center middle;
    }
    #cookie-help-dialog {
        width: 90%;
        max-width: 76;
        height: 90%;
        max-height: 22;
        background: $surface;
        border: solid $secondary;
        padding: 0 1;
    }
    #cookie-help-title {
        height: 1;
        text-style: bold;
    }
    #cookie-help-steps {
        height: 1fr;
    }
    #cookie-help-actions {
        height: 3;
    }
    """

    def compose(self) -> ComposeResult:
        with Vertical(id="cookie-help-dialog"):
            yield Label("Cookie 获取说明", id="cookie-help-title")
            with VerticalScroll(id="cookie-help-steps"):
                yield Static(COOKIE_HELP_TEXT, markup=False)
            with Horizontal(id="cookie-help-actions"):
                yield Button("打开 QQ 音乐网页版", id="open-qq-music", variant="primary")
                yield Button("返回填写", id="close-cookie-help")

    @on(Button.Pressed, "#open-qq-music")
    def open_qq_music(self) -> None:
        try:
            if webbrowser.open(QQ_MUSIC_URL):
                return
        except (OSError, webbrowser.Error):
            pass
        self.notify("浏览器未能打开，请在 Edge 访问 y.qq.com。", severity="warning")

    @on(Button.Pressed, "#close-cookie-help")
    def close_help(self) -> None:
        self.dismiss()


class FolderList(OptionList):
    """文件夹列表：上下移动，回车进入高亮的那一项，空格选中当前目录，Backspace 回上一级。"""

    class ChooseCurrent(Message):
        """用户要选中列表上方显示的当前目录。"""

    class UpRequested(Message):
        """用户要回上一级。"""

    BINDINGS = [
        Binding("space", "choose_current", "选中当前目录"),
        Binding("backspace", "go_up", "上一级"),
    ]

    def action_choose_current(self) -> None:
        self.post_message(self.ChooseCurrent())

    def action_go_up(self) -> None:
        self.post_message(self.UpRequested())


class DirectoryPickerScreen(ModalScreen[Path | None]):
    """用键盘浏览文件夹来选下载目录，不用手敲路径。

    上下移动，回车进入高亮的文件夹（第一项「..」回上一级），空格选中上方显示的当前目录。
    一直往上到头是各个盘符，所以别的盘也能选。关掉时把选中的目录交给调用方，取消给 None。
    """

    BINDINGS = [("escape", "cancel", "取消")]
    CSS = """
    DirectoryPickerScreen {
        align: center middle;
    }
    #picker-dialog {
        width: 92%;
        max-width: 90;
        height: 90%;
        max-height: 20;
        background: $surface;
        border: solid $secondary;
        padding: 0 1;
    }
    #picker-dialog Label {
        height: 1;
    }
    #picker-dialog FolderList {
        height: 1fr;
    }
    #picker-hint {
        color: $text-muted;
    }
    #picker-actions {
        height: 3;
    }
    #picker-actions Button {
        margin-right: 1;
    }
    """

    def __init__(self, start: Path) -> None:
        super().__init__()
        # None 表示最上面一层：各个盘符
        self._current: Path | None = start

    def compose(self) -> ComposeResult:
        with Vertical(id="picker-dialog"):
            yield Label("", id="picker-path", markup=False)
            yield FolderList(id="picker-list", markup=False)
            yield Label("↑↓ 移动  回车 进入  Backspace 上一级  空格 选中当前目录", id="picker-hint")
            with Horizontal(id="picker-actions"):
                yield Button("选择此目录", id="picker-choose", variant="primary")
                yield Button("上一级", id="picker-up")
                yield Button("取消", id="picker-cancel")

    def on_mount(self) -> None:
        self._reload()
        self.call_after_refresh(self.query_one(FolderList).focus)

    def _reload(self) -> None:
        listing = self.query_one(FolderList)
        listing.clear_options()
        unreadable = False
        if self._current is None:
            options = [Option(f"磁盘 {drive}", id=f"drive:{drive}") for drive in os.listdrives()]
        else:
            names: list[str] = []
            try:
                with os.scandir(self._current) as entries:
                    names = sorted(
                        (entry.name for entry in entries
                         if entry.is_dir() and not entry.name.startswith(".")),
                        key=str.lower)
            except OSError:
                # 读不了的目录（没有权限、光盘没放）只留「..」
                unreadable = True
            options = [Option("..", id="up")]
            options += [Option(name, id=f"dir:{name}") for name in names]
        listing.add_options(options)
        listing.highlighted = 0
        at_drives = self._current is None
        title = "此电脑" if at_drives else f"当前目录：{self._current}"
        self.query_one("#picker-path", Label).update(title + ("（无法读取这个目录）" if unreadable else ""))
        self.query_one("#picker-choose", Button).disabled = at_drives
        self.query_one("#picker-up", Button).disabled = at_drives

    def on_option_list_option_selected(self, event: OptionList.OptionSelected) -> None:
        # 回车落在列表的哪一项上：进文件夹，或者回上一级
        option_id = event.option.id or ""
        if option_id == "up":
            self._go_up()
        elif option_id.startswith("drive:"):
            self._current = Path(option_id[len("drive:"):])
            self._reload()
        elif option_id.startswith("dir:") and self._current is not None:
            self._current = self._current / option_id[len("dir:"):]
            self._reload()

    def on_folder_list_up_requested(self, _: FolderList.UpRequested) -> None:
        self._go_up()

    def _go_up(self) -> None:
        if self._current is None:
            return
        parent = self._current.parent
        # 盘符根目录、共享根目录再往上就是各个盘符
        self._current = None if parent == self._current else parent
        self._reload()

    def on_folder_list_choose_current(self, _: FolderList.ChooseCurrent) -> None:
        self._choose()

    @on(Button.Pressed, "#picker-choose")
    def choose_pressed(self) -> None:
        self._choose()

    def _choose(self) -> None:
        if self._current is not None:
            self.dismiss(self._current)

    @on(Button.Pressed, "#picker-up")
    def up_pressed(self) -> None:
        self._go_up()

    @on(Button.Pressed, "#picker-cancel")
    def cancel_pressed(self) -> None:
        self.dismiss(None)

    def action_cancel(self) -> None:
        self.dismiss(None)


class SelectAllResultsPanel(ResultsPanel):
    """上游的搜索结果面板，标题行右边多了「全选 / 全不选」两个按钮。

    标题、列表、「已选 N 首」的摆法照上游（2cfd582 的 ResultsPanel.compose）。按钮放在列表
    前面，Tab 的顺序是「全选 → 全不选 → 列表 → 音质 → 开始下载」：在列表里勾完歌再去按
    「开始下载」，步数和没有这两个按钮时一样。
    """

    def compose(self) -> ComposeResult:
        with Horizontal(id="results-title-row"):
            yield Label("搜索结果", classes="section-title")
            yield Button("全选 Ctrl+A", id="select-all", compact=True)
            yield Button("全不选 Ctrl+D", id="select-none", compact=True)
        yield self._selection
        yield self._label

    @property
    def result_count(self) -> int:
        return self._selection.option_count

    def select_everything(self, selected: bool) -> int:
        """全选或全不选，返回选中的首数。"""
        if selected:
            self._selection.select_all()
        else:
            self._selection.deselect_all()
        return len(self._selection.selected)


class YinxiaDownloader(QQMusicApp):
    TITLE = "QQ 音乐下载器"
    CSS_PATH = None
    BINDINGS = [
        Binding("ctrl+v", "paste_clipboard", "粘贴", priority=True, show=False),
        # 搜索完焦点还在搜索框里，全选 / 全不选要在这时就管用，所以优先于输入框自己的
        # Ctrl+A（到行首，Home 照样能用）和 Ctrl+D（向右删一个字符）
        Binding("ctrl+a", "select_all", "全选", priority=True),
        Binding("ctrl+d", "select_none", "全不选", priority=True),
        Binding("f9", "show_results", "下载结果"),
    ]
    CSS = """
    #download-form {
        height: 1fr;
        padding: 0 1;
    }
    .section {
        height: auto;
        border: solid $secondary;
        padding: 0 1;
    }
    .section-title {
        height: 1;
        text-style: bold;
    }
    #cookie-box, #path-line, #search-line, #actions {
        layout: horizontal;
        height: 3;
    }
    Input, #quality {
        width: 1fr;
    }
    #actions Checkbox {
        width: auto;
        margin-left: 1;
    }
    #results-title-row {
        height: 1;
    }
    #results-title-row .section-title {
        width: 1fr;
    }
    #results-title-row Button {
        margin-left: 1;
    }
    #results {
        height: 8;
    }
    """

    def __init__(self) -> None:
        super().__init__()
        # 上游的 compose 挂的就是这个属性，换成带「全选 / 全不选」的那一版
        self.results_panel = SelectAllResultsPanel()
        # 最近一批下载里每首歌的结果，F9 随时可以再看
        self._last_outcomes: list[SongOutcome] = []

    def compose(self) -> ComposeResult:
        yield Header(show_clock=True)
        # 上游用固定高度的 Vertical。短窗口下多个区域被压扁，输入框被裁掉。
        with VerticalScroll(id="download-form"):
            yield self.cookie_panel
            yield self.path_panel
            yield self.search_panel
            yield self.results_panel
            yield self.actions_panel
            yield self.status_panel
        yield Footer()

    async def on_ready(self) -> None:
        # 缺省音质改选 FLAC。不能放在 App 的 on_mount 里：Select 自己挂载时会把值设回构造时
        # 的 128k（上游传的缺省值），Ready 在所有控件挂载完之后才发，这时改才留得住。
        self.actions_panel.reset_quality(DEFAULT_QUALITY)
        # 打开就把焦点放到 Cookie 输入框。外层是可获焦的滚动容器，排在焦点链最前，
        # 不这样做启动时焦点在容器上：这个窗口里鼠标点不动输入框，Ctrl+V 也就没处贴。
        self.query_one("#cookie-input", Input).focus()
        await self.query_one("#cookie-box").mount(
            Button("Cookie 获取说明", id="show-cookie-help"))
        # 下载目录那一行加一个「选择目录」：传统控制台窗口里鼠标点不进输入框，
        # 手敲完整路径又容易错，用键盘浏览文件夹来选。
        await self.query_one("#path-line").mount(Button("选择目录", id="pick-path"))
        # 所选音质没有文件时是不是自动降一档。缺省开（design.md §13.1）：
        # QQ 音乐上不少歌只有 128k、没有 FLAC，不开的话这些歌在 FLAC 档永远下不了。
        # 文案里的「没有」指左边选的那种音质，挨着放就不用写全。
        await self.query_one("#actions").mount(
            Checkbox("没有时自动降级", value=True, id="auto-downgrade"))

    def check_action(self, action: str, parameters: tuple[object, ...]) -> bool | None:
        if action == "paste_clipboard":
            # 「Cookie 获取说明」或「选择目录」盖在上面时不响应，免得贴到被盖住的输入框里
            return not isinstance(self.screen, (CookieHelpScreen, DirectoryPickerScreen))
        if action in ("select_all", "select_none"):
            # 有窗口盖在上面（说明页、选目录、下载结果）时不碰被盖住的搜索结果
            return not isinstance(self.screen, (CookieHelpScreen, DirectoryPickerScreen, ResultScreen))
        if action == "show_results":
            # 结果窗口已经开着就不再叠一个
            return bool(self._last_outcomes) and not isinstance(self.screen, ResultScreen)
        return super().check_action(action, parameters)

    def action_show_results(self) -> None:
        self.push_screen(ResultScreen(result_lines(self._last_outcomes)))

    def action_select_all(self) -> None:
        self._select_results(True)

    def action_select_none(self) -> None:
        self._select_results(False)

    def _select_results(self, selected: bool) -> None:
        panel = self.results_panel
        if not panel.result_count:
            self.set_status("还没有搜索结果，先搜索再全选")
            return
        count = panel.select_everything(selected)
        self.set_status(f"已全选 {count} 首" if selected else "已取消全部选择")

    @on(Button.Pressed, "#select-all")
    def select_all_pressed(self, event: Button.Pressed) -> None:
        event.stop()
        self._select_results(True)

    @on(Button.Pressed, "#select-none")
    def select_none_pressed(self, event: Button.Pressed) -> None:
        event.stop()
        self._select_results(False)

    def _song_label(self, song: SongRecord) -> str:
        name = self.normalize_text(song.get("name", "未知歌曲"))
        singer = self.normalize_text(song.get("singer", "未知歌手"))
        return f"{name} - {singer}"

    async def _start_download(self) -> None:
        # 上游的循环把这一批停在第一首失败的歌上（break），后面没轮到的全不下；
        # 失败原因只进日志，界面上只有一句「下载失败」。这里整批跑完，记下每首的结果，
        # 结束时汇总，有没下成的或降级的就弹出「本次下载结果」。
        if self.is_downloading:
            self.set_status("已有下载任务进行中")
            return

        service = self.service
        if not service:
            self.set_status("请先配置 Cookie")
            return

        indices = list(self.results_panel.selected_indices())
        if not indices:
            self.set_status("请先选择要下载的歌曲")
            return

        # 下载期间照样可以搜索，搜索会换掉 current_songs：先把这一批的歌固定下来
        queue = [self.current_songs[idx] for idx in indices if idx < len(self.current_songs)]
        if not queue:
            self.set_status("请先选择要下载的歌曲")
            return
        quality = self.actions_panel.get_quality()
        total = len(queue)

        self.is_downloading = True
        self.actions_panel.enable_start(False)
        self.actions_panel.enable_pause(True)
        self.status_panel.set_progress(total, 0)
        outcomes: list[SongOutcome] = []
        try:
            for position, song in enumerate(queue, start=1):
                # 暂停只在下载单个文件的间隙生效，换歌之前也等一下
                await service.global_pause_event.wait()
                label = self._song_label(song)
                self.set_status(f"下载中 ({position}/{total}): {label}")

                def note(extra: str, position: int = position, label: str = label) -> None:
                    self.set_status(f"下载中 ({position}/{total}): {label}{extra}")

                outcomes.append(await self._download_song(song, quality, note))
                self.status_panel.set_progress(total, position)
        except Exception as exc:  # noqa: BLE001 - 兜底：前面几首的结果照样留得住
            LOGGER.exception("下载任务失败")
            outcomes.append(SongOutcome("这一批剩下的歌", "failed", reason=f"下载任务中断：{exc}"))
        finally:
            self.is_downloading = False
            self.actions_panel.enable_pause(False)
            self.actions_panel.enable_start(True)
            await asyncio.sleep(1)
            self.status_panel.set_progress(0, 0)

        self._last_outcomes = outcomes
        self.set_status(summarize(outcomes))
        if any(outcome.status in ("failed", "downgraded") for outcome in outcomes):
            self.push_screen(ResultScreen(result_lines(outcomes)))

    async def _download_song(self, song: SongRecord, quality: int,
                             note: Callable[[str], None] | None = None) -> SongOutcome:
        """下一首歌，返回它的结果。所选音质拿不到文件时依次往低一档试，其余失败不算数、直接报原因。"""
        service = self.service
        label = self._song_label(song)
        if service is None:
            return SongOutcome(label, "failed", reason="下载器还没有登录（没有可用的 Cookie）")

        candidates = [quality]
        if self.query_one("#auto-downgrade", Checkbox).value:
            candidates.extend(LOWER_QUALITIES[quality])
        missing = {candidate: quality_missing(song, candidate) for candidate in candidates}
        if all(missing.values()):
            # 文件大小这项信息偶尔不准：每种音质都说没有时，仍然按所选音质实际请求一次
            missing[quality] = False

        attempts: list[tuple[int, str]] = []
        details: list[str] = []
        for candidate in candidates:
            if missing[candidate]:
                attempts.append((candidate, f"QQ音乐上没有这首歌的 {QUALITY_NAMES[candidate]} 文件"))
                continue
            if candidate != quality and note is not None:
                note(f"（{'；'.join(reason for _, reason in attempts)}，改下 {QUALITY_NAMES[candidate]}）")
            catcher = ReasonCatcher()
            log = logging.getLogger("qqmusicdownloader")
            log.addHandler(catcher)
            try:
                success = await service.download_song(song, candidate)
            except ValueError as exc:
                success = False
                catcher.errors.append(f"歌曲信息不完整: {exc}")
            except Exception as exc:  # noqa: BLE001 - 和上游一样兜住，记下原因后去下一首
                LOGGER.exception("下载失败: %s", song)
                catcher.errors.append(f"下载时出错: {exc!r}")
            finally:
                log.removeHandler(catcher)
            if success:
                if candidate == quality:
                    exists = any("文件已存在" in text for text in catcher.notes)
                    return SongOutcome(label, "exists" if exists else "ok", quality)
                return SongOutcome(label, "downgraded", candidate,
                                   reason=compose_reason(attempts, candidate))
            kind, reason = explain_failure(catcher.errors, song, candidate)
            attempts.append((candidate, reason))
            details.extend(catcher.errors)
            if kind not in ("missing", "denied"):
                # 网络、服务器、磁盘的问题，换音质也没用
                break
        return SongOutcome(label, "failed", reason=compose_reason(attempts, None),
                           detail="\n".join(dict.fromkeys(text[:240] for text in details)))

    @on(Button.Pressed, "#pick-path")
    def pick_path(self, event: Button.Pressed) -> None:
        event.stop()
        # 输入框里已经是一个现成的目录就从那里开始浏览，否则从当前生效的目录开始
        typed = self.path_panel.get_candidate_path()
        try:
            start = Path(typed) if typed and Path(typed).is_dir() else self._download_path
        except (OSError, ValueError):
            start = self._download_path
        self.push_screen(DirectoryPickerScreen(start), callback=self._directory_chosen)

    def _directory_chosen(self, chosen: Path | None) -> None:
        if chosen is None:
            return
        # 和手敲路径后回车走同一条路：上游会建 Music / Lyrics 子目录、更新状态行，
        # 并记住这是用户自己选的目录（重新登录时不改回去）
        self.path_panel.set_path(str(chosen))
        self.path_panel.post_message(PathPanel.ApplyRequested(str(chosen)))

    async def on_event(self, event: events.Event) -> None:
        # 音匣有 Windows Terminal 时在里面打开这个程序（没有才退回传统控制台）。Windows Terminal
        # 把 Ctrl+V 留给自己（缺省绑定就是「粘贴」），剪贴板文本经 bracketed paste 以 Paste 事件
        # 进来；传统控制台不粘贴，Ctrl+V 到达程序时只是一个按键，走 action_paste_clipboard。
        # 两条路整理成同一个样子：Input 自带的粘贴是原样插到光标处、只取第一行。
        if isinstance(event, events.Paste) and not event.is_forwarded:
            self._paste_text(event.text)
            return
        await super().on_event(event)

    def action_paste_clipboard(self) -> None:
        # 传统控制台窗口不把系统剪贴板交给 Textual；
        # Input 自带的 Ctrl+V 只认 Textual 应用内的剪贴板（恒为空），所以这里读系统剪贴板。
        text = read_windows_clipboard()
        if not text.strip():
            self.notify("剪贴板没有可粘贴的文本，请重新复制 Cookie。", severity="warning")
            return
        self._paste_text(text)

    def _paste_text(self, text: str) -> None:
        # 焦点在别的输入框上就贴进那个框；其余情况整框替换 Cookie 输入框的内容，
        # 折行的内容并成一行，整行复制带上的「Cookie:」前缀去掉。
        text = " ".join(text.split())
        if not text:
            return
        field = self.query_one("#cookie-input", Input)
        if isinstance(self.focused, Input) and self.focused is not field:
            self.focused.replace(text, *self.focused.selection)
            return
        if text.lower().startswith("cookie:"):
            text = text[len("cookie:"):].lstrip()
        field.replace(text, 0, len(field.value))
        field.focus()

    @on(Button.Pressed, "#show-cookie-help")
    def show_cookie_help(self, event: Button.Pressed) -> None:
        event.stop()
        self.push_screen(
            CookieHelpScreen(),
            callback=lambda _: self.query_one("#cookie-input", Input).focus(),
        )


def create_app(directory: Path) -> QQMusicApp:
    app = YinxiaDownloader()
    # 上游在挂载时建立目录，在验证登录时恢复默认目录。先覆盖这两个值，
    # 就能避免建立默认的桌面目录，并在登录后保留音匣选择的位置。
    app._download_path = directory
    app._path_overridden = True
    return app


async def settle(pilot, rounds: int = 12) -> None:
    """等界面把排着队的事情做完再回来（只给自检用）。

    pilot.pause() 只保证「调用那一刻已经排队的消息」处理完，之后只是等 20 毫秒、看进程
    在这段时间里用没用 CPU。一次点击要经过屏幕、按钮、外层容器、应用各自独立的处理循环，
    一环处理完才给下一环发消息；其中一环被卡住二十毫秒以上（CI 的虚拟机上会这样）时
    pause 照样返回，断言就跑到了界面的前面——CI 上出过「说明页的返回已经点了，焦点还
    没回到 Cookie 输入框」。这里给应用和当前屏幕上每个控件的处理队列末尾各放一个回调，
    等它们全部执行；上一轮之后才排进来的消息由下一轮接着等，所以 12 轮够走完十几环的链，
    而且不靠真实时间。
    """
    app = pilot.app
    for _ in range(rounds):
        remaining = 0
        done = asyncio.Event()

        def processed() -> None:
            nonlocal remaining
            remaining -= 1
            if remaining == 0:
                done.set()

        for node in (app, *app.screen.walk_children(with_self=True)):
            if node.call_later(processed):
                remaining += 1
        if not remaining:
            return
        try:
            await asyncio.wait_for(done.wait(), timeout=30)
        except asyncio.TimeoutError:
            raise AssertionError("界面 30 秒内没有处理完排着队的消息") from None


async def click(pilot, selector: str) -> None:
    # 刚推上去或弹回来的屏幕要过一帧才有尺寸，紧接着点会落在屏幕外（偶发），
    # 所以先等目标在当前屏幕里排好位置。
    for _ in range(100):
        target = pilot.app.screen.query_one(selector).region
        if target.height and pilot.app.screen.region.contains_region(target):
            break
        await pilot.pause()
    assert await pilot.click(selector)
    # 点完等这一下引发的消息都处理完，后面的断言才不是在跟界面的处理循环赛跑
    await settle(pilot)


def release_node() -> None:
    # 上游把 Node 脚本复制进 %TEMP% 再启动，退出时只结束进程、不清目录，每开一次下载器
    # 漏掉约半 MB（这台机器 C 盘紧张）。正常退出时顺手删掉。刚结束的进程或杀毒软件
    # 可能还占着这几个文件，所以稍等重试几次。
    bridge._NODE_CLIENT.close()
    workspace = bridge._NODE_WORKSPACE
    for attempt in range(5):
        if workspace is None or not workspace.exists():
            return
        shutil.rmtree(workspace, ignore_errors=True)
        time.sleep(0.1 * (attempt + 1))


async def self_test() -> None:
    from unittest.mock import patch

    import aiohttp
    import aiofiles

    node = shutil.which("node")
    assert node and Path(node).parent == Path(__file__).resolve().parent
    subprocess.run([node, "--version"], check=True, capture_output=True)
    crypto = files("qqmusicdownloader.infrastructure.crypto.node_tools")
    assert crypto.joinpath("vendor.js").is_file()
    # 随包的 bridge.py 由 prepare 脚本打过补丁，和 Node 之间的管道按 UTF-8 读写。上游只写了
    # text=True，中文 Windows 上就按 GBK：搜索词到 Node 变成乱码；回复里带中文（保存 Cookie 的
    # 验证结果、搜索结果）直接 UnicodeDecodeError。两个方向各验一遍，只跑本地 Node，不碰网络。
    body, sign = bridge.encrypt_payload('{"query": "周杰伦"}')
    assert body and sign
    # 请求方向：送进 Node 的文本流必须是 UTF-8
    assert bridge._NODE_CLIENT._stdin.encoding.lower() == "utf-8"
    # 回复方向：Node 的错误信息是中文，按 GBK 读会变成乱码或抛 UnicodeDecodeError
    # （这一下会打一条 ERROR 日志，自检里先压掉，免得看着像构建出错）
    logging.getLogger("qqmusicdownloader.infrastructure.crypto.bridge").setLevel(logging.CRITICAL)
    try:
        bridge._node_request("nosuch")
    except bridge.NodeCryptoError as error:
        assert str(error) == "Node 返回错误: 未知 action: nosuch"
    else:
        raise AssertionError("Node should reject an unknown action")
    finally:
        logging.getLogger("qqmusicdownloader.infrastructure.crypto.bridge").setLevel(logging.NOTSET)
    release_node()
    with tempfile.TemporaryDirectory(prefix="yinxia-qq-test-") as path:
        output = Path(path) / "中文 下载"
        # 终端送进来的 bracketed paste 经 Textual 的解析器（Windows 驱动读控制台输入用的就是它）
        # 变成一个 Paste 事件、正文原样保留：下面按 Paste 事件整理粘贴内容的前提
        from textual._xterm_parser import XTermParser

        pasted = list(XTermParser().feed("\x1b[200~Cookie: a=1;\r\n b=2\r\n\x1b[201~"))
        assert [(type(event).__name__, getattr(event, "text", None)) for event in pasted] == [
            ("Paste", "Cookie: a=1;\r\n b=2\r\n")], ascii(pasted)
        app = create_app(output)
        async with app.run_test(size=(80, 24)) as pilot:
            await pilot.pause()
            assert (output / "Music").is_dir()
            assert app._download_path == output
            # 缺省音质是 FLAC（上游定的是 128k；Select 挂载时会设回构造时的值，所以要等 Ready 之后）
            assert app.actions_panel.get_quality() == 3
            assert app.query_one("#quality").value == "3"
            # 启动后焦点就在 Cookie 输入框上（不用先点一下）。on_ready 里的 focus() 是排到
            # 之后才生效的，先等它。
            await settle(pilot)
            assert app.focused is app.query_one("#cookie-input", Input), ascii(repr(app.focused))
            await click(pilot, "#show-cookie-help")
            assert isinstance(app.screen, CookieHelpScreen)
            with patch("webbrowser.open", return_value=True) as open_browser:
                await click(pilot, "#open-qq-music")
                open_browser.assert_called_once_with(QQ_MUSIC_URL)
            await click(pilot, "#close-cookie-help")
            assert app.focused == app.query_one("#cookie-input", Input), ascii(repr(app.focused))
            cookie = app.query_one("#cookie-input", Input)
            with patch.dict(globals(), {"read_windows_clipboard": lambda: "Cookie: example=trial;\r\n second=2\r\n"}):
                # 关掉说明后焦点回到 Cookie 输入框：Ctrl+V 读系统剪贴板并整框替换，
                # 折行的内容并成一行，整行复制带上的「Cookie:」前缀去掉
                cookie.value = "old=1"
                await pilot.press("ctrl+v")
                assert cookie.value == "example=trial; second=2"
                # 说明盖在上面时 Ctrl+V 不起作用
                await click(pilot, "#show-cookie-help")
                await pilot.press("ctrl+v")
                assert cookie.value == "example=trial; second=2"
                assert isinstance(app.screen, CookieHelpScreen)
                await pilot.press("escape")
                await pilot.pause()
                assert not isinstance(app.screen, CookieHelpScreen)
                # 焦点在别的输入框上时贴进那个框
                await click(pilot, "#search-input")
                await pilot.press("ctrl+v")
                assert app.query_one("#search-input", Input).value == "Cookie: example=trial; second=2"
                assert cookie.value == "example=trial; second=2"
                app.query_one("#search-input", Input).value = ""
                # 音匣有 Windows Terminal 时在里面打开这个程序：Ctrl+V 由终端自己粘贴，文本经
                # bracketed paste 以 Paste 事件进来，整理的结果要和上面一样
                cookie.focus()
                cookie.value = "old=1"
                app.post_message(events.Paste("Cookie: example=trial;\r\n second=2\r\n"))
                await settle(pilot)
                assert cookie.value == "example=trial; second=2"
                assert app.focused is cookie, ascii(repr(app.focused))
                app.query_one("#search-input", Input).focus()
                app.post_message(events.Paste("Cookie: a=1;\n b=2"))
                await settle(pilot)
                assert app.query_one("#search-input", Input).value == "Cookie: a=1; b=2"
                assert cookie.value == "example=trial; second=2"
                app.query_one("#search-input", Input).value = ""
            await click(pilot, "#path-input")
            await click(pilot, "#search-input")
            await pilot.press("t", "e", "s", "t")
            assert app.query_one("#search-input", Input).value == "test"
            form = app.query_one("#download-form", VerticalScroll)
            app.post_message(MouseScrollDown(None, 5, 2, 0, 1, 0, False, False, False))
            await pilot.pause(0.3)
            assert form.scroll_y > 0
            form.focus()
            await pilot.press("pageup")
            await pilot.pause(0.3)
            assert form.scroll_y == 0

            # 「选择目录」：不手敲路径，用键盘浏览文件夹
            picked = output / "挑选"
            (picked / "子目录甲").mkdir(parents=True)
            (picked / "子目录乙").mkdir()
            shown = lambda: app.screen.query_one("#picker-path", Label).content  # noqa: E731
            await click(pilot, "#pick-path")
            assert isinstance(app.screen, DirectoryPickerScreen)
            listing = app.screen.query_one(FolderList)
            assert [option.id for option in listing.options] == [
                "up", "dir:Lyrics", "dir:Music", "dir:挑选"]
            # 回车进入高亮的文件夹；上下键移动
            listing.highlighted = 3
            await pilot.press("enter")
            assert shown() == f"当前目录：{picked}"
            await pilot.press("down", "enter")
            assert shown() == f"当前目录：{picked / '子目录乙'}"
            # Backspace 回上一级，空格选中当前目录
            await pilot.press("backspace")
            assert shown() == f"当前目录：{picked}"
            await pilot.press("space")
            await pilot.pause()
            assert not isinstance(app.screen, DirectoryPickerScreen)
            assert app.query_one("#path-input", Input).value == str(picked)
            assert app._download_path == picked
            assert app._path_overridden
            assert (picked / "Music").is_dir()
            # Esc 取消：目录不变
            await click(pilot, "#pick-path")
            assert shown() == f"当前目录：{picked}"
            await pilot.press("escape")
            await pilot.pause()
            assert not isinstance(app.screen, DirectoryPickerScreen)
            assert app._download_path == picked
            # 一直往上到头是各个盘符，这一层不能选；进入一个盘符后又能选
            await click(pilot, "#pick-path")
            for _ in range(12):
                await pilot.press("backspace")
            assert shown() == "此电脑"
            assert app.screen.query_one("#picker-choose", Button).disabled
            drives = os.listdrives()
            # 每次打开都是新的选择窗口，要重新取列表（上面那个已经随旧窗口关掉了）
            assert [option.id for option in app.screen.query_one(FolderList).options] == [
                f"drive:{drive}" for drive in drives]
            await pilot.press("enter")
            assert shown() == f"当前目录：{Path(drives[0])}"
            assert not app.screen.query_one("#picker-choose", Button).disabled
            await pilot.press("escape")
            await pilot.pause()
            assert app._download_path == picked

            # 搜索结果一键全选 / 全不选。搜索这一步由假数据代替：直接把结果交给界面
            app.results_panel.set_options([(f"{i + 1}. 歌", i) for i in range(3)])
            selected = lambda: app.results_panel.selected_indices()  # noqa: E731
            status = lambda: app.query_one("#status-label", Label).content  # noqa: E731
            # 搜索完焦点还在搜索框里，Ctrl+A 就在这时按（输入框自己把 Ctrl+A 当「到行首」）
            await click(pilot, "#search-input")
            await pilot.press("ctrl+a")
            await pilot.pause()
            assert selected() == (0, 1, 2), ascii(selected())
            assert app.query_one("#selection-label", Label).content == "已选 3 首"
            assert status() == "已全选 3 首", ascii(status())
            await pilot.press("ctrl+d")
            await pilot.pause()
            assert selected() == ()
            assert status() == "已取消全部选择", ascii(status())
            # 说明页盖在上面时，Ctrl+D 不碰被盖住的搜索结果
            await pilot.press("ctrl+a")
            await click(pilot, "#show-cookie-help")
            await pilot.press("ctrl+d")
            await pilot.pause()
            assert selected() == (0, 1, 2), ascii(selected())
            await pilot.press("escape")
            await pilot.pause()
            # Tab 的顺序：搜索框 →「搜索」→ 全选 → 全不选 → 列表 → 音质（两个新按钮排在列表前面，
            # 勾完歌去「开始下载」的步数和原来一样）
            await click(pilot, "#search-input")
            await pilot.press("tab")
            assert app.focused is app.query_one("#search", Button), ascii(repr(app.focused))
            await pilot.press("tab")
            assert app.focused is app.query_one("#select-all", Button), ascii(repr(app.focused))
            await pilot.press("tab")
            assert app.focused is app.query_one("#select-none", Button), ascii(repr(app.focused))
            await pilot.press("tab")
            assert app.focused is app.query_one("#results"), ascii(repr(app.focused))
            await pilot.press("tab")
            assert app.focused is app.query_one("#quality"), ascii(repr(app.focused))
            # 两个按钮和「搜索结果」在同一行；短窗口里要先滚到它们
            select_all = app.query_one("#select-all", Button)
            form.scroll_to_widget(select_all, animate=False)
            await pilot.pause()
            row = next(strip.text for strip in app.screen._compositor.render_strips()
                       if "搜索结果" in strip.text)
            assert "全选 Ctrl+A" in row and "全不选 Ctrl+D" in row, ascii(row)
            await click(pilot, "#select-none")
            assert selected() == ()
            await click(pilot, "#select-all")
            assert selected() == (0, 1, 2)
            # 没有搜索结果时只提示，不报错
            app.results_panel.clear()
            await pilot.press("ctrl+a")
            await pilot.pause()
            assert status() == "还没有搜索结果，先搜索再全选", ascii(status())

        # 批量下载：一首失败不能停掉整批，每首没下成的都要说清原因；所选音质没有文件时降一档
        class FakeApi:
            """自检用的假接口：不联网，按歌返回事先定好的结果。"""

            def __init__(self, answers: dict[str, str]) -> None:
                # 每首歌的答案：ok 有文件；exists 文件已经在硬盘上；nofile 没有 FLAC；
                # gone 每种音质都没有；denied 账号拿不到；network 接口请求失败。日志照上游的说法打。
                self.answers = answers
                self.music_dir: Path | None = None
                self.requests: list[tuple[str, int]] = []

            def configure_download_dirs(self, base_dir: Path) -> None:
                self.music_dir = base_dir / "Music"

            async def get_song_url(self, songmid: str, media_mid: str, quality: int):
                self.requests.append((songmid, quality))
                answer = self.answers[songmid]
                log = logging.getLogger("qqmusicdownloader.infrastructure.qq_music_api")
                if (answer == "nofile" and quality == 3) or answer in ("gone", "denied"):
                    log.error("musics.fcg 返回空 purl，服务端消息: %s", "203.0.113.7;fnameHitCache_404")
                    return None
                if answer == "network":
                    log.error("musics.fcg 请求失败: %s", "TimeoutError()")
                    return None
                return f"https://example.invalid/{songmid}"

            async def download_with_lyrics(self, url, filename, quality, songmid, **kwargs):
                if self.answers[songmid] == "exists":
                    logging.getLogger(
                        "qqmusicdownloader.infrastructure.qq_music_api").info("文件已存在: %s", filename)
                    return True
                assert self.music_dir is not None
                (self.music_dir / f"{filename}.{quality}").write_bytes(b"0")
                return True

        def song(mid: str, flac: int = 1, s320: int = 1, s128: int = 1) -> SongRecord:
            return {"name": f"歌[{mid}]", "singer": "测试", "album": "专辑", "songmid": mid,
                    "media_mid": mid, "interval": 1, "size": {"flac": flac, "320": s320, "128": s128}}

        api = FakeApi({"ok": "ok", "part": "nofile", "none": "gone", "locked": "denied",
                       "flaky": "network", "kept": "exists"})
        songs = [song("ok"), song("part", flac=0), song("none", flac=0, s320=0, s128=0), song("locked"),
                 song("flaky"), song("kept")]
        app = create_app(Path(path) / "批量")
        app.service = DownloadService(api)

        async def run_batch(pilot, chosen: list[int]) -> list[SongOutcome]:
            app.results_panel.set_options([(f"{i + 1}. 歌", i) for i in range(len(songs))])
            for index in range(len(songs)):
                app.results_panel._selection.deselect(index)
            for index in chosen:
                app.results_panel._selection.select(index)
            app._last_outcomes = []
            api.requests.clear()
            app.post_message(ActionsPanel.StartRequested())
            for _ in range(200):
                await pilot.pause(0.05)
                if app._last_outcomes and not app.is_downloading:
                    return app._last_outcomes
            raise AssertionError(f"batch did not finish: {app.is_downloading=} "
                                 f"{app.query_one('#status-label', Label).content!r} {api.requests=} "
                                 f"{app.service=} {type(app.screen).__name__}")

        result_text = lambda: "\n".join(  # noqa: E731
            widget.content for widget in app.screen.query("#result-lines Static"))
        upstream_log = logging.getLogger("qqmusicdownloader")
        # 假接口照上游的说法打 ERROR 日志（失败原因就是从这里收的）。不再往根记录器传，
        # 免得自检的输出里一片红、看着像构建出错；下载器自己挂的收集器照样收得到。
        upstream_log.propagate = False
        try:
            async with app.run_test(size=(100, 30)) as pilot:
                await pilot.pause()
                assert app.query_one("#auto-downgrade", Checkbox).value is True
                # 搜索这一步由假接口代替：直接把搜索结果交给界面（正常是 _search_songs 填进去的）
                app.current_songs = songs
                # 全选。第三首之后就是失败的歌，后面三首照样要下
                outcomes = await run_batch(pilot, list(range(6)))
                assert [outcome.status for outcome in outcomes] == [
                    "ok", "downgraded", "failed", "failed", "failed", "exists"]
                assert outcomes[1].reason == "QQ音乐上没有这首歌的 FLAC 文件，已改下 320k MP3"
                # 每种音质的文件大小都是 0：按所选音质实际试了一次，报「都没有」
                assert outcomes[2].reason == "QQ音乐上没有这首歌的 FLAC、320k MP3、128k M4A 文件", ascii(outcomes[2])
                # 文件都在、账号拿不到：三档都试过
                assert outcomes[3].reason == "账号拿不到这首歌的 FLAC、320k MP3、128k M4A（需要会员，或这首歌不允许下载）"
                assert outcomes[4].reason.startswith("请求 QQ 音乐接口失败")
                # 搜索结果说没有的音质不再请求；网络问题不换音质硬试
                assert api.requests == [
                    ("ok", 3), ("part", 2), ("none", 3), ("locked", 3), ("locked", 2), ("locked", 1),
                    ("flaky", 3), ("kept", 3)]
                assert app.query_one("#status-label", Label).content == "⚠ 共 6 首：成功 2，降级 1，失败 3（按 F9 看详情）"
                assert isinstance(app.screen, ResultScreen)
                shown = result_text()
                assert "成功 2 · 降级 1 · 失败 3" in shown
                assert "✅ 歌[ok] - 测试  FLAC" in shown
                assert "✅ 歌[kept] - 测试  FLAC（之前已下载，跳过）" in shown
                assert "⬇ 歌[part] - 测试  QQ音乐上没有这首歌的 FLAC 文件，已改下 320k MP3" in shown
                assert "❌ 歌[flaky] - 测试  请求 QQ 音乐接口失败（网络不通，或接口暂时不可用）" in shown
                # 上游的原始报错跟在后面，排查时用
                assert "     musics.fcg 返回空 purl，服务端消息: 203.0.113.7;fnameHitCache_404" in shown
                await pilot.press("escape")
                await pilot.pause()
                assert not isinstance(app.screen, ResultScreen)
                await pilot.press("f9")
                await pilot.pause()
                assert isinstance(app.screen, ResultScreen)
                await pilot.press("enter")
                await pilot.pause()
                assert not isinstance(app.screen, ResultScreen)
                # 关掉自动降级：只试所选音质，失败原因照说，整批照样走完
                # （按搜索结果的顺序下载，和勾选的先后无关）
                app.query_one("#auto-downgrade", Checkbox).value = False
                api.requests.clear()
                outcomes = await run_batch(pilot, [1, 0])
                assert [(outcome.status, outcome.label) for outcome in outcomes] == [
                    ("ok", "歌[ok] - 测试"), ("failed", "歌[part] - 测试")], ascii(outcomes)
                assert outcomes[1].reason == "QQ音乐上没有这首歌的 FLAC 文件", ascii(outcomes[1])
                assert api.requests == [("ok", 3), ("part", 3)], api.requests
                assert isinstance(app.screen, ResultScreen)
                await pilot.press("escape")
                await pilot.pause()
                # 全部顺利时不弹结果窗口，状态行和上游一样
                outcomes = await run_batch(pilot, [0, 5])
                assert [outcome.status for outcome in outcomes] == ["ok", "exists"]
                assert app.query_one("#status-label", Label).content == "✅ 已完成 2 首歌曲下载"
                assert not isinstance(app.screen, ResultScreen)
        finally:
            upstream_log.propagate = True
    assert aiohttp.__version__ and aiofiles.__name__
    print("QQ Music downloader self-test passed")


def main() -> None:
    bundle = Path(__file__).resolve().parent
    os.environ["PATH"] = str(bundle) + os.pathsep + os.environ.get("PATH", "")
    os.environ.pop("QQMUSIC_COOKIE", None)
    if sys.argv[1:] == ["--self-test"]:
        asyncio.run(self_test())
        return
    directory = os.environ.get("QQMUSIC_DOWNLOAD_DIR")
    if not directory:
        raise SystemExit("Launch this downloader from Yinxia.")
    atexit.register(release_node)
    create_app(Path(directory)).run()


if __name__ == "__main__":
    main()
