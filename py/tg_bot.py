#!/usr/bin/env python3
"""
Angum Telegram Bot — Zero-Dependency Python 3 Management Bot (v4.10.5)
Modes:
  --pair --token <TOKEN> [--mode owner|admin] [--timeout 180] [--config /opt/angum/bot.json]
  --run [--config /opt/angum/bot.json]
  --notify '<JSON_EVENT>' [--config /opt/angum/bot.json]
  --add-admin <TG_ID> [--name "..."] [--config /opt/angum/bot.json]
  --remove-admin <TG_ID> [--config /opt/angum/bot.json]
  --list-admins [--config /opt/angum/bot.json]
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import html
import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

_BOT_PY_DIR = os.path.dirname(os.path.abspath(__file__))
if _BOT_PY_DIR not in sys.path:
    sys.path.insert(0, _BOT_PY_DIR)
try:
    from angum.audit import (
        ACTION_LABELS as AUDIT_ACTION_LABELS,
        append_audit,
        fmt_audit_ts,
        read_audit,
    )
    from angum.guides import (
        PLATFORMS as GUIDE_PLATFORMS,
        load_guide_markdown,
        markdown_to_telegram_html,
        sync_guides_from_github,
    )
except Exception:
    GUIDE_PLATFORMS = (
        ("android", "🤖 Android (Throne / Incy)", "android.md"),
        ("ios",     "🍎 iPhone / iOS (Karing / Incy)", "ios.md"),
        ("windows", "🪟 Windows (Throne)", "windows.md"),
        ("macos",   "🍏 macOS (Throne)", "macos.md"),
        ("linux",   "🐧 Linux (Throne)", "linux.md"),
    )
    load_guide_markdown = None
    markdown_to_telegram_html = None
    sync_guides_from_github = None
import uuid

DEFAULT_CONFIG = "/opt/angum/bot.json"
DEFAULT_ANGUM_BIN = "/usr/local/bin/angum"
DEFAULT_CLIENT_META = "/opt/angum/client_meta.json"
DEFAULT_EPHEMERAL_FILE = "/run/angum-bot-ephemeral.json"

_PY_DIR = os.path.dirname(os.path.abspath(__file__))
if _PY_DIR not in sys.path:
    sys.path.insert(0, _PY_DIR)
try:
    from angum.transport import LocalTransport as _LocalTransport
except Exception:
    _LocalTransport = None


def _ephemeral_store_path() -> str:
    return os.environ.get("ANGUM_BOT_EPHEMERAL") or DEFAULT_EPHEMERAL_FILE


def _append_persisted_ephemeral(chat_id: int, message_id: int) -> None:
    if not message_id:
        return
    path = _ephemeral_store_path()
    try:
        parent = os.path.dirname(os.path.abspath(path))
        os.makedirs(parent, exist_ok=True)
        data = {}
        if os.path.isfile(path):
            try:
                with open(path, "r", encoding="utf-8") as f:
                    loaded = json.load(f)
                if isinstance(loaded, dict):
                    data = loaded
            except Exception:
                data = {}
        key = str(int(chat_id))
        mids = [int(x) for x in data.get(key, []) if str(x).isdigit()]
        if int(message_id) not in mids:
            mids.append(int(message_id))
        data[key] = mids[-30:]
        fd, tmp_p = tempfile.mkstemp(dir=parent, prefix=".bot-eph.tmp.")
        with os.fdopen(fd, "w", encoding="utf-8") as wf:
            json.dump(data, wf)
        os.chmod(tmp_p, 0o600)
        os.replace(tmp_p, path)
    except Exception:
        pass


def _pop_persisted_ephemeral(chat_id: int, remove_mid: int = 0) -> list:
    path = _ephemeral_store_path()
    if not os.path.isfile(path):
        return []
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return []
        key = str(int(chat_id))
        if key not in data:
            return []
        if remove_mid:
            data[key] = [int(x) for x in data.get(key, []) if int(x) != int(remove_mid)]
            popped = [int(remove_mid)]
            if not data[key]:
                data.pop(key, None)
        else:
            popped = [int(x) for x in data.pop(key, []) if str(x).isdigit()]
        parent = os.path.dirname(os.path.abspath(path))
        fd, tmp_p = tempfile.mkstemp(dir=parent, prefix=".bot-eph.tmp.")
        with os.fdopen(fd, "w", encoding="utf-8") as wf:
            json.dump(data, wf)
        os.chmod(tmp_p, 0o600)
        os.replace(tmp_p, path)
        return popped
    except Exception:
        return []
PAIR_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
MAX_TG_FILE_BYTES = 49 * 1024 * 1024
CLIENTS_PER_PAGE = 8

PSIPHON_COUNTRIES = [
    ("NL", "🇳🇱 NL"), ("DE", "🇩🇪 DE"), ("US", "🇺🇸 US"),
    ("GB", "🇬🇧 GB"), ("FI", "🇫🇮 FI"), ("FR", "🇫🇷 FR"),
    ("SE", "🇸🇪 SE"), ("CH", "🇨🇭 CH"), ("PL", "🇵🇱 PL"),
    ("CZ", "🇨🇿 CZ"), ("AT", "🇦🇹 AT"), ("CA", "🇨🇦 CA"),
    ("SG", "🇸🇬 SG"), ("JP", "🇯🇵 JP"), ("AUTO", "⚡ AUTO"),
]

AWG_CPS_PRESETS = [
    ("1", "1. STUN / WebRTC (VoIP)"),
    ("2", "2. DTLS 1.2 (Client Hello)"),
    ("3", "3. NTPv4 + Gaming UDP"),
    ("4", "4. Mobile RU (iCloud DNS)"),
    ("5", "5. Minecraft Bedrock (RakNet)"),
    ("clear", "🗑 Очистить сигнатуры (I1–I5)"),
]

OPENFLUX_TRANSPORTS = [
    ("yandex", "Yandex Docs"),
    ("mailru", "Mail.ru Docs"),
    ("cupsonline", "Cups.online"),
    ("vyandex", "Yandex Volga"),
    ("boards", "Yandex Board"),
    ("avito", "Avito Code"),
    ("telemost", "Telemost"),
    ("oneme", "MAX / OneMe"),
]

DNS_PRESETS = [
    ("1.1.1.1, 1.0.0.1", "Cloudflare (1.1.1.1)"),
    ("94.140.14.14, 94.140.15.15", "AdGuard DNS (без рекламы)"),
    ("9.9.9.9, 149.112.112.112", "Quad9 Security"),
    ("1.1.1.2, 1.0.0.2", "Cloudflare Malware Block"),
]


def strip_ansi(s: str) -> str:
    if not s:
        return ""
    s = re.sub(r"\x1b\[[0-9;]*m", "", s)
    s = re.sub(r"\\033\[[0-9;]*m", "", s)
    s = re.sub(r"\[[0-9;]+m", "", s)
    return s.strip()


def fmt_bytes(b: int) -> str:
    val = float(b or 0)
    if val < 1024:
        return f"{int(val)} B"
    if val < 1048576:
        return f"{val / 1024:.2f} KiB"
    if val < 1073741824:
        return f"{val / 1048576:.2f} MiB"
    if val < 1099511627776:
        return f"{val / 1073741824:.2f} GiB"
    return f"{val / 1099511627776:.2f} TiB"


def fmt_last_seen(ts: int, online: bool) -> str:
    if online:
        return "🟢 Онлайн"
    if not ts:
        return "⚪ Не подключался"
    diff = max(0, int(time.time()) - int(ts))
    if diff < 3600:
        return f"🕒 {diff // 60} м. назад"
    if diff < 86400:
        return f"🕒 {diff // 3600} ч. {(diff % 3600) // 60} м. назад"
    return f"🕒 {diff // 86400} дн. назад"


def fmt_pause_reason(reason: str, auto_resume_at: int = 0) -> str:
    r = str(reason or "").strip()
    if not r:
        return ""
    if r == "sharing" or r.startswith("sharing:"):
        rem = int(auto_resume_at or 0) - int(time.time())
        if rem > 60:
            mins = max(1, (rem + 59) // 60)
            return f"лимит устройств — авто-снятие через ~{mins} мин"
        if rem > 0:
            return "лимит устройств — авто-снятие через <1 мин"
        return "лимит устройств"
    if r == "quota":
        return "исчерпана квота"
    if r == "expired":
        return "истёк срок"
    return r


def make_code(length: int = 6) -> str:
    return "".join(secrets.choice(PAIR_ALPHABET) for _ in range(length))


def load_bot_config(path: str) -> dict:
    if not os.path.exists(path):
        return {
            "schema": 1,
            "token": "",
            "bot_username": "",
            "owner_id": 0,
            "admins": [],
            "admin_meta": {},
            "notifications": True,
            "invites": {},
        }
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("Invalid bot.json format")
    data.setdefault("schema", 1)
    data.setdefault("token", "")
    data.setdefault("bot_username", "")
    data["owner_id"] = int(data.get("owner_id", 0) or 0)
    admins = [int(x) for x in data.get("admins", []) if str(x).isdigit()]
    if data["owner_id"] and data["owner_id"] not in admins:
        admins.insert(0, data["owner_id"])
    data["admins"] = list(dict.fromkeys(admins))
    data.setdefault("admin_meta", {})
    data.setdefault("notifications", True)
    data.setdefault("invites", {})
    return data


def save_bot_config(path: str, data: dict) -> None:
    d_dir = os.path.dirname(os.path.abspath(path))
    os.makedirs(d_dir, exist_ok=True)
    fd, tmp_p = tempfile.mkstemp(dir=d_dir, prefix=".bot.json.tmp.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
        os.chmod(tmp_p, 0o600)
        os.replace(tmp_p, path)
    except Exception:
        try:
            os.unlink(tmp_p)
        except OSError:
            pass
        raise


class TelegramAPI:
    def __init__(self, token: str, api_base: str = ""):
        self.token = token.strip()
        self.api_root = (api_base or os.environ.get("ANGUM_TG_API_BASE") or "https://api.telegram.org").rstrip("/")
        self.base_url = f"{self.api_root}/bot{self.token}"

    def call(self, method: str, params: dict = None, timeout: int = 20) -> dict:
        url = f"{self.base_url}/{method}"
        body = json.dumps(params or {}, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=body,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            raw = e.read().decode("utf-8", errors="ignore")
            try:
                return json.loads(raw)
            except Exception:
                return {"ok": False, "error_code": e.code, "description": raw or str(e)}
        except Exception as e:
            return {"ok": False, "description": str(e)}

    def call_multipart(self, method: str, fields: dict, file_field: str, filename: str, file_bytes: bytes, content_type: str = "application/octet-stream", timeout: int = 60) -> dict:
        boundary = f"----AngumBot{uuid.uuid4().hex}"
        chunks = []
        for k, v in (fields or {}).items():
            if v is None:
                continue
            val_s = json.dumps(v, ensure_ascii=False) if isinstance(v, (dict, list)) else str(v)
            chunks.append(
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="{k}"\r\n\r\n'
                f"{val_s}\r\n".encode("utf-8")
            )
        chunks.append(
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="{file_field}"; filename="{filename}"\r\n'
            f"Content-Type: {content_type}\r\n\r\n".encode("utf-8")
        )
        chunks.append(file_bytes)
        chunks.append(f"\r\n--{boundary}--\r\n".encode("utf-8"))
        body = b"".join(chunks)

        url = f"{self.base_url}/{method}"
        req = urllib.request.Request(
            url,
            data=body,
            headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            raw = e.read().decode("utf-8", errors="ignore")
            try:
                return json.loads(raw)
            except Exception:
                return {"ok": False, "error_code": e.code, "description": raw or str(e)}
        except Exception as e:
            return {"ok": False, "description": str(e)}

    def get_me(self) -> dict:
        return self.call("getMe", timeout=10)

    def delete_webhook(self) -> dict:
        return self.call("deleteWebhook", {"drop_pending_updates": False}, timeout=10)

    def set_my_commands(self, commands: list) -> dict:
        return self.call("setMyCommands", {"commands": commands}, timeout=10)

    def set_chat_menu_button(self, menu_button: dict) -> dict:
        return self.call("setChatMenuButton", {"menu_button": menu_button}, timeout=10)

    def get_updates(self, offset: int = 0, timeout: int = 25) -> dict:
        params = {"timeout": timeout, "allowed_updates": ["message", "callback_query"]}
        if offset:
            params["offset"] = offset
        return self.call("getUpdates", params, timeout=timeout + 10)

    @staticmethod
    def _strip_button_styles(reply_markup: dict) -> dict:
        if not isinstance(reply_markup, dict) or "inline_keyboard" not in reply_markup:
            return reply_markup
        return {
            **reply_markup,
            "inline_keyboard": [
                [{k: v for k, v in btn.items() if k != "style"} for btn in row]
                for row in reply_markup["inline_keyboard"]
            ],
        }

    def send_message(self, chat_id: int, text: str, reply_markup: dict = None, parse_mode: str = "HTML") -> dict:
        params = {
            "chat_id": chat_id,
            "text": text[:4096],
            "disable_web_page_preview": True,
        }
        if parse_mode:
            params["parse_mode"] = parse_mode
        if reply_markup:
            params["reply_markup"] = reply_markup
        res = self.call("sendMessage", params)
        if not res.get("ok") and reply_markup and "style" in str(res.get("description", "")).lower():
            params["reply_markup"] = self._strip_button_styles(reply_markup)
            res = self.call("sendMessage", params)
        return res

    def edit_message(self, chat_id: int, message_id: int, text: str, reply_markup: dict = None, parse_mode: str = "HTML") -> dict:
        params = {
            "chat_id": chat_id,
            "message_id": message_id,
            "text": text[:4096],
            "disable_web_page_preview": True,
        }
        if parse_mode:
            params["parse_mode"] = parse_mode
        if reply_markup:
            params["reply_markup"] = reply_markup
        res = self.call("editMessageText", params)
        if not res.get("ok") and reply_markup and "style" in str(res.get("description", "")).lower():
            params["reply_markup"] = self._strip_button_styles(reply_markup)
            res = self.call("editMessageText", params)
        if not res.get("ok") and "message is not modified" not in str(res.get("description", "")).lower():
            return self.send_message(chat_id, text, reply_markup=reply_markup, parse_mode=parse_mode)
        return res

    def delete_message(self, chat_id: int, message_id: int) -> dict:
        return self.call("deleteMessage", {"chat_id": chat_id, "message_id": int(message_id)}, timeout=10)

    def answer_callback(self, cb_id: str, text: str = "", show_alert: bool = False) -> dict:
        params = {"callback_query_id": cb_id}
        if text:
            params["text"] = text[:190]
        if show_alert:
            params["show_alert"] = True
        return self.call("answerCallbackQuery", params, timeout=10)

    def send_document(self, chat_id: int, file_path: str, caption: str = "", filename: str = "", reply_markup: dict = None) -> dict:
        with open(file_path, "rb") as f:
            raw = f.read()
        fn = filename or os.path.basename(file_path)
        fields = {"chat_id": chat_id, "parse_mode": "HTML"}
        if caption:
            fields["caption"] = caption[:1024]
        if reply_markup:
            fields["reply_markup"] = reply_markup
        return self.call_multipart("sendDocument", fields, "document", fn, raw)

    def send_photo_bytes(self, chat_id: int, png_bytes: bytes, caption: str = "", filename: str = "qr.png", reply_markup: dict = None) -> dict:
        fields = {"chat_id": chat_id, "parse_mode": "HTML"}
        if caption:
            fields["caption"] = caption[:1024]
        if reply_markup:
            fields["reply_markup"] = reply_markup
        return self.call_multipart("sendPhoto", fields, "photo", filename, png_bytes, content_type="image/png")

    def send_photo_id(self, chat_id: int, file_id: str, caption: str = "", reply_markup: dict = None) -> dict:
        params = {"chat_id": chat_id, "photo": file_id, "parse_mode": "HTML"}
        if caption:
            params["caption"] = caption[:1024]
        if reply_markup:
            params["reply_markup"] = reply_markup
        res = self.call("sendPhoto", params, timeout=25)
        if not res.get("ok") and reply_markup and "style" in json.dumps(reply_markup):
            params["reply_markup"] = self._strip_button_styles(reply_markup)
            res = self.call("sendPhoto", params, timeout=25)
        return res

    def download_file(self, file_id: str, dst_path: str, timeout: int = 60, max_bytes: int = 26214400) -> bool:
        info = self.call("getFile", {"file_id": file_id}, timeout=15)
        if not info.get("ok"):
            return False
        res = info.get("result") or {}
        fpath = res.get("file_path", "")
        fsize = int(res.get("file_size", 0) or 0)
        if not fpath or (max_bytes > 0 and fsize > max_bytes):
            return False
        url = f"{self.api_root}/file/bot{self.token}/{fpath}"
        written = 0
        try:
            with urllib.request.urlopen(url, timeout=timeout) as resp, open(dst_path, "wb") as wf:
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    written += len(chunk)
                    if max_bytes > 0 and written > max_bytes:
                        raise ValueError("file exceeds max_bytes limit")
                    wf.write(chunk)
            os.chmod(dst_path, 0o600)
            return True
        except Exception:
            try:
                if os.path.exists(dst_path):
                    os.unlink(dst_path)
            except OSError:
                pass
            return False


class AngumBridge:
    def __init__(self, angum_bin: str = ""):
        self.angum_bin = angum_bin or os.environ.get("ANGUM_BIN") or DEFAULT_ANGUM_BIN
        self.transport = _LocalTransport(angum_bin=self.angum_bin) if _LocalTransport else None

    def api(self, *args: str, timeout: int = 90, extra_env: dict = None) -> dict:
        if self.transport is not None:
            return self.transport.api(*args, timeout=timeout, extra_env=extra_env)
        cmd = [self.angum_bin, "api", *args]
        env = None
        if extra_env:
            env = dict(os.environ)
            env.update({str(k): str(v) for k, v in extra_env.items()})
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        except subprocess.TimeoutExpired:
            return {"ok": False, "error": f"Таймаут выполнения команды: angum api {' '.join(args)}"}
        except Exception as e:
            return {"ok": False, "error": strip_ansi(str(e))}

        out = (p.stdout or "").strip()
        for line in reversed(out.splitlines()):
            s = line.strip()
            if s.startswith("{") and s.endswith("}"):
                try:
                    obj = json.loads(s)
                    if isinstance(obj, dict) and not obj.get("ok") and "error" in obj:
                        obj["error"] = strip_ansi(str(obj["error"]))
                    return obj
                except Exception:
                    pass
        err = strip_ansi(p.stderr or out or f"exit code {p.returncode}")
        return {"ok": False, "error": err[:500]}

    def make_qr_png(self, payload: str) -> bytes:
        if not payload or not shutil.which("qrencode"):
            return b""
        try:
            p = subprocess.run(
                ["qrencode", "-8", "-l", "L", "-s", "8", "-m", "2", "-t", "PNG", "-o", "-"],
                input=payload.encode("utf-8"),
                capture_output=True,
                timeout=10,
            )
            if p.returncode == 0 and p.stdout:
                return p.stdout
        except Exception:
            pass
        return b""


def _is_pairing_code_match(text: str, code: str) -> bool:
    """Strict 6-char pairing code check (prevents unauthorized /start hijack)."""
    t = (text or "").strip()
    if not t or not code:
        return False
    parts = t.split()
    cmd0 = parts[0].split("@")[0].lower() if parts else ""
    if cmd0 == "/start":
        return len(parts) >= 2 and parts[1].upper() == code.upper()
    return t.upper() == code.upper()


def run_pairing(config_path: str, token: str, mode: str = "owner", timeout_sec: int = 180) -> int:
    cfg = load_bot_config(config_path)
    use_token = (token or cfg.get("token") or "").strip()
    if not use_token:
        sys.stderr.write("ERROR: Bot token is empty.\n")
        return 1

    tg = TelegramAPI(use_token)
    me = tg.get_me()
    if not me.get("ok"):
        sys.stderr.write(f"ERROR: Invalid bot token (getMe failed): {me.get('description', 'unknown')}\n")
        return 1

    bot_info = me.get("result", {})
    bot_user = bot_info.get("username", "")
    tg.delete_webhook()

    offset = 0
    drain = tg.get_updates(offset=0, timeout=0)
    if drain.get("ok") and drain.get("result"):
        offset = drain["result"][-1]["update_id"] + 1

    code = make_code(6)
    deep_link = f"https://t.me/{bot_user}?start={code}" if bot_user else ""

    print(f"BOT_USERNAME=@{bot_user}", flush=True)
    print(f"PAIR_CODE={code}", flush=True)
    if deep_link:
        print(f"PAIR_LINK={deep_link}", flush=True)
    print(f"WAITING_SECONDS={timeout_sec}", flush=True)

    deadline = time.time() + max(10, timeout_sec)
    while time.time() < deadline:
        rem = max(1, int(min(15, deadline - time.time())))
        res = tg.get_updates(offset=offset, timeout=rem)
        if not res.get("ok"):
            time.sleep(2)
            continue

        for upd in res.get("result", []):
            offset = upd["update_id"] + 1
            msg = upd.get("message") or {}
            chat = msg.get("chat") or {}
            if chat.get("type") != "private":
                continue
            sender = msg.get("from") or {}
            uid = int(sender.get("id", 0) or 0)
            if not uid:
                continue

            text = (msg.get("text") or "").strip()
            if not _is_pairing_code_match(text, code):
                tg.send_message(
                    uid,
                    "🔐 Бот ожидает подтверждения из консоли сервера.\n"
                    "Перейдите по одноразовой ссылке из терминала или отправьте 6-значный код подтверждения.",
                )
                continue

            first_name = " ".join(x for x in (sender.get("first_name"), sender.get("last_name")) if x).strip() or f"User {uid}"
            username = sender.get("username") or ""

            cfg["token"] = use_token
            cfg["bot_username"] = bot_user
            if mode == "owner" or not cfg.get("owner_id"):
                cfg["owner_id"] = uid
                role_label = "owner"
                reply_txt = (
                    f"✅ <b>Привязка выполнена!</b>\n\n"
                    f"Вы назначены <b>Владельцем (Owner)</b> Angum.\n"
                    f"Ваш Telegram ID: <code>{uid}</code>\n\n"
                    f"Служба бота запускается — через 2–3 секунды отправьте /start для открытия панели управления."
                )
            else:
                role_label = "admin"
                reply_txt = (
                    f"✅ <b>Доступ выдан!</b>\n\n"
                    f"Вы добавлены в список <b>администраторов</b> Angum.\n"
                    f"Ваш Telegram ID: <code>{uid}</code>\n\n"
                    f"Отправьте /start для открытия панели управления."
                )

            if uid not in cfg["admins"]:
                cfg["admins"].append(uid)
            cfg["admin_meta"][str(uid)] = {
                "name": first_name,
                "username": username,
                "role": "owner" if uid == cfg["owner_id"] else role_label,
                "added_at": int(time.time()),
            }
            save_bot_config(config_path, cfg)
            tg.send_message(uid, reply_txt)
            tg.get_updates(offset=offset, timeout=0)

            print(f"PAIRED_ID={uid}", flush=True)
            print(f"PAIRED_NAME={first_name}", flush=True)
            print(f"PAIRED_USERNAME={username}", flush=True)
            print(f"PAIRED_ROLE={'owner' if uid == cfg['owner_id'] else 'admin'}", flush=True)
            return 0

    sys.stderr.write("ERROR: Pairing timed out before receiving confirmation.\n")
    return 2


def run_notify(config_path: str, raw_payload: str) -> int:
    if not os.path.exists(config_path):
        return 0
    cfg = load_bot_config(config_path)
    if not cfg.get("token") or not cfg.get("notifications", True):
        return 0

    try:
        ev = json.loads(raw_payload)
    except Exception:
        return 1

    ev_type = str(ev.get("event", ""))
    target = str(ev.get("target", ""))
    detail = str(ev.get("detail", ""))
    tg = TelegramAPI(cfg["token"])

    del_kb = {"inline_keyboard": [[{"text": "🗑 Удалить", "callback_data": "ep:del"}]]}
    admin_kb = del_kb
    admin_msg = ""
    client_msg = ""

    if ev_type == "client_auto_paused":
        if detail.startswith("sharing:"):
            sp = detail.split(":", 3)
            ip_cnt = sp[1] if len(sp) > 1 else "3+"
            p_min = sp[2] if len(sp) > 2 else "15"
            ip_list = sp[3] if len(sp) > 3 else ""
            admin_msg = (
                f"🚨 <b>Анти-шеринг: авто-пауза клиента</b>\n"
                f"Клиент: <code>{html.escape(target)}</code>\n"
                f"Одновременных IP: <b>{html.escape(ip_cnt)}</b>\n"
                + (f"IP-адреса: <code>{html.escape(ip_list)}</code>\n" if ip_list else "")
                + f"Временная пауза: <b>{html.escape(p_min)} мин.</b>"
            )
            admin_kb = {
                "inline_keyboard": [
                    [{"text": "👤 Открыть клиента", "callback_data": f"c:v:{target}"},
                     {"text": "▶️ Снять паузу", "callback_data": f"c:unpause:{target}"}],
                    [{"text": "🔄 Перевыпустить ключи", "callback_data": f"c:reissueq:{target}"},
                     {"text": "🗑 Удалить", "callback_data": "ep:del"}],
                ]
            }
            client_msg = (
                f"⏸ <b>Доступ временно приостановлен ({html.escape(p_min)} мин.)</b>\n"
                f"Профиль: <code>{html.escape(target)}</code>\n"
                f"Причина: превышено число одновременных устройств ({html.escape(ip_cnt)} IP)."
            )
        else:
            reason_ru = "исчерпана месячная квота трафика" if detail == "quota" else (
                "истёк срок действия" if detail == "expired" else detail
            )
            admin_msg = f"⚠️ <b>Авто-пауза клиента</b>\nКлиент: <code>{html.escape(target)}</code>\nПричина: {html.escape(reason_ru)}"
            client_msg = f"⏸ <b>Доступ приостановлен</b>\nПрофиль: <code>{html.escape(target)}</code>\nПричина: {html.escape(reason_ru)}."
    elif ev_type == "client_auto_resumed":
        if detail == "sharing_expired":
            admin_msg = f"✅ <b>Авто-возобновление клиента</b>\nКлиент: <code>{html.escape(target)}</code>\nПричина: истекло время временной паузы анти-шеринга"
            client_msg = f"▶️ <b>Доступ возобновлён!</b>\nПрофиль <code>{html.escape(target)}</code> снова активен."
        else:
            admin_msg = f"✅ <b>Авто-возобновление клиента</b>\nКлиент: <code>{html.escape(target)}</code>\nПричина: новый расчётный месяц (квота сброшена)"
            client_msg = f"▶️ <b>Доступ возобновлён!</b>\nПрофиль <code>{html.escape(target)}</code> снова активен (квота на новый месяц сброшена)."
    elif ev_type == "client_quota_warn":
        sp = detail.split(":", 1)
        pct = sp[0] if sp and sp[0] else "80"
        lim_s = sp[1] if len(sp) > 1 and sp[1] else "?"
        client_msg = (
            f"⚠️ <b>Использовано {html.escape(pct)}% месячного трафика</b>\n"
            f"Профиль: <code>{html.escape(target)}</code> (лимит: <b>{html.escape(lim_s)} GiB</b>)."
        )
    elif ev_type == "client_expire_warn":
        sp = detail.split(":", 1)
        d_left = sp[0] if sp and sp[0] else "3"
        exp_d = sp[1] if len(sp) > 1 and sp[1] else ""
        exp_tail = f" (до <b>{html.escape(exp_d)}</b>)" if exp_d else ""
        client_msg = (
            f"📅 <b>Срок действия профиля истекает через {html.escape(d_left)} дн.</b>\n"
            f"Профиль: <code>{html.escape(target)}</code>{exp_tail}."
        )
    elif ev_type == "client_keys_reissued":
        client_msg = (
            f"🔑 <b>Ключи доступа обновлены</b>\n"
            f"Профиль: <code>{html.escape(target)}</code>\n"
            f"Обновите подписку в вашем VPN-клиенте (или нажмите «🔗 Ссылки и подписки» в боте)."
        )
    elif ev_type == "service_restarted":
        if detail == "restart_failed":
            admin_msg = (
                f"🚨 <b>Watchdog: сбой восстановления службы!</b>\n"
                f"Служба: <code>{html.escape(target)}</code>\n"
                f"Статус: 🔴 Не удалось запустить — требуется проверка"
            )
        else:
            admin_msg = (
                f"🛠 <b>Watchdog: служба перезапущена</b>\n"
                f"Служба: <code>{html.escape(target)}</code>\n"
                f"Статус: 🟢 Восстановлена"
            )
    elif ev_type == "health_alert":
        sp = target.split(":", 2)
        h_sc = sp[0] if len(sp) > 0 and sp[0] else "?"
        h_fl = sp[1] if len(sp) > 1 and sp[1] else "0"
        h_wn = sp[2] if len(sp) > 2 and sp[2] else "0"
        iss_lines = [x.strip() for x in detail.split(";") if x.strip()][:5]
        iss_blk = "\n".join(html.escape(x) for x in iss_lines)
        admin_msg = (
            f"🩺 <b>Суточная проверка здоровья: {html.escape(h_sc)}/100</b>\n"
            f"Критич.: <b>{html.escape(h_fl)}</b> · Предупр.: <b>{html.escape(h_wn)}</b>"
            + (f"\n\n{iss_blk}" if iss_blk else "")
        )
        admin_kb = {
            "inline_keyboard": [
                [{"text": "🩺 Открыть отчёт", "callback_data": "m:diag"},
                 {"text": "⚡ Бесшовный фикс", "callback_data": "hl:fix:seamless"}],
                [{"text": "🔧 Автофикс", "callback_data": "m:diagfix"},
                 {"text": "🗑 Удалить", "callback_data": "ep:del"}],
            ]
        }
    elif ev_type == "warp_reprobed":
        sp = detail.split("|")
        old_ep = sp[0] if len(sp) > 0 else "?"
        old_rtt = sp[1] if len(sp) > 1 else "?"
        new_rtt = sp[2] if len(sp) > 2 else "?"
        admin_msg = (
            f"🔄 <b>Watchdog: переподобран Endpoint WARP</b>\n"
            f"Узел: <code>{html.escape(old_ep)}</code> → <code>{html.escape(target)}</code>\n"
            f"Задержка (RTT): <b>{html.escape(old_rtt)} мс → {html.escape(new_rtt)} мс</b>"
        )
    elif ev_type == "angum_update_rollback":
        reason_s = detail.replace("failed:", "").strip() or detail
        admin_msg = (
            f"🚨 <b>Angum: автооткат обновления до <code>{html.escape(target)}</code>!</b>\n"
            f"Health Gate выявил падение служб: <code>{html.escape(reason_s)}</code>\n"
            f"Восстановлена предыдущая рабочая версия и снимок конфигов."
        )
        admin_kb = {
            "inline_keyboard": [
                [{"text": "🩺 Проверить здоровье", "callback_data": "m:diag"},
                 {"text": "🗑 Удалить", "callback_data": "ep:del"}],
            ]
        }
    elif ev_type == "angum_updated":
        parts_d = {}
        for seg in detail.split("|"):
            if ":" in seg:
                k_d, v_d = seg.split(":", 1)
                parts_d[k_d.strip()] = v_d.strip()
        from_v = parts_d.get("from", "")
        sc_s = parts_d.get("score", "")
        mig_s = parts_d.get("mig", "")
        ver_ln = f"<code>{html.escape(from_v)}</code> → <code>{html.escape(target)}</code>" if from_v else f"<code>{html.escape(target)}</code>"
        extra_lns = []
        if sc_s:
            extra_lns.append(f"Здоровье: <b>{html.escape(sc_s.replace('->', ' → '))}</b>")
        if mig_s:
            extra_lns.append(f"Миграции: {html.escape(mig_s)}")
        admin_msg = f"🚀 <b>Angum обновлён</b>\nВерсия: {ver_ln}" + ("\n" + "\n".join(extra_lns) if extra_lns else "")
    else:
        admin_msg = f"ℹ️ <b>Событие Angum</b>: <code>{html.escape(ev_type)}</code> ({html.escape(target)} {html.escape(detail)})"

    owner_id = int(cfg.get("owner_id", 0) or 0)
    if not owner_id and cfg.get("admins"):
        owner_id = int(cfg["admins"][0])
    if owner_id and admin_msg:
        resp = tg.send_message(owner_id, admin_msg, reply_markup=admin_kb)
        if isinstance(resp, dict) and resp.get("ok"):
            mid = (resp.get("result") or {}).get("message_id")
            if mid:
                _append_persisted_ephemeral(owner_id, int(mid))

    if client_msg and target:
        meta_path = os.environ.get("ANGUM_CLIENT_META") or DEFAULT_CLIENT_META
        if os.path.exists(meta_path):
            try:
                with open(meta_path, "r", encoding="utf-8") as mf:
                    c_meta = json.load(mf).get("clients", {}).get(target, {})
                tg_id_str = str(c_meta.get("tg_id", "") or "").strip()
                if tg_id_str.isdigit():
                    c_uid = int(tg_id_str)
                    if not (c_uid == owner_id and admin_msg):
                        tg.send_message(c_uid, client_msg, reply_markup=del_kb)
            except Exception:
                pass
    return 0


def run_send_offsite_backup(config_path: str, enc_path: str, orig_name: str = "") -> int:
    if not os.path.exists(config_path) or not os.path.isfile(enc_path):
        return 1
    cfg = load_bot_config(config_path)
    if not cfg.get("token"):
        return 1
    owner_id = int(cfg.get("owner_id", 0) or 0)
    if not owner_id and cfg.get("admins"):
        owner_id = int(cfg["admins"][0])
    if not owner_id:
        return 1

    sz = os.path.getsize(enc_path)
    if sz > MAX_TG_FILE_BYTES:
        return 1
    send_name = (orig_name or os.path.basename(enc_path)).strip()
    tg = TelegramAPI(cfg["token"])
    cap = (
        f"🛡 <b>Зашифрованный оффсайт-бэкап Angum</b> (🔒 AES-256, {fmt_bytes(sz)})\n"
        f"Расшифровка: <code>openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in {html.escape(send_name)} -out backup.tar.gz</code>\n"
        f"<i>Ключ расшифровки хранится отдельно (Бэкапы → Оффсайт-бэкап → Показать ключ).</i>"
    )
    res = tg.send_document(owner_id, enc_path, caption=cap, filename=send_name)
    return 0 if (isinstance(res, dict) and res.get("ok")) else 1


class AngumBot:
    def __init__(self, config_path: str, angum_bin: str = ""):
        self.config_path = config_path
        self._lock = threading.RLock()
        self.cfg_mtime = 0.0
        self.cfg = load_bot_config(config_path)
        self.reload_config(force=True)
        self.tg = TelegramAPI(self.cfg["token"])
        self.angum = AngumBridge(angum_bin)
        self.states = {}          # uid -> {"step": str, "data": dict}
        self.ephemeral_msgs = {}  # chat_id -> [msg_id, ...]
        self.rt_drafts = {}       # uid -> {"main": set, "sites": set, "saved_main": set, "saved_sites": set, "data": dict}
        self.health_cache = {}    # uid -> last healthcheck dict
        self.bc_drafts = {}       # uid -> {"target": str, "text": str, "targets": list}
        self.report_cooldowns = {}  # uid -> last support report ts
        self.chat_cooldowns = {}    # uid -> last client->owner chat msg ts
        self.reply_map = {}         # owner_msg_id -> {"tg_id": int, "client": str}
        self.bottom_kb_sent = set()  # (uid, is_admin) pairs that already got persistent ReplyKeyboard
        self.running = True

    def reload_config(self, force: bool = False) -> None:
        with self._lock:
            if not os.path.exists(self.config_path):
                return
            mt = os.path.getmtime(self.config_path)
            if force or mt != self.cfg_mtime:
                self.cfg = load_bot_config(self.config_path)
                self.cfg_mtime = mt

    def save_config(self) -> None:
        with self._lock:
            save_bot_config(self.config_path, self.cfg)
            self.cfg_mtime = os.path.getmtime(self.config_path)

    def is_owner(self, uid: int) -> bool:
        with self._lock:
            return bool(self.cfg.get("owner_id") and int(uid) == int(self.cfg["owner_id"]))

    def log_audit(self, uid: int, action: str, target: str = "", detail: str = "", alert_owner_if_admin: bool = False) -> None:
        with self._lock:
            role = "owner" if self.is_owner(uid) else ("admin" if uid in self.cfg.get("admins", []) else "client")
            am = (self.cfg.get("admin_meta") or {}).get(str(uid)) or {}
            aname = am.get("name") or f"User {uid}"
            owner_id = int(self.cfg.get("owner_id", 0) or 0)
        try:
            append_audit(uid, role, aname, action, target=target, detail=detail)
        except Exception:
            pass
        if alert_owner_if_admin and role == "admin" and owner_id and owner_id != uid:
            lbl = AUDIT_ACTION_LABELS.get(action, action)
            det_s = f" ({html.escape(detail)})" if detail else ""
            tgt_s = f" <code>{html.escape(target)}</code>" if target else ""
            del_kb = {"inline_keyboard": [[{"text": "🗑 Удалить", "callback_data": "ep:del"}]]}
            r = self.tg.send_message(
                owner_id,
                f"📋 <b>Действие администратора {html.escape(aname)} (<code>{uid}</code>):</b>\n"
                f"{html.escape(lbl)}{tgt_s}{det_s}",
                reply_markup=del_kb,
            )
            if isinstance(r, dict) and r.get("ok"):
                mid = (r.get("result") or {}).get("message_id")
                if mid:
                    _append_persisted_ephemeral(owner_id, int(mid))

    def is_admin(self, uid: int) -> bool:
        with self._lock:
            return int(uid) in self.cfg.get("admins", [])

    def prune_invites(self) -> None:
        with self._lock:
            now_ts = int(time.time())
            invs = self.cfg.get("invites", {})
            stale = [k for k, v in invs.items() if int(v.get("expires_at", 0) or 0) < now_ts]
            if stale:
                for k in stale:
                    invs.pop(k, None)
                self.save_config()

    # ---------- Ephemeral Message Cleanup ----------

    def ephemeral_kb(self) -> dict:
        return {"inline_keyboard": [[{"text": "✖️ Закрыть", "callback_data": "ep:del"}]]}

    def track_ephemeral(self, chat_id: int, resp: dict) -> None:
        if isinstance(resp, dict) and resp.get("ok"):
            mid = (resp.get("result") or {}).get("message_id")
            if mid:
                with self._lock:
                    self.ephemeral_msgs.setdefault(int(chat_id), []).append(int(mid))

    def clear_ephemeral(self, chat_id: int) -> None:
        with self._lock:
            mids = list(self.ephemeral_msgs.pop(int(chat_id), []))
            mids.extend(_pop_persisted_ephemeral(int(chat_id)))
        for mid in dict.fromkeys(mids):
            try:
                self.tg.delete_message(chat_id, mid)
            except Exception:
                pass

    def _prune_runtime_caches(self, now_ts: int = None) -> None:
        now_i = int(now_ts if now_ts is not None else time.time())
        with self._lock:
            for cd_map in (self.chat_cooldowns, self.report_cooldowns):
                stale = [k for k, ts in cd_map.items() if (now_i - int(ts or 0)) > 86400]
                for k in stale:
                    cd_map.pop(k, None)
                while len(cd_map) > 500:
                    cd_map.pop(next(iter(cd_map)), None)
            for d_map, cap in (
                (self.states, 200),
                (self.rt_drafts, 200),
                (self.bc_drafts, 200),
                (self.health_cache, 200),
                (self.reply_map, 200),
            ):
                while len(d_map) > cap:
                    d_map.pop(next(iter(d_map)), None)
            while len(self.ephemeral_msgs) > 200:
                self.ephemeral_msgs.pop(next(iter(self.ephemeral_msgs)), None)
            for cid_k, mids in list(self.ephemeral_msgs.items()):
                if len(mids) > 20:
                    self.ephemeral_msgs[cid_k] = mids[-20:]
            if len(self.bottom_kb_sent) > 1000:
                self.bottom_kb_sent.clear()

    def get_clients_for_tg_user(self, uid: int) -> list:
        res = self.angum.api("clients")
        if not res.get("ok"):
            return []
        s_uid = str(uid)
        return [c for c in res.get("clients", []) if str(c.get("tg_id", "")) == s_uid]

    # ---------- Main Panel (/start & Home) ----------

    def _is_openflux_installed(self, status_data: dict = None) -> bool:
        d = status_data if isinstance(status_data, dict) else self.angum.api("status")
        if not isinstance(d, dict) or not d.get("ok"):
            return False
        return bool(((d.get("protocols") or {}).get("openflux") or {}).get("installed"))

    BTN_MAIN_MENU = "🏠 Главное меню"
    BTN_MY_PROFILE = "👤 Мой профиль"
    BTN_GUIDES = "📖 Инструкции"

    def bottom_reply_kb(self, uid: int) -> dict:
        if self.is_admin(uid):
            rows = [[{"text": self.BTN_MAIN_MENU}, {"text": self.BTN_GUIDES}]]
        else:
            rows = [[{"text": self.BTN_MY_PROFILE}, {"text": self.BTN_GUIDES}]]
        return {"keyboard": rows, "resize_keyboard": True, "is_persistent": True}

    def ensure_bottom_menu(self, uid: int, force: bool = False) -> None:
        key = (int(uid), bool(self.is_admin(uid)))
        with self._lock:
            already = key in self.bottom_kb_sent
            if not force and already:
                return
            self.bottom_kb_sent.add(key)
        self.tg.send_message(
            uid,
            "⌨️ <i>Быстрое меню закреплено внизу экрана.</i>",
            reply_markup=self.bottom_reply_kb(uid),
        )

    def render_my_profile_view(self, uid: int):
        my_clients = self.get_clients_for_tg_user(uid)
        is_adm_v = self.is_admin(uid)
        if not my_clients:
            return (
                "👤 <b>Мой профиль</b>\n\n"
                "К вашему Telegram пока не привязан ни один VPN-профиль.\n"
                "<i>Привяжите профиль через «👥 Клиенты → выбрать клиента → 👤 Привязать TG».</i>"
            ), {"inline_keyboard": []}
        if len(my_clients) == 1:
            return self.render_client_card(
                my_clients[0]["name"], for_client_self=True, viewer_is_admin=is_adm_v, total_my_profiles=1
            )
        my_clients.sort(key=lambda c: str(c.get("name", "")).lower())
        kb = []
        lines = ["👤 <b>Мои профили</b>\n", "Выберите профиль для просмотра ссылок и статистики:"]
        for c in my_clients:
            cn = str(c.get("name", ""))
            if c.get("paused"):
                ico = "⏸"
            elif c.get("online"):
                ico = "🟢"
            else:
                ico = "⚪"
            kb.append([{"text": f"{ico} {cn}", "callback_data": f"me:v:{cn}"}])
        if not is_adm_v:
            kb.append([{"text": "💬 Написать админу", "callback_data": "me:msg:_auto"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    def main_menu_kb(self, uid: int, status_data: dict = None) -> dict:
        has_my_vpn = bool(self.get_clients_for_tg_user(uid))
        if self.is_owner(uid):
            protos = (status_data or {}).get("protocols", {})
            has_nv = bool((protos.get("naive") or {}).get("installed"))
            has_xr = bool((protos.get("xray") or {}).get("installed"))
            has_of = bool((protos.get("openflux") or {}).get("installed"))
            top_row = [{"text": "👥 Клиенты", "callback_data": "cl:0"}]
            if has_my_vpn:
                top_row.append({"text": "👤 Мой профиль", "callback_data": "me:home"})
            rows = [
                top_row,
                [{"text": "⚙️ Настройки AmneziaWG 3.1", "callback_data": "awg:menu"}],
                [{"text": "🌐 Настройки NaiveProxy и заглушки", "callback_data": "nv:menu"}],
            ]
            if has_xr or has_nv or not protos:
                xr_lbl = "🛰 Настройки Xray (XHTTP)" if has_xr else "🛰 Xray (XHTTP) — установить"
                rows.append([{"text": xr_lbl, "callback_data": "xr:menu"}])
            if has_of:
                rows.append([{"text": "⚡ Настройки OpenFlux", "callback_data": "of:menu"}])
            rows.extend([
                [{"text": "🔀 Маршрутизация (Sing-box)", "callback_data": "rt:show"}],
                [{"text": "🛠 Обслуживание", "callback_data": "mnt:menu"},
                 {"text": "👑 Админы", "callback_data": "adm:menu"}],
                [{"text": "🔄 Обновить", "callback_data": "m:home"}],
            ])
        else:
            top_row = [{"text": "👥 Клиенты", "callback_data": "cl:0"}]
            if has_my_vpn:
                top_row.append({"text": "👤 Мой профиль", "callback_data": "me:home"})
            rows = [
                top_row,
                [{"text": "🔁 Рестарт", "callback_data": "rst:menu"},
                 {"text": "🔄 Обновить", "callback_data": "m:home"}],
            ]
        return {"inline_keyboard": rows}

    def render_main_panel(self, uid: int):
        d = self.angum.api("status")
        if not d.get("ok"):
            err = strip_ansi(str(d.get("error", "неизвестная ошибка")))
            txt = (
                f"🛡 <b>Angum Control Panel</b>\n\n"
                f"⚠️ Не удалось получить статус сервера:\n<code>{html.escape(err)}</code>"
            )
            return txt, self.main_menu_kb(uid)

        ver = html.escape(str(d.get("version") or "v4.10.5"))
        p = d.get("protocols", {})
        awg = p.get("awg", {})
        nv = p.get("naive", {})
        xr = p.get("xray", {})
        of = p.get("openflux", {})
        tr = d.get("traffic_month", {})

        def _fmt_proto_st(p_obj: dict) -> str:
            if not p_obj.get("installed"):
                return "⚪ Не установлен"
            if not p_obj.get("active"):
                return "🔴 Остановлен"
            hl = str(p_obj.get("health") or "ok")
            hn = str(p_obj.get("health_note") or "").strip()
            if hl == "fail":
                return f"🔴 Сбой ({html.escape(hn)})" if hn else "🔴 Сбой E2E"
            if hl == "warn":
                return f"🟡 Внимание ({html.escape(hn)})" if hn else "🟡 Внимание"
            return "🟢 Работает"

        awg_s = _fmt_proto_st(awg)
        nv_s = _fmt_proto_st(nv)

        ip1 = strip_ansi(str(d.get("exit_ip") or "Н/Д"))
        ip2_raw = strip_ansi(str(d.get("sites_exit_ip") or ""))
        ip2 = ip2_raw if ip2_raw else "как IP 1"

        tot_clients = d.get("clients_unique_total")
        if tot_clients is None:
            tot_clients = max(int(awg.get("clients_total", 0) or 0), int(nv.get("clients_total", 0) or 0))
        online_clients = d.get("clients_unique_online")
        if online_clients is None:
            online_clients = max(
                int(awg.get("clients_online", 0) or 0),
                int(xr.get("clients_online", 0) or 0),
                int(of.get("clients_online", 0) or 0),
            )

        lines = [
            f"🛡 <b>Angum Control Panel</b> (<code>{ver}</code>)\n",
            f"<b>AWG:</b> {awg_s}",
            f"<b>Naive:</b> {nv_s}",
        ]
        if xr.get("installed"):
            xr_s = _fmt_proto_st(xr)
            if xr.get("cdn_domain"):
                xr_s += " (+CDN)"
            lines.append(f"<b>Xray XHTTP:</b> {xr_s}")
        if of.get("installed"):
            of_run = int(of.get("running_channels", 0) or 0)
            of_tot = int(of.get("clients_total", 0) or 0)
            if not of.get("enabled"):
                of_s = "🟡 Остановлен вручную"
            elif of_run > 0:
                of_s = f"🟢 Работает ({of_run}/{of_tot})"
            elif of_tot == 0:
                of_s = "⚪ Готов (0 клиентов)"
            else:
                of_s = f"🔴 Остановлен (0/{of_tot})"
            lines.append(f"<b>OpenFlux:</b> {of_s}")

        lines.extend([
            "",
            f"<b>IP 1:</b> <code>{html.escape(ip1)}</code>",
            f"<b>IP 2:</b> <code>{html.escape(ip2)}</code>",
            f"<b>Трафик (мес):</b> ↓ {fmt_bytes(tr.get('dl_bytes', 0))} | ↑ {fmt_bytes(tr.get('ul_bytes', 0))} | Σ <b>{fmt_bytes(tr.get('total_bytes', 0))}</b>",
            f"<b>Клиенты:</b> <b>{int(tot_clients)}</b> (🟢 онлайн: <b>{int(online_clients)}</b>)",
        ])
        return "\n".join(lines), self.main_menu_kb(uid, status_data=d)

    def render_main_text(self, uid: int) -> str:
        txt, _ = self.render_main_panel(uid)
        return txt

    # ---------- Clients ----------

    def render_clients_page(self, uid: int, page: int = 0, filter_mode: str = "all"):
        res = self.angum.api("clients")
        if not res.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(strip_ansi(str(res.get('error', ''))))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "m:home"}]]
            }
        all_clients = list(res.get("clients", []))
        total = len(all_clients)
        if total == 0:
            return "👥 <b>Клиенты</b>\n\nСписок клиентов пока пуст.", {
                "inline_keyboard": [
                    [{"text": "➕ Создать клиента", "callback_data": "new:start"}],
                ]
            }

        all_clients.sort(key=lambda c: (
            0 if (c.get("online") and not c.get("paused")) else (2 if c.get("paused") else 1),
            str(c.get("name", "")).lower(),
        ))

        online_cnt = sum(1 for c in all_clients if c.get("online") and not c.get("paused"))
        paused_cnt = sum(1 for c in all_clients if c.get("paused"))

        mode = "onl" if filter_mode == "onl" else "all"
        shown = [c for c in all_clients if c.get("online") and not c.get("paused")] if mode == "onl" else all_clients
        shown_total = len(shown)

        max_page = max(0, (shown_total - 1) // CLIENTS_PER_PAGE) if shown_total > 0 else 0
        page = max(0, min(page, max_page))
        chunk = shown[page * CLIENTS_PER_PAGE : (page + 1) * CLIENTS_PER_PAGE]

        mode_lbl = " · фильтр: <b>🟢 Только онлайн</b>" if mode == "onl" else ""
        text = (
            f"👥 <b>Клиенты</b> (всего: <b>{total}</b> | 🟢 онлайн: <b>{online_cnt}</b> | ⏸ пауза: <b>{paused_cnt}</b>){mode_lbl}\n"
            + (f"Страница {page + 1}/{max_page + 1}:" if shown_total > 0 else "Сейчас никто не в сети.")
        )

        kb = []
        if mode == "onl":
            kb.append([{"text": f"👥 Показать всех ({total})", "callback_data": "cl:0:all"}])
        else:
            kb.append([{"text": f"🟢 Только онлайн ({online_cnt})", "callback_data": "cl:0:onl"}])

        row = []
        for c in chunk:
            icon = "⏸" if c.get("paused") else ("🟢" if c.get("online") else "⚪")
            btn = {"text": f"{icon} {c['name']}", "callback_data": f"c:v:{c['name']}"}
            row.append(btn)
            if len(row) == 2:
                kb.append(row)
                row = []
        if row:
            kb.append(row)

        nav = []
        if page > 0:
            nav.append({"text": "◀️ Назад", "callback_data": f"cl:{page - 1}:{mode}"})
        if page < max_page:
            nav.append({"text": "Вперёд ▶️", "callback_data": f"cl:{page + 1}:{mode}"})
        if nav:
            kb.append(nav)

        ctrl = [
            {"text": "➕ Создать", "callback_data": "new:start"},
            {"text": "🔄 Обновить", "callback_data": f"cl:{page}:{mode}"},
        ]
        if self.is_owner(uid):
            ctrl.append({"text": "🗑 Всех", "callback_data": "cl:delallq"})
        kb.append(ctrl)
        return text, {"inline_keyboard": kb}

    def render_client_card(self, name: str, for_client_self: bool = False, viewer_is_owner: bool = False, viewer_is_admin: bool = False, total_my_profiles: int = 1):
        res = self.angum.api("client-info", name)
        if not res.get("ok"):
            return f"❌ Клиент <code>{html.escape(name)}</code> не найден.", {
                "inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "cl:0" if not for_client_self else ("m:home" if viewer_is_admin else "me:home")}]]
            }
        c = res["client"]
        tr = c.get("traffic", {})
        pr = c.get("protocols", {})
        has_of_srv = bool(res.get("openflux_installed")) or bool(pr.get("openflux"))

        st_str = "⏸ На паузе" if c.get("paused") else "✅ Включён"
        if c.get("paused") and c.get("auto_paused_reason"):
            rsn_h = fmt_pause_reason(c.get("auto_paused_reason", ""), int(c.get("auto_resume_at", 0) or 0))
            if rsn_h:
                st_str += f" ({rsn_h})"

        lim_gb = float(c.get("limit_gb", 0) or 0)
        lim_str = f"{lim_gb:g} GiB / мес" if lim_gb > 0 else "Безлимит"
        exp_str = c.get("expire_date") or "Бессрочно"

        lines = [
            f"👤 <b>Клиент:</b> <code>{html.escape(name)}</code>",
            f"Статус: <b>{st_str}</b> · {fmt_last_seen(c.get('last_seen', 0), c.get('online', False) and not c.get('paused', False))}",
            f"Лимит: <b>{lim_str}</b> · Срок: <b>{exp_str}</b>",
            f"Трафик (мес): ↓ {fmt_bytes(tr.get('dl_bytes', 0))} | ↑ {fmt_bytes(tr.get('ul_bytes', 0))} | Σ <b>{fmt_bytes(tr.get('total_bytes', 0))}</b>",
        ]
        for p_key, p_lbl, dl_k, ul_k, tot_k in (
            ("awg",      "AWG 3.1",    "awg_dl",      "awg_ul",      "awg_bytes"),
            ("naive",    "NaiveProxy", "naive_dl",    "naive_ul",    "naive_bytes"),
            ("xray",     "Xray XHTTP", "xray_dl",     "xray_ul",     "xray_bytes"),
            ("openflux", "OpenFlux",   "openflux_dl", "openflux_ul", "openflux_bytes"),
        ):
            if pr.get(p_key):
                p_dl = int(tr.get(dl_k, 0) or 0)
                p_ul = int(tr.get(ul_k, 0) or 0)
                p_tot = int(tr.get(tot_k, p_dl + p_ul) or 0)
                lines.append(f"{p_lbl}: ↓ {fmt_bytes(p_dl)} | ↑ {fmt_bytes(p_ul)} | Σ <b>{fmt_bytes(p_tot)}</b>")

        if not for_client_self:
            act_ips = int(c.get("active_ips_count", 0) or 0)
            lines.append(f"Активные IP (2 мин): <b>{act_ips}</b>")
            if c.get("tg_id"):
                lines.append(f"Привязан TG ID: <code>{html.escape(str(c['tg_id']))}</code>")

        if for_client_self:
            help_row = [{"text": "🛠 Нет связи?", "callback_data": f"me:help:{name}"}]
            if not viewer_is_admin:
                help_row.append({"text": "💬 Написать админу", "callback_data": f"me:msg:{name}"})
            kb = [
                [{"text": "🔗 Ссылки и подписки", "callback_data": f"me:links:{name}"}],
                help_row,
                [{"text": "🔄 Обновить", "callback_data": f"me:v:{name}"}],
            ]
            if total_my_profiles > 1:
                kb.append([{"text": "⬅️ Все мои профили", "callback_data": "me:home"}])
            return "\n".join(lines), {"inline_keyboard": kb}

        pause_btn = (
            {"text": "▶️ Возобновить", "callback_data": f"c:unpause:{name}"}
            if c.get("paused")
            else {"text": "⏸ Пауза", "callback_data": f"c:pause:{name}"}
        )
        tg_btn = (
            {"text": "🔓 Отвязать TG", "callback_data": f"c:unbindq:{name}"}
            if c.get("tg_id")
            else {"text": "👤 Привязать TG", "callback_data": f"c:bind:{name}"}
        )
        kb = [
            [{"text": "🔗 Ссылки и подписки", "callback_data": f"c:links:{name}"}],
            [pause_btn,
             {"text": "📊 Квота", "callback_data": f"c:qm:{name}"},
             {"text": "📅 Срок", "callback_data": f"c:em:{name}"}],
            [tg_btn,
             {"text": "🔄 Перевыпустить ключи", "callback_data": f"c:reissueq:{name}"}],
        ]
        if viewer_is_owner and c.get("tg_id"):
            kb.append([{"text": "✉️ Написать в Telegram", "callback_data": f"bc:pick:{name}"}])
        if viewer_is_owner and has_of_srv:
            kb.append([{"text": "⚡ OpenFlux клиента", "callback_data": f"cof:m:{name}"}])
        kb.append([
            {"text": "🗑 Удалить", "callback_data": f"c:delq:{name}"},
            {"text": "⬅️ К списку", "callback_data": "cl:0"},
        ])
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_client_links_panel(self, name: str, prefix: str = "c"):
        res = self.angum.api("client-info", name)
        if not res.get("ok"):
            return f"❌ Клиент <code>{html.escape(name)}</code> не найден.", self.ephemeral_kb()
        c = res["client"]

        app_btns = []
        if c.get("open_throne_url"):
            app_btns.append({"text": "📲 Открыть в Throne", "url": c["open_throne_url"]})
        if c.get("open_karing_url"):
            app_btns.append({"text": "📲 Открыть в Karing", "url": c["open_karing_url"]})
        if c.get("open_incy_url") and (c.get("xray_direct_uri") or c.get("awg_conf_path") or c.get("awg_vpn_uri")):
            app_btns.append({"text": "📲 Открыть в Incy", "url": c["open_incy_url"]})

        proto_btns = []
        if c.get("sub_url"):
            proto_btns.append({"text": "🔗 Единая подписка", "callback_data": f"{prefix}:qr:{name}:sub"})
        if c.get("naive_uri"):
            proto_btns.append({"text": "🌐 NaiveProxy", "callback_data": f"{prefix}:qr:{name}:naive"})
        if c.get("xray_direct_uri"):
            proto_btns.append({"text": "🛰 Xray VLESS XHTTP", "callback_data": f"{prefix}:qr:{name}:xray"})
        if c.get("xray_cdn_uri"):
            proto_btns.append({"text": "☁️ Xray CDN", "callback_data": f"{prefix}:qr:{name}:xray_cdn"})
        if c.get("awg_vpn_uri"):
            proto_btns.append({"text": "🟣 AmneziaVPN", "callback_data": f"{prefix}:qr:{name}:awg_vpn"})
        if c.get("openflux_uri"):
            proto_btns.append({"text": "⚡ OpenFlux", "callback_data": f"{prefix}:qr:{name}:openflux"})

        lines = [f"🔗 <b>Ссылки и подписки — {html.escape(name)}</b>"]
        if app_btns or proto_btns or c.get("portal_url"):
            lines.append("\n<i>Выберите приложение для мгновенного импорта или протокол для получения ссылки и QR-кода:</i>")
        else:
            lines.append("\n⚠️ У клиента пока нет активных ссылок подключения.")

        kb_rows = []
        if app_btns:
            for idx in range(0, len(app_btns), 2):
                kb_rows.append(app_btns[idx:idx + 2])
        if c.get("portal_url"):
            kb_rows.append([{"text": "🌐 Открыть веб-карточку", "url": c["portal_url"]}])
        for pb in proto_btns:
            kb_rows.append([pb])
        kb_rows.append([{"text": "✖️ Закрыть", "callback_data": "ep:del"}])
        return "\n".join(lines), {"inline_keyboard": kb_rows}

    def render_client_links_text(self, name: str) -> str:
        txt, _ = self.render_client_links_panel(name)
        return txt

    def render_guides_menu(self, back: str = "home", is_owner: bool = False):
        lines = [
            "📖 <b>Инструкции по подключению</b>\n",
            "Выберите вашу платформу — внутри пошаговая инструкция по установке клиента, импорту подписки и настройке маршрутизации:",
        ]
        kb = [
            [{"text": lbl, "callback_data": f"gd:show:{key}:{back}"}]
            for key, lbl, _ in GUIDE_PLATFORMS
        ]
        if back == "me" and not is_owner:
            kb.append([{"text": "💬 Написать админу", "callback_data": "me:msg:_auto"}])
        back_cb = "me:home" if back == "me" else "m:home"
        kb.append([{"text": "⬅️ Назад", "callback_data": back_cb}])
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_guide_platform(self, platform: str, back: str = "home", force_remote: bool = False):
        cache_dir = os.path.join(os.path.dirname(self.config_path) or "/opt/angum", "guides")
        bundled_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "guides")
        if load_guide_markdown and markdown_to_telegram_html:
            md, src = load_guide_markdown(
                platform,
                cache_dir=cache_dir,
                bundled_dir=bundled_dir,
                max_age_sec=0 if force_remote else 259200,
                allow_remote=True,
            )
            txt = markdown_to_telegram_html(md) if md else "❌ Инструкция для этой платформы пока не найдена."
        else:
            txt = "❌ Модуль инструкций недоступен."
        kb_rows = [[{"text": "⬅️ Все платформы", "callback_data": f"gd:menu:{back}"}]]
        if back == "me":
            kb_rows.append([{"text": "👤 Мой профиль", "callback_data": "me:home"}])
        kb = {"inline_keyboard": kb_rows}
        return txt, kb

    # ---------- Owner: AmneziaWG 3.1 Settings ----------

    def render_awg_menu(self, data: dict = None):
        d = data or self.angum.api("awg-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {"inline_keyboard": []}
        if not d.get("installed"):
            return (
                "⚙️ <b>Настройки AmneziaWG 3.1</b>\n\n"
                "Статус: ⚪ <b>Не установлен</b>\n"
                "Установить протокол можно через SSH-консоль (<code>angum</code>).",
                {"inline_keyboard": []},
            )
        st = "🟢 РАБОТАЕТ" if d.get("active") else "🔴 ОСТАНОВЛЕН"
        cps = html.escape(str(d.get("cps_profile") or ("Пользовательский" if d.get("cps_set") else "Не используются")))
        lines = [
            "⚙️ <b>Настройки AmneziaWG 3.1</b>\n",
            f"Статус AWG: <b>{st}</b>",
            f"Endpoint: <code>{html.escape(str(d.get('endpoint', '')))}:{d.get('port', 0)}</code>",
            f"Подсеть: <code>{html.escape(str(d.get('subnet', '')))}</code>",
            f"S1–S4: <code>{d.get('s1')}, {d.get('s2')}, {d.get('s3')}, {d.get('s4')}</code>",
            f"Junk: <code>Jc={d.get('jc')}, Jmin={d.get('jmin')}, Jmax={d.get('jmax')}</code>",
            f"Сигнатуры CPS: <b>{cps}</b>",
            f"UDP GRO Forwarding: <b>{'🟢 ВКЛ' if d.get('udp_gro') else '⚪ ВЫКЛ'}</b>",
        ]
        toggle_btn = (
            {"text": "⏹ Остановить AWG", "callback_data": "awg:tog:stop"}
            if d.get("active")
            else {"text": "▶️ Запустить AWG", "callback_data": "awg:tog:start"}
        )
        kb = [
            [{"text": "🎛 Обфускация, тайминги и сигнатуры (I1–I5)", "callback_data": "awg:obf"}],
            [{"text": "🔌 UDP-порт", "callback_data": "awg:port"},
             {"text": "🌍 Endpoint", "callback_data": "awg:ep"}],
            [{"text": "🔄 Перезапустить AWG", "callback_data": "awg:tog:restart"}, toggle_btn],
            [{"text": "🔀 UDP GRO: " + ("Выкл" if d.get("udp_gro") else "Вкл"), "callback_data": "awg:gro"}],
            [{"text": "⬆️ Обновить модуль ядра и утилиты AWG 3.1", "callback_data": "awg:upd"}],
            [{"text": "🗑 Удалить AmneziaWG 3.1", "callback_data": "awg:unq"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_awg_obf_menu(self, d: dict = None):
        d = d or self.angum.api("awg-info")
        cps = html.escape(str(d.get("cps_profile") or ("Пользовательский" if d.get("cps_set") else "Не используются")))
        lines = [
            "🎛 <b>Обфускация и сигнатуры AWG 3.1</b>\n",
            f"S1–S4: <code>S1={d.get('s1')}, S2={d.get('s2')}, S3={d.get('s3')}, S4={d.get('s4')}</code>",
            f"H1–H4: <code>H1={d.get('h1')}, H2={d.get('h2')}, H3={d.get('h3')}, H4={d.get('h4')}</code>",
            f"Junk: <code>Jc={d.get('jc')}, Jmin={d.get('jmin')}, Jmax={d.get('jmax')}, Padding={d.get('content_padding')}</code>",
            f"Сигнатуры CPS: <b>{cps}</b>",
        ]
        kb = [
            [{"text": "🎲 Сгенерировать новые случайно", "callback_data": "awg:obfr"}],
            [{"text": "✏️ Изменить параметры вручную", "callback_data": "awg:obfm"}],
            [{"text": "🎭 Изменить пресет сигнатур (I1–I5)", "callback_data": "awg:cps"}],
            [{"text": "⬅️ Назад", "callback_data": "awg:menu"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_awg_sync_prompt(self, header: str):
        txt = (
            f"{header}\n\n"
            f"⚠️ <b>ВАЖНО:</b> Для работы туннеля клиенты должны использовать эти же параметры.\n"
            f"Что сделать с существующими клиентами AWG?"
        )
        kb = {
            "inline_keyboard": [
                [{"text": "✅ Обновить у всех клиентов (Рекомендуется)", "callback_data": "awg:sync:update"}],
                [{"text": "🗑 Удалить всех клиентов AWG", "callback_data": "awg:sync:delete_all"}],
                [{"text": "Оставить без изменений", "callback_data": "awg:sync:keep"}],
            ]
        }
        return txt, kb

    # ---------- Owner: NaiveProxy & Decoy Settings ----------

    def render_naive_menu(self, data: dict = None):
        d = data or self.angum.api("naive-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {"inline_keyboard": []}
        if not d.get("installed"):
            return (
                "🌐 <b>Настройки NaiveProxy и заглушки Nginx</b>\n\n"
                "Статус: ⚪ <b>Не установлен</b>\n"
                "Установить протокол можно через SSH-консоль (<code>angum</code>).",
                {"inline_keyboard": []},
            )
        nv_st = "🟢 РАБОТАЕТ" if d.get("active") else "🔴 ОСТАНОВЛЕН"
        ngx_st = "🟢 РАБОТАЕТ" if d.get("nginx_active") else "🔴 ОСТАНОВЛЕНА"
        dmode = d.get("decoy_mode", "builtin")
        dsrc = d.get("decoy_src", "")
        mode_lbl = "Встроенная" if dmode == "builtin" else (f"Proxy: {dsrc}" if dmode == "proxy" else f"Свой сайт ({dsrc or 'custom'})")
        sb_st = "🟢 Upstream -> Sing-box (127.0.0.1:10881)" if d.get("singbox_upstream_active") else "🔴 Sing-box ОСТАНОВЛЕН"
        cert_msg = strip_ansi(str(d.get("cert_message") or "—"))

        lines = [
            "🌐 <b>Настройки NaiveProxy и заглушки Nginx</b>\n",
            f"Статус Naive: <b>{nv_st}</b> (<code>{html.escape(str(d.get('domain', '')))}:{d.get('port', 443)}</code>)",
            f"Заглушка Nginx: <b>{ngx_st}</b> ({html.escape(mode_lbl)})",
            f"TLS-сертификат: <code>{html.escape(cert_msg)}</code>",
            f"Маршрут: {sb_st}",
            "ACME продление: 🟢 Прямое (мимо туннелей)",
        ]
        kb = [
            [{"text": "🌐 Изменить домен NaiveProxy", "callback_data": "nv:dom"}],
            [{"text": "🎭 Настроить сайт-заглушку", "callback_data": "nv:dec"}],
            [{"text": "🔄 Перезапустить NaiveProxy и Nginx", "callback_data": "nv:rst"}],
            [{"text": "🛠 Пересобрать бинарник angum-naive", "callback_data": "nv:reb"}],
            [{"text": "🗑 Удалить NaiveProxy", "callback_data": "nv:unq"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_naive_decoy_menu(self, data: dict = None):
        d = data or self.angum.api("naive-info")
        dmode = d.get("decoy_mode", "builtin")
        dsrc = d.get("decoy_src", "")
        mode_lbl = "Встроенная заглушка" if dmode == "builtin" else (f"Reverse Proxy ({dsrc})" if dmode == "proxy" else f"Свой сайт ({dsrc or '/var/www/angum-decoy'})")
        txt = (
            "🎭 <b>Сайт-заглушка для NaiveProxy</b>\n\n"
            f"Текущий режим: <b>{html.escape(mode_lbl)}</b>\n"
            f"Домен: <code>{html.escape(str(d.get('domain', '')))}</code>\n\n"
            "Выберите вариант:"
        )
        kb = {
            "inline_keyboard": [
                [{"text": "🧩 Встроенная заглушка (с уникализацией)", "callback_data": "nv:dbin"}],
                [{"text": "📦 Загрузить архив сайта (.zip / .tar.gz)", "callback_data": "nv:darc"}],
                [{"text": "🐙 Клонировать сайт из Git (URL)", "callback_data": "nv:dgit"}],
                [{"text": "🔁 Проксировать внешний сайт (Reverse Proxy)", "callback_data": "nv:dprx"}],
                [{"text": "⬅️ Назад", "callback_data": "nv:menu"}],
            ]
        }
        return txt, kb

    # ---------- Owner: OpenFlux Settings (TUI Mirror) ----------

    # ---------- Owner: Xray (VLESS + XHTTP) Settings ----------

    def render_xray_menu(self, data: dict = None):
        d = data or self.angum.api("xray-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {"inline_keyboard": []}
        if not d.get("installed"):
            if not d.get("caddy_ready"):
                return (
                    "🛰 <b>Настройки Xray (VLESS + XHTTP)</b>\n\n"
                    "Статус: ⚪ <b>Не установлен</b>\n"
                    "⚠️ Для работы Xray поверх порта 443 требуется установленный NaiveProxy (Caddy).",
                    {"inline_keyboard": []},
                )
            nv_dom = html.escape(str(d.get("naive_domain") or ""))
            return (
                "🛰 <b>Настройки Xray (VLESS + XHTTP)</b>\n\n"
                "Статус: ⚪ <b>Не установлен</b>\n"
                f"Caddy (:443): 🟢 Готов (<code>{nv_dom}</code>)\n"
                "Транспорт: <code>VLESS + XHTTP (packet-up + xmux)</code>\n"
                "Выход: <code>Sing-box (127.0.0.1:10881)</code>\n\n"
                "Нажмите кнопку ниже и укажите субдомен с A-записью на этот VPS — Xray установится автоматически, а все существующие клиенты получат ссылки в подписках.",
                {
                    "inline_keyboard": [
                        [{"text": "⚡ Установить Xray (XHTTP)", "callback_data": "xr:inst"}],
                    ]
                },
            )

        st = "🟢 РАБОТАЕТ" if d.get("active") else "🔴 ОСТАНОВЛЕН"
        ver = html.escape(str(d.get("version") or "—"))
        dom = html.escape(str(d.get("domain") or "—"))
        cdn_d = str(d.get("cdn_domain") or "")
        cdn_line = f"<code>{html.escape(cdn_d)}</code>" if cdn_d else "<i>не задан</i>"
        okey_on = bool(d.get("origin_key_enabled") if "origin_key_enabled" in d else d.get("origin_key"))
        okey_line = "🟢 включена" if okey_on else "⚪ отключена"
        mode = html.escape(str(d.get("mode") or "packet-up"))
        xmux = "🟢 ВКЛ" if d.get("xmux", True) else "🟡 ВЫКЛ"
        fp = html.escape(str(d.get("fp") or "chrome"))
        cert_d = strip_ansi(str(d.get("cert_direct_msg") or "—"))
        cert_c = strip_ansi(str(d.get("cert_cdn_msg") or ""))

        lines = [
            f"🛰 <b>Настройки Xray (VLESS + XHTTP)</b> (<code>{ver}</code>)\n",
            f"Статус: <b>{st}</b>",
            f"Субдомен Direct: <code>{dom}</code>",
            f"TLS Direct: <code>{html.escape(cert_d)}</code>",
            f"Субдомен CDN: {cdn_line}",
        ]
        if cdn_d and cert_c:
            lines.append(f"TLS CDN: <code>{html.escape(cert_c)}</code>")
        lines.extend([
            f"Защита X-Origin-Key: <b>{okey_line}</b>",
            f"Режим Direct: <b>{mode}</b> · xmux: <b>{xmux}</b> · TLS fp: <b>{fp}</b>",
            f"Клиенты: <b>{d.get('clients_total', 0)}</b> (онлайн: {d.get('clients_online', 0)}, пауза: {d.get('clients_paused', 0)})",
        ])
        next_mode = "auto" if mode == "packet-up" else "packet-up"
        kb = [
            [{"text": "✏️ Субдомен Direct", "callback_data": "xr:dom"},
             {"text": "☁️ CDN-субдомен", "callback_data": "xr:cdn"}],
            [{"text": "🔑 X-Origin-Key (ген.)", "callback_data": "xr:ok:gen"},
             {"text": "🔓 Убрать Key", "callback_data": "xr:ok:off"}],
            [{"text": f"🔀 Режим: {mode} → {next_mode}", "callback_data": f"xr:mode:{next_mode}"},
             {"text": "🧩 xmux Вкл/Выкл", "callback_data": "xr:xmux"}],
            [{"text": f"🌐 Имитация TLS: {fp}", "callback_data": "xr:fpm"},
             {"text": "🔄 Ротация путей", "callback_data": "xr:rot"}],
            [{"text": "🎭 Пересобрать заглушки", "callback_data": "xr:dec"},
             {"text": "🔁 Перезапуск Xray", "callback_data": "xr:rst"}],
            [{"text": "⬆️ Обновить Xray-core", "callback_data": "xr:upd"},
             {"text": "🗑 Удалить Xray", "callback_data": "xr:delq"}],
            [{"text": "🔄 Обновить", "callback_data": "xr:menu"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_openflux_menu(self, data: dict = None):
        d = data or self.angum.api("openflux-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {"inline_keyboard": []}
        if not d.get("installed"):
            return (
                "⚡ <b>Настройки OpenFlux</b>\n\n"
                "Статус: ⚪ <b>Не установлен</b>\n"
                "Установить протокол можно через SSH-консоль (<code>angum</code>).",
                {"inline_keyboard": []},
            )
        en = bool(d.get("enabled"))
        run_c = int(d.get("running_channels", 0) or 0)
        tot = int(d.get("clients_total", 0) or 0)
        st_lbl = "🟡 ОСТАНОВЛЕН ВРУЧНУЮ" if not en else (f"🟢 РАБОТАЕТ ({run_c}/{tot})" if run_c > 0 else ("⚪ ГОТОВ (0 клиентов)" if tot == 0 else f"🔴 ОСТАНОВЛЕН (0/{tot})"))
        lines = [
            f"⚡ <b>Настройки OpenFlux</b> (<code>{html.escape(str(d.get('version') or ''))}</code>)\n",
            f"Статус: <b>{st_lbl}</b>",
            f"Клиенты OF: всего <b>{tot}</b> | онлайн <b>{d.get('clients_online', 0)}</b> | пауза <b>{d.get('clients_paused', 0)}</b>",
            f"Транспорт по умолчанию: <code>{html.escape(str(d.get('transport', '')))}</code>",
            f"Маршрут: <code>{html.escape(str(d.get('route_mode', '')))}</code>",
            f"Релей: <code>{html.escape(str(d.get('relay_message', '—')))}</code>",
        ]
        tog_btn = (
            {"text": "⏹ Остановить OpenFlux", "callback_data": "of:tog:off"}
            if en
            else {"text": "▶️ Запустить OpenFlux", "callback_data": "of:tog:on"}
        )
        kb = [
            [{"text": "🔀 Транспорт по умолчанию", "callback_data": "of:trm"},
             {"text": "🔄 Перезапустить каналы", "callback_data": "of:rst"}],
            [tog_btn, {"text": "📜 Логи клиента", "callback_data": "of:logm"}],
            [{"text": "⬆️ Обновить бинарник OpenFlux", "callback_data": "of:upd"}],
            [{"text": "🗑 Удалить OpenFlux", "callback_data": "of:unq"}],
            [{"text": "🔄 Обновить статус", "callback_data": "of:menu"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_client_openflux_menu(self, c_name: str):
        of_srv = self.angum.api("openflux-info")
        if not of_srv.get("ok") or not of_srv.get("installed"):
            return "⚡ <b>OpenFlux не установлен на сервере.</b>", {
                "inline_keyboard": [[{"text": "⬅️ К клиенту", "callback_data": f"c:v:{c_name}"}]]
            }
        res = self.angum.api("client-info", c_name)
        if not res.get("ok"):
            return f"❌ Клиент <code>{html.escape(c_name)}</code> не найден.", {
                "inline_keyboard": [[{"text": "⬅️ К списку", "callback_data": "cl:0"}]]
            }
        c = res["client"]
        has_of = bool((c.get("protocols") or {}).get("openflux"))
        of_info = c.get("openflux_info") or {}
        if not has_of:
            txt = (
                f"⚡ <b>OpenFlux для клиента <code>{html.escape(c_name)}</code></b>\n\n"
                f"Статус: ⚪ <b>Не подключён</b>\nВыберите транспорт для подключения:"
            )
            kb = []
            row = []
            for tid, lbl in OPENFLUX_TRANSPORTS:
                row.append({"text": lbl, "callback_data": f"cof:set:{c_name}:{tid}"})
                if len(row) == 2:
                    kb.append(row); row = []
            if row:
                kb.append(row)
            kb.append([{"text": "⬅️ К клиенту", "callback_data": f"c:v:{c_name}"}])
            return txt, {"inline_keyboard": kb}

        txt = (
            f"⚡ <b>OpenFlux клиента <code>{html.escape(c_name)}</code></b>\n\n"
            f"Транспорт: <code>{html.escape(str(of_info.get('transport') or '—'))}</code>\n"
            f"URL: <code>{html.escape(str(of_info.get('url') or '(авто)'))}</code>\n"
        )
        kb = [
            [{"text": "🔀 Сменить транспорт / URL", "callback_data": f"cof:tr:{c_name}"}],
            [{"text": "🔑 Ротация ключа", "callback_data": f"cof:rot:{c_name}"},
             {"text": "🔄 Рестарт канала", "callback_data": f"cof:rst:{c_name}"}],
            [{"text": "📜 Логи канала", "callback_data": f"of:log:{c_name}"},
             {"text": "🗑 Отключить OF", "callback_data": f"cof:rmq:{c_name}"}],
            [{"text": "⬅️ К клиенту", "callback_data": f"c:v:{c_name}"}],
        ]
        return txt, {"inline_keyboard": kb}

    # ---------- Owner: Routing Constructor Sing-box + Engineering ----------

    def _load_rt_draft(self, uid: int, fresh_data: dict = None) -> dict:
        with self._lock:
            if fresh_data is not None or uid not in self.rt_drafts:
                d = fresh_data if fresh_data is not None else self.angum.api("routing-status")
                if not d.get("ok"):
                    return {"ok": False, "error": d.get("error", "routing error")}
                mp = set(d.get("main_pool", []))
                sp = set(d.get("sites_pool", []))
                self.rt_drafts[uid] = {
                    "ok": True,
                    "main": set(mp),
                    "sites": set(sp),
                    "saved_main": set(mp),
                    "saved_sites": set(sp),
                    "data": d,
                }
            return self.rt_drafts[uid]

    def format_channel_popup(self, uid: int, key: str) -> str:
        st = self._load_rt_draft(uid)
        if not st.get("ok"):
            return "Не удалось получить статус канала."
        d = st["data"]
        tuns = d.get("tunnels", {})
        if key == "direct":
            return "Direct (Открытый IP VPS)\nСтатус: 🟢 Готов\nВыход напрямую с IP вашего сервера."
        names = {
            "opera": "Opera Proxy",
            "psiphon": "Psiphon VPN",
            "warp": "Cloudflare WARP",
            "wg1": "Внешний WG 1",
            "wg2": "Внешний WG 2",
        }
        info = tuns.get(key, {})
        title = names.get(key, key)
        extra = info.get("country") or info.get("profile") or ""
        if extra:
            title = f"{title} ({extra})"
        if info.get("active"):
            p_ms = int(info.get("ping_ms", 0) or 0)
            ping_s = f"{p_ms} мс" if p_ms > 0 else "измеряется..."
            tr_s = strip_ansi(str(info.get("traffic") or "")) or "0 B"
            return f"{title}\nСтатус: 🟢 ВКЛ\nПинг: {ping_s}\nТрафик: {tr_s}"
        return f"{title}\nСтатус: ⚪ ВЫКЛ\nВключите канал в разделе «🔧 Туннели»."

    def render_routing_constructor(self, uid: int, fresh_data: dict = None):
        st = self._load_rt_draft(uid, fresh_data=fresh_data)
        if not st.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(st.get('error', '')))}</code>", {"inline_keyboard": []}
        d = st["data"]
        tuns = d.get("tunnels", {})
        mp = st["main"]
        sp = st["sites"]
        wm = d.get("winner_main", "")
        ws = d.get("winner_sites", "")
        dirty = (mp != st["saved_main"]) or (sp != st["saved_sites"])

        rows_def = [
            ("opera",   "Opera",   tuns.get("opera", {})),
            ("psiphon", "Psiphon", tuns.get("psiphon", {})),
            ("warp",    "WARP CF", tuns.get("warp", {})),
            ("wg1",     "WG 1",    tuns.get("wg1", {})),
            ("wg2",     "WG 2",    tuns.get("wg2", {})),
            ("direct",  "Direct",  {"active": True}),
        ]

        ip1 = strip_ansi(str(d.get("exit_ip") or "Н/Д"))
        ip2 = strip_ansi(str(d.get("sites_exit_ip") or "")) or "как Основной IP"
        p_cnt = int(d.get("sites_presets_count", 0) or 0)
        c_cnt = int(d.get("sites_custom_count", 0) or 0)

        lines = [
            "🔀 <b>Конструктор маршрутизации Sing-box</b>\n",
            f"<b>Основной IP:</b> <code>{html.escape(ip1)}</code>",
            f"<b>IP Сайтов:</b> <code>{html.escape(ip2)}</code>",
            f"<b>Списки сайтов:</b> {p_cnt} кат. + {c_cnt} дом.",
        ]
        if dirty:
            lines.append("\n🟡 <i>Есть несохранённые изменения — нажмите «Применить»</i>")
        else:
            lines.append("\n<i>⭐ активный · 🟢 в пуле · ⚪ выкл (нажмите на канал для пинга)</i>")

        def mark(pool: set, key: str, winner: str, active: bool) -> str:
            if key in pool:
                if not active and key != "direct":
                    return "🟡"
                return "⭐" if (winner == key and not dirty) else "🟢"
            return "⚪"

        kb = [
            [
                {"text": "Канал",       "callback_data": "noop", "style": "primary"},
                {"text": "Основной IP", "callback_data": "noop", "style": "primary"},
                {"text": "IP Сайтов",   "callback_data": "noop", "style": "primary"},
            ]
        ]

        for key, label, info in rows_def:
            is_act = bool(info.get("active"))
            m_sym = mark(mp, key, wm, is_act)
            s_sym = mark(sp, key, ws, is_act)
            kb.append([
                {"text": label, "callback_data": f"rt:info:{key}", "style": "primary"},
                {"text": m_sym, "callback_data": f"rt:tm:{key}"},
                {"text": s_sym, "callback_data": f"rt:ts:{key}"},
            ])

        kb.append([
            {"text": "🔄 Обновить", "callback_data": "rt:show"},
            {"text": "🔧 Туннели",  "callback_data": "tun:menu"},
            {"text": "Применить",   "callback_data": "rt:apply", "style": "success"},
        ])
        kb.append([
            {"text": "↩️ Сброс",     "callback_data": "rt:reset"},
            {"text": "🎯 Сайты",     "callback_data": "st:menu"},
            {"text": "🛠 Настройки", "callback_data": "sbe:menu"},
        ])
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_sb_eng_menu(self, data: dict = None):
        d = data or self.angum.api("sb-eng-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Конструктор", "callback_data": "rt:show"}]]
            }
        bt = d.get("torrent_block", True)
        geo = d.get("geo_autoupdate_active", False)
        lines = [
            f"🛠 <b>Инженерные настройки Sing-box</b> (<code>{html.escape(str(d.get('singbox_version') or ''))}</code>)\n",
            f"Тайминги: <code>{html.escape(str(d.get('urltest_interval', '60s')))}</code> | tolerance: <code>{d.get('urltest_tolerance', 100)} мс</code>",
            f"DNS клиентов: <code>{html.escape(str(d.get('client_dns', '')))}</code>",
            f"Geo-базы: <b>{d.get('srs_count', 0)}</b> .srs | GeoBlock: <b>{d.get('geoblock_domains', 0)}</b> доменов",
            f"Блокировка торрентов: <b>{'🟢 ВКЛ' if bt else '🟡 ВЫКЛ'}</b>",
            f"Автообновление Geo: <b>{'🟢 ВКЛ' if geo else '🟡 ВЫКЛ'}</b>",
        ]
        kb = [
            [{"text": "⏱ Тайминги сплитов", "callback_data": "sbe:tim"},
             {"text": "🧭 DNS клиентов", "callback_data": "sbe:dns"}],
            [{"text": "🌍 Обновить Geo сейчас", "callback_data": "sbe:geou"},
             {"text": f"📆 Авто-Geo: {'Выкл' if geo else 'Вкл'}", "callback_data": f"sbe:geoa:{'off' if geo else 'on'}"}],
            [{"text": f"🚫 Торренты: {'Выкл' if bt else 'Вкл'}", "callback_data": f"sbe:bt:{'off' if bt else 'on'}"},
             {"text": "🔁 Рестарт Sing-box", "callback_data": "sbe:rst"}],
            [{"text": "⬅️ Конструктор", "callback_data": "rt:show"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_tunnels_menu(self, data: dict = None):
        d = data or self.angum.api("routing-status")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Конструктор", "callback_data": "rt:show"}]]
            }
        t = d.get("tunnels", {})

        def fmt_t(key: str, title: str):
            info = t.get(key, {})
            if info.get("active"):
                ex = info.get("country") or info.get("profile") or ""
                ex_s = f" ({html.escape(ex)})" if ex else ""
                p_ms = int(info.get("ping_ms", 0) or 0)
                p_s = f" · {p_ms} мс" if p_ms > 0 else ""
                tr_s = info.get("traffic") or ""
                tr_l = f"\n   └ трафик: <code>{html.escape(tr_s)}</code>" if tr_s else ""
                return f"🟢 <b>{title}</b>{ex_s}{p_s}{tr_l}"
            return f"⚪ <b>{title}</b>: выключен"

        lines = [
            "🔧 <b>Управление туннелями, странами и профилями</b>\n",
            fmt_t("opera", "Opera Proxy"),
            fmt_t("psiphon", "Psiphon VPN"),
            fmt_t("warp", "Cloudflare WARP"),
            fmt_t("wg1", "Внешний WG1"),
            fmt_t("wg2", "Внешний WG2"),
        ]
        kb = [
            [{"text": "Opera Proxy (EU/AM/AS)", "callback_data": "tun:op"},
             {"text": "Psiphon VPN (страны)", "callback_data": "tun:psi"}],
            [{"text": "Cloudflare WARP", "callback_data": "tun:warp"}],
            [{"text": "Внешний WG1", "callback_data": "tun:wg:1"},
             {"text": "Внешний WG2", "callback_data": "tun:wg:2"}],
            [{"text": "🛑 Отключить ВСЕ туннели (Direct)", "callback_data": "tun:alloffq"}],
            [{"text": "⬅️ Конструктор", "callback_data": "rt:show"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_sites_menu(self, data: dict = None):
        d = data or self.angum.api("sites-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Конструктор", "callback_data": "rt:show"}]]
            }
        presets = d.get("presets", [])
        doms = d.get("custom_domains", [])
        en_cnt = sum(1 for x in presets if x.get("enabled"))
        txt = (
            f"🎯 <b>Сайты и категории для пула «Сайты» (IP 2)</b>\n\n"
            f"Активно категорий: <b>{en_cnt}/{len(presets)}</b> · Свои домены: <b>{len(doms)}</b>\n"
            f"Нажмите категорию для переключения:"
        )
        kb = []
        row = []
        for item in presets:
            mark = "✅ " if item.get("enabled") else "⬜ "
            row.append({"text": f"{mark}{item['label']}", "callback_data": f"st:tog:{item['key']}"})
            if len(row) == 2:
                kb.append(row)
                row = []
        if row:
            kb.append(row)
        kb.append([{"text": f"📝 Свои домены ({len(doms)} шт.)", "callback_data": "st:doms"}])
        kb.append([{"text": "⬅️ Конструктор", "callback_data": "rt:show"}])
        return txt, {"inline_keyboard": kb}

    def render_sites_domains_menu(self, data: dict = None):
        d = data or self.angum.api("sites-info")
        doms = d.get("custom_domains", []) if d.get("ok") else []
        lines = ["📝 <b>Свои домены (пул «Сайты»)</b>\n"]
        if doms:
            for i, dm in enumerate(doms, 1):
                lines.append(f"{i}. <code>{html.escape(dm)}</code>")
            lines.append("\nНажмите на домен ниже, чтобы удалить его:")
        else:
            lines.append("<i>Список пуст.</i>")

        kb = []
        row = []
        for idx, dm in enumerate(doms[:20]):
            short_lbl = dm if len(dm) <= 24 else (dm[:21] + "...")
            row.append({"text": f"❌ {short_lbl}", "callback_data": f"st:ddeli:{idx}"})
            if len(row) == 2:
                kb.append(row)
                row = []
        if row:
            kb.append(row)
        kb.append([{"text": "➕ Добавить домен", "callback_data": "st:dadd"}])
        kb.append([{"text": "⬅️ Назад к категориям", "callback_data": "st:menu"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    # ---------- Owner: Maintenance, Backups, Updates, Logs, VPS ----------

    def render_maintenance_menu(self, status_data: dict = None):
        has_of = self._is_openflux_installed(status_data)
        txt = (
            "🛠 <b>Обслуживание и управление сервером VPS</b>\n\n"
            "Полное управление диагностикой, резервным копированием, обновлениями, логами и защитой сервера:"
        )
        spd_row = [{"text": "🚀 Спидтест", "callback_data": "spd:menu"}]
        if has_of:
            spd_row.append({"text": "⚡ OpenFlux", "callback_data": "of:menu"})
        kb = {
            "inline_keyboard": [
                [{"text": "🩺 Здоровье и автофикс", "callback_data": "m:diag"},
                 {"text": "🐕 Watchdog", "callback_data": "wd:menu"}],
                [{"text": "💾 Бэкапы", "callback_data": "bkp:menu"},
                 {"text": "⬆️ Обновления", "callback_data": "upd:menu"}],
                [{"text": "🔒 Анти-шеринг", "callback_data": "shr:menu"},
                 {"text": "🛡 Защита VPS (SSH/F2B)", "callback_data": "vps:menu"}],
                spd_row,
                [{"text": "📢 Написать клиентам", "callback_data": "bc:menu"}],
                [{"text": "🔁 Рестарт служб", "callback_data": "rst:menu"},
                 {"text": "🔄 Reboot VPS", "callback_data": "mnt:rebq"}],
            ]
        }
        return txt, kb


    def render_watchdog_menu(self, data: dict = None):
        d = data or self.angum.api("watchdog-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]]
            }
        act = bool(d.get("active"))
        wd_int = int(d.get("interval_min", 2) or 2)
        dh_act = bool(d.get("daily_health_active"))
        last_ts = int(d.get("last_run_ts", 0) or 0)
        last_s = fmt_audit_ts(last_ts) if last_ts > 0 else "ещё не запускался"
        hc_sc = d.get("last_health_score")
        hc_str = f"{hc_sc}/100" if hc_sc is not None else "нет данных"
        w_bad = int(d.get("warp_window_bad", 0) or 0)
        w_len = int(d.get("warp_window_len", 0) or 0)
        w_cd = int(d.get("warp_cooldown_rem_min", 0) or 0)
        fails = d.get("fail_counters") or {}
        logs = d.get("recent_logs") or []

        lines = [
            "🐕 <b>Watchdog — мониторинг и обслуживание служб</b>\n",
            f"Статус: <b>{'🟢 АКТИВЕН' if act else '🟡 ОТКЛЮЧЕН'}</b> (интервал: <b>{wd_int} мин</b>)",
            f"Последний прогон: <code>{html.escape(last_s)}</code>",
            f"Суточный авточек: <b>{'🟢 ВКЛ' if dh_act else '🟡 ВЫКЛ'}</b> · оценка: <b>{html.escape(hc_str)}</b>",
            "Уведомления в Telegram: <b>🟢 Всегда включены</b>",
        ]
        if d.get("warp_enabled"):
            w_line = f"Окно WARP: <b>{w_bad}/{w_len}</b> плохих проб" if w_len > 0 else "Окно WARP: <b>чисто</b>"
            if w_cd > 0:
                w_line += f" (кулдаун {w_cd} мин)"
            lines.append(w_line)
        if fails:
            f_str = ", ".join(f"{html.escape(str(k))}={v}" for k, v in list(fails.items())[:5])
            lines.append(f"Счётчики сбоев: <code>{f_str}</code>")
        else:
            lines.append("Счётчики сбоев: <b>0 (всё в норме)</b>")

        lines.append("\n<b>Последние события (Watchdog / WARP):</b>")
        if logs:
            lines.append("<pre>" + html.escape("\n".join(logs[-6:]))[:1200] + "</pre>")
        else:
            lines.append("<i>Сбоев и перезапусков не зафиксировано.</i>")

        kb = [
            [{"text": f"🐕 Watchdog: {'Выключить' if act else 'Включить'}", "callback_data": f"wd:set:{'off' if act else 'on'}"},
             {"text": f"⏱ Интервал: {wd_int} мин", "callback_data": "wd:int"}],
            [{"text": "▶️ Проверить сейчас", "callback_data": "wd:set:run"},
             {"text": "🔄 Переподобрать WARP", "callback_data": "wd:set:warp-reset"}],
            [{"text": f"🩺 Авточек 24ч: {'Выкл' if dh_act else 'Вкл'}", "callback_data": f"wd:set:{'daily-off' if dh_act else 'daily-on'}"},
             {"text": "🔄 Обновить", "callback_data": "wd:menu"}],
            [{"text": "📜 Логи служб", "callback_data": "log:menu"},
             {"text": "📋 Журнал аудита", "callback_data": "aud:view:20"}],
            [{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_health_summary(self, data: dict):
        if not isinstance(data, dict) or not data.get("ok"):
            err = html.escape(str((data or {}).get("error", "ошибка запуска проверки")))
            return f"❌ Ошибка проверки здоровья: <code>{err}</code>", {
                "inline_keyboard": [
                    [{"text": "🔄 Повторить", "callback_data": "hl:run:deep"},
                     {"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]
                ]
            }

        dur_s = (int(data.get("duration_ms", 0) or 0)) / 1000.0
        score = int(data.get("score", 0) or 0)
        cnt = data.get("counts", {})
        ok_c = int(cnt.get("ok", 0) or 0)
        warn_c = int(cnt.get("warn", 0) or 0)
        fail_c = int(cnt.get("fail", 0) or 0)
        fix_plan = data.get("fix_plan") or []
        seamless_n = sum(1 for x in fix_plan if x.get("impact") == "seamless")
        restart_n = sum(1 for x in fix_plan if x.get("impact") != "seamless")

        badge = "🟢" if fail_c == 0 and warn_c == 0 else ("🔴" if fail_c > 0 else "🟡")
        lines = [
            f"{badge} <b>Здоровье сервера: {score}/100</b> (E2E · {dur_s:.1f}с)",
            f"🔴 Крит.: <b>{fail_c}</b> · 🟡 Предупр.: <b>{warn_c}</b> · 🟢 Норма: <b>{ok_c}</b>\n",
        ]
        layers = data.get("layers", [])
        for l in layers:
            lines.append(f"{l.get('icon', '⚪')} <b>{html.escape(l.get('title', ''))}</b> · {html.escape(l.get('summary', ''))}")
        if fix_plan:
            lines.append(f"\n🔧 Доступно автоисправлений: <b>{len(fix_plan)}</b> (без разрыва: {seamless_n}, с рестартом: {restart_n})")
        lines.append("\n<i>Нажмите на узел ниже для подробного списка проверок:</i>")

        kb_rows = []
        row = []
        for l in layers:
            row.append({
                "text": f"{l.get('icon', '⚪')} {l.get('short_title') or l.get('title', '')}",
                "callback_data": f"hl:cat:{l.get('id', '')}",
            })
            if len(row) == 2:
                kb_rows.append(row)
                row = []
        if row:
            kb_rows.append(row)

        if fix_plan:
            fix_row = [{"text": f"🔧 Исправить ({len(fix_plan)})", "callback_data": "hl:fix:targeted"}]
            if seamless_n > 0 and restart_n > 0:
                fix_row.append({"text": f"⚡ Без разрыва ({seamless_n})", "callback_data": "hl:fix:seamless"})
            kb_rows.append(fix_row)
        elif (fail_c + warn_c) > 0:
            kb_rows.append([{"text": "🔧 Полный автофикс", "callback_data": "m:diagfix"}])

        daily_on = bool(data.get("daily_enabled"))
        daily_lbl = "🔔 Суточный авточек: ВКЛ" if daily_on else "🔕 Суточный авточек: ВЫКЛ"
        kb_rows.append([
            {"text": "🔄 Обновить", "callback_data": "hl:run:deep"},
            {"text": daily_lbl, "callback_data": f"hl:daily:{'off' if daily_on else 'on'}"},
        ])
        kb_rows.append([{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}])
        return "\n".join(lines), {"inline_keyboard": kb_rows}

    def render_health_layer(self, data: dict, layer_id: str):
        layers = (data or {}).get("layers", [])
        target = next((l for l in layers if l.get("id") == layer_id), None)
        if not target:
            return self.render_health_summary(data)

        st_ico = {"ok": "🟢", "warn": "🟡", "fail": "🔴", "info": "ℹ️"}
        lines = [f"{target.get('icon', '⚪')} <b>{html.escape(target.get('title', ''))}</b>\n"]
        checks = target.get("checks", [])
        if not checks:
            lines.append("<i>Нет активных проверок в этом узле.</i>")
        else:
            for c in checks:
                ico = st_ico.get(c.get("status", "info"), "ℹ️")
                det = f" — {html.escape(str(c.get('detail', '')))}" if c.get("detail") else ""
                lines.append(f"{ico} <b>{html.escape(str(c.get('name', '')))}</b>{det}")

        cnt = target.get("counts", {})
        kb_rows = []
        if (int(cnt.get("fail", 0) or 0) + int(cnt.get("warn", 0) or 0)) > 0:
            kb_rows.append([{"text": "🔧 Исправить найденное", "callback_data": "hl:fix:targeted"}])
        kb_rows.append([
            {"text": "⬅️ К сводке", "callback_data": "hl:back"},
            {"text": "🔄 Обновить", "callback_data": "hl:run:deep"},
        ])
        return "\n".join(lines)[:4000], {"inline_keyboard": kb_rows}

    def render_client_help_panel(self, name: str, viewer_is_admin: bool = False):
        ci_res = self.angum.api("client-info", name)
        if not ci_res.get("ok"):
            return f"❌ Профиль <code>{html.escape(name)}</code> не найден.", {
                "inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "me:home"}]]
            }
        c = ci_res["client"]
        if c.get("paused"):
            rsn = fmt_pause_reason(c.get("auto_paused_reason", ""), int(c.get("auto_resume_at", 0) or 0))
            rsn_line = f"Причина: <b>{html.escape(rsn)}</b>." if rsn else "Профиль временно отключён администратором."
            txt = (
                f"🛠 <b>Диагностика подключения — <code>{html.escape(name)}</code></b>\n\n"
                f"⏸ <b>Ваш профиль сейчас на паузе.</b>\n"
                f"{rsn_line}\n\n"
                f"Если это ограничение по количеству устройств — отключите лишние устройства и дождитесь автоматического снятия паузы."
            )
            kb = [
                [{"text": "📨 Сообщить администратору", "callback_data": f"me:report:{name}"}],
            ]
            if not viewer_is_admin:
                kb.append([{"text": "💬 Написать админу", "callback_data": f"me:msg:{name}"}])
            kb.append([{"text": "⬅️ К профилю", "callback_data": f"me:v:{name}"}])
            return txt, {"inline_keyboard": kb}

        hc = self.angum.api("healthcheck", "quick", timeout=25)
        srv_issues = []
        if isinstance(hc, dict) and hc.get("ok"):
            for l in hc.get("layers", []):
                if l.get("id") in ("protocols", "tunnels"):
                    for chk in l.get("checks", []):
                        if chk.get("status") == "fail":
                            srv_issues.append(chk.get("name", ""))

        if srv_issues:
            iss_str = ", ".join(html.escape(x) for x in srv_issues[:3])
            txt = (
                f"🛠 <b>Диагностика подключения — <code>{html.escape(name)}</code></b>\n\n"
                f"⚠️ <b>На сервере обнаружена техническая неполадка:</b> {iss_str}.\n"
                f"Нажмите кнопку ниже, чтобы отправить отчёт администратору, или попробуйте переключиться на другой протокол в «Ссылках и подписках»."
            )
        else:
            txt = (
                f"🛠 <b>Диагностика подключения — <code>{html.escape(name)}</code></b>\n\n"
                f"✅ <b>Профиль активен, службы сервера работают в штатном режиме.</b>\n\n"
                f"<b>Что помогает в 90% случаев:</b>\n"
                f"1️⃣ Обновите подписку внутри VPN-приложения (потяните вниз / кнопка 🔄).\n"
                f"2️⃣ Переключитесь на резервный протокол (например, с <b>AWG</b> на <b>Xray XHTTP</b> или <b>NaiveProxy</b>).\n"
                f"3️⃣ Проверьте переключение Wi-Fi ↔ мобильный интернет (часть провайдеров режет UDP).\n\n"
                f"Если не помогло — отправьте отчёт администратору одной кнопкой:"
            )
        kb = [
            [{"text": "🔗 Ссылки и подписки", "callback_data": f"me:links:{name}"}],
            [{"text": "📨 Сообщить администратору", "callback_data": f"me:report:{name}"}],
        ]
        if not viewer_is_admin:
            kb.append([{"text": "💬 Написать админу", "callback_data": f"me:msg:{name}"}])
        kb.append([{"text": "⬅️ К профилю", "callback_data": f"me:v:{name}"}])
        return txt, {"inline_keyboard": kb}

    def render_offsite_backup_menu(self):
        d = self.angum.api("offsite-backup-info")
        en = bool(d.get("enabled")) if d.get("ok") else False
        has_k = bool(d.get("has_key")) if d.get("ok") else False
        last_ts = int(d.get("last_sent_ts", 0) or 0) if d.get("ok") else 0
        last_s = fmt_audit_ts(last_ts) if last_ts > 0 else "ещё не отправлялся"
        st_lbl = "🟢 ВКЛ (раз в неделю)" if en else "⚪ ВЫКЛ"
        key_lbl = "🔑 сгенерирован" if has_k else "⚪ будет создан при отправке"
        txt = (
            "🛡 <b>Зашифрованный оффсайт-бэкап в Telegram</b>\n\n"
            f"Расписание: <b>{st_lbl}</b>\n"
            f"Ключ AES-256: <b>{key_lbl}</b>\n"
            f"Последняя отправка: <code>{last_s}</code>\n\n"
            "<i>Архив шифруется алгоритмом AES-256-CBC (PBKDF2) и отправляется Владельцу без пароля в сообщении. Сохраните ключ расшифровки в надёжном месте!</i>"
        )
        tog_btn = (
            {"text": "🔕 Отключить еженедельную отправку", "callback_data": "bkp:offsite:set:off"}
            if en
            else {"text": "🔔 Включить еженедельную отправку", "callback_data": "bkp:offsite:set:on"}
        )
        kb = {
            "inline_keyboard": [
                [{"text": "📤 Отправить оффсайт-бэкап сейчас", "callback_data": "bkp:offsite:now"}],
                [tog_btn],
                [{"text": "🔑 Показать ключ расшифровки", "callback_data": "bkp:offsite:key"}],
                [{"text": "🔄 Сменить ключ шифрования", "callback_data": "bkp:offsite:rotq"}],
                [{"text": "⬅️ Бэкапы", "callback_data": "bkp:menu"}],
            ]
        }
        return txt, kb

    def _get_bound_clients(self) -> list:
        res = self.angum.api("clients")
        if not res.get("ok"):
            return []
        return [c for c in res.get("clients", []) if str(c.get("tg_id", "") or "").strip().isdigit()]

    def render_broadcast_menu(self):
        bound = self._get_bound_clients()
        uniq_ids = {int(str(c["tg_id"]).strip()) for c in bound}
        txt = (
            "📢 <b>Рассылка и сообщения клиентам</b>\n\n"
            f"Привязанных Telegram-аккаунтов: <b>{len(uniq_ids)}</b>\n\n"
            "Выберите получателя:"
        )
        kb = []
        if bound:
            kb.append([{"text": f"📢 Отправить ВСЕМ ({len(uniq_ids)})", "callback_data": "bc:all"}])
            kb.append([{"text": "👤 Выбрать пользователя", "callback_data": "bc:list:0"}])
        kb.append([{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}])
        return txt, {"inline_keyboard": kb}

    def render_broadcast_pick_list(self, page: int = 0):
        bound = sorted(self._get_bound_clients(), key=lambda c: str(c.get("name", "")).lower())
        if not bound:
            return "📢 Нет клиентов с привязанным Telegram.", {
                "inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "bc:menu"}]]
            }
        per_p = 10
        max_p = max(0, (len(bound) - 1) // per_p)
        page = max(0, min(page, max_p))
        chunk = bound[page * per_p : (page + 1) * per_p]
        kb = []
        row = []
        for c in chunk:
            row.append({"text": f"👤 {c['name']}", "callback_data": f"bc:pick:{c['name']}"})
            if len(row) == 2:
                kb.append(row)
                row = []
        if row:
            kb.append(row)
        nav = []
        if page > 0:
            nav.append({"text": "◀️ Назад", "callback_data": f"bc:list:{page - 1}"})
        if page < max_p:
            nav.append({"text": "Вперёд ▶️", "callback_data": f"bc:list:{page + 1}"})
        if nav:
            kb.append(nav)
        kb.append([{"text": "⬅️ Рассылка", "callback_data": "bc:menu"}])
        return f"👤 <b>Выберите получателя</b> (стр. {page + 1}/{max_p + 1}):", {"inline_keyboard": kb}

    def render_audit_log_menu(self, limit: int = 20):
        entries = read_audit(limit=limit)
        if not entries:
            txt = "📋 <b>Журнал аудита</b>\n\nЗаписей пока нет."
        else:
            role_ico = {"owner": "👑", "admin": "🛡", "client": "👤", "system": "⚙️"}
            lines = [f"📋 <b>Журнал аудита</b> (последние {len(entries)}):\n"]
            for e in entries:
                ts_s = fmt_audit_ts(e.get("ts", 0))
                ico = role_ico.get(str(e.get("actor_role", "")), "•")
                aname = html.escape(str(e.get("actor_name", "")))
                act_lbl = html.escape(AUDIT_ACTION_LABELS.get(str(e.get("action", "")), str(e.get("action", ""))))
                tgt = f" <code>{html.escape(str(e.get('target', '')))}</code>" if e.get("target") else ""
                det = f" · {html.escape(str(e.get('detail', '')))}" if e.get("detail") else ""
                lines.append(f"<code>{ts_s}</code> {ico} {aname}: {act_lbl}{tgt}{det}")
            txt = "\n".join(lines)[:4000]
        kb = {
            "inline_keyboard": [
                [{"text": "🔄 Обновить", "callback_data": f"aud:view:{limit}"},
                 {"text": "⬅️ Watchdog", "callback_data": "wd:menu"}],
            ]
        }
        return txt, kb

    def render_sharing_menu(self, data: dict = None):
        d = data or self.angum.api("sharing-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]]
            }
        en = bool(d.get("enabled", True))
        max_ips = int(d.get("max_ips", 3) or 3)
        p_min = int(d.get("pause_min", 15) or 15)
        paused = d.get("paused_clients") or []
        lines = [
            "🔒 <b>Контроль шеринга подписок (по одновременным IP)</b>\n",
            f"Статус: <b>{'🟢 ВКЛЮЧЁН' if en else '⚪ ОТКЛЮЧЁН'}</b>",
            f"Порог срабатывания: <b>≥ {max_ips} IP</b> (за 120 сек.)",
            f"Временная авто-пауза: <b>{p_min} мин.</b> (+ алерт в бот)",
        ]
        if paused:
            p_list = ", ".join(f"<code>{html.escape(x['name'])}</code> (~{max(1, int(x.get('resume_in_sec', 0)) // 60)}м)" for x in paused)
            lines.append(f"\nНа паузе сейчас: {p_list}")
        kb = [
            [{"text": "⏸ Отключить защиту" if en else "▶️ Включить защиту", "callback_data": "shr:tog"}],
            [{"text": f"{'✅ ' if max_ips == n else ''}{n} IP", "callback_data": f"shr:ips:{n}"} for n in (2, 3, 4, 5)],
            [{"text": f"{'✅ ' if p_min == m else ''}{m} мин", "callback_data": f"shr:min:{m}"} for m in (5, 15, 30, 60)],
            [{"text": "🔄 Обновить", "callback_data": "shr:menu"}, {"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_backups_list_menu(self, data: dict = None):
        d = data or self.angum.api("backups-list")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Бэкапы", "callback_data": "bkp:menu"}]]
            }
        items = d.get("backups", [])
        lines = [f"📂 <b>Архивы в <code>{html.escape(str(d.get('dir', '/root/angum-backups')))}</code></b> ({len(items)} шт.)\n"]
        kb = []
        if not items:
            lines.append("<i>Резервных копий пока нет.</i>")
        else:
            for idx, it in enumerate(items[:10]):
                nm = it["name"]
                sz = fmt_bytes(it.get("size_bytes", 0))
                lines.append(f"{idx + 1}. <code>{html.escape(nm)}</code> ({sz})")
                kb.append([
                    {"text": f"⬇️ #{idx + 1} ({sz})", "callback_data": f"bkp:get:{idx}"},
                    {"text": f"🗑 #{idx + 1}", "callback_data": f"bkp:del:{idx}"},
                ])
            kb.append([{"text": "🗑 Удалить ВСЕ бэкапы", "callback_data": "bkp:delallq"}])
        kb.append([{"text": "⬅️ Бэкапы", "callback_data": "bkp:menu"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_updates_menu(self, data: dict = None):
        d = data or self.angum.api("updates-check", timeout=60)
        if not d.get("ok"):
            return f"❌ Ошибка проверки обновлений: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]]
            }
        comps = d.get("components", {})

        def fmt_c(key: str, title: str):
            c = comps.get(key, {})
            loc, rem = c.get("local") or "—", c.get("remote") or "—"
            badge = "🟡" if c.get("outdated") else ("🟢" if loc != "—" else "⚪")
            return f"{badge} <b>{title}:</b> <code>{html.escape(loc)}</code> → <code>{html.escape(rem)}</code>"

        apt_n = int(d.get("apt_upgradable", 0) or 0)
        has_of_u = bool((comps.get("openflux") or {}).get("local") not in (None, "", "—"))
        lines = [
            "⬆️ <b>Проверка и обновление компонентов</b>\n",
            fmt_c("angum", "Angum"),
            fmt_c("awg_tools", "AWG 3.1"),
            fmt_c("naive", "NaiveProxy"),
            fmt_c("xray", "Xray-core"),
        ]
        if has_of_u:
            lines.append(fmt_c("openflux", "OpenFlux"))
        lines.extend([
            fmt_c("singbox", "Sing-box"),
            fmt_c("opera", "Opera Proxy"),
            fmt_c("psiphon", "Psiphon"),
            fmt_c("warpscout", "Warpscout"),
            f"{'🟡' if apt_n > 0 else '🟢'} <b>Ubuntu APT:</b> ядро <code>{html.escape(str(d.get('kernel', '')))}</code> (обновлений: <b>{apt_n}</b>)",
        ])
        proto_upd_row = [
            {"text": "NaiveProxy", "callback_data": "upd:run:naive"},
            {"text": "Xray-core", "callback_data": "upd:run:xray"},
        ]
        if has_of_u:
            proto_upd_row.append({"text": "OpenFlux", "callback_data": "upd:run:openflux"})
        proto_upd_row.append({"text": "Ubuntu APT", "callback_data": "upd:run:apt"})
        kb = [
            [{"text": "🚀 Обновить ВСЁ", "callback_data": "upd:run:all"}],
            [{"text": "Angum", "callback_data": "upd:run:angum"},
             {"text": "AWG 3.1", "callback_data": "upd:run:awg"},
             {"text": "Sing-box", "callback_data": "upd:run:singbox"}],
            proto_upd_row,
            [{"text": "Opera", "callback_data": "upd:run:opera"},
             {"text": "Psiphon", "callback_data": "upd:run:psiphon"},
             {"text": "Warpscout", "callback_data": "upd:run:warpscout"}],
        ]
        if d.get("previous_angum_release"):
            kb.append([{"text": f"↩️ Откатить Angum ({d['previous_angum_release']})", "callback_data": "upd:rbq"}])
        kb.append([{"text": "🔄 Проверить снова", "callback_data": "upd:menu"}, {"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_vps_menu(self, data: dict = None):
        d = data or self.angum.api("vps-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]]
            }
        pw_s = "🔴 Включён" if d.get("password_auth") else "🟢 Только ключи"
        f2b_s = f"🟢 Активен (бан: {d.get('fail2ban_banned_now', 0)} / всего: {d.get('fail2ban_banned_total', 0)})" if d.get("fail2ban_active") else ("🟡 Остановлен" if d.get("fail2ban_installed") else "⚪ Не установлен")
        ipo_on = bool(d.get("ipopts_active"))
        ips = d.get("fail2ban_banned_ips", [])
        lines = [
            "🛡 <b>Защита VPS, SSH и Fail2Ban</b>\n",
            f"Ядро Linux: <code>{html.escape(str(d.get('kernel', '')))}</code>",
            f"SSH: порт <code>{d.get('ssh_port', 22)}/tcp</code> · ключей: <b>{d.get('ssh_keys_count', 0)}</b> · пароли: {pw_s}",
            f"UFW фаервол: <b>{'🟢 Активен' if d.get('ufw_active') else '🔴 Выкл'}</b>",
            f"Fail2Ban: {f2b_s}",
            f"RAM / Swap: <code>{d.get('ram_mb', 0)} МБ</code> / <code>{d.get('swap_mb', 0)} МБ</code>",
            f"IP-Options Guard: <b>{'🟢 Активна' if ipo_on else '🟡 Выкл'}</b>",
        ]
        if ips:
            lines.append(f"\nЗабаненные IP: <code>{html.escape(', '.join(ips[:15]))}</code>")

        kb = [
            [{"text": f"🛡 IP-Options: {'Выключить' if ipo_on else 'Включить'}", "callback_data": f"vps:ipo:{'off' if ipo_on else 'on'}"}],
        ]
        if d.get("fail2ban_active"):
            kb.append([
                {"text": "🔓 Разбанить IP", "callback_data": "vps:unban1"},
                {"text": "🔓 Разбанить ВСЕ IP", "callback_data": "vps:unbanall"},
            ])
        kb.append([{"text": "🔄 Обновить", "callback_data": "vps:menu"}, {"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    # ---------- Owner: Admins ----------

    def render_admins_view(self, uid: int):
        self.prune_invites()
        with self._lock:
            owner_id = self.cfg.get("owner_id", 0)
            admins = list(self.cfg.get("admins", []))
            meta = dict(self.cfg.get("admin_meta", {}))
            notif_on = self.cfg.get("notifications", True)

        lines = [f"👑 <b>Администраторы бота</b> ({len(admins)} шт.)\n"]
        for aid in admins:
            m = meta.get(str(aid), {})
            name = html.escape(str(m.get("name") or f"ID {aid}"))
            uname = f" (@{html.escape(m['username'])})" if m.get("username") else ""
            badge = "👑 <b>Owner</b>" if aid == owner_id else "🛡 Admin"
            lines.append(f"• {badge}: {name}{uname} — <code>{aid}</code>")

        lines.append(f"\n🔔 Уведомления о квотах/событиях: <b>{'ВКЛ' if notif_on else 'ВЫКЛ'}</b>")

        kb = [
            [{"text": "➕ Пригласить (ссылка)", "callback_data": "adm:inv"},
             {"text": "➕ По ID", "callback_data": "adm:addid"}],
        ]
        removable = [a for a in admins if a != owner_id]
        if removable:
            kb.append([{"text": "❌ Удалить администратора", "callback_data": "adm:delm"}])
        kb.append([{"text": f"🔔 Уведомления: {'Выключить' if notif_on else 'Включить'}", "callback_data": "adm:notif"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    # ---------- Invite Redemption (/start <token>) ----------

    def handle_invite_token(self, uid: int, sender: dict, token: str) -> bool:
        self.prune_invites()
        with self._lock:
            inv = self.cfg.get("invites", {}).get(token)
            if not inv:
                return False
            inv = dict(inv)

        first_name = " ".join(x for x in (sender.get("first_name"), sender.get("last_name")) if x).strip() or f"User {uid}"
        username = sender.get("username") or ""
        role = inv.get("role", "")

        if role == "admin":
            with self._lock:
                self.cfg["invites"].pop(token, None)
                if uid not in self.cfg["admins"]:
                    self.cfg["admins"].append(uid)
                self.cfg["admin_meta"][str(uid)] = {
                    "name": first_name,
                    "username": username,
                    "role": "owner" if uid == self.cfg.get("owner_id") else "admin",
                    "added_at": int(time.time()),
                }
                owner_id = self.cfg.get("owner_id", 0)
                self.save_config()
            self.ensure_bottom_menu(uid, force=True)
            txt, kb = self.render_main_panel(uid)
            self.tg.send_message(uid, f"✅ <b>Вы добавлены в администраторы Angum!</b>\n\n{txt}", reply_markup=kb)
            if owner_id and owner_id != uid:
                uname_s = f" (@{html.escape(username)})" if username else ""
                del_kb = {"inline_keyboard": [[{"text": "🗑 Удалить", "callback_data": "ep:del"}]]}
                r_adm = self.tg.send_message(
                    owner_id,
                    f"🛡 <b>Новый администратор активировал приглашение:</b>\n"
                    f"{html.escape(first_name)}{uname_s} — <code>{uid}</code>",
                    reply_markup=del_kb,
                )
                if isinstance(r_adm, dict) and r_adm.get("ok"):
                    mid = (r_adm.get("result") or {}).get("message_id")
                    if mid:
                        _append_persisted_ephemeral(int(owner_id), int(mid))
            return True

        if role == "client":
            c_name = inv.get("client_name", "")
            with self._lock:
                owner_id = self.cfg.get("owner_id", 0)
            if not c_name:
                with self._lock:
                    self.cfg["invites"].pop(token, None)
                    self.save_config()
                return False

            ci_res = self.angum.api("client-info", c_name)
            cur_tg = str((ci_res.get("client") or {}).get("tg_id", "") or "").strip() if ci_res.get("ok") else ""
            if cur_tg and cur_tg != str(uid):
                with self._lock:
                    self.cfg["invites"].pop(token, None)
                    self.save_config()
                self.tg.send_message(uid, "⛔ <b>Этот профиль уже привязан к другому Telegram-аккаунту.</b>\nОбратитесь к администратору сервера.")
                return True

            # Multi-profile binding: one Telegram account may hold multiple VPN profiles

            with self._lock:
                self.cfg["invites"].pop(token, None)
                for k_tok in [k for k, v in self.cfg.get("invites", {}).items() if v.get("role") == "client" and v.get("client_name") == c_name]:
                    self.cfg["invites"].pop(k_tok, None)
                self.save_config()

            self.angum.api("client-set-meta", c_name, "tg_id", str(uid))
            self.log_audit(uid, "client_bind", target=c_name, detail=f"tg_id={uid}")
            self.ensure_bottom_menu(uid, force=True)
            total_my = max(1, len(self.get_clients_for_tg_user(uid)))
            txt, kb = self.render_client_card(c_name, for_client_self=True, viewer_is_admin=self.is_admin(uid), total_my_profiles=total_my)
            self.tg.send_message(
                uid,
                "✅ <b>Профиль привязан к вашему Telegram!</b>\n\n"
                "💡 <i>Нажмите «🔗 Ссылки и подписки», чтобы подключиться в 1 клик, или «📖 Инструкции», если настраиваете VPN впервые.</i>\n\n"
                + txt,
                reply_markup=kb,
            )
            if owner_id and owner_id != uid:
                del_kb = {"inline_keyboard": [[{"text": "🗑 Удалить", "callback_data": "ep:del"}]]}
                r_cl = self.tg.send_message(
                    owner_id,
                    f"👤 Клиент <code>{html.escape(c_name)}</code> привязал Telegram: "
                    f"{html.escape(first_name)} (<code>{uid}</code>)",
                    reply_markup=del_kb,
                )
                if isinstance(r_cl, dict) and r_cl.get("ok"):
                    mid = (r_cl.get("result") or {}).get("message_id")
                    if mid:
                        _append_persisted_ephemeral(int(owner_id), int(mid))
            return True
        return False

    # ---------- Update Dispatch ----------

    def _remember_owner_reply(self, owner_msg_id: int, target_uid: int, client_name: str) -> None:
        if not owner_msg_id:
            return
        with self._lock:
            self.reply_map[int(owner_msg_id)] = {"tg_id": int(target_uid), "client": str(client_name)}
            while len(self.reply_map) > 200:
                oldest = next(iter(self.reply_map))
                self.reply_map.pop(oldest, None)

    def _send_support_to_owner(self, uid: int, sender: dict, c_name: str, text: str, photo_file_id: str = "") -> tuple:
        now_ts = int(time.time())
        with self._lock:
            last_t = int(self.chat_cooldowns.get(uid, 0) or 0)
            owner_id = int(self.cfg.get("owner_id", 0) or 0)
        if (now_ts - last_t) < 15:
            return False, max(1, 15 - (now_ts - last_t))
        if not owner_id:
            return False, -1
        with self._lock:
            self.chat_cooldowns[uid] = now_ts

        ci_r = self.angum.api("client-info", c_name)
        c_obj = ci_r.get("client", {}) if ci_r.get("ok") else {}
        st_s = "⏸ Пауза" if c_obj.get("paused") else ("🟢 Онлайн" if c_obj.get("online") else "✅ Включён")
        tr = c_obj.get("traffic") or {}
        tot_b = int(tr.get("total_bytes", 0) or 0)
        lim_gb = float(c_obj.get("limit_gb", 0) or 0)
        tr_s = f"{fmt_bytes(tot_b)} / {lim_gb:g} GiB" if lim_gb > 0 else fmt_bytes(tot_b)
        exp_d = str(c_obj.get("expire_date", "") or "").strip()
        exp_s = f" · До: <code>{html.escape(exp_d)}</code>" if exp_d else ""

        uname = str(sender.get("username") or "").strip()
        fname = " ".join(x for x in (sender.get("first_name"), sender.get("last_name")) if x).strip()
        who = f"@{uname}" if uname else (fname or f"User {uid}")
        body_part = f"\n\n{html.escape(text)}" if text else ""
        hdr = (
            f"📩 <b>Сообщение от <code>{html.escape(c_name)}</code></b> ({html.escape(who)} · <code>{uid}</code>)\n"
            f"Статус: {st_s} · Трафик: <b>{tr_s}</b>{exp_s}"
            f"{body_part}\n\n"
            f"<i>Ответьте кнопкой ниже или свайпом (Reply) на это сообщение.</i>"
        )
        kb = {
            "inline_keyboard": [
                [{"text": "↩️ Ответить", "callback_data": f"chat:reply:{uid}:{c_name}"},
                 {"text": "👤 Профиль", "callback_data": f"c:v:{c_name}"}],
                [{"text": "🗑 Удалить", "callback_data": "ep:del"}],
            ]
        }
        if photo_file_id:
            resp = self.tg.send_photo_id(owner_id, photo_file_id, caption=hdr[:1024], reply_markup=kb)
        else:
            resp = self.tg.send_message(owner_id, hdr[:4000], reply_markup=kb)
        if isinstance(resp, dict) and resp.get("ok"):
            mid = (resp.get("result") or {}).get("message_id")
            if mid:
                self._remember_owner_reply(int(mid), uid, c_name)
            self.log_audit(uid, "client_msg_owner", target=c_name, detail="photo" if photo_file_id else "text")
            return True, 0
        return False, -2

    def _send_owner_reply_to_client(self, owner_uid: int, target_uid: int, c_name: str, text: str, photo_file_id: str = "") -> bool:
        cli_kb = {
            "inline_keyboard": [
                [{"text": "↩️ Ответить админу", "callback_data": f"me:msg:{c_name}"},
                 {"text": "🗑 Удалить", "callback_data": "ep:del"}],
            ]
        }
        body = f"💬 <b>Ответ администратора:</b>\n\n{html.escape(text)}" if text else "💬 <b>Ответ администратора:</b>"
        if photo_file_id:
            r = self.tg.send_photo_id(target_uid, photo_file_id, caption=body[:1024], reply_markup=cli_kb)
        else:
            r = self.tg.send_message(target_uid, body[:4000], reply_markup=cli_kb)
        ok = bool(isinstance(r, dict) and r.get("ok"))
        self.log_audit(owner_uid, "owner_msg_client", target=c_name, detail=("ok" if ok else "fail"))
        if ok:
            self.tg.send_message(
                owner_uid,
                f"✅ Ответ отправлен клиенту <code>{html.escape(c_name)}</code>.",
                reply_markup={"inline_keyboard": [[{"text": "👤 Профиль", "callback_data": f"c:v:{c_name}"}, {"text": "🗑 Удалить", "callback_data": "ep:del"}]]},
            )
        else:
            self.tg.send_message(
                owner_uid,
                f"❌ Не удалось доставить ответ клиенту <code>{html.escape(c_name)}</code> (возможно, бот заблокирован).",
                reply_markup=self.ephemeral_kb(),
            )
        return ok

    def handle_update(self, upd: dict) -> None:
        self.reload_config()
        if "message" in upd:
            self.handle_message(upd["message"])
        elif "callback_query" in upd:
            self.handle_callback(upd["callback_query"])

    def handle_message(self, msg: dict) -> None:
        chat = msg.get("chat") or {}
        if chat.get("type") != "private":
            return
        sender = msg.get("from") or {}
        uid = int(sender.get("id", 0) or 0)
        if not uid:
            return
        text = (msg.get("text") or "").strip()

        if text.startswith("/start"):
            with self._lock:
                self.states.pop(uid, None)
            self.clear_ephemeral(uid)
            parts = text.split(maxsplit=1)
            if len(parts) == 2 and parts[1].strip():
                if self.handle_invite_token(uid, sender, parts[1].strip()):
                    return

        user_mid = int(msg.get("message_id", 0) or 0)

        if self.is_admin(uid):
            if text == self.BTN_MAIN_MENU:
                if user_mid:
                    self.tg.delete_message(uid, user_mid)
                with self._lock:
                    self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                self.ensure_bottom_menu(uid)
                txt, kb = self.render_main_panel(uid)
                self.tg.send_message(uid, txt, reply_markup=kb)
                return
            if text == self.BTN_GUIDES:
                if user_mid:
                    self.tg.delete_message(uid, user_mid)
                with self._lock:
                    self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                self.ensure_bottom_menu(uid)
                g_txt, g_kb = self.render_guides_menu(back="home", is_owner=self.is_owner(uid))
                self.tg.send_message(uid, g_txt, reply_markup=g_kb)
                return
            if text == self.BTN_MY_PROFILE:
                if user_mid:
                    self.tg.delete_message(uid, user_mid)
                with self._lock:
                    self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                self.ensure_bottom_menu(uid)
                txt, kb = self.render_my_profile_view(uid)
                self.tg.send_message(uid, txt, reply_markup=kb)
                return
            if text in ("/start", "/menu", "/status"):
                with self._lock:
                    self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                self.ensure_bottom_menu(uid, force=(text == "/start"))
                txt, kb = self.render_main_panel(uid)
                self.tg.send_message(uid, txt, reply_markup=kb)
                return
            if text == "/cancel":
                with self._lock:
                    self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                txt, kb = self.render_main_panel(uid)
                self.tg.send_message(uid, f"Действие отменено.\n\n{txt}", reply_markup=kb)
                return
            with self._lock:
                has_state = uid in self.states
            if has_state:
                self.handle_admin_state_input(uid, msg, text)
                return
            if self.is_owner(uid) and isinstance(msg.get("reply_to_message"), dict):
                r_mid = int(msg["reply_to_message"].get("message_id", 0) or 0)
                with self._lock:
                    r_tgt = self.reply_map.get(r_mid)
                if r_tgt:
                    photos = msg.get("photo") or []
                    p_id = str(photos[-1].get("file_id", "") or "") if photos else ""
                    body = (msg.get("text") or msg.get("caption") or "").strip()
                    if body or p_id:
                        self._send_owner_reply_to_client(uid, r_tgt["tg_id"], r_tgt["client"], body, p_id)
                        return
            self.clear_ephemeral(uid)
            self.ensure_bottom_menu(uid)
            txt, kb = self.render_main_panel(uid)
            self.tg.send_message(uid, txt, reply_markup=kb)
            return

        my_clients = self.get_clients_for_tg_user(uid)
        if my_clients:
            if text in (self.BTN_MY_PROFILE, self.BTN_GUIDES) and user_mid:
                self.tg.delete_message(uid, user_mid)
            if text in (self.BTN_MY_PROFILE, self.BTN_GUIDES, "/start", "/cancel"):
                with self._lock:
                    had_st = self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                self.ensure_bottom_menu(uid, force=text.startswith("/start"))
                if text == self.BTN_GUIDES:
                    g_txt, g_kb = self.render_guides_menu(back="me", is_owner=False)
                    self.tg.send_message(uid, g_txt, reply_markup=g_kb)
                    return
                txt, kb = self.render_my_profile_view(uid)
                prefix = "Отправка отменена.\n\n" if (text == "/cancel" and had_st) else ""
                self.tg.send_message(uid, prefix + txt, reply_markup=kb)
                return

            with self._lock:
                c_st = self.states.get(uid)
            if c_st and c_st.get("step") == "client_chat_msg":
                c_name = str((c_st.get("data") or {}).get("client") or my_clients[0]["name"])
                photos = msg.get("photo") or []
                p_id = str(photos[-1].get("file_id", "") or "") if photos else ""
                body = (msg.get("text") or msg.get("caption") or "").strip()
                if not body and not p_id:
                    self.tg.send_message(
                        uid,
                        "❌ Отправьте текстовое сообщение или фото/скриншот (или нажмите /cancel).",
                        reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": f"me:msg_cancel:{c_name}"}]]},
                    )
                    return
                with self._lock:
                    self.states.pop(uid, None)
                ok_s, wait_s = self._send_support_to_owner(uid, sender, c_name, body, p_id)
                if ok_s:
                    self.tg.send_message(
                        uid,
                        "✅ <b>Сообщение отправлено администратору!</b>\nКогда он ответит, вы получите сообщение прямо здесь.",
                        reply_markup={"inline_keyboard": [[{"text": "⬅️ К профилю", "callback_data": f"me:v:{c_name}"}]]},
                    )
                elif wait_s > 0:
                    with self._lock:
                        self.states[uid] = c_st
                    self.tg.send_message(
                        uid,
                        f"⏳ Подождите ~{wait_s} сек перед отправкой следующего сообщения.",
                        reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": f"me:msg_cancel:{c_name}"}]]},
                    )
                else:
                    self.tg.send_message(
                        uid,
                        "⚠️ Не удалось отправить сообщение администратору. Попробуйте позже.",
                        reply_markup={"inline_keyboard": [[{"text": "⬅️ К профилю", "callback_data": f"me:v:{c_name}"}]]},
                    )
                return

            self.clear_ephemeral(uid)
            self.ensure_bottom_menu(uid, force=text.startswith("/start"))
            txt, kb = self.render_my_profile_view(uid)
            self.tg.send_message(uid, txt, reply_markup=kb)
            return

        self.tg.send_message(
            uid,
            f"⛔ <b>Доступ запрещён.</b>\nВаш Telegram ID: <code>{uid}</code>\n"
            f"Обратитесь к администратору сервера для получения приглашения.",
        )

    def handle_admin_state_input(self, uid: int, msg: dict, text: str) -> None:
        with self._lock:
            st = self.states.pop(uid, {})
        step = st.get("step", "")
        data = st.get("data", {})
        is_own = self.is_owner(uid)

        # Admin & Owner client flows
        if step == "new_client_name":
            clean = re.sub(r"[^a-zA-Z0-9_-]", "", text.replace(" ", "_"))[:32]
            if not clean:
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ Некорректное имя (латиница, цифры, дефис). Введите ещё раз или /cancel:")
                return
            kb = {
                "inline_keyboard": [
                    [{"text": "♾ Безлимит", "callback_data": f"new:q:{clean}:0"},
                     {"text": "50 GiB", "callback_data": f"new:q:{clean}:50"}],
                    [{"text": "100 GiB", "callback_data": f"new:q:{clean}:100"},
                     {"text": "250 GiB", "callback_data": f"new:q:{clean}:250"}],
                    [{"text": "❌ Отмена", "callback_data": "m:home"}],
                ]
            }
            self.tg.send_message(uid, f"➕ Новый клиент: <code>{html.escape(clean)}</code>\nВыберите месячный лимит трафика:", reply_markup=kb)
            return

        if step == "client_quota_custom":
            c_name = data.get("name", "")
            val = text.replace(",", ".").strip()
            res = self.angum.api("client-quota", c_name, val)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>")
                return
            txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
            self.tg.send_message(uid, f"✅ Квота обновлена!\n\n{txt}", reply_markup=kb)
            return

        if step == "client_expire_custom":
            c_name = data.get("name", "")
            res = self.angum.api("client-expire", c_name, text.strip())
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>")
                return
            txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
            self.tg.send_message(uid, f"✅ Срок действия обновлён!\n\n{txt}", reply_markup=kb)
            return

        # All remaining interactive inputs are Owner-only
        if not is_own:
            self.tg.send_message(uid, "⛔ Только для Владельца (Owner).")
            return

        if step == "add_admin_id":
            raw_id = text.strip()
            if not raw_id.isdigit():
                self.tg.send_message(uid, "❌ Telegram ID должен состоять только из цифр.")
                return
            new_aid = int(raw_id)
            with self._lock:
                if new_aid not in self.cfg["admins"]:
                    self.cfg["admins"].append(new_aid)
                    self.cfg["admin_meta"][str(new_aid)] = {
                        "name": f"Admin {new_aid}",
                        "username": "",
                        "role": "admin",
                        "added_at": int(time.time()),
                    }
                    self.save_config()
            txt, kb = self.render_admins_view(uid)
            self.tg.send_message(uid, f"✅ Администратор <code>{new_aid}</code> добавлен!\n\n{txt}", reply_markup=kb)
            return

        if step == "awg_port":
            res = self.angum.api("awg-port", text.strip())
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:menu"}]]})
                return
            txt, kb = self.render_awg_menu(res)
            self.tg.send_message(uid, f"✅ UDP-порт обновлён!\n\n{txt}", reply_markup=kb)
            return

        if step == "awg_endpoint":
            res = self.angum.api("awg-endpoint", text.strip())
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:menu"}]]})
                return
            txt, kb = self.render_awg_menu(res)
            self.tg.send_message(uid, f"✅ Endpoint обновлён!\n\n{txt}", reply_markup=kb)
            return

        if step in ("awg_dns_custom", "sbe_dns_custom"):
            api_cmd = "awg-dns" if step == "awg_dns_custom" else "sb-dns"
            res = self.angum.api(api_cmd, text.strip())
            if not res.get("ok"):
                back_cb = "awg:menu" if step == "awg_dns_custom" else "sbe:menu"
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": back_cb}]]})
                return
            if step == "awg_dns_custom":
                txt, kb = self.render_awg_menu(res)
            else:
                txt, kb = self.render_sb_eng_menu(res)
            self.tg.send_message(uid, f"✅ DNS-серверы обновлены!\n\n{txt}", reply_markup=kb)
            return

        if step == "awg_obf_manual":
            parts = text.strip().split()
            if len(parts) != 7 or not all(p.isdigit() for p in parts):
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ Введите ровно 7 чисел через пробел: <code>Jc Jmin Jmax S1 S2 S3 S4</code> (или /cancel):")
                return
            res = self.angum.api("awg-obf-set", *parts)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:obf"}]]})
                return
            txt, kb = self.render_awg_sync_prompt("✅ <b>Параметры AWG 3.1 обновлены!</b>")
            self.tg.send_message(uid, txt, reply_markup=kb)
            return

        if step == "xr_install":
            dom = text.strip()
            self.tg.send_message(uid, f"⏳ <i>Установка Xray (XHTTP) на <code>{html.escape(dom)}</code> (проверка DNS, загрузка Xray-core, настройка Caddy и заглушки)...</i>")
            res = self.angum.api("xray-install", dom, "0", timeout=180)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка установки Xray: <code>{html.escape(str(res.get('error', '')))}</code>",
                                     reply_markup={"inline_keyboard": [[{"text": "⬅️ К Xray", "callback_data": "xr:menu"}]]})
                return
            txt, kb = self.render_xray_menu(res)
            self.tg.send_message(uid, f"✅ Xray (VLESS + XHTTP) установлен!\n\n{txt}", reply_markup=kb)
            return

        if step == "xr_domain":
            dom = text.strip()
            res = self.angum.api("xray-domain", dom, "0", timeout=120)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка смены субдомена: <code>{html.escape(str(res.get('error', '')))}</code>",
                                     reply_markup={"inline_keyboard": [[{"text": "⬅️ К Xray", "callback_data": "xr:menu"}]]})
                return
            txt, kb = self.render_xray_menu(res)
            self.tg.send_message(uid, f"✅ Субдомен Direct обновлён!\n\n{txt}", reply_markup=kb)
            return

        if step == "xr_cdn":
            dom = text.strip()
            res = self.angum.api("xray-cdn", dom, timeout=120)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка настройки CDN-субдомена: <code>{html.escape(str(res.get('error', '')))}</code>",
                                     reply_markup={"inline_keyboard": [[{"text": "⬅️ К Xray", "callback_data": "xr:menu"}]]})
                return
            txt, kb = self.render_xray_menu(res)
            self.tg.send_message(uid, f"✅ Настройка CDN-субдомена применена!\n\n{txt}", reply_markup=kb)
            return

        if step == "nv_domain":
            res = self.angum.api("naive-domain", text.strip(), timeout=120)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "nv:menu"}]]})
                return
            txt, kb = self.render_naive_menu(res)
            self.tg.send_message(uid, f"✅ Домен NaiveProxy обновлён!\n\n{txt}", reply_markup=kb)
            return

        if step == "nv_decoy_proxy":
            res = self.angum.api("naive-decoy-proxy", text.strip())
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "nv:dec"}]]})
                return
            txt, kb = self.render_naive_menu(res)
            self.tg.send_message(uid, f"✅ Reverse Proxy заглушка настроена!\n\n{txt}", reply_markup=kb)
            return

        if step == "nv_decoy_git":
            res = self.angum.api("naive-decoy-git", text.strip(), timeout=120)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "nv:dec"}]]})
                return
            txt, kb = self.render_naive_menu(res)
            self.tg.send_message(uid, f"✅ Сайт из Git-репозитория развёрнут!\n\n{txt}", reply_markup=kb)
            return

        if step == "nv_decoy_archive":
            doc = msg.get("document")
            if not doc or not doc.get("file_id"):
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ В целях безопасности принимается только файл архива (<code>.zip</code> / <code>.tar.gz</code>), отправленный в чат (или /cancel):")
                return
            fn = os.path.basename(doc.get("file_name") or "decoy.zip")
            if not fn.lower().endswith((".zip", ".tar.gz", ".tgz")):
                self.tg.send_message(uid, "❌ Поддерживаются только архивы <code>.zip</code>, <code>.tar.gz</code> или <code>.tgz</code>.")
                return
            tmp_file = os.path.join("/tmp", f"angum_tg_decoy_{uuid.uuid4().hex}_{fn}")
            if not self.tg.download_file(doc["file_id"], tmp_file):
                self.tg.send_message(uid, "❌ Не удалось скачать файл из Telegram.")
                return
            try:
                res = self.angum.api("naive-decoy-archive", tmp_file, "--uploaded-only", timeout=120)
            finally:
                if os.path.exists(tmp_file):
                    try:
                        os.unlink(tmp_file)
                    except OSError:
                        pass
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "nv:dec"}]]})
                return
            txt, kb = self.render_naive_menu(res)
            self.tg.send_message(uid, f"✅ Сайт-заглушка из архива активирован!\n\n{txt}", reply_markup=kb)
            return

        if step == "cof_url":
            c_name = data.get("name", "")
            tr = data.get("tr", "yandex")
            if tr == "oneme":
                parts = text.strip().split()
                if len(parts) < 2:
                    with self._lock:
                        self.states[uid] = st
                    self.tg.send_message(uid, "❌ Для MAX / OneMe отправьте через пробел: <code>TOKEN UID</code> (или /cancel):")
                    return
                res = self.angum.api("openflux-client-setup", c_name, tr, "", parts[0], parts[1], timeout=60)
            else:
                url_v = "" if (tr == "cupsonline" and text.strip() in ("-", "0", "auto")) else text.strip()
                res = self.angum.api("openflux-client-setup", c_name, tr, url_v, timeout=60)
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": f"cof:m:{c_name}"}]]})
                return
            txt, kb = self.render_client_openflux_menu(c_name)
            self.tg.send_message(uid, f"✅ OpenFlux для <code>{html.escape(c_name)}</code> настроен!\n\n{txt}", reply_markup=kb)
            return

        if step == "wg_add_name":
            slot = data.get("slot", "1")
            clean = re.sub(r"[^a-zA-Z0-9_-]", "", text.replace(" ", "_"))[:32]
            if not clean:
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ Некорректное имя профиля (латиница, цифры, дефис). Введите ещё раз или /cancel:")
                return
            with self._lock:
                self.states[uid] = {"step": "wg_add_conf", "data": {"slot": slot, "name": clean}}
            self.tg.send_message(
                uid,
                f"📄 Профиль <code>{html.escape(clean)}</code> для <b>WG{slot}</b>.\n"
                f"Теперь отправьте <b>.conf файл</b> или вставьте его текст сообщением (или /cancel):",
            )
            return

        if step == "wg_add_conf":
            slot = data.get("slot", "1")
            name = data.get("name", "")
            doc = msg.get("document")
            tmp_cfg = os.path.join(tempfile.gettempdir(), f"angum_wg_{uuid.uuid4().hex}.conf")
            try:
                if doc and doc.get("file_id"):
                    if not self.tg.download_file(doc["file_id"], tmp_cfg):
                        self.tg.send_message(uid, "❌ Не удалось скачать файл из Telegram.")
                        return
                elif text:
                    with open(tmp_cfg, "w", encoding="utf-8") as wf:
                        wf.write(text + "\n")
                    os.chmod(tmp_cfg, 0o600)
                else:
                    self.tg.send_message(uid, "❌ Отправьте файл .conf или его текст.")
                    return
                res = self.angum.api("tunnel-wg", slot, "add", name, tmp_cfg, timeout=120)
            finally:
                if os.path.exists(tmp_cfg):
                    try:
                        os.unlink(tmp_cfg)
                    except OSError:
                        pass
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Туннели", "callback_data": "tun:menu"}]]})
                return
            with self._lock:
                self.rt_drafts.pop(uid, None)
            txt, kb = self.render_tunnels_menu(res)
            self.tg.send_message(uid, f"✅ Профиль <code>{html.escape(name)}</code> активирован в WG{slot}!\n\n{txt}", reply_markup=kb)
            return

        if step == "sites_domain_add":
            res = self.angum.api("sites-domain-add", text.strip())
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "st:doms"}]]})
                return
            txt, kb = self.render_sites_domains_menu(res)
            self.tg.send_message(uid, f"✅ Домен добавлен!\n\n{txt}", reply_markup=kb)
            return

        if step == "sbe_timings":
            parts = text.strip().split()
            if len(parts) != 2:
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ Введите два числа: <code>ИНТЕРВАЛ_СЕК TOLERANCE_МС</code> (например <code>60 100</code>) или /cancel:")
                return
            res = self.angum.api("sb-timings", parts[0], parts[1])
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "sbe:menu"}]]})
                return
            txt, kb = self.render_sb_eng_menu(res)
            self.tg.send_message(uid, f"✅ Тайминги Sing-box обновлены!\n\n{txt}", reply_markup=kb)
            return

        if step == "owner_chat_reply":
            if not is_own:
                return
            photos = msg.get("photo") or []
            p_id = str(photos[-1].get("file_id", "") or "") if photos else ""
            body = (msg.get("text") or msg.get("caption") or "").strip()
            if not body and not p_id:
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ Отправьте текст или фото/скриншот с подписью (или /cancel):")
                return
            self._send_owner_reply_to_client(uid, int(data["target_uid"]), str(data["client"]), body, p_id)
            return

        if step == "bc_compose":
            msg_txt = text.strip()
            if not msg_txt:
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ Текст сообщения не может быть пустым. Отправьте текст или /cancel:")
                return
            tgt = data.get("target", "__ALL__")
            if tgt == "__ALL__":
                bound = self._get_bound_clients()
                seen_ids = set()
                targets = []
                for c in bound:
                    cid_i = int(str(c["tg_id"]).strip())
                    if cid_i not in seen_ids:
                        seen_ids.add(cid_i)
                        targets.append((cid_i, c["name"]))
                tgt_hdr = f"ВСЕМ привязанным пользователям (<b>{len(targets)}</b>)"
            else:
                ci_r = self.angum.api("client-info", tgt)
                c_obj = ci_r.get("client", {}) if ci_r.get("ok") else {}
                tid_s = str(c_obj.get("tg_id", "") or "").strip()
                targets = [(int(tid_s), tgt)] if tid_s.isdigit() else []
                tgt_hdr = f"пользователю <code>{html.escape(tgt)}</code>"
            if not targets:
                self.tg.send_message(uid, "⚠️ У выбранного получателя нет привязанного Telegram.", reply_markup={"inline_keyboard": [[{"text": "⬅️ Рассылка", "callback_data": "bc:menu"}]]})
                return
            with self._lock:
                self.bc_drafts[uid] = {"target": tgt, "text": msg_txt, "targets": targets}
            kb = {
                "inline_keyboard": [
                    [{"text": f"✅ Отправить ({len(targets)})", "callback_data": "bc:send"}],
                    [{"text": "❌ Отмена", "callback_data": "bc:menu"}],
                ]
            }
            self.tg.send_message(
                uid,
                f"📢 <b>Предпросмотр отправки</b> ({tgt_hdr}):\n\n{html.escape(msg_txt)}",
                reply_markup=kb,
            )
            return

        if step == "bkp_enc_pass":
            btype = data.get("btype", "full")
            pwd = text.strip()
            msg_mid = msg.get("message_id")
            if msg_mid:
                try:
                    self.tg.delete_message(uid, msg_mid)
                except Exception:
                    pass
            if len(pwd) < 6:
                with self._lock:
                    self.states[uid] = st
                self.tg.send_message(uid, "❌ Пароль должен быть не короче 6 символов. Введите снова или /cancel:")
                return
            self._run_backup_send(uid, None, btype, enc_pass=pwd)
            return

        if step == "vps_unban_ip":
            res = self.angum.api("fail2ban-unban", text.strip())
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "vps:menu"}]]})
                return
            txt, kb = self.render_vps_menu(res)
            self.tg.send_message(uid, f"✅ IP <code>{html.escape(text.strip())}</code> разбанен!\n\n{txt}", reply_markup=kb)
            return

    # ---------- Backup Runner Helper ----------

    def _run_backup_send(self, chat_id: int, edit_msg_id, btype: str, enc_pass: str = "") -> None:
        enc_lbl = " (🔒 AES-256)" if enc_pass else ""
        if edit_msg_id:
            self.tg.edit_message(chat_id, edit_msg_id, f"⏳ <i>Создание бэкапа ({html.escape(btype)}){enc_lbl}...</i>")
        else:
            r = self.tg.send_message(chat_id, f"⏳ <i>Создание бэкапа ({html.escape(btype)}){enc_lbl}...</i>")
            edit_msg_id = (r.get("result") or {}).get("message_id") if isinstance(r, dict) else None

        extra_env = {"ANGUM_BACKUP_PASS": enc_pass} if enc_pass else None
        res = self.angum.api("backup", btype, timeout=180, extra_env=extra_env)
        if not res.get("ok"):
            err_txt = f"❌ Ошибка бэкапа: <code>{html.escape(str(res.get('error', '')))}</code>"
            kb = {"inline_keyboard": [[{"text": "⬅️ Бэкапы", "callback_data": "bkp:menu"}]]}
            if edit_msg_id:
                self.tg.edit_message(chat_id, edit_msg_id, err_txt, reply_markup=kb)
            else:
                self.tg.send_message(chat_id, err_txt, reply_markup=kb)
            return

        b_path = res.get("path", "")
        enc_path = res.get("enc_path", "")
        is_enc = bool(res.get("encrypted")) and enc_path and os.path.isfile(enc_path)
        send_path = enc_path if is_enc else b_path
        send_name = (os.path.basename(b_path) + ".enc") if is_enc else os.path.basename(b_path)
        b_sz = int(res.get("size_bytes", 0) or 0)
        dec_hint = f"\nРасшифровка: <code>openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in {html.escape(send_name)} -out backup.tar.gz</code>" if is_enc else ""

        try:
            if send_path and os.path.isfile(send_path) and b_sz <= MAX_TG_FILE_BYTES:
                self.tg.send_document(
                    chat_id, send_path,
                    caption=f"💾 Бэкап <b>{html.escape(btype)}</b>{enc_lbl} ({fmt_bytes(b_sz)}){dec_hint}",
                    filename=send_name,
                )
                done_txt = f"✅ Бэкап создан и отправлен{enc_lbl}!\nПуть на VPS: <code>{html.escape(b_path)}</code>"
            else:
                done_txt = f"✅ Бэкап создан ({fmt_bytes(b_sz)}), но превышает лимит Telegram (50 МБ).\nПуть на VPS: <code>{html.escape(b_path)}</code>"
        finally:
            if enc_path and os.path.exists(enc_path):
                try:
                    os.unlink(enc_path)
                except OSError:
                    pass

        kb = {"inline_keyboard": [[{"text": "⬅️ Бэкапы", "callback_data": "bkp:menu"}]]}
        if edit_msg_id:
            self.tg.edit_message(chat_id, edit_msg_id, done_txt, reply_markup=kb)
        else:
            self.tg.send_message(chat_id, done_txt, reply_markup=kb)

    # ---------- Callback Dispatch ----------

    def handle_callback(self, cb: dict) -> None:
        cb_id = cb.get("id", "")
        sender = cb.get("from") or {}
        uid = int(sender.get("id", 0) or 0)
        msg = cb.get("message") or {}
        chat_id = int((msg.get("chat") or {}).get("id", uid))
        msg_id = int(msg.get("message_id", 0) or 0)
        data = str(cb.get("data", ""))

        if data == "noop":
            self.tg.answer_callback(cb_id)
            return

        if data == "ep:del":
            self.tg.answer_callback(cb_id)
            try:
                self.tg.delete_message(chat_id, msg_id)
            except Exception:
                pass
            with self._lock:
                if chat_id in self.ephemeral_msgs:
                    self.ephemeral_msgs[chat_id] = [m for m in self.ephemeral_msgs[chat_id] if m != msg_id]
                _pop_persisted_ephemeral(chat_id, remove_mid=msg_id)
            return

        # Guides callbacks (gd:...) — available to authorized clients, admins and owner
        if data.startswith("gd:"):
            is_adm = self.is_admin(uid)
            is_own = self.is_owner(uid)
            has_client = bool(self.get_clients_for_tg_user(uid)) if not is_adm else False
            if not (is_adm or has_client):
                self.tg.answer_callback(cb_id, "⛔ Нет доступа", show_alert=True)
                return
            self.tg.answer_callback(cb_id)
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else "menu"
            if act == "menu":
                back = parts[2] if len(parts) > 2 else ("home" if is_adm else "me")
                txt, kb = self.render_guides_menu(back=back, is_owner=is_own)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "show" and len(parts) > 2:
                plat = parts[2]
                back = parts[3] if len(parts) > 3 else ("home" if is_adm else "me")
                txt, kb = self.render_guide_platform(plat, back=back)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "sync":
                back = parts[2] if len(parts) > 2 else "home"
                if not is_own:
                    self.tg.answer_callback(cb_id, "⛔ Доступно только Владельцу", show_alert=True)
                    return
                cache_dir = os.path.join(os.path.dirname(self.config_path) or "/opt/angum", "guides")
                res = sync_guides_from_github(cache_dir) if sync_guides_from_github else {"ok": False, "updated": []}
                txt, kb = self.render_guides_menu(back=back, is_owner=True)
                note = f"✅ Обновлено с GitHub: <b>{len(res.get('updated', []))}</b> инструкций.\n\n" if res.get("ok") else "⚠️ Не удалось загрузить с GitHub (используются локальные файлы).\n\n"
                self.tg.edit_message(chat_id, msg_id, note + txt, reply_markup=kb)
            return

        # Client self-service callbacks (me:...)
        if data.startswith("me:"):
            my_clients = {c["name"] for c in self.get_clients_for_tg_user(uid)}
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            c_name = parts[2] if len(parts) > 2 else ""
            is_adm_v = self.is_admin(uid)
            if act == "home":
                self.tg.answer_callback(cb_id)
                with self._lock:
                    self.states.pop(uid, None)
                self.clear_ephemeral(chat_id)
                txt, kb = self.render_my_profile_view(uid)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
                return
            if act == "msg" and c_name == "_auto" and my_clients:
                c_name = sorted(my_clients)[0]
            if c_name not in my_clients:
                self.tg.answer_callback(cb_id, "⛔ Нет доступа к этому профилю", show_alert=True)
                return
            self.tg.answer_callback(cb_id)
            if act == "v":
                self.clear_ephemeral(chat_id)
                txt, kb = self.render_client_card(c_name, for_client_self=True, viewer_is_admin=is_adm_v, total_my_profiles=len(my_clients))
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "links":
                self.clear_ephemeral(chat_id)
                l_txt, l_kb = self.render_client_links_panel(c_name, prefix="me")
                r = self.tg.send_message(chat_id, l_txt, reply_markup=l_kb)
                self.track_ephemeral(chat_id, r)
            elif act == "qr":
                qtype = parts[3] if len(parts) > 3 else "sub"
                self._send_client_qr(chat_id, c_name, qtype)
            elif act == "help":
                self.clear_ephemeral(chat_id)
                self.tg.edit_message(chat_id, msg_id, "🛠 <i>Проверяю статус вашего профиля и сервера...</i>")
                h_txt, h_kb = self.render_client_help_panel(c_name, viewer_is_admin=is_adm_v)
                self.tg.edit_message(chat_id, msg_id, h_txt, reply_markup=h_kb)
            elif act == "msg":
                self.clear_ephemeral(chat_id)
                with self._lock:
                    self.states[uid] = {"step": "client_chat_msg", "data": {"client": c_name}}
                self.tg.send_message(
                    chat_id,
                    f"💬 <b>Написать администратору</b> (профиль <code>{html.escape(c_name)}</code>)\n\n"
                    f"Отправьте текстовое сообщение или фото/скриншот с подписью.\n"
                    f"<i>Для отмены нажмите кнопку ниже или отправьте /cancel:</i>",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": f"me:msg_cancel:{c_name}"}]]},
                )
            elif act == "msg_cancel":
                with self._lock:
                    self.states.pop(uid, None)
                txt, kb = self.render_client_card(c_name, for_client_self=True, viewer_is_admin=is_adm_v, total_my_profiles=len(my_clients))
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "report":
                now_ts = int(time.time())
                with self._lock:
                    last_r = int(self.report_cooldowns.get(uid, 0) or 0)
                    owner_id = int(self.cfg.get("owner_id", 0) or 0)
                if (now_ts - last_r) < 600:
                    rem_m = max(1, (600 - (now_ts - last_r) + 59) // 60)
                    self.tg.edit_message(
                        chat_id, msg_id,
                        f"⏳ Вы уже отправляли отчёт недавно. Повторно можно через ~{rem_m} мин.",
                        reply_markup={"inline_keyboard": [[{"text": "⬅️ К профилю", "callback_data": f"me:v:{c_name}"}]]},
                    )
                    return
                with self._lock:
                    self.report_cooldowns[uid] = now_ts
                ci_r = self.angum.api("client-info", c_name)
                c_obj = ci_r.get("client", {}) if ci_r.get("ok") else {}
                hc_r = self.angum.api("healthcheck", "quick", timeout=25)
                h_sc = hc_r.get("score", "?") if isinstance(hc_r, dict) and hc_r.get("ok") else "?"
                st_s = "⏸ Пауза" if c_obj.get("paused") else ("🟢 Онлайн" if c_obj.get("online") else "✅ Включён")
                sender = cb.get("from") or {}
                s_name = " ".join(x for x in (sender.get("first_name"), sender.get("last_name")) if x).strip() or f"User {uid}"
                if owner_id:
                    rep_kb = {
                        "inline_keyboard": [
                            [{"text": "👤 Открыть клиента", "callback_data": f"c:v:{c_name}"},
                             {"text": "✉️ Написать клиенту", "callback_data": f"bc:pick:{c_name}"}],
                            [{"text": "🩺 Здоровье сервера", "callback_data": "m:diag"},
                             {"text": "🗑 Удалить", "callback_data": "ep:del"}],
                        ]
                    }
                    r_rep = self.tg.send_message(
                        owner_id,
                        f"🆘 <b>Запрос помощи от клиента</b>\n"
                        f"Профиль: <code>{html.escape(c_name)}</code> ({st_s})\n"
                        f"Telegram: {html.escape(s_name)} (<code>{uid}</code>)\n"
                        f"Здоровье сервера: <b>{h_sc}/100</b>",
                        reply_markup=rep_kb,
                    )
                    if isinstance(r_rep, dict) and r_rep.get("ok"):
                        mid = (r_rep.get("result") or {}).get("message_id")
                        if mid:
                            self._remember_owner_reply(int(mid), uid, c_name)
                            _append_persisted_ephemeral(owner_id, int(mid))
                self.log_audit(uid, "client_support_report", target=c_name, detail=f"health={h_sc}/100")
                self.tg.edit_message(
                    chat_id, msg_id,
                    "✅ <b>Отчёт отправлен администратору!</b>\nОн получил статус вашего профиля и проверит подключение.",
                    reply_markup={"inline_keyboard": [[{"text": "⬅️ К профилю", "callback_data": f"me:v:{c_name}"}]]},
                )
            return

        if not self.is_admin(uid):
            self.tg.answer_callback(cb_id, "⛔ Только для администраторов", show_alert=True)
            return

        is_own = self.is_owner(uid)
        owner_only_prefixes = ("awg:", "nv:", "xr:", "of:", "cof:", "rt:", "sbe:", "tun:", "st:", "bkp:", "adm:", "mnt:", "upd:", "log:", "vps:", "shr:", "spd:", "hl:", "bc:", "aud:", "chat:", "wd:")
        if data in ("m:diag", "m:diagfix", "cl:delallq", "cl:delall") or data.startswith(owner_only_prefixes):
            if not is_own:
                self.tg.answer_callback(cb_id, "⛔ Доступно только Владельцу (Owner)", show_alert=True)
                return

        if data.startswith("rt:info:"):
            ch_key = data.split(":", 2)[2]
            self.tg.answer_callback(cb_id, self.format_channel_popup(uid, ch_key), show_alert=True)
            return

        self.tg.answer_callback(cb_id)
        with self._lock:
            self.states.pop(uid, None)
        self.clear_ephemeral(chat_id)

        # Home, Stats, Diag, Autofix
        if data in ("m:home", "m:status"):
            with self._lock:
                self.rt_drafts.pop(uid, None)
            txt, kb = self.render_main_panel(uid)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data == "m:diag" or data.startswith("hl:run:"):
            self.tg.edit_message(chat_id, msg_id, "🩺 <i>Выполняется глубокая E2E-проверка всех узлов...</i>")
            d = self.angum.api("healthcheck", "deep", timeout=60)
            if d.get("ok") and "layers" in d:
                with self._lock:
                    self.health_cache[uid] = d
                text, kb = self.render_health_summary(d)
                self.tg.edit_message(chat_id, msg_id, text, reply_markup=kb)
            else:
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"❌ Ошибка проверки: <code>{html.escape(str(d.get('error', 'unknown')))}</code>",
                    reply_markup={"inline_keyboard": [[{"text": "🔄 Повторить", "callback_data": "m:diag"}, {"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]]},
                )
        elif data.startswith("hl:cat:"):
            layer_id = data.split(":", 2)[2]
            with self._lock:
                cached = self.health_cache.get(uid)
            if not cached:
                self.tg.edit_message(chat_id, msg_id, "🩺 <i>Обновление отчёта...</i>")
                cached = self.angum.api("healthcheck", "deep", timeout=60)
                if cached.get("ok"):
                    with self._lock:
                        self.health_cache[uid] = cached
            text, kb = self.render_health_layer(cached, layer_id)
            self.tg.edit_message(chat_id, msg_id, text, reply_markup=kb)
        elif data == "hl:back":
            with self._lock:
                cached = self.health_cache.get(uid)
            if not cached:
                cached = self.angum.api("healthcheck", "deep", timeout=60)
                if cached.get("ok"):
                    with self._lock:
                        self.health_cache[uid] = cached
            text, kb = self.render_health_summary(cached)
            self.tg.edit_message(chat_id, msg_id, text, reply_markup=kb)
        elif data.startswith("hl:daily:"):
            st_val = data.split(":", 2)[2]
            res_d = self.angum.api("health-daily-set", st_val)
            with self._lock:
                cached = self.health_cache.get(uid)
                if isinstance(cached, dict) and cached.get("ok"):
                    cached = dict(cached)
                    cached["daily_enabled"] = bool(res_d.get("daily_enabled", st_val == "on"))
                    self.health_cache[uid] = cached
            if not cached:
                cached = self.angum.api("healthcheck", "deep", timeout=60)
                if cached.get("ok"):
                    with self._lock:
                        self.health_cache[uid] = cached
            text, kb = self.render_health_summary(cached)
            note = "🔔 <b>Тихий суточный авточек включён</b> (пишет в Telegram только при WARN/FAIL).\n\n" if st_val == "on" else "🔕 <b>Тихий суточный авточек отключён.</b>\n\n"
            self.tg.edit_message(chat_id, msg_id, note + text, reply_markup=kb)
        elif data == "m:diagfix" or data.startswith("hl:fix:"):
            fx_mode = data.split(":", 2)[2] if data.startswith("hl:fix:") else "targeted"
            fx_lbl = "бесшовное автоисправление (без разрыва)" if fx_mode == "seamless" else "адресное автоисправление"
            self.tg.edit_message(chat_id, msg_id, f"🔧 <i>Выполняется {fx_lbl} и повторная проверка здоровья...</i>")
            d_af = self.angum.api("autofix", fx_mode, timeout=240)
            if d_af.get("ok") and isinstance(d_af.get("after"), dict) and "layers" in d_af["after"]:
                after_hc = d_af["after"]
                before_sc = int((d_af.get("before") or {}).get("score", 0) or 0)
                after_sc = int(after_hc.get("score", 0) or 0)
                steps = d_af.get("steps") or []
                step_lns = [f"{'✅' if s.get('ok') else '❌'} {html.escape(str(s.get('title', '')))}" for s in steps[:6]]
                hdr = f"🔧 <b>Автоисправление завершено</b> ({before_sc}/100 → <b>{after_sc}/100</b>)\n"
                if step_lns:
                    hdr += "\n".join(step_lns) + "\n"
                with self._lock:
                    self.health_cache[uid] = after_hc
                text, kb = self.render_health_summary(after_hc)
                self.tg.edit_message(chat_id, msg_id, f"{hdr}\n{text}"[:4000], reply_markup=kb)
            else:
                d_fix = self.angum.api("diag-fix", timeout=240)
                d_hl = self.angum.api("healthcheck", "deep", timeout=60)
                if d_hl.get("ok") and "layers" in d_hl:
                    with self._lock:
                        self.health_cache[uid] = d_hl
                    text, kb = self.render_health_summary(d_hl)
                    self.tg.edit_message(chat_id, msg_id, "🔧 <b>Автоисправление завершено!</b>\n\n" + text, reply_markup=kb)
                else:
                    text = f"❌ Ошибка автоисправления: <code>{html.escape(str(d_af.get('error', d_fix.get('error', ''))))}</code>"
                    kb = {"inline_keyboard": [[{"text": "🔄 Повторить диагностику", "callback_data": "m:diag"}, {"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]]}
                    self.tg.edit_message(chat_id, msg_id, text, reply_markup=kb)

        # Speedtest (Admin & Owner)
        elif data.startswith("spd:"):
            act = data.split(":", 1)[1]
            if act == "menu":
                kb = {
                    "inline_keyboard": [
                        [{"text": "🌐 Через активные туннели", "callback_data": "spd:tunnel"}],
                        [{"text": "🖥 Direct (напрямую с VPS)", "callback_data": "spd:direct"}],
                        [{"text": "⚡ Полный тест (Direct + Туннели)", "callback_data": "spd:full"}],
                        [{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}],
                    ]
                }
                self.tg.edit_message(chat_id, msg_id, "🚀 <b>Замер скорости и пинга</b>\nВыберите режим:", reply_markup=kb)
            elif act in ("direct", "tunnel", "full"):
                self.tg.edit_message(chat_id, msg_id, f"🚀 <i>Выполняется замер скорости ({html.escape(act)}), подождите 15–45 сек...</i>")
                res = self.angum.api("speedtest", act, timeout=180)
                if res.get("ok"):
                    rep = html.escape(strip_ansi(str(res.get("report", ""))))[:3600]
                    txt = f"🚀 <b>Результаты замера ({html.escape(act)})</b>\n\n<pre>{rep}</pre>"
                else:
                    txt = f"❌ Ошибка спидтеста: <code>{html.escape(str(res.get('error', '')))}</code>"
                kb = {"inline_keyboard": [[{"text": "🔄 Ещё раз", "callback_data": "spd:menu"}, {"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        # Clients pagination & bulk delete
        elif data == "cl:delallq":
            kb = {"inline_keyboard": [[{"text": "🗑 Да, удалить ВСЕХ клиентов", "callback_data": "cl:delall"}], [{"text": "⬅️ Отмена", "callback_data": "cl:0"}]]}
            p_lbls = "AWG 3.1, NaiveProxy, Xray XHTTP и OpenFlux" if self._is_openflux_installed() else "AWG 3.1, NaiveProxy и Xray XHTTP"
            self.tg.edit_message(chat_id, msg_id, f"⚠️ <b>ВНИМАНИЕ:</b> Удалить <b>ВСЕХ</b> клиентов ({p_lbls})? Действие необратимо!", reply_markup=kb)
        elif data == "cl:delall":
            self.angum.api("clients-delete-all")
            self.log_audit(uid, "clients_delete_all")
            txt, kb = self.render_clients_page(uid, 0)
            self.tg.edit_message(chat_id, msg_id, f"✅ Все клиенты удалены.\n\n{txt}", reply_markup=kb)
        elif data.startswith("cl:"):
            cl_parts = data.split(":")
            page = int(cl_parts[1] or 0) if len(cl_parts) > 1 and cl_parts[1].isdigit() else 0
            f_mode = cl_parts[2] if len(cl_parts) > 2 else "all"
            txt, kb = self.render_clients_page(uid, page, filter_mode=f_mode)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        # Create client wizard
        elif data == "new:start":
            with self._lock:
                self.states[uid] = {"step": "new_client_name", "data": {}}
            self.tg.edit_message(
                chat_id, msg_id,
                "➕ <b>Создание нового клиента</b>\n\nОтправьте имя клиента (латиница, цифры, дефис, до 32 символов) или /cancel:",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "cl:0"}]]},
            )
        elif data.startswith("new:q:"):
            _, _, c_name, lim_gb = data.split(":", 3)
            kb = {
                "inline_keyboard": [
                    [{"text": "♾ Безлимит", "callback_data": f"new:go:{c_name}:{lim_gb}:0"},
                     {"text": "+30 дн.", "callback_data": f"new:go:{c_name}:{lim_gb}:+30d"}],
                    [{"text": "+90 дн.", "callback_data": f"new:go:{c_name}:{lim_gb}:+90d"},
                     {"text": "+365 дн.", "callback_data": f"new:go:{c_name}:{lim_gb}:+365d"}],
                    [{"text": "❌ Отмена", "callback_data": "cl:0"}],
                ]
            }
            self.tg.edit_message(
                chat_id, msg_id,
                f"➕ Клиент: <code>{html.escape(c_name)}</code> · Лимит: <b>{'Безлимит' if lim_gb == '0' else lim_gb + ' GiB'}</b>\nВыберите срок действия:",
                reply_markup=kb,
            )
        elif data.startswith("new:go:"):
            _, _, c_name, lim_gb, exp = data.split(":", 4)
            self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Создание клиента <code>{html.escape(c_name)}</code>...</i>")
            args = ["client-create", c_name]
            if lim_gb != "0":
                args += ["--limit-gb", lim_gb]
            if exp != "0":
                args += ["--expire", exp]
            res = self.angum.api(*args)
            if not res.get("ok"):
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"❌ Не удалось создать клиента: <code>{html.escape(str(res.get('error', '')))}</code>",
                    reply_markup={"inline_keyboard": [[{"text": "⬅️ К списку", "callback_data": "cl:0"}]]},
                )
                return
            txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
            self.tg.edit_message(chat_id, msg_id, f"✅ <b>Клиент создан!</b>\n\n{txt}", reply_markup=kb)

        # Single client actions
        elif data.startswith("c:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            c_name = parts[2] if len(parts) > 2 else ""
            if act == "v":
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "links":
                l_txt, l_kb = self.render_client_links_panel(c_name, prefix="c")
                r = self.tg.send_message(chat_id, l_txt, reply_markup=l_kb)
                self.track_ephemeral(chat_id, r)
            elif act == "qr":
                qtype = parts[3] if len(parts) > 3 else "sub"
                self._send_client_qr(chat_id, c_name, qtype)
            elif act == "pause":
                self.angum.api("client-pause", c_name)
                self.log_audit(uid, "client_pause", target=c_name)
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "unpause":
                self.angum.api("client-unpause", c_name)
                self.log_audit(uid, "client_unpause", target=c_name)
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "qm":
                kb = {
                    "inline_keyboard": [
                        [{"text": "♾ Безлимит", "callback_data": f"c:qs:{c_name}:0"},
                         {"text": "50 GiB", "callback_data": f"c:qs:{c_name}:50"}],
                        [{"text": "100 GiB", "callback_data": f"c:qs:{c_name}:100"},
                         {"text": "250 GiB", "callback_data": f"c:qs:{c_name}:250"}],
                        [{"text": "✏️ Ввести вручную", "callback_data": f"c:qc:{c_name}"},
                         {"text": "⬅️ Назад", "callback_data": f"c:v:{c_name}"}],
                    ]
                }
                self.tg.edit_message(chat_id, msg_id, f"📊 <b>Месячная квота для <code>{html.escape(c_name)}</code></b>:", reply_markup=kb)
            elif act == "qs":
                val = parts[3] if len(parts) > 3 else "0"
                self.angum.api("client-quota", c_name, val)
                self.log_audit(uid, "client_quota", target=c_name, detail=f"{val} GiB")
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "qc":
                with self._lock:
                    self.states[uid] = {"step": "client_quota_custom", "data": {"name": c_name}}
                self.tg.edit_message(chat_id, msg_id, f"✏️ Введите лимит в GiB для <code>{html.escape(c_name)}</code> (например <code>150</code> или <code>0</code>):")
            elif act == "em":
                kb = {
                    "inline_keyboard": [
                        [{"text": "♾ Бессрочно", "callback_data": f"c:es:{c_name}:0"},
                         {"text": "+30 дн.", "callback_data": f"c:es:{c_name}:+30d"}],
                        [{"text": "+90 дн.", "callback_data": f"c:es:{c_name}:+90d"},
                         {"text": "+365 дн.", "callback_data": f"c:es:{c_name}:+365d"}],
                        [{"text": "✏️ Ввести дату", "callback_data": f"c:ec:{c_name}"},
                         {"text": "⬅️ Назад", "callback_data": f"c:v:{c_name}"}],
                    ]
                }
                self.tg.edit_message(chat_id, msg_id, f"📅 <b>Срок действия для <code>{html.escape(c_name)}</code></b>:", reply_markup=kb)
            elif act == "es":
                val = parts[3] if len(parts) > 3 else "0"
                self.angum.api("client-expire", c_name, val)
                self.log_audit(uid, "client_expire", target=c_name, detail=str(val))
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "ec":
                with self._lock:
                    self.states[uid] = {"step": "client_expire_custom", "data": {"name": c_name}}
                self.tg.edit_message(chat_id, msg_id, f"✏️ Введите дату для <code>{html.escape(c_name)}</code> (<code>ГГГГ-ММ-ДД</code>, <code>+60d</code> или <code>0</code>):")
            elif act == "reissueq":
                kb = {
                    "inline_keyboard": [
                        [{"text": "🔄 Да, перевыпустить все ключи", "callback_data": f"c:reissue:{c_name}"}],
                        [{"text": "⬅️ Отмена", "callback_data": f"c:v:{c_name}"}],
                    ]
                }
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"⚠️ <b>Перевыпустить все ключи для <code>{html.escape(c_name)}</code>?</b>\n\n"
                    f"Будут заменены: ссылка подписки, ключи AmneziaWG 3.1, пароль NaiveProxy и UUID Xray"
                    + (" (а также ключ OpenFlux)" if self._is_openflux_installed() else "")
                    + ".\nСтарые ключи и ссылки перестанут работать — клиенту потребуется обновить подписку.",
                    reply_markup=kb,
                )
            elif act == "reissue":
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Перевыпуск ключей для <code>{html.escape(c_name)}</code>...</i>")
                res = self.angum.api("client-reissue-keys", c_name, timeout=60)
                if res.get("ok"):
                    self.log_audit(uid, "client_reissue_keys", target=c_name, alert_owner_if_admin=True)
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                hdr = "🔄 <b>Все ключи и ссылка подписки перевыпущены!</b>\n\n" if res.get("ok") else f"❌ <b>Ошибка перевыпуска:</b> <code>{html.escape(str(res.get('error', '')))}</code>\n\n"
                self.tg.edit_message(chat_id, msg_id, hdr + txt, reply_markup=kb)
            elif act == "bind":
                ci_res = self.angum.api("client-info", c_name)
                cur_tg = str((ci_res.get("client") or {}).get("tg_id", "") or "").strip() if ci_res.get("ok") else ""
                if cur_tg:
                    txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                    self.tg.edit_message(
                        chat_id, msg_id,
                        f"⚠️ Профиль <code>{html.escape(c_name)}</code> уже привязан к TG ID <code>{html.escape(cur_tg)}</code>. Сначала отвяжите текущий аккаунт.\n\n{txt}",
                        reply_markup=kb,
                    )
                    return
                tok = f"cli_{secrets.token_hex(6)}"
                with self._lock:
                    for k_tok in [k for k, v in self.cfg.get("invites", {}).items() if v.get("role") == "client" and v.get("client_name") == c_name]:
                        self.cfg["invites"].pop(k_tok, None)
                    self.cfg["invites"][tok] = {
                        "role": "client",
                        "client_name": c_name,
                        "created_by": uid,
                        "expires_at": int(time.time()) + 86400,
                    }
                    b_user = self.cfg.get("bot_username", "")
                    self.save_config()
                link = f"https://t.me/{b_user}?start={tok}" if b_user else f"/start {tok}"
                r = self.tg.send_message(
                    chat_id,
                    f"👤 <b>Одноразовая ссылка привязки клиента <code>{html.escape(c_name)}</code></b>\n"
                    f"(действует 24 часа, 1 аккаунт на профиль):\n\n<code>{html.escape(link)}</code>",
                    reply_markup=self.ephemeral_kb(),
                )
                self.track_ephemeral(chat_id, r)
            elif act == "unbindq":
                kb = {
                    "inline_keyboard": [
                        [{"text": "🔓 Просто отвязать TG", "callback_data": f"c:unbind:{c_name}:0"}],
                        [{"text": "⏸ Отвязать и поставить на паузу", "callback_data": f"c:unbind:{c_name}:1"}],
                        [{"text": "⬅️ Отмена", "callback_data": f"c:v:{c_name}"}],
                    ]
                }
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"🔓 <b>Отвязать Telegram от профиля <code>{html.escape(c_name)}</code>?</b>\nВыберите действие:",
                    reply_markup=kb,
                )
            elif act == "unbind":
                do_pause = (parts[3] if len(parts) > 3 else "0") == "1"
                self.angum.api("client-set-meta", c_name, "tg_id", "")
                with self._lock:
                    for k_tok in [k for k, v in self.cfg.get("invites", {}).items() if v.get("role") == "client" and v.get("client_name") == c_name]:
                        self.cfg["invites"].pop(k_tok, None)
                    self.save_config()
                if do_pause:
                    self.angum.api("client-pause", c_name)
                self.log_audit(uid, "client_unbind", target=c_name, detail=("+pause" if do_pause else "unbind_only"), alert_owner_if_admin=True)
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                msg_p = "🔓 Telegram отвязан и профиль поставлен на паузу." if do_pause else "🔓 Telegram отвязан от профиля."
                self.tg.edit_message(chat_id, msg_id, f"{msg_p}\n\n{txt}", reply_markup=kb)
            elif act == "delq":
                kb = {
                    "inline_keyboard": [
                        [{"text": "🗑 Да, удалить навсегда", "callback_data": f"c:del:{c_name}"}],
                        [{"text": "⬅️ Отмена", "callback_data": f"c:v:{c_name}"}],
                    ]
                }
                self.tg.edit_message(chat_id, msg_id, f"⚠️ Удалить клиента <code>{html.escape(c_name)}</code> из всех протоколов?", reply_markup=kb)
            elif act == "del":
                self.angum.api("client-delete", c_name)
                self.log_audit(uid, "client_delete", target=c_name, alert_owner_if_admin=True)
                txt, kb = self.render_clients_page(uid, 0)
                self.tg.edit_message(chat_id, msg_id, f"✅ Клиент <code>{html.escape(c_name)}</code> удалён.\n\n{txt}", reply_markup=kb)

        # ---------- Owner: Client OpenFlux Management ----------
        elif data.startswith("cof:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            c_name = parts[2] if len(parts) > 2 else ""
            if act == "m":
                txt, kb = self.render_client_openflux_menu(c_name)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "tr":
                kb = []
                row = []
                for tid, lbl in OPENFLUX_TRANSPORTS:
                    row.append({"text": lbl, "callback_data": f"cof:set:{c_name}:{tid}"})
                    if len(row) == 2:
                        kb.append(row); row = []
                if row:
                    kb.append(row)
                kb.append([{"text": "⬅️ Назад", "callback_data": f"cof:m:{c_name}"}])
                self.tg.edit_message(chat_id, msg_id, f"🔀 Выберите транспорт OpenFlux для <code>{html.escape(c_name)}</code>:", reply_markup={"inline_keyboard": kb})
            elif act == "set":
                tr = parts[3] if len(parts) > 3 else "yandex"
                if tr == "cupsonline":
                    self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Настройка OpenFlux (cupsonline) для <code>{html.escape(c_name)}</code>...</i>")
                    res = self.angum.api("openflux-client-setup", c_name, "cupsonline", "", timeout=60)
                    txt, kb = self.render_client_openflux_menu(c_name)
                    prefix = "✅ Канал настроен!\n\n" if res.get("ok") else f"❌ {html.escape(str(res.get('error', '')))}\n\n"
                    self.tg.edit_message(chat_id, msg_id, prefix + txt, reply_markup=kb)
                elif tr == "oneme":
                    with self._lock:
                        self.states[uid] = {"step": "cof_url", "data": {"name": c_name, "tr": tr}}
                    self.tg.edit_message(chat_id, msg_id, f"✏️ Введите через пробел <code>TOKEN UID</code> для MAX / OneMe клиента <code>{html.escape(c_name)}</code> (или /cancel):")
                else:
                    with self._lock:
                        self.states[uid] = {"step": "cof_url", "data": {"name": c_name, "tr": tr}}
                    self.tg.edit_message(chat_id, msg_id, f"✏️ Введите URL документа/комнаты ({html.escape(tr)}) для <code>{html.escape(c_name)}</code> (или /cancel):")
            elif act == "rot":
                self.angum.api("openflux-client-rotate", c_name, timeout=60)
                txt, kb = self.render_client_openflux_menu(c_name)
                self.tg.edit_message(chat_id, msg_id, f"🔑 Ключ шифрования OpenFlux обновлён!\n\n{txt}", reply_markup=kb)
            elif act == "rst":
                res = self.angum.api("openflux-client-restart", c_name, timeout=60)
                txt, kb = self.render_client_openflux_menu(c_name)
                prefix = "✅ Канал перезапущен!\n\n" if res.get("ok") else f"❌ {html.escape(str(res.get('error', '')))}\n\n"
                self.tg.edit_message(chat_id, msg_id, prefix + txt, reply_markup=kb)
            elif act == "rmq":
                kb = {"inline_keyboard": [[{"text": "🗑 Да, отключить OpenFlux", "callback_data": f"cof:rm:{c_name}"}], [{"text": "⬅️ Отмена", "callback_data": f"cof:m:{c_name}"}]]}
                self.tg.edit_message(chat_id, msg_id, f"⚠️ Отключить OpenFlux у клиента <code>{html.escape(c_name)}</code>?", reply_markup=kb)
            elif act == "rm":
                self.angum.api("openflux-client-remove", c_name)
                txt, kb = self.render_client_card(c_name, viewer_is_owner=is_own)
                self.tg.edit_message(chat_id, msg_id, f"✅ OpenFlux отключён у клиента.\n\n{txt}", reply_markup=kb)

        # ---------- Owner: AmneziaWG 3.1 ----------
        elif data.startswith("awg:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "menu":
                txt, kb = self.render_awg_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "obf":
                txt, kb = self.render_awg_obf_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "gro":
                res = self.angum.api("awg-udp-gro", "toggle")
                txt, kb = self.render_awg_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "obfr":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Генерация и проверка новых параметров через ядро AWG 3.1...</i>")
                res = self.angum.api("awg-obf-random")
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:obf"}]]})
                    return
                txt, kb = self.render_awg_sync_prompt("✅ <b>Новые случайные параметры применены!</b>")
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "obfm":
                with self._lock:
                    self.states[uid] = {"step": "awg_obf_manual", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "✏️ <b>Ручная настройка параметров AWG 3.1</b>\n\n"
                    "Отправьте 7 чисел через пробел:\n<code>Jc Jmin Jmax S1 S2 S3 S4</code>\n"
                    "Пример: <code>6 20 80 18 18 18 18</code> (или /cancel)",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "awg:obf"}]]},
                )
            elif act == "cps":
                kb = [[{"text": lbl, "callback_data": f"awg:cpss:{pid}"}] for pid, lbl in AWG_CPS_PRESETS]
                kb.append([{"text": "⬅️ Назад", "callback_data": "awg:obf"}])
                self.tg.edit_message(chat_id, msg_id, "🎭 <b>Выберите пресет сигнатур CPS (I1–I5):</b>", reply_markup={"inline_keyboard": kb})
            elif act == "cpss":
                pid = parts[2] if len(parts) > 2 else "clear"
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Проверка и применение пресета сигнатур...</i>")
                res = self.angum.api("awg-obf-preset", pid)
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:obf"}]]})
                    return
                txt, kb = self.render_awg_sync_prompt("✅ <b>Сигнатуры CPS (I1–I5) обновлены!</b>")
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "sync":
                s_act = parts[2] if len(parts) > 2 else "keep"
                self.angum.api("awg-sync-clients", s_act)
                txt, kb = self.render_awg_menu()
                self.tg.edit_message(chat_id, msg_id, f"✅ Синхронизация клиентов выполнена (<code>{html.escape(s_act)}</code>).\n\n{txt}", reply_markup=kb)
            elif act == "port":
                with self._lock:
                    self.states[uid] = {"step": "awg_port", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "🔌 Введите новый UDP-порт (<code>1024–65535</code>) или <code>R</code> для случайного свободного порта (или /cancel):",
                    reply_markup={"inline_keyboard": [[{"text": "🎲 Случайный порт", "callback_data": "awg:portr"}], [{"text": "❌ Отмена", "callback_data": "awg:menu"}]]},
                )
            elif act == "portr":
                res = self.angum.api("awg-port", "R")
                txt, kb = self.render_awg_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Случайный UDP-порт применён!\n\n{txt}", reply_markup=kb)
            elif act == "ep":
                with self._lock:
                    self.states[uid] = {"step": "awg_endpoint", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "🌍 Введите новый внешний IP-адрес или домен (Endpoint) для клиентских конфигов (или /cancel):",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "awg:menu"}]]},
                )
            elif act == "dns":
                kb = [[{"text": lbl, "callback_data": f"awg:dnss:{idx}"}] for idx, (_, lbl) in enumerate(DNS_PRESETS)]
                kb.append([{"text": "✏️ Ввести свои IPv4 DNS", "callback_data": "awg:dnsc"}])
                kb.append([{"text": "⬅️ Назад", "callback_data": "awg:menu"}])
                self.tg.edit_message(chat_id, msg_id, "🧭 <b>Выберите DNS-серверы для клиентов:</b>", reply_markup={"inline_keyboard": kb})
            elif act == "dnss":
                idx = int(parts[2] or 0)
                if 0 <= idx < len(DNS_PRESETS):
                    res = self.angum.api("awg-dns", DNS_PRESETS[idx][0])
                    txt, kb = self.render_awg_menu(res if res.get("ok") else None)
                    self.tg.edit_message(chat_id, msg_id, f"✅ DNS обновлены!\n\n{txt}", reply_markup=kb)
            elif act == "dnsc":
                with self._lock:
                    self.states[uid] = {"step": "awg_dns_custom", "data": {}}
                self.tg.edit_message(chat_id, msg_id, "✏️ Введите IPv4 DNS через запятую (например <code>1.1.1.1, 1.0.0.1</code>) или /cancel:")
            elif act == "tog":
                t_act = parts[2] if len(parts) > 2 else "restart"
                res = self.angum.api("awg-toggle", t_act)
                txt, kb = self.render_awg_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "upd":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Обновление модуля ядра и утилит AWG 3.1 (может занять 1–2 мин)...</i>")
                res = self.angum.api("awg-update", timeout=240)
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:menu"}]]})
                    return
                txt, kb = self.render_awg_menu(res)
                self.tg.edit_message(chat_id, msg_id, f"✅ Модуль ядра и утилиты AWG 3.1 обновлены!\n\n{txt}", reply_markup=kb)
            elif act == "unq":
                kb = {"inline_keyboard": [[{"text": "🗑 Да, удалить AmneziaWG 3.1", "callback_data": "awg:un"}], [{"text": "⬅️ Отмена", "callback_data": "awg:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, "⚠️ Удалить сервер <b>AmneziaWG 3.1</b>? (Другие протоколы останутся работать.)", reply_markup=kb)
            elif act == "un":
                res = self.angum.api("awg-uninstall")
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ {html.escape(str(res.get('error', '')))}", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:menu"}]]})
                    return
                txt, kb = self.render_main_panel(uid)
                self.tg.edit_message(chat_id, msg_id, f"✅ AmneziaWG 3.1 удалён.\n\n{txt}", reply_markup=kb)

        # ---------- Owner: NaiveProxy & Decoy ----------
        elif data.startswith("nv:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "menu":
                txt, kb = self.render_naive_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "dom":
                with self._lock:
                    self.states[uid] = {"step": "nv_domain", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "🌐 Введите новый домен для NaiveProxy (например <code>cloud.example.org</code>, A-запись должна указывать на VPS) или /cancel:",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "nv:menu"}]]},
                )
            elif act == "dec":
                txt, kb = self.render_naive_decoy_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "dbin":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Развёртывание и уникализация встроенной заглушки...</i>")
                res = self.angum.api("naive-decoy-builtin")
                txt, kb = self.render_naive_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Встроенная заглушка активирована!\n\n{txt}", reply_markup=kb)
            elif act == "darc":
                with self._lock:
                    self.states[uid] = {"step": "nv_decoy_archive", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "📦 Отправьте архив статического сайта (<code>.zip</code> или <code>.tar.gz</code>) файлом прямо сюда в чат (или /cancel):",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "nv:dec"}]]},
                )
            elif act == "dgit":
                with self._lock:
                    self.states[uid] = {"step": "nv_decoy_git", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "🐙 Введите HTTPS-ссылку на Git-репозиторий статического сайта (например <code>https://github.com/user/site.git</code>) или /cancel:",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "nv:dec"}]]},
                )
            elif act == "dprx":
                with self._lock:
                    self.states[uid] = {"step": "nv_decoy_proxy", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "🔁 Введите URL внешнего сайта для Reverse Proxy (например <code>https://example.org</code>) или /cancel:",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "nv:dec"}]]},
                )
            elif act == "rst":
                res = self.angum.api("naive-restart")
                txt, kb = self.render_naive_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ NaiveProxy и Nginx перезапущены!\n\n{txt}", reply_markup=kb)
            elif act == "reb":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Пересборка бинарника angum-naive из исходников (может занять 2–5 мин)...</i>")
                res = self.angum.api("naive-rebuild", timeout=420)
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "nv:menu"}]]})
                    return
                txt, kb = self.render_naive_menu(res)
                self.tg.edit_message(chat_id, msg_id, f"✅ Бинарник angum-naive пересобран и запущен!\n\n{txt}", reply_markup=kb)
            elif act == "unq":
                kb = {"inline_keyboard": [[{"text": "🗑 Да, удалить NaiveProxy", "callback_data": "nv:un"}], [{"text": "⬅️ Отмена", "callback_data": "nv:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, "⚠️ Удалить <b>NaiveProxy</b> и заглушку Nginx? (TLS-сертификат сохранится на VPS.)", reply_markup=kb)
            elif act == "un":
                res = self.angum.api("naive-uninstall")
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ {html.escape(str(res.get('error', '')))}", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "nv:menu"}]]})
                    return
                txt, kb = self.render_main_panel(uid)
                self.tg.edit_message(chat_id, msg_id, f"✅ NaiveProxy удалён.\n\n{txt}", reply_markup=kb)

        # ---------- Owner: OpenFlux Server ----------
        elif data.startswith("xr:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else "menu"
            if act == "menu":
                txt, kb = self.render_xray_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "inst":
                self.states[uid] = {"step": "xr_install", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "⚡ <b>Установка Xray (VLESS + XHTTP)</b>\n\n"
                    "Отправьте субдомен для прямого подключения (например, <code>api.example.com</code>).\n"
                    "A-запись домена должна указывать на IP этого VPS.\n"
                    "<i>CDN-субдомен можно добавить позже.</i>\n/cancel — отмена.",
                    reply_markup={"inline_keyboard": [[{"text": "✖️ Отмена", "callback_data": "xr:menu"}]]},
                )
            elif act == "dom":
                self.states[uid] = {"step": "xr_domain", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "✏️ Отправьте новый субдомен Direct для Xray (A-запись → IP VPS).\n/cancel — отмена.",
                    reply_markup={"inline_keyboard": [[{"text": "✖️ Отмена", "callback_data": "xr:menu"}]]},
                )
            elif act == "cdn":
                self.states[uid] = {"step": "xr_cdn", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "☁️ Отправьте CDN-субдомен (CNAME → Yandex / Selectel CDN), либо отправьте <code>off</code> для отключения.\n/cancel — отмена.",
                    reply_markup={"inline_keyboard": [[{"text": "✖️ Отмена", "callback_data": "xr:menu"}]]},
                )
            elif act == "ok" and len(parts) > 2:
                res = self.angum.api("xray-origin-key", parts[2])
                txt, kb = self.render_xray_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "mode" and len(parts) > 2:
                res = self.angum.api("xray-mode", parts[2])
                txt, kb = self.render_xray_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "xmux":
                res = self.angum.api("xray-xmux", "toggle")
                txt, kb = self.render_xray_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "fpm":
                d_xr = self.angum.api("xray-info")
                cur_fp = str(d_xr.get("fp") or "chrome")
                fps = ["chrome", "firefox", "safari", "ios", "edge", "randomized"]
                fp_kb = []
                row = []
                for f_item in fps:
                    lbl = f"✅ {f_item}" if f_item == cur_fp else f_item
                    row.append({"text": lbl, "callback_data": f"xr:fp:{f_item}"})
                    if len(row) == 3:
                        fp_kb.append(row)
                        row = []
                if row:
                    fp_kb.append(row)
                fp_kb.append([{"text": "⬅️ Назад к Xray", "callback_data": "xr:menu"}])
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"🌐 <b>Имитация браузера TLS-рукопожатия (uTLS fp)</b>\n\n"
                    f"Текущее значение: <b>{html.escape(cur_fp)}</b>\n"
                    "После выбора все клиентские подписки обновятся автоматически:",
                    reply_markup={"inline_keyboard": fp_kb},
                )
            elif act == "fp" and len(parts) > 2:
                res = self.angum.api("xray-fp", parts[2])
                self.log_audit(uid, "xray_fp", detail=parts[2])
                txt, kb = self.render_xray_menu(res if res.get("ok") else None)
                pref = f"🌐 Имитация TLS обновлена: <b>{html.escape(parts[2])}</b> (подписки пересобраны).\n\n" if res.get("ok") else f"❌ {html.escape(str(res.get('error', '')))}\n\n"
                self.tg.edit_message(chat_id, msg_id, pref + txt, reply_markup=kb)
            elif act == "rot":
                kb_rot = {
                    "inline_keyboard": [
                        [{"text": "✅ Да, ротировать пути", "callback_data": "xr:rot_do"}],
                        [{"text": "⬅️ Нет, отмена", "callback_data": "xr:menu"}],
                    ]
                }
                self.tg.edit_message(
                    chat_id, msg_id,
                    "⚠️ <b>Ротация секретных путей XHTTP</b>\n\n"
                    "Все единые подписки обновятся автоматически, но клиенты, подключённые по старым путям или прямым ссылкам <code>vless://</code>, <b>не смогут подключиться</b> до обновления подписки в приложении.\n\n"
                    "Продолжить ротацию?",
                    reply_markup=kb_rot,
                )
            elif act == "rot_do":
                res = self.angum.api("xray-rotate-paths")
                self.log_audit(uid, "xray_rotate_paths", detail="ok" if res.get("ok") else "err")
                txt, kb = self.render_xray_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"🔄 Секретные пути XHTTP обновлены!\n\n{txt}", reply_markup=kb)
            elif act == "dec":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Перегенерация заглушек субдоменов XHTTP...</i>")
                res = self.angum.api("xray-decoys-rebuild")
                txt, kb = self.render_xray_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Заглушки субдоменов обновлены!\n\n{txt}", reply_markup=kb)
            elif act == "rst":
                res = self.angum.api("xray-restart")
                if res.get("ok"):
                    txt, kb = self.render_xray_menu(res)
                    self.tg.edit_message(chat_id, msg_id, f"🔁 Xray перезапущен!\n\n{txt}", reply_markup=kb)
                else:
                    err_s = html.escape(str(res.get("error", "Ошибка запуска Xray")))
                    txt, kb = self.render_xray_menu()
                    self.tg.edit_message(chat_id, msg_id, f"❌ <b>Ошибка перезапуска Xray:</b>\n<code>{err_s}</code>\n\n{txt}", reply_markup=kb)
            elif act == "upd":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Обновление бинарника Xray-core (SHA-256)...</i>")
                res = self.angum.api("xray-update", timeout=180)
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>",
                                         reply_markup={"inline_keyboard": [[{"text": "⬅️ К Xray", "callback_data": "xr:menu"}]]})
                else:
                    txt, kb = self.render_xray_menu(res)
                    self.tg.edit_message(chat_id, msg_id, f"✅ Xray-core обновлён!\n\n{txt}", reply_markup=kb)
            elif act == "delq":
                self.tg.edit_message(
                    chat_id, msg_id,
                    ("⚠️ <b>Удалить Xray (VLESS + XHTTP)?</b>\n\nNaiveProxy, AmneziaWG и OpenFlux останутся нетронутыми." if self._is_openflux_installed() else "⚠️ <b>Удалить Xray (VLESS + XHTTP)?</b>\n\nNaiveProxy и AmneziaWG останутся нетронутыми."),
                    reply_markup={"inline_keyboard": [
                        [{"text": "🗑 Да, удалить Xray", "callback_data": "xr:del"}],
                        [{"text": "✖️ Отмена", "callback_data": "xr:menu"}],
                    ]},
                )
            elif act == "del":
                res = self.angum.api("xray-uninstall", timeout=90)
                txt, kb = self.render_xray_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Xray (XHTTP) удалён.\n\n{txt}", reply_markup=kb)

        elif data.startswith("of:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "menu":
                txt, kb = self.render_openflux_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "tog":
                t_act = parts[2] if len(parts) > 2 else "on"
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Переключение OpenFlux ({html.escape(t_act)})...</i>")
                res = self.angum.api("openflux-toggle", t_act, timeout=90)
                txt, kb = self.render_openflux_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "trm":
                kb = []
                row = []
                for tid, lbl in OPENFLUX_TRANSPORTS:
                    row.append({"text": lbl, "callback_data": f"of:trs:{tid}"})
                    if len(row) == 2:
                        kb.append(row); row = []
                if row:
                    kb.append(row)
                kb.append([{"text": "⬅️ Назад", "callback_data": "of:menu"}])
                self.tg.edit_message(chat_id, msg_id, "🔀 <b>Выберите транспорт OpenFlux по умолчанию:</b>", reply_markup={"inline_keyboard": kb})
            elif act == "trs":
                tid = parts[2] if len(parts) > 2 else "yandex"
                res = self.angum.api("openflux-transport", tid)
                txt, kb = self.render_openflux_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Транспорт изменён на <code>{html.escape(tid)}</code>.\n\n{txt}", reply_markup=kb)
            elif act == "rst":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Перезапуск всех активных каналов OpenFlux...</i>")
                res = self.angum.api("openflux-restart", timeout=90)
                txt, kb = self.render_openflux_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Каналы OpenFlux перезапущены!\n\n{txt}", reply_markup=kb)
            elif act == "logm":
                d = self.angum.api("openflux-info")
                cls = d.get("clients", []) if d.get("ok") else []
                if not cls:
                    self.tg.edit_message(chat_id, msg_id, "📜 Клиенты OpenFlux ещё не созданы.", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "of:menu"}]]})
                    return
                kb = [[{"text": f"📜 {c['name']} ({c.get('transport', '')})", "callback_data": f"of:log:{c['name']}"}] for c in cls[:15]]
                kb.append([{"text": "⬅️ Назад", "callback_data": "of:menu"}])
                self.tg.edit_message(chat_id, msg_id, "📜 Выберите клиента для просмотра логов OpenFlux:", reply_markup={"inline_keyboard": kb})
            elif act == "log":
                cn = parts[2] if len(parts) > 2 else ""
                res = self.angum.api("openflux-logs", cn)
                logs = html.escape(str(res.get("logs", "") or "(пусто)"))[-3500:] if res.get("ok") else html.escape(str(res.get("error", "")))
                kb = {"inline_keyboard": [[{"text": "🔄 Обновить", "callback_data": f"of:log:{cn}"}, {"text": "⬅️ OpenFlux", "callback_data": "of:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, f"📜 <b>Логи OpenFlux — <code>{html.escape(cn)}</code></b>\n\n<pre>{logs}</pre>", reply_markup=kb)
            elif act == "upd":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Обновление бинарника OpenFlux (может занять 1–2 мин)...</i>")
                res = self.angum.api("openflux-update", timeout=240)
                txt, kb = self.render_openflux_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ OpenFlux обновлён!\n\n{txt}", reply_markup=kb)
            elif act == "unq":
                kb = {"inline_keyboard": [[{"text": "🗑 Да, удалить OpenFlux", "callback_data": "of:un"}], [{"text": "⬅️ Отмена", "callback_data": "of:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, "⚠️ Удалить протокол <b>OpenFlux</b> и все его клиентские каналы?", reply_markup=kb)
            elif act == "un":
                res = self.angum.api("openflux-uninstall")
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ {html.escape(str(res.get('error', '')))}", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "of:menu"}]]})
                    return
                txt, kb = self.render_main_panel(uid)
                self.tg.edit_message(chat_id, msg_id, f"✅ OpenFlux удалён.\n\n{txt}", reply_markup=kb)

        # ---------- Owner: Routing Constructor Sing-box ----------
        elif data.startswith("rt:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "show":
                txt, kb = self.render_routing_constructor(uid, fresh_data=self.angum.api("routing-status"))
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "reset":
                st = self._load_rt_draft(uid)
                if st.get("ok"):
                    with self._lock:
                        st["main"] = set(st["saved_main"])
                        st["sites"] = set(st["saved_sites"])
                txt, kb = self.render_routing_constructor(uid)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act in ("tm", "ts"):
                key = parts[2] if len(parts) > 2 else ""
                st = self._load_rt_draft(uid)
                if st.get("ok") and key:
                    with self._lock:
                        pool = st["main"] if act == "tm" else st["sites"]
                        if key == "direct":
                            if "direct" in pool:
                                pool.discard("direct")
                            else:
                                pool.clear()
                                pool.add("direct")
                        else:
                            pool.discard("direct")
                            if key in pool:
                                pool.discard(key)
                            else:
                                pool.add(key)
                txt, kb = self.render_routing_constructor(uid)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "apply":
                st = self._load_rt_draft(uid)
                if not st.get("ok"):
                    return
                mp = st["main"]
                tuns = st["data"].get("tunnels", {})
                active_in_main = [k for k in mp if k != "direct" and tuns.get(k, {}).get("active")]
                if "direct" in mp:
                    kb = {"inline_keyboard": [[{"text": "⚠️ Да, включить Открытый IP (Direct)", "callback_data": "rt:applyc"}], [{"text": "⬅️ Отмена", "callback_data": "rt:show"}]]}
                    self.tg.edit_message(chat_id, msg_id, "⚠️ <b>ВНИМАНИЕ:</b> Основной трафик пойдёт напрямую с IP вашего VPS!\nПодтвердить переключение на Direct?", reply_markup=kb)
                    return
                if not active_in_main:
                    kb = {"inline_keyboard": [[{"text": "⚠️ Да, включить Kill Switch", "callback_data": "rt:applyc"}], [{"text": "⬅️ Отмена", "callback_data": "rt:show"}]]}
                    self.tg.edit_message(chat_id, msg_id, "⚠️ <b>ВНИМАНИЕ:</b> В пуле «Основной» нет ни одного активного туннеля — включится <b>Kill Switch</b> (трафик клиентов будет заблокирован).\nПрименить?", reply_markup=kb)
                    return
                self._apply_routing_draft(uid, chat_id, msg_id)
            elif act == "applyc":
                self._apply_routing_draft(uid, chat_id, msg_id)

        # ---------- Owner: Sing-box Engineering Settings ----------
        elif data.startswith("sbe:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            arg = parts[2] if len(parts) > 2 else ""
            if act == "menu":
                txt, kb = self.render_sb_eng_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "tim":
                with self._lock:
                    self.states[uid] = {"step": "sbe_timings", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "⏱ Введите интервал проверки (15–3600 сек) и порог tolerance (10–1000 мс) через пробел:\nПример: <code>60 100</code> (или /cancel)",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "sbe:menu"}]]},
                )
            elif act == "geou":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Обновление баз GeoIP / Geosite / GeoBlock...</i>")
                res = self.angum.api("sb-geo-update", timeout=120)
                txt, kb = self.render_sb_eng_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Geo-базы обновлены!\n\n{txt}", reply_markup=kb)
            elif act == "geoa":
                res = self.angum.api("sb-geo-autoupdate", arg)
                txt, kb = self.render_sb_eng_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "dns":
                kb = [[{"text": lbl, "callback_data": f"sbe:dnss:{idx}"}] for idx, (_, lbl) in enumerate(DNS_PRESETS)]
                kb.append([{"text": "✏️ Ввести свои IPv4 DNS", "callback_data": "sbe:dnsc"}])
                kb.append([{"text": "⬅️ Назад", "callback_data": "sbe:menu"}])
                self.tg.edit_message(chat_id, msg_id, "🧭 <b>Выберите DNS-серверы для клиентов:</b>", reply_markup={"inline_keyboard": kb})
            elif act == "dnss":
                idx = int(arg or 0)
                if 0 <= idx < len(DNS_PRESETS):
                    res = self.angum.api("sb-dns", DNS_PRESETS[idx][0])
                    txt, kb = self.render_sb_eng_menu(res if res.get("ok") else None)
                    self.tg.edit_message(chat_id, msg_id, f"✅ DNS обновлены!\n\n{txt}", reply_markup=kb)
            elif act == "dnsc":
                with self._lock:
                    self.states[uid] = {"step": "sbe_dns_custom", "data": {}}
                self.tg.edit_message(chat_id, msg_id, "✏️ Введите IPv4 DNS через запятую (например <code>1.1.1.1, 1.0.0.1</code>) или /cancel:")
            elif act == "wd":
                res = self.angum.api("sb-watchdog", arg)
                txt, kb = self.render_sb_eng_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "bt":
                res = self.angum.api("sb-torrent", arg)
                txt, kb = self.render_sb_eng_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

            elif act == "rst":
                self.angum.api("restart", "singbox")
                txt, kb = self.render_sb_eng_menu()
                self.tg.edit_message(chat_id, msg_id, f"✅ Sing-box перезапущен!\n\n{txt}", reply_markup=kb)

        # ---------- Owner: Tunnels Management ----------
        elif data.startswith("tun:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "menu":
                txt, kb = self.render_tunnels_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "op":
                d = self.angum.api("routing-status")
                info = (d.get("tunnels") or {}).get("opera", {}) if d.get("ok") else {}
                cur_c = info.get("country", "EU")
                is_on = bool(info.get("active"))
                kb = [
                    [{"text": f"{'✅ ' if cur_c == 'EU' else ''}🇪🇺 Европа (EU)", "callback_data": "tun:ops:EU"},
                     {"text": f"{'✅ ' if cur_c == 'AM' else ''}🇺🇸 Америка (AM)", "callback_data": "tun:ops:AM"},
                     {"text": f"{'✅ ' if cur_c == 'AS' else ''}🇸🇬 Азия (AS)", "callback_data": "tun:ops:AS"}],
                ]
                if is_on:
                    kb.append([{"text": "🛑 Отключить Opera Proxy", "callback_data": "tun:opoff"}])
                kb.append([{"text": "⬅️ Туннели", "callback_data": "tun:menu"}])
                self.tg.edit_message(chat_id, msg_id, f"🌐 <b>Opera Proxy</b> — статус: <b>{'🟢 ВКЛ' if is_on else '⚪ ВЫКЛ'}</b> (регион: <code>{cur_c}</code>)\nВыберите регион для запуска/смены:", reply_markup={"inline_keyboard": kb})
            elif act == "ops":
                reg = parts[2] if len(parts) > 2 else "EU"
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Запуск Opera Proxy ({html.escape(reg)})...</i>")
                res = self.angum.api("tunnel-opera", "on", reg, timeout=120)
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "opoff":
                res = self.angum.api("tunnel-opera", "off")
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "psi":
                d = self.angum.api("routing-status")
                info = (d.get("tunnels") or {}).get("psiphon", {}) if d.get("ok") else {}
                cur_c = info.get("country", "CZ")
                is_on = bool(info.get("active"))
                kb = []
                row = []
                for code, lbl in PSIPHON_COUNTRIES:
                    mark = "✅ " if (is_on and cur_c == code) else ""
                    row.append({"text": f"{mark}{lbl}", "callback_data": f"tun:psis:{code}"})
                    if len(row) == 3:
                        kb.append(row); row = []
                if row:
                    kb.append(row)
                if is_on:
                    kb.append([{"text": "🛑 Отключить Psiphon VPN", "callback_data": "tun:psioff"}])
                kb.append([{"text": "⬅️ Туннели", "callback_data": "tun:menu"}])
                self.tg.edit_message(chat_id, msg_id, f"🌐 <b>Psiphon VPN</b> — статус: <b>{'🟢 ВКЛ' if is_on else '⚪ ВЫКЛ'}</b> (страна: <code>{cur_c}</code>)\nВыберите страну:", reply_markup={"inline_keyboard": kb})
            elif act == "psis":
                cc = parts[2] if len(parts) > 2 else "CZ"
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Подключение Psiphon VPN ({html.escape(cc)})...</i>")
                res = self.angum.api("tunnel-psiphon", "on", cc, timeout=120)
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "psioff":
                res = self.angum.api("tunnel-psiphon", "off")
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "warp":
                d = self.angum.api("routing-status")
                is_on = bool(((d.get("tunnels") or {}).get("warp") or {}).get("active")) if d.get("ok") else False
                kb = [
                    [{"text": "▶️ Включить / Обновить WARP", "callback_data": "tun:warpa:on"}],
                    [{"text": "🔎 Подобрать лучший Endpoint (warpscout)", "callback_data": "tun:warpa:reprobe"}],
                    [{"text": "♻️ Перегенерировать аккаунт WARP", "callback_data": "tun:warpa:recreate"}],
                ]
                if is_on:
                    kb.append([{"text": "🛑 Отключить WARP", "callback_data": "tun:warpa:off"}])
                kb.append([{"text": "⬅️ Туннели", "callback_data": "tun:menu"}])
                self.tg.edit_message(chat_id, msg_id, f"☁️ <b>Cloudflare WARP</b> — статус: <b>{'🟢 ВКЛ' if is_on else '⚪ ВЫКЛ'}</b>", reply_markup={"inline_keyboard": kb})
            elif act == "warpa":
                w_act = parts[2] if len(parts) > 2 else "on"
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Выполнение WARP ({html.escape(w_act)})...</i>")
                res = self.angum.api("tunnel-warp", w_act, timeout=180)
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                if res.get("ok"):
                    w_msg = str(res.get("warp_message") or "").strip()
                    self.log_audit(uid, f"warp_{w_act}", detail=w_msg[:80])
                    prefix = f"✅ <b>{html.escape(w_msg)}</b>\n\n" if w_msg else ""
                else:
                    prefix = f"❌ Ошибка WARP: <code>{html.escape(str(res.get('error', '')))}</code>\n\n"
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, prefix + txt, reply_markup=kb)
            elif act == "wg":
                slot = parts[2] if len(parts) > 2 else "1"
                d = self.angum.api("routing-status")
                info = (d.get("tunnels") or {}).get(f"wg{slot}", {}) if d.get("ok") else {}
                saved = d.get("wg_saved_configs", []) if d.get("ok") else []
                cur_prof = info.get("profile", "")
                is_on = bool(info.get("active"))
                kb = []
                for nm in saved[:16]:
                    mark = "✅ " if (is_on and cur_prof == nm) else ""
                    kb.append([
                        {"text": f"{mark}{nm}", "callback_data": f"tun:wga:{slot}:{nm}"},
                        {"text": "🗑", "callback_data": f"tun:wgd:{slot}:{nm}"},
                    ])
                if saved:
                    kb.append([{"text": "📡 Проверить пинг всех профилей WG", "callback_data": f"tun:wgp:{slot}"}])
                kb.append([{"text": "➕ Добавить новый конфиг (.conf)", "callback_data": f"tun:wgadd:{slot}"}])
                if is_on:
                    kb.append([{"text": f"🛑 Отключить слот WG{slot}", "callback_data": f"tun:wgoff:{slot}"}])
                kb.append([{"text": "⬅️ Туннели", "callback_data": "tun:menu"}])
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"🔌 <b>Внешний WireGuard — слот WG{slot}</b>\n"
                    f"Статус: <b>{'🟢 ВКЛ (' + html.escape(cur_prof) + ')' if is_on else '⚪ ВЫКЛ'}</b>\n"
                    f"Сохранённых профилей: <b>{len(saved)}</b>",
                    reply_markup={"inline_keyboard": kb},
                )
            elif act == "wgp":
                slot = parts[2] if len(parts) > 2 else "1"
                self.tg.edit_message(chat_id, msg_id, "📡 <i>Поочередная проверка пинга всех сохранённых профилей WG...</i>")
                res = self.angum.api("tunnel-wg-probe", timeout=180)
                lines = ["📡 <b>Результаты проверки профилей WG:</b>\n"]
                for item in res.get("probes", []):
                    ic = "🟢" if item.get("status") == "OK" else "🔴"
                    lines.append(f"{ic} <code>{html.escape(item.get('name', ''))}</code> — {html.escape(item.get('detail', ''))}")
                if len(lines) == 1:
                    lines.append("<i>Нет сохранённых профилей.</i>")
                self.tg.edit_message(chat_id, msg_id, "\n".join(lines), reply_markup={"inline_keyboard": [[{"text": f"⬅️ К WG{slot}", "callback_data": f"tun:wg:{slot}"}]]})
            elif act == "wga":
                slot, nm = parts[2], parts[3]
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Активация профиля <code>{html.escape(nm)}</code> в WG{slot}...</i>")
                res = self.angum.api("tunnel-wg", slot, "activate", nm, timeout=90)
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": f"tun:wg:{slot}"}]]})
                    return
                txt, kb = self.render_tunnels_menu(res)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "wgd":
                slot, nm = parts[2], parts[3]
                res = self.angum.api("tunnel-wg", slot, "delete", nm)
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Профиль <code>{html.escape(nm)}</code> удалён.\n\n{txt}", reply_markup=kb)
            elif act == "wgoff":
                slot = parts[2]
                res = self.angum.api("tunnel-wg", slot, "off")
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "wgadd":
                slot = parts[2]
                with self._lock:
                    self.states[uid] = {"step": "wg_add_name", "data": {"slot": slot}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"➕ <b>Новый профиль WireGuard для WG{slot}</b>\n\nВведите имя профиля (латиница, цифры, дефис, например <code>proton_nl</code>) или /cancel:",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": f"tun:wg:{slot}"}]]},
                )
            elif act == "alloffq":
                kb = {"inline_keyboard": [[{"text": "🛑 Да, отключить ВСЕ туннели", "callback_data": "tun:alloff"}], [{"text": "⬅️ Отмена", "callback_data": "tun:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, "⚠️ Отключить все внешние туннели (Opera, Psiphon, WARP, WG1, WG2) и перевести сервер на Открытый IP?", reply_markup=kb)
            elif act == "alloff":
                res = self.angum.api("tunnel-all-off")
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_routing_constructor(uid, fresh_data=res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        # ---------- Owner: Sites & Categories ----------
        elif data.startswith("st:"):
            parts = data.split(":", 2)
            act = parts[1] if len(parts) > 1 else ""
            arg = parts[2] if len(parts) > 2 else ""
            if act == "menu":
                txt, kb = self.render_sites_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "tog":
                cur = self.angum.api("sites-info")
                if cur.get("ok"):
                    en = [x["key"] for x in cur.get("presets", []) if x.get("enabled")]
                    if arg in en:
                        en.remove(arg)
                    else:
                        en.append(arg)
                    res = self.angum.api("sites-presets-set", ",".join(en))
                    with self._lock:
                        self.rt_drafts.pop(uid, None)
                    txt, kb = self.render_sites_menu(res if res.get("ok") else None)
                    self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "doms":
                txt, kb = self.render_sites_domains_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "dadd":
                with self._lock:
                    self.states[uid] = {"step": "sites_domain_add", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "➕ Введите домен для пула «Сайты» (например <code>rezka.ag</code>) или /cancel:",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "st:doms"}]]},
                )
            elif act == "ddeli":
                res = self.angum.api("sites-domain-del-idx", arg)
                with self._lock:
                    self.rt_drafts.pop(uid, None)
                txt, kb = self.render_sites_domains_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        # ---------- Owner: Maintenance, Updates, Logs, VPS ----------
        elif data.startswith("mnt:"):
            act = data.split(":", 1)[1]
            if act == "menu":
                txt, kb = self.render_maintenance_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "rebq":
                kb = {"inline_keyboard": [[{"text": "⚠️ Да, перезагрузить VPS", "callback_data": "mnt:reb"}], [{"text": "⬅️ Отмена", "callback_data": "mnt:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, "⚠️ <b>Перезагрузить сервер VPS сейчас?</b>\nВсе VPN-подключения и бот будут недоступны 30–60 секунд.", reply_markup=kb)
            elif act == "reb":
                self.angum.api("reboot")
                self.tg.edit_message(chat_id, msg_id, "🔄 <b>Команда перезагрузки VPS отправлена!</b>\nСервер вернётся онлайн через 30–60 секунд.", reply_markup={"inline_keyboard": []})

        elif data.startswith("wd:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else "menu"
            if act == "menu":
                txt, kb = self.render_watchdog_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "int":
                d_w = self.angum.api("watchdog-info")
                cur_i = int(d_w.get("interval_min", 2) or 2)
                row = []
                for m_v in (1, 2, 5, 10):
                    lbl = f"✅ {m_v} мин" if m_v == cur_i else f"{m_v} мин"
                    row.append({"text": lbl, "callback_data": f"wd:set:interval:{m_v}"})
                kb_i = {"inline_keyboard": [row, [{"text": "⬅️ Назад к Watchdog", "callback_data": "wd:menu"}]]}
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"⏱ <b>Интервал проверки Watchdog</b>\n\nТекущий: <b>{cur_i} мин</b>. Выберите новый интервал:",
                    reply_markup=kb_i,
                )
            elif act == "set" and len(parts) > 2:
                s_act = parts[2]
                s_val = parts[3] if len(parts) > 3 else ""
                if s_act in ("run", "warp-reset"):
                    self.tg.edit_message(chat_id, msg_id, "⏳ <i>Выполняется проверка Watchdog...</i>")
                res = self.angum.api("watchdog-set", s_act, *([s_val] if s_val else []), timeout=180)
                self.log_audit(uid, f"watchdog_{s_act}", detail=s_val or "ok")
                txt, kb = self.render_watchdog_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        elif data.startswith("upd:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "menu":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Проверка версий в GitHub и APT...</i>")
                txt, kb = self.render_updates_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "run":
                tgt = parts[2] if len(parts) > 2 else "all"
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Обновление: <code>{html.escape(tgt)}</code> (может занять 1–4 мин)...</i>")
                res = self.angum.api("updates-run", tgt, timeout=420)
                if res.get("ok"):
                    m_txt = f"✅ {html.escape(str(res.get('message', 'Обновлено')))}"
                else:
                    m_txt = f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>"
                self.tg.edit_message(chat_id, msg_id, m_txt, reply_markup={"inline_keyboard": [[{"text": "⬅️ К обновлениям", "callback_data": "upd:menu"}]]})
            elif act == "rbq":
                kb = {"inline_keyboard": [[{"text": "↩️ Да, откатить Angum", "callback_data": "upd:rb"}], [{"text": "⬅️ Отмена", "callback_data": "upd:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, "⚠️ Выполнить откат Angum на предыдущую установленную версию?", reply_markup=kb)
            elif act == "rb":
                res = self.angum.api("angum-rollback")
                m_txt = "✅ Откат Angum выполнен! Служба бота перезапускается." if res.get("ok") else f"❌ {html.escape(str(res.get('error', '')))}"
                self.tg.edit_message(chat_id, msg_id, m_txt, reply_markup={"inline_keyboard": []})

        elif data.startswith("log:"):
            act = data.split(":", 1)[1]
            if act == "menu":
                kb = {
                    "inline_keyboard": [
                        [{"text": "Установка (install.log)", "callback_data": "log:install"},
                         {"text": "AmneziaWG", "callback_data": "log:awg"}],
                        [{"text": "NaiveProxy", "callback_data": "log:naive"},
                         {"text": "🛰 Xray (XHTTP)", "callback_data": "log:xray"}],
                        [{"text": "Sing-box", "callback_data": "log:singbox"},
                         {"text": "Watchdog", "callback_data": "log:watchdog"}],
                        [{"text": "Telegram-бот", "callback_data": "log:bot"}],
                        [{"text": "⬅️ Watchdog", "callback_data": "wd:menu"}],
                    ]
                }
                self.tg.edit_message(chat_id, msg_id, "📜 <b>Просмотр логов служб</b>\nВыберите источник:", reply_markup=kb)
            else:
                res = self.angum.api("logs", act)
                logs = html.escape(str(res.get("logs", "") or "(пусто)"))[-3500:] if res.get("ok") else html.escape(str(res.get("error", "")))
                kb = {"inline_keyboard": [[{"text": "🔄 Обновить", "callback_data": f"log:{act}"}, {"text": "⬅️ Логи", "callback_data": "log:menu"}]]}
                self.tg.edit_message(chat_id, msg_id, f"📜 <b>Логи: <code>{html.escape(act)}</code></b>\n\n<pre>{logs}</pre>", reply_markup=kb)

        elif data.startswith("shr:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else "menu"
            if act == "menu":
                txt, kb = self.render_sharing_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "tog":
                res = self.angum.api("sharing-set", "--enabled", "toggle")
                txt, kb = self.render_sharing_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "ips" and len(parts) > 2:
                res = self.angum.api("sharing-set", "--max-ips", parts[2])
                txt, kb = self.render_sharing_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "min" and len(parts) > 2:
                res = self.angum.api("sharing-set", "--pause-min", parts[2])
                txt, kb = self.render_sharing_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        elif data.startswith("vps:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "menu":
                txt, kb = self.render_vps_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "ipo":
                val = parts[2] if len(parts) > 2 else "on"
                res = self.angum.api("ipopts-toggle", val)
                txt, kb = self.render_vps_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "unban1":
                with self._lock:
                    self.states[uid] = {"step": "vps_unban_ip", "data": {}}
                self.tg.edit_message(chat_id, msg_id, "🔓 Введите IPv4-адрес для разбана в Fail2Ban (или /cancel):")
            elif act == "unbanall":
                res = self.angum.api("fail2ban-unban", "all")
                txt, kb = self.render_vps_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Все IP разбанены.\n\n{txt}", reply_markup=kb)

        # ---------- Owner: Backups (Plain / Encrypted + List / Delete) ----------
        elif data == "bkp:menu":
            kb = {
                "inline_keyboard": [
                    [{"text": "🛡 Оффсайт-бэкап в Telegram (AES-256)", "callback_data": "bkp:offsite"}],
                    [{"text": "📦 Полный бэкап (сервер + клиенты)", "callback_data": "bkp:ask:full"}],
                    [{"text": "🌐 Сеть + клиенты", "callback_data": "bkp:ask:net"}],
                    [{"text": "👥 Только клиенты", "callback_data": "bkp:ask:clients"}],
                    [{"text": "📂 Список / Скачать / Удалить архивы", "callback_data": "bkp:list"}],
                    [{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}],
                ]
            }
            self.tg.edit_message(chat_id, msg_id, "💾 <b>Резервное копирование</b>\nВыберите действие:", reply_markup=kb)
        elif data == "bkp:offsite":
            txt, kb = self.render_offsite_backup_menu()
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data.startswith("bkp:offsite:set:"):
            st_val = data.split(":", 3)[3]
            self.angum.api("offsite-backup-set", st_val)
            self.log_audit(uid, "offsite_backup_toggle", detail=st_val)
            txt, kb = self.render_offsite_backup_menu()
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data == "bkp:offsite:key":
            res_k = self.angum.api("offsite-backup-key", "show")
            k_val = str(res_k.get("key", "") or "")
            if res_k.get("ok") and k_val:
                r_k = self.tg.send_message(
                    chat_id,
                    f"🔑 <b>Ключ расшифровки оффсайт-бэкапов (AES-256):</b>\n\n"
                    f"<code>{html.escape(k_val)}</code>\n\n"
                    f"<i>Сохраните этот ключ в менеджере паролей и закройте сообщение.</i>",
                    reply_markup=self.ephemeral_kb(),
                )
                self.track_ephemeral(chat_id, r_k)
        elif data == "bkp:offsite:rotq":
            kb = {
                "inline_keyboard": [
                    [{"text": "🔄 Да, сгенерировать новый ключ", "callback_data": "bkp:offsite:rot"}],
                    [{"text": "⬅️ Отмена", "callback_data": "bkp:offsite"}],
                ]
            }
            self.tg.edit_message(
                chat_id, msg_id,
                "⚠️ <b>Сменить ключ шифрования оффсайт-бэкапов?</b>\n\n"
                "Новые архивы будут шифроваться новым ключом. Старые архивы потребуют старый ключ.",
                reply_markup=kb,
            )
        elif data == "bkp:offsite:rot":
            res_k = self.angum.api("offsite-backup-key", "rotate")
            k_val = str(res_k.get("key", "") or "")
            self.log_audit(uid, "offsite_backup_key_rotate")
            txt, kb = self.render_offsite_backup_menu()
            self.tg.edit_message(chat_id, msg_id, "🔄 <b>Ключ шифрования обновлён!</b>\n\n" + txt, reply_markup=kb)
            if k_val:
                r_k = self.tg.send_message(
                    chat_id,
                    f"🔑 <b>Новый ключ расшифровки оффсайт-бэкапов:</b>\n\n<code>{html.escape(k_val)}</code>",
                    reply_markup=self.ephemeral_kb(),
                )
                self.track_ephemeral(chat_id, r_k)
        elif data == "bkp:offsite:now":
            self.tg.edit_message(chat_id, msg_id, "⏳ <i>Создание и шифрование оффсайт-бэкапа (AES-256)...</i>")
            res = self.angum.api("offsite-backup-run", timeout=180)
            enc_path = res.get("enc_path", "") if res.get("ok") else ""
            b_path = res.get("path", "") if res.get("ok") else ""
            b_sz = int(res.get("size_bytes", 0) or 0) if res.get("ok") else 0
            send_name = (os.path.basename(b_path) + ".enc") if b_path else "angum-offsite-backup.tar.gz.enc"
            sent_ok = False
            try:
                if res.get("ok") and enc_path and os.path.isfile(enc_path) and b_sz <= MAX_TG_FILE_BYTES:
                    cap = (
                        f"🛡 <b>Зашифрованный оффсайт-бэкап Angum</b> (🔒 AES-256, {fmt_bytes(b_sz)})\n"
                        f"Расшифровка: <code>openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in {html.escape(send_name)} -out backup.tar.gz</code>"
                    )
                    r_doc = self.tg.send_document(chat_id, enc_path, caption=cap, filename=send_name)
                    sent_ok = bool(isinstance(r_doc, dict) and r_doc.get("ok"))
            finally:
                if enc_path and os.path.exists(enc_path):
                    try:
                        os.unlink(enc_path)
                    except OSError:
                        pass
            if sent_ok:
                self.log_audit(uid, "offsite_backup_send", target=send_name, detail="manual_tg")
            txt, kb = self.render_offsite_backup_menu()
            hdr = "✅ <b>Зашифрованный оффсайт-бэкап отправлен!</b>\n\n" if sent_ok else f"❌ <b>Ошибка отправки бэкапа:</b> <code>{html.escape(str(res.get('error', 'file/send error')))}</code>\n\n"
            self.tg.edit_message(chat_id, msg_id, hdr + txt, reply_markup=kb)

        # ---------- Owner: Broadcast & Targeted Messaging (bc:*) ----------
        elif data == "bc:menu":
            with self._lock:
                self.states.pop(uid, None)
                self.bc_drafts.pop(uid, None)
            txt, kb = self.render_broadcast_menu()
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data.startswith("bc:list:"):
            pg = int(data.split(":", 2)[2] or 0)
            txt, kb = self.render_broadcast_pick_list(pg)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data == "bc:all":
            with self._lock:
                self.states[uid] = {"step": "bc_compose", "data": {"target": "__ALL__"}}
            self.tg.edit_message(
                chat_id, msg_id,
                "📢 <b>Рассылка ВСЕМ привязанным пользователям</b>\n\nВведите текст сообщения или /cancel:",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "bc:menu"}]]},
            )
        elif data.startswith("bc:pick:"):
            c_name = data.split(":", 2)[2]
            with self._lock:
                self.states[uid] = {"step": "bc_compose", "data": {"target": c_name}}
            self.tg.edit_message(
                chat_id, msg_id,
                f"✉️ <b>Личное сообщение пользователю <code>{html.escape(c_name)}</code></b>\n\nВведите текст сообщения или /cancel:",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "bc:menu"}]]},
            )
        elif data == "bc:send":
            with self._lock:
                draft = self.bc_drafts.pop(uid, None)
            if not draft:
                txt, kb = self.render_broadcast_menu()
                self.tg.edit_message(chat_id, msg_id, "⚠️ Черновик сообщения истёк.\n\n" + txt, reply_markup=kb)
                return
            body = f"📢 <b>Сообщение от администратора:</b>\n\n{html.escape(draft['text'])}"
            ok_cnt = 0
            fail_cnt = 0
            for cid_i, _cn in draft["targets"]:
                cli_bc_kb = {"inline_keyboard": [[
                    {"text": "↩️ Ответить админу", "callback_data": f"me:msg:{_cn}"},
                    {"text": "🗑 Удалить", "callback_data": "ep:del"},
                ]]}
                r_bc = self.tg.send_message(cid_i, body, reply_markup=cli_bc_kb)
                if isinstance(r_bc, dict) and r_bc.get("ok"):
                    ok_cnt += 1
                else:
                    fail_cnt += 1
            tgt_lbl = "all" if draft["target"] == "__ALL__" else draft["target"]
            self.log_audit(uid, "broadcast_send", target=tgt_lbl, detail=f"ok={ok_cnt},fail={fail_cnt}")
            txt, kb = self.render_broadcast_menu()
            self.tg.edit_message(
                chat_id, msg_id,
                f"✅ <b>Отправка завершена!</b> Доставлено: <b>{ok_cnt}</b>" + (f", ошибок: <b>{fail_cnt}</b>" if fail_cnt else "") + "\n\n" + txt,
                reply_markup=kb,
            )

        # ---------- Owner: Client <-> Owner Mini-Chat (chat:*) ----------
        elif data.startswith("chat:"):
            cparts = data.split(":")
            cact = cparts[1] if len(cparts) > 1 else ""
            if cact == "reply" and len(cparts) >= 4 and cparts[2].isdigit():
                t_uid = int(cparts[2])
                t_cn = cparts[3]
                with self._lock:
                    self.states[uid] = {"step": "owner_chat_reply", "data": {"target_uid": t_uid, "client": t_cn}}
                self.tg.send_message(
                    chat_id,
                    f"↩️ <b>Ответ клиенту <code>{html.escape(t_cn)}</code></b>\n\n"
                    f"Отправьте текст или фото/скриншот с подписью (или /cancel):",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "chat:cancel"}]]},
                )
            elif cact == "cancel":
                with self._lock:
                    self.states.pop(uid, None)
                self.tg.edit_message(chat_id, msg_id, "Отправка ответа отменена.", reply_markup=self.ephemeral_kb())

        # ---------- Owner: Audit Log (aud:*) ----------
        elif data.startswith("aud:view"):
            aparts = data.split(":")
            lim = int(aparts[2]) if len(aparts) > 2 and aparts[2].isdigit() else 20
            txt, kb = self.render_audit_log_menu(limit=lim)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data.startswith("bkp:ask:"):
            btype = data.split(":", 2)[2]
            kb = {
                "inline_keyboard": [
                    [{"text": "🔒 Зашифровать паролем (AES-256, рекомендуется)", "callback_data": f"bkp:enc:{btype}"}],
                    [{"text": "📦 Отправить обычный .tar.gz", "callback_data": f"bkp:go:{btype}"}],
                    [{"text": "⬅️ Назад", "callback_data": "bkp:menu"}],
                ]
            }
            self.tg.edit_message(
                chat_id, msg_id,
                f"💾 <b>Бэкап: <code>{html.escape(btype)}</code></b>\n\n"
                f"Архив содержит приватные ключи клиентов и токены. Рекомендуется отправить его в зашифрованном виде:",
                reply_markup=kb,
            )
        elif data.startswith("bkp:enc:"):
            btype = data.split(":", 2)[2]
            with self._lock:
                self.states[uid] = {"step": "bkp_enc_pass", "data": {"btype": btype}}
            self.tg.edit_message(
                chat_id, msg_id,
                f"🔒 Введите пароль для шифрования бэкапа <code>{html.escape(btype)}</code> (от 6 символов; ваше сообщение будет сразу удалено из чата) или /cancel:",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "bkp:menu"}]]},
            )
        elif data.startswith("bkp:go:"):
            btype = data.split(":", 2)[2]
            self._run_backup_send(chat_id, msg_id, btype, enc_pass="")
        elif data == "bkp:list":
            txt, kb = self.render_backups_list_menu()
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data.startswith("bkp:get:"):
            idx = int(data.split(":", 2)[2] or 0)
            d = self.angum.api("backups-list")
            items = d.get("backups", []) if d.get("ok") else []
            if 0 <= idx < len(items):
                it = items[idx]
                if os.path.isfile(it["path"]) and int(it.get("size_bytes", 0)) <= MAX_TG_FILE_BYTES:
                    r = self.tg.send_document(chat_id, it["path"], caption=f"💾 {html.escape(it['name'])}", reply_markup=self.ephemeral_kb())
                    self.track_ephemeral(chat_id, r)
                else:
                    r = self.tg.send_message(chat_id, "⚠️ Файл превышает 50 МБ или не найден.", reply_markup=self.ephemeral_kb())
                    self.track_ephemeral(chat_id, r)
        elif data.startswith("bkp:del:"):
            idx = int(data.split(":", 2)[2] or 0)
            d = self.angum.api("backups-list")
            items = d.get("backups", []) if d.get("ok") else []
            if 0 <= idx < len(items):
                self.angum.api("backup-delete", items[idx]["name"])
            txt, kb = self.render_backups_list_menu()
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data == "bkp:delallq":
            kb = {"inline_keyboard": [[{"text": "🗑 Да, удалить ВСЕ архивы", "callback_data": "bkp:delall"}], [{"text": "⬅️ Отмена", "callback_data": "bkp:list"}]]}
            self.tg.edit_message(chat_id, msg_id, "⚠️ Удалить <b>все</b> архивы резервных копий на VPS?", reply_markup=kb)
        elif data == "bkp:delall":
            self.angum.api("backup-delete", "all")
            txt, kb = self.render_backups_list_menu()
            self.tg.edit_message(chat_id, msg_id, f"✅ Все архивы удалены.\n\n{txt}", reply_markup=kb)

        # ---------- Admin & Owner: Restart Services ----------
        elif data == "rst:menu":
            rst_rows = [
                [{"text": "🔄 Все службы", "callback_data": "rst:go:all"}],
                [{"text": "AmneziaWG", "callback_data": "rst:go:awg"},
                 {"text": "NaiveProxy", "callback_data": "rst:go:naive"}],
                [{"text": "Xray (XHTTP)", "callback_data": "rst:go:xray"},
                 {"text": "Sing-box", "callback_data": "rst:go:singbox"}],
            ]
            if self._is_openflux_installed():
                rst_rows.append([{"text": "OpenFlux", "callback_data": "rst:go:openflux"}])
            rst_rows.append([{"text": "⬅️ Обслуживание", "callback_data": "mnt:menu"}])
            kb = {"inline_keyboard": rst_rows}
            self.tg.edit_message(chat_id, msg_id, "🔁 <b>Перезапуск служб</b>\nВыберите компонент:", reply_markup=kb)
        elif data.startswith("rst:go:"):
            tgt = data.split(":", 2)[2]
            self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Перезапуск: <code>{html.escape(tgt)}</code>...</i>")
            res = self.angum.api("restart", tgt)
            if res.get("ok"):
                msg_t = f"✅ Перезапуск <code>{html.escape(tgt)}</code> выполнен!"
            else:
                msg_t = f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>"
            self.tg.edit_message(chat_id, msg_id, msg_t, reply_markup={"inline_keyboard": []})

        # ---------- Owner: Admin Management ----------
        elif data == "adm:menu":
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data == "adm:inv":
            tok = f"adm_{secrets.token_hex(6)}"
            with self._lock:
                self.cfg["invites"][tok] = {
                    "role": "admin",
                    "created_by": uid,
                    "expires_at": int(time.time()) + 600,
                }
                b_user = self.cfg.get("bot_username", "")
                self.save_config()
            link = f"https://t.me/{b_user}?start={tok}" if b_user else f"/start {tok}"
            r = self.tg.send_message(
                chat_id,
                f"🛡 <b>Одноразовая ссылка-приглашение администратора</b>\n"
                f"(действует 10 минут):\n\n<code>{html.escape(link)}</code>\n\n"
                f"Перешлите эту ссылку человеку — после нажатия Start он автоматически получит права администратора.",
                reply_markup=self.ephemeral_kb(),
            )
            self.track_ephemeral(chat_id, r)
        elif data == "adm:addid":
            with self._lock:
                self.states[uid] = {"step": "add_admin_id", "data": {}}
            self.tg.edit_message(
                chat_id, msg_id,
                "✏️ Введите числовой <b>Telegram ID</b> нового администратора (или /cancel):",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "adm:menu"}]]},
            )
        elif data == "adm:delm":
            with self._lock:
                owner_id = self.cfg.get("owner_id", 0)
                meta = dict(self.cfg.get("admin_meta", {}))
                admins = list(self.cfg.get("admins", []))
            kb = []
            for aid in admins:
                if aid == owner_id:
                    continue
                nm = (meta.get(str(aid)) or {}).get("name") or str(aid)
                kb.append([{"text": f"❌ {nm} ({aid})", "callback_data": f"adm:del:{aid}"}])
            kb.append([{"text": "⬅️ Назад", "callback_data": "adm:menu"}])
            self.tg.edit_message(chat_id, msg_id, "❌ Выберите администратора для удаления:", reply_markup={"inline_keyboard": kb})
        elif data.startswith("adm:del:"):
            del_id = int(data.split(":", 2)[2])
            with self._lock:
                if del_id != self.cfg.get("owner_id", 0):
                    self.cfg["admins"] = [a for a in self.cfg.get("admins", []) if a != del_id]
                    self.cfg.get("admin_meta", {}).pop(str(del_id), None)
                    self.save_config()
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, f"✅ Администратор <code>{del_id}</code> удалён.\n\n{txt}", reply_markup=kb)
        elif data == "adm:notif":
            with self._lock:
                self.cfg["notifications"] = not bool(self.cfg.get("notifications", True))
                self.save_config()
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

    def _apply_routing_draft(self, uid: int, chat_id: int, msg_id: int) -> None:
        st = self._load_rt_draft(uid)
        if not st.get("ok"):
            return
        self.tg.edit_message(chat_id, msg_id, "⏳ <i>Применение схемы маршрутизации Sing-box...</i>")
        with self._lock:
            main_csv = ",".join(sorted(st["main"]))
            sites_csv = ",".join(sorted(st["sites"]))
        res = self.angum.api("routing-set", main_csv, sites_csv, timeout=90)
        if not res.get("ok"):
            self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Конструктор", "callback_data": "rt:show"}]]})
            return
        txt, kb = self.render_routing_constructor(uid, fresh_data=res)
        self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

    def _send_client_qr(self, chat_id: int, c_name: str, qtype: str) -> None:
        res = self.angum.api("client-info", c_name)
        if not res.get("ok"):
            r = self.tg.send_message(chat_id, "❌ Клиент не найден.", reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r)
            return
        c = res["client"]
        payload = ""
        title = ""
        if qtype == "sub":
            payload = c.get("sub_url") or ""
            title = f"🔗 <b>Единая подписка</b> — <code>{html.escape(c_name)}</code>"
        elif qtype == "naive":
            payload = c.get("naive_uri") or ""
            title = f"🌐 <b>NaiveProxy</b> — <code>{html.escape(c_name)}</code>"
        elif qtype == "xray":
            payload = c.get("xray_direct_uri") or ""
            title = f"🛰 <b>Xray VLESS XHTTP</b> — <code>{html.escape(c_name)}</code>"
        elif qtype == "xray_cdn":
            payload = c.get("xray_cdn_uri") or ""
            title = f"☁️ <b>Xray VLESS XHTTP (CDN)</b> — <code>{html.escape(c_name)}</code>"
        elif qtype == "awg_vpn":
            payload = c.get("awg_vpn_uri") or ""
            title = f"🟣 <b>AmneziaVPN</b> — <code>{html.escape(c_name)}</code>"
        elif qtype == "openflux":
            payload = c.get("openflux_uri") or ""
            title = f"⚡ <b>OpenFlux</b> — <code>{html.escape(c_name)}</code>"

        if not payload:
            r = self.tg.send_message(
                chat_id,
                f"⚠️ Ссылка ({html.escape(qtype)}) отсутствует у клиента <code>{html.escape(c_name)}</code>.",
                reply_markup=self.ephemeral_kb(),
            )
            self.track_ephemeral(chat_id, r)
            return

        full_msg = f"{title}\n\n<code>{html.escape(payload)}</code>"
        png = self.angum.make_qr_png(payload)

        if not png:
            r = self.tg.send_message(chat_id, full_msg, reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r)
            return

        # Universal Telegram photo caption limit check (1024 chars) for ALL protocols (XHTTP, AmneziaVPN, etc.)
        if len(full_msg) <= 1000:
            r = self.tg.send_photo_bytes(
                chat_id,
                png,
                caption=full_msg,
                filename=f"{c_name}_{qtype}.png",
                reply_markup=self.ephemeral_kb(),
            )
            self.track_ephemeral(chat_id, r)
        else:
            r_qr = self.tg.send_photo_bytes(
                chat_id,
                png,
                caption=title,
                filename=f"{c_name}_{qtype}.png",
                reply_markup=self.ephemeral_kb(),
            )
            self.track_ephemeral(chat_id, r_qr)
            r_txt = self.tg.send_message(chat_id, full_msg, reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r_txt)

    def _safe_handle_update(self, upd: dict) -> None:
        try:
            self.handle_update(upd)
        except Exception as e:
            sys.stderr.write(f"[ERROR] handle_update failed: {e}\n")

    def run_forever(self) -> int:
        if not self.cfg.get("token"):
            sys.stderr.write("ERROR: No bot token configured.\n")
            return 1

        def _stop(_sig, _frame):
            self.running = False

        signal.signal(signal.SIGTERM, _stop)
        signal.signal(signal.SIGINT, _stop)

        self.tg.delete_webhook()
        try:
            self.tg.set_my_commands([{"command": "start", "description": "Главное меню"}])
            self.tg.set_chat_menu_button({"type": "commands"})
        except Exception:
            pass

        last_guides_sync = 0.0
        guides_cache_dir = os.path.join(os.path.dirname(self.config_path) or "/opt/angum", "guides")
        guides_stamp = os.path.join(guides_cache_dir, ".last_bg_sync")
        if os.path.isfile(guides_stamp):
            try:
                last_guides_sync = float(open(guides_stamp).read().strip() or 0)
            except Exception:
                last_guides_sync = 0.0

        def _bg_sync_guides():
            if not sync_guides_from_github:
                return
            try:
                sync_guides_from_github(guides_cache_dir)
                os.makedirs(guides_cache_dir, exist_ok=True)
                with open(guides_stamp, "w", encoding="utf-8") as sf:
                    sf.write(str(int(time.time())))
            except Exception:
                pass

        offset = 0
        backoff = 2
        last_cache_prune = time.time()
        with ThreadPoolExecutor(max_workers=6, thread_name_prefix="angum-bot") as pool:
            while self.running:
                now_m = time.time()
                if (now_m - last_cache_prune) >= 3600:
                    last_cache_prune = now_m
                    self._prune_runtime_caches(int(now_m))
                if sync_guides_from_github and (now_m - last_guides_sync) >= 259200:
                    last_guides_sync = now_m
                    pool.submit(_bg_sync_guides)
                res = self.tg.get_updates(offset=offset, timeout=25)
                if not res.get("ok"):
                    time.sleep(backoff)
                    backoff = min(30, backoff * 2)
                    continue
                backoff = 2
                for upd in res.get("result", []):
                    offset = upd["update_id"] + 1
                    pool.submit(self._safe_handle_update, upd)
        return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Angum Telegram Bot")
    parser.add_argument("--config", default=DEFAULT_CONFIG)
    parser.add_argument("--angum-bin", default=DEFAULT_ANGUM_BIN)
    parser.add_argument("--pair", action="store_true")
    parser.add_argument("--token", default="")
    parser.add_argument("--mode", choices=["owner", "admin"], default="owner")
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--run", action="store_true")
    parser.add_argument("--notify", default="")
    parser.add_argument("--send-offsite-backup", default="")
    parser.add_argument("--orig-name", default="")
    parser.add_argument("--add-admin", default="")
    parser.add_argument("--name", default="")
    parser.add_argument("--remove-admin", default="")
    parser.add_argument("--list-admins", action="store_true")
    args = parser.parse_args()

    if args.pair:
        return run_pairing(args.config, args.token, mode=args.mode, timeout_sec=args.timeout)

    if args.notify:
        return run_notify(args.config, args.notify)

    if args.send_offsite_backup:
        return run_send_offsite_backup(args.config, args.send_offsite_backup, args.orig_name)

    if args.add_admin:
        if not args.add_admin.isdigit():
            sys.stderr.write("ERROR: Telegram ID must be numeric.\n")
            return 1
        cfg = load_bot_config(args.config)
        aid = int(args.add_admin)
        if not cfg.get("owner_id"):
            cfg["owner_id"] = aid
        if aid not in cfg["admins"]:
            cfg["admins"].append(aid)
        cfg["admin_meta"][str(aid)] = {
            "name": args.name or f"Admin {aid}",
            "username": "",
            "role": "owner" if aid == cfg["owner_id"] else "admin",
            "added_at": int(time.time()),
        }
        save_bot_config(args.config, cfg)
        print(f"OK: added admin {aid}")
        return 0

    if args.remove_admin:
        if not args.remove_admin.isdigit():
            sys.stderr.write("ERROR: Telegram ID must be numeric.\n")
            return 1
        cfg = load_bot_config(args.config)
        aid = int(args.remove_admin)
        if aid == cfg.get("owner_id"):
            sys.stderr.write("ERROR: Cannot remove Owner from admins.\n")
            return 1
        if aid not in cfg["admins"]:
            sys.stderr.write("ERROR: Admin ID not found.\n")
            return 1
        cfg["admins"] = [x for x in cfg["admins"] if x != aid]
        cfg.get("admin_meta", {}).pop(str(aid), None)
        save_bot_config(args.config, cfg)
        print(f"OK: removed admin {aid}")
        return 0

    if args.list_admins:
        if not os.path.exists(args.config):
            return 0
        cfg = load_bot_config(args.config)
        owner_id = cfg.get("owner_id", 0)
        meta = cfg.get("admin_meta", {})
        for aid in cfg.get("admins", []):
            m = meta.get(str(aid), {})
            role = "OWNER" if aid == owner_id else "ADMIN"
            nm = m.get("name") or f"User {aid}"
            un = f"@{m['username']}" if m.get("username") else "-"
            print(f"{aid}|{role}|{nm}|{un}")
        return 0

    if args.run:
        bot = AngumBot(args.config, angum_bin=args.angum_bin)
        return bot.run_forever()

    parser.print_help()
    return 1


if __name__ == "__main__":
    sys.exit(main())
