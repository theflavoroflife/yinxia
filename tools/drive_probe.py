"""设计 §19.18 的 Windows 预验：只读授权、列测试目录、读取字节区间并试续期。"""

import argparse
import base64
import hashlib
import json
import re
import secrets
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPEN = build_opener(NoRedirect()).open
AUTH = "https://accounts.google.com/o/oauth2/v2/auth"
TOKEN = "https://oauth2.googleapis.com/token"
FILES = "https://www.googleapis.com/drive/v3/files"
DRIVE_ID = r"[A-Za-z0-9_-]+"


def authorize(client):
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest())
    state = secrets.token_urlsafe(32)
    reply = {}

    class Callback(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass  # 回调 URL 里有一次性授权码。

        def do_GET(self):
            url = urlsplit(self.path)
            params = parse_qs(url.query)
            if url.path != "/callback" or not secrets.compare_digest(
                state, params.get("state", [""])[0]
            ):
                self.send_error(400)
                return
            reply.update(params)
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write("可以关闭此页，返回终端查看验证结果。".encode())

    with HTTPServer(("127.0.0.1", 0), Callback) as server:
        redirect = f"http://127.0.0.1:{server.server_port}/callback"
        query = urlencode({
            "client_id": client["client_id"], "redirect_uri": redirect,
            "response_type": "code", "scope": "https://www.googleapis.com/auth/drive.readonly",
            "code_challenge": challenge.decode().rstrip("="),
            "code_challenge_method": "S256", "state": state,
            "access_type": "offline", "prompt": "consent",
        })
        if not webbrowser.open(f"{AUTH}?{query}"):
            raise ValueError("打不开默认浏览器")
        server.timeout = 1
        deadline = time.monotonic() + 180
        while not reply and time.monotonic() < deadline:
            server.handle_request()
    if not reply.get("code"):
        raise ValueError("未完成 Google 授权或授权已超时")
    return exchange(client, {
        "code": reply["code"][0], "code_verifier": verifier,
        "redirect_uri": redirect, "grant_type": "authorization_code",
    })


def exchange(client, fields):
    payload = {"client_id": client["client_id"], **fields}
    if client.get("client_secret"):
        payload["client_secret"] = client["client_secret"]
    with OPEN(Request(TOKEN, data=urlencode(payload).encode()), timeout=12) as response:
        return json.load(response)


def parse_target(target):
    if re.fullmatch(DRIVE_ID, target):
        return "folder", target  # 兼容此前的文件夹 ID 参数。
    url = urlsplit(target)
    match = re.fullmatch(
        rf"/(?:(file)/d|(drive)/folders)/({DRIVE_ID})(?:/view|/edit|/)?", url.path
    )
    if url.netloc != "drive.google.com" or url.scheme != "https" or not match:
        raise ValueError("请填写 Google Drive 文件链接、文件夹链接或文件夹 ID")
    return ("file" if match[1] else "folder"), match[3]


def folder_audio(folder_id, auth):
    query = urlencode({
        "q": f"'{folder_id}' in parents and trashed = false",
        "fields": "files(id,mimeType,size),nextPageToken", "pageSize": 100,
    })
    with OPEN(Request(f"{FILES}?{query}", headers=auth), timeout=12) as response:
        listing = json.load(response)
    print("列出测试目录成功。")
    audio = next((f for f in listing["files"]
                  if f.get("mimeType", "").startswith("audio/")
                  and int(f.get("size", 0)) >= 4096), None)
    if audio is None:
        raise ValueError("测试目录第一页没有可用音频，请将一首 MP3 放在目录顶层")
    return audio


def probe_target(kind, file_id, token):
    auth = {"Authorization": "Bearer " + token["access_token"]}
    if kind == "folder":
        audio = folder_audio(file_id, auth)
    else:
        metadata = f"{FILES}/{file_id}?fields=id,mimeType,size"
        with OPEN(Request(metadata, headers=auth), timeout=12) as response:
            audio = json.load(response)
        if int(audio.get("size", 0)) < 2048:
            raise ValueError("文件不足 2048 字节，请选一首测试音乐")
        print("读取测试文件信息成功。")
    audio_id = audio["id"]
    if not re.fullmatch(DRIVE_ID, audio_id):
        raise ValueError("Drive 返回了无效文件 ID")
    req = Request(f"{FILES}/{audio_id}?alt=media",
                  headers={**auth, "Range": "bytes=1024-2047"})
    with OPEN(req, timeout=12) as response:
        expected = f"bytes 1024-2047/{audio['size']}"
        if response.status != 206 or response.headers.get("Content-Range") != expected:
            raise ValueError("Drive 未返回匹配的 HTTP 206 区间")
        if len(response.read(1025)) != 1024:
            raise ValueError("Drive 返回的字节数不符")
    print("分段读取成功（HTTP 206，1024 字节）。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("credentials", type=Path, help="从 Google 下载的桌面客户端 JSON")
    parser.add_argument("target", help="测试音乐文件链接、文件夹链接或文件夹 ID")
    args = parser.parse_args()
    try:
        kind, file_id = parse_target(args.target)
        try:
            client = json.loads(args.credentials.read_text(encoding="utf-8-sig"))["installed"]
        except (OSError, ValueError, KeyError) as error:
            raise ValueError("无法读取桌面客户端 OAuth JSON") from error
        if not isinstance(client, dict) or not client.get("client_id"):
            raise ValueError("OAuth JSON 缺少桌面客户端 ID")
        # 先验证命令行能连 Google，避免在浏览器授权后才发现令牌无法交换。
        discovery = "https://www.googleapis.com/discovery/v1/apis/drive/v3/rest"
        with OPEN(discovery, timeout=8):
            pass
        token = authorize(client)
        probe_target(kind, file_id, token)
        if not token.get("refresh_token"):
            raise ValueError("未获得刷新令牌")
        updated = exchange(client, {
            "grant_type": "refresh_token", "refresh_token": token["refresh_token"],
        })
        if not updated.get("access_token"):
            raise ValueError("续期未返回访问令牌")
        print("即时续期成功。长期有效性仍需在之后复测。")
    except HTTPError as error:
        parser.exit(1, f"Google 请求失败（HTTP {error.code}）。\n")
    except URLError as error:
        if getattr(error.reason, "winerror", None) == 10013:
            parser.exit(1, "当前进程的出站连接被 Windows 拒绝（WinError 10013）。\n")
        parser.exit(1, "命令行无法连接 Google，请检查此环境的网络。\n")
    except ValueError as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
