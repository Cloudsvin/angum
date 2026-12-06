#!/usr/bin/env python3
"""
Angum Telegram Bot — Zero-Dependency Python 3 Management Bot (v4.8.1)
Modes:
  --pair --token <TOKEN> [--mode owner|admin] [--timeout 180] [--config /opt/angum/bot.json]
  --run [--config /opt/angum/bot.json]
  --notify '<JSON_EVENT>' [--config /opt/angum/bot.json]
  --add-admin <TG_ID> [--name "..."] [--config /opt/angum/bot.json]
  --remove-admin <TG_ID> [--config /opt/angum/bot.json]
  --list-admins [--config /opt/angum/bot.json]
"""

import argparse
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
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

DEFAULT_CONFIG = "/opt/angum/bot.json"
DEFAULT_ANGUM_BIN = "/usr/local/bin/angum"
DEFAULT_CLIENT_META = "/opt/angum/client_meta.json"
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

    def download_file(self, file_id: str, dst_path: str, timeout: int = 60) -> bool:
        info = self.call("getFile", {"file_id": file_id}, timeout=15)
        if not info.get("ok"):
            return False
        fpath = (info.get("result") or {}).get("file_path", "")
        if not fpath:
            return False
        url = f"{self.api_root}/file/bot{self.token}/{fpath}"
        try:
            with urllib.request.urlopen(url, timeout=timeout) as resp:
                data = resp.read()
            with open(dst_path, "wb") as wf:
                wf.write(data)
            return True
        except Exception:
            return False


class AngumBridge:
    def __init__(self, angum_bin: str = ""):
        self.angum_bin = angum_bin or os.environ.get("ANGUM_BIN") or DEFAULT_ANGUM_BIN

    def api(self, *args: str, timeout: int = 90) -> dict:
        cmd = [self.angum_bin, "api", *args]
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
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
            parts = text.split()
            cmd0 = parts[0].split("@")[0].lower() if parts else ""
            matched = False
            if cmd0 == "/start" and (len(parts) == 1 or parts[1].upper() == code):
                matched = True
            elif text.upper() == code:
                matched = True

            if not matched:
                tg.send_message(
                    uid,
                    "⏳ Бот ожидает подтверждения из консоли сервера.\n"
                    "Нажмите /start, перейдите по ссылке из терминала или отправьте 6-значный код.",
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

    admin_msg = ""
    client_msg = ""
    if ev_type == "client_auto_paused":
        reason_ru = "исчерпана месячная квота трафика" if detail == "quota" else (
            "истёк срок действия" if detail == "expired" else detail
        )
        admin_msg = f"⚠️ <b>Авто-пауза клиента</b>\nКлиент: <code>{html.escape(target)}</code>\nПричина: {html.escape(reason_ru)}"
        client_msg = f"⏸ <b>Доступ приостановлен</b>\nПрофиль: <code>{html.escape(target)}</code>\nПричина: {html.escape(reason_ru)}."
    elif ev_type == "client_auto_resumed":
        admin_msg = f"✅ <b>Авто-возобновление клиента</b>\nКлиент: <code>{html.escape(target)}</code>\nПричина: новый расчётный месяц (квота сброшена)"
        client_msg = f"▶️ <b>Доступ возобновлён!</b>\nПрофиль <code>{html.escape(target)}</code> снова активен (квота на новый месяц сброшена)."
    elif ev_type == "angum_updated":
        admin_msg = f"🚀 <b>Angum обновлён</b>\nНовая версия: <code>{html.escape(target)}</code> ({html.escape(detail)})"
    else:
        admin_msg = f"ℹ️ <b>Событие Angum</b>: <code>{html.escape(ev_type)}</code> ({html.escape(target)} {html.escape(detail)})"

    for adm_id in cfg.get("admins", []):
        tg.send_message(int(adm_id), admin_msg)

    if client_msg and target:
        meta_path = os.environ.get("ANGUM_CLIENT_META") or DEFAULT_CLIENT_META
        if os.path.exists(meta_path):
            try:
                with open(meta_path, "r", encoding="utf-8") as mf:
                    c_meta = json.load(mf).get("clients", {}).get(target, {})
                tg_id_str = str(c_meta.get("tg_id", "") or "").strip()
                if tg_id_str.isdigit():
                    c_uid = int(tg_id_str)
                    if c_uid not in cfg.get("admins", []):
                        tg.send_message(c_uid, client_msg)
            except Exception:
                pass
    return 0


class AngumBot:
    def __init__(self, config_path: str, angum_bin: str = ""):
        self.config_path = config_path
        self.cfg_mtime = 0.0
        self.cfg = load_bot_config(config_path)
        self.reload_config(force=True)
        self.tg = TelegramAPI(self.cfg["token"])
        self.angum = AngumBridge(angum_bin)
        self.states = {}          # uid -> {"step": str, "data": dict}
        self.ephemeral_msgs = {}  # chat_id -> [msg_id, ...]
        self.rt_drafts = {}       # uid -> {"main": set, "sites": set, "saved_main": set, "saved_sites": set, "data": dict}
        self.running = True

    def reload_config(self, force: bool = False) -> None:
        if not os.path.exists(self.config_path):
            return
        mt = os.path.getmtime(self.config_path)
        if force or mt != self.cfg_mtime:
            self.cfg = load_bot_config(self.config_path)
            self.cfg_mtime = mt

    def save_config(self) -> None:
        save_bot_config(self.config_path, self.cfg)
        self.cfg_mtime = os.path.getmtime(self.config_path)

    def is_owner(self, uid: int) -> bool:
        return bool(self.cfg.get("owner_id") and int(uid) == int(self.cfg["owner_id"]))

    def is_admin(self, uid: int) -> bool:
        return int(uid) in self.cfg.get("admins", [])

    def prune_invites(self) -> None:
        now_ts = int(time.time())
        invs = self.cfg.get("invites", {})
        stale = [k for k, v in invs.items() if int(v.get("expires_at", 0) or 0) < now_ts]
        if stale:
            for k in stale:
                invs.pop(k, None)
            self.save_config()

    # ---------- Ephemeral Message Cleanup (Bug 1 Fix) ----------

    def ephemeral_kb(self) -> dict:
        return {"inline_keyboard": [[{"text": "✖️ Закрыть", "callback_data": "ep:del"}]]}

    def track_ephemeral(self, chat_id: int, resp: dict) -> None:
        if isinstance(resp, dict) and resp.get("ok"):
            mid = (resp.get("result") or {}).get("message_id")
            if mid:
                self.ephemeral_msgs.setdefault(int(chat_id), []).append(int(mid))

    def clear_ephemeral(self, chat_id: int) -> None:
        mids = self.ephemeral_msgs.pop(int(chat_id), [])
        for mid in mids:
            try:
                self.tg.delete_message(chat_id, mid)
            except Exception:
                pass

    def get_clients_for_tg_user(self, uid: int) -> list:
        res = self.angum.api("clients")
        if not res.get("ok"):
            return []
        s_uid = str(uid)
        return [c for c in res.get("clients", []) if str(c.get("tg_id", "")) == s_uid]

    # ---------- Main Panel (/start & Home) ----------

    def main_menu_kb(self, uid: int) -> dict:
        if self.is_owner(uid):
            rows = [
                [{"text": "👥 Клиенты", "callback_data": "cl:0"},
                 {"text": "🔄 Обновить", "callback_data": "m:home"}],
                [{"text": "⚙️ Настройки AmneziaWG 3.1", "callback_data": "awg:menu"}],
                [{"text": "🌐 Настройки NaiveProxy и заглушки", "callback_data": "nv:menu"}],
                [{"text": "🔀 Маршрутизация (Sing-box)", "callback_data": "rt:show"}],
                [{"text": "💾 Бэкап", "callback_data": "bkp:menu"},
                 {"text": "🩺 Диагностика", "callback_data": "m:diag"},
                 {"text": "🔁 Рестарт", "callback_data": "rst:menu"}],
                [{"text": "👑 Админы", "callback_data": "adm:menu"}],
            ]
        else:
            rows = [
                [{"text": "👥 Клиенты", "callback_data": "cl:0"},
                 {"text": "🔄 Обновить", "callback_data": "m:home"}],
                [{"text": "🔁 Рестарт", "callback_data": "rst:menu"}],
            ]
        return {"inline_keyboard": rows}

    def render_main_text(self, uid: int) -> str:
        d = self.angum.api("status")
        if not d.get("ok"):
            err = strip_ansi(str(d.get("error", "неизвестная ошибка")))
            return (
                f"🛡 <b>Angum Control Panel</b>\n\n"
                f"⚠️ Не удалось получить статус сервера:\n<code>{html.escape(err)}</code>"
            )

        ver = html.escape(str(d.get("version") or "v4.8.1"))
        p = d.get("protocols", {})
        awg = p.get("awg", {})
        nv = p.get("naive", {})
        tr = d.get("traffic_month", {})

        if not awg.get("installed"):
            awg_s = "⚪ Не установлен"
        elif awg.get("active"):
            awg_s = "🟢 Работает"
        else:
            awg_s = "🔴 Остановлен"

        if not nv.get("installed"):
            nv_s = "⚪ Не установлен"
        else:
            nv_state = "🟢 Работает" if nv.get("active") else "🔴 Остановлен"
            dec_state = "🟢 Работает" if nv.get("decoy_active") else "🔴 Остановлена"
            nv_s = f"{nv_state} | Заглушка: {dec_state}"

        ip1 = strip_ansi(str(d.get("exit_ip") or "Н/Д"))
        ip2_raw = strip_ansi(str(d.get("sites_exit_ip") or ""))
        ip2 = ip2_raw if ip2_raw else "как IP 1"

        tot_clients = d.get("clients_unique_total")
        if tot_clients is None:
            tot_clients = max(int(awg.get("clients_total", 0) or 0), int(nv.get("clients_total", 0) or 0))

        lines = [
            f"🛡 <b>Angum Control Panel</b> (<code>{ver}</code>)\n",
            f"<b>AWG:</b> {awg_s}",
            f"<b>Naive:</b> {nv_s}\n",
            f"<b>IP 1:</b> <code>{html.escape(ip1)}</code>",
            f"<b>IP 2:</b> <code>{html.escape(ip2)}</code>",
            f"<b>Трафик (мес):</b> ↓ {fmt_bytes(tr.get('dl_bytes', 0))} | ↑ {fmt_bytes(tr.get('ul_bytes', 0))} | Σ <b>{fmt_bytes(tr.get('total_bytes', 0))}</b>",
            f"<b>Клиенты:</b> <b>{int(tot_clients)}</b>",
        ]
        return "\n".join(lines)

    # ---------- Clients ----------

    def render_clients_page(self, page: int = 0):
        res = self.angum.api("clients")
        if not res.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(strip_ansi(str(res.get('error', ''))))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "m:home"}]]
            }
        clients = res.get("clients", [])
        total = len(clients)
        if total == 0:
            return "👥 <b>Клиенты</b>\n\nСписок клиентов пока пуст.", {
                "inline_keyboard": [
                    [{"text": "➕ Создать клиента", "callback_data": "new:start"}],
                    [{"text": "🏠 Меню", "callback_data": "m:home"}],
                ]
            }

        max_page = max(0, (total - 1) // CLIENTS_PER_PAGE)
        page = max(0, min(page, max_page))
        chunk = clients[page * CLIENTS_PER_PAGE : (page + 1) * CLIENTS_PER_PAGE]

        online_cnt = sum(1 for c in clients if c.get("online"))
        paused_cnt = sum(1 for c in clients if c.get("paused"))
        text = (
            f"👥 <b>Клиенты</b> (всего: <b>{total}</b> | 🟢 онлайн: <b>{online_cnt}</b> | ⏸ пауза: <b>{paused_cnt}</b>)\n"
            f"Страница {page + 1}/{max_page + 1}:"
        )

        kb = []
        row = []
        for c in chunk:
            icon = "⏸" if c.get("paused") else ("🟢" if c.get("online") else "⚪")
            tr_tot = fmt_bytes(c.get("traffic", {}).get("total_bytes", 0))
            btn = {"text": f"{icon} {c['name']} ({tr_tot})", "callback_data": f"c:v:{c['name']}"}
            row.append(btn)
            if len(row) == 2:
                kb.append(row)
                row = []
        if row:
            kb.append(row)

        nav = []
        if page > 0:
            nav.append({"text": "◀️ Назад", "callback_data": f"cl:{page - 1}"})
        if page < max_page:
            nav.append({"text": "Вперёд ▶️", "callback_data": f"cl:{page + 1}"})
        if nav:
            kb.append(nav)

        kb.append([
            {"text": "➕ Создать", "callback_data": "new:start"},
            {"text": "🔄 Обновить", "callback_data": f"cl:{page}"},
            {"text": "🏠 Меню", "callback_data": "m:home"},
        ])
        return text, {"inline_keyboard": kb}

    def render_client_card(self, name: str, for_client_self: bool = False):
        res = self.angum.api("client-info", name)
        if not res.get("ok"):
            return f"❌ Клиент <code>{html.escape(name)}</code> не найден.", {
                "inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "cl:0" if not for_client_self else "me:home"}]]
            }
        c = res["client"]
        tr = c.get("traffic", {})
        pr = c.get("protocols", {})
        protos = [lbl for k, lbl in (("awg", "AWG 3.1"), ("naive", "NaiveProxy"), ("openflux", "OpenFlux")) if pr.get(k)]

        st_str = "⏸ На паузе" if c.get("paused") else "🟢 Активен"
        if c.get("paused") and c.get("auto_paused_reason"):
            st_str += f" ({c['auto_paused_reason']})"

        lim_gb = float(c.get("limit_gb", 0) or 0)
        lim_str = f"{lim_gb:g} GiB / мес" if lim_gb > 0 else "Безлимит"
        exp_str = c.get("expire_date") or "Бессрочно"

        lines = [
            f"👤 <b>Клиент:</b> <code>{html.escape(name)}</code>",
            f"Статус: <b>{st_str}</b> · {fmt_last_seen(c.get('last_seen', 0), c.get('online', False))}",
            f"Протоколы: <code>{', '.join(protos) or 'нет'}</code>",
            f"Лимит: <b>{lim_str}</b> · Срок: <b>{exp_str}</b>",
            f"Трафик (мес): ↓ {fmt_bytes(tr.get('dl_bytes', 0))} | ↑ {fmt_bytes(tr.get('ul_bytes', 0))} | Σ <b>{fmt_bytes(tr.get('total_bytes', 0))}</b>",
        ]
        if not for_client_self:
            if c.get("tg_id"):
                lines.append(f"Привязан TG ID: <code>{html.escape(str(c['tg_id']))}</code>")
            if c.get("note"):
                lines.append(f"Заметка: <i>{html.escape(str(c['note']))}</i>")

        if for_client_self:
            kb = [
                [{"text": "🔗 Ссылки и подписка", "callback_data": f"me:links:{name}"},
                 {"text": "📱 QR-код", "callback_data": f"me:qr:{name}"}],
            ]
            if c.get("awg_conf_path"):
                kb.append([{"text": "📄 Скачать .conf (AmneziaWG)", "callback_data": f"me:conf:{name}"}])
            kb.append([{"text": "🔄 Обновить", "callback_data": f"me:v:{name}"}])
            return "\n".join(lines), {"inline_keyboard": kb}

        pause_btn = (
            {"text": "▶️ Возобновить", "callback_data": f"c:unpause:{name}"}
            if c.get("paused")
            else {"text": "⏸ Пауза", "callback_data": f"c:pause:{name}"}
        )
        kb = [
            [{"text": "🔗 Ссылки", "callback_data": f"c:links:{name}"},
             {"text": "📱 QR-коды", "callback_data": f"c:qrm:{name}"}],
        ]
        if c.get("awg_conf_path"):
            kb[0].append({"text": "📄 .conf", "callback_data": f"c:conf:{name}"})

        kb.extend([
            [pause_btn,
             {"text": "📊 Квота", "callback_data": f"c:qm:{name}"},
             {"text": "📅 Срок", "callback_data": f"c:em:{name}"}],
            [{"text": "👤 Привязать TG", "callback_data": f"c:bind:{name}"},
             {"text": "🔑 Новый токен", "callback_data": f"c:rot:{name}"}],
            [{"text": "🗑 Удалить", "callback_data": f"c:delq:{name}"},
             {"text": "⬅️ К списку", "callback_data": "cl:0"}],
        ])
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_client_links_text(self, name: str) -> str:
        res = self.angum.api("client-info", name)
        if not res.get("ok"):
            return f"❌ Клиент <code>{html.escape(name)}</code> не найден."
        c = res["client"]
        lines = [f"🔗 <b>Ссылки подключения — {html.escape(name)}</b>\n"]
        if c.get("sub_url"):
            lines.append(f"<b>Единая подписка (Karing / Throne / NekoBox):</b>\n<code>{html.escape(c['sub_url'])}</code>\n")
        if c.get("portal_url"):
            lines.append(f"<b>Веб-карточка:</b>\n<code>{html.escape(c['portal_url'])}</code>\n")
        if c.get("naive_uri"):
            lines.append(f"<b>NaiveProxy:</b>\n<code>{html.escape(c['naive_uri'])}</code>\n")
        if c.get("awg_vpn_uri"):
            lines.append(f"<b>AmneziaVPN (vpn://):</b>\n<code>{html.escape(c['awg_vpn_uri'])}</code>\n")
        if c.get("openflux_uri"):
            lines.append(f"<b>OpenFlux:</b>\n<code>{html.escape(c['openflux_uri'])}</code>\n")
        return "\n".join(lines)

    # ---------- Owner: AmneziaWG 3.1 Settings (TUI Mirror) ----------

    def render_awg_menu(self, data: dict = None):
        d = data or self.angum.api("awg-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]
            }
        if not d.get("installed"):
            return (
                "⚙️ <b>Настройки AmneziaWG 3.1</b>\n\n"
                "Статус: ⚪ <b>Не установлен</b>\n"
                "Установить протокол можно через SSH-консоль (<code>angum</code>).",
                {"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]},
            )
        st = "🟢 РАБОТАЕТ" if d.get("active") else "🔴 ОСТАНОВЛЕН"
        cps = "Заданы (I1–I5)" if d.get("cps_set") else "Не используются"
        lines = [
            "⚙️ <b>Настройки AmneziaWG 3.1</b>\n",
            f"Статус AWG: <b>{st}</b>",
            f"Endpoint: <code>{html.escape(str(d.get('endpoint', '')))}:{d.get('port', 0)}</code>",
            f"Подсеть: <code>{html.escape(str(d.get('subnet', '')))}</code> | DNS: <code>{html.escape(str(d.get('dns', '')))}</code>",
            f"S1–S4: <code>{d.get('s1')}, {d.get('s2')}, {d.get('s3')}, {d.get('s4')}</code>",
            f"Junk: <code>Jc={d.get('jc')}, Jmin={d.get('jmin')}, Jmax={d.get('jmax')}</code>",
            f"Сигнатуры CPS: <b>{cps}</b>",
        ]
        toggle_btn = (
            {"text": "⏹ Остановить AWG", "callback_data": "awg:tog:stop"}
            if d.get("active")
            else {"text": "▶️ Запустить AWG", "callback_data": "awg:tog:start"}
        )
        kb = [
            [{"text": "🎛 Обфускация, тайминги и сигнатуры (I1–I5)", "callback_data": "awg:obf"}],
            [{"text": "🔌 Изменить UDP-порт", "callback_data": "awg:port"},
             {"text": "🌍 Изменить Endpoint", "callback_data": "awg:ep"}],
            [{"text": "🔄 Перезапустить AWG", "callback_data": "awg:tog:restart"}, toggle_btn],
            [{"text": "⬆️ Обновить модуль ядра и утилиты AWG 3.1", "callback_data": "awg:upd"}],
            [{"text": "🗑 Удалить AmneziaWG 3.1", "callback_data": "awg:unq"}],
            [{"text": "🏠 Меню", "callback_data": "m:home"}],
        ]
        return "\n".join(lines), {"inline_keyboard": kb}

    def render_awg_obf_menu(self, d: dict = None):
        d = d or self.angum.api("awg-info")
        cps = "Заданы (I1–I5)" if d.get("cps_set") else "Не используются"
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
            f"Что сделать с существующими клиентами?"
        )
        kb = {
            "inline_keyboard": [
                [{"text": "✅ Обновить у всех клиентов (Рекомендуется)", "callback_data": "awg:sync:update"}],
                [{"text": "🗑 Удалить всех клиентов", "callback_data": "awg:sync:delete_all"}],
                [{"text": "Оставить без изменений", "callback_data": "awg:sync:keep"}],
            ]
        }
        return txt, kb

    # ---------- Owner: NaiveProxy & Decoy Settings (TUI Mirror) ----------

    def render_naive_menu(self, data: dict = None):
        d = data or self.angum.api("naive-info")
        if not d.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(d.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]
            }
        if not d.get("installed"):
            return (
                "🌐 <b>Настройки NaiveProxy и заглушки Nginx</b>\n\n"
                "Статус: ⚪ <b>Не установлен</b>\n"
                "Установить протокол можно через SSH-консоль (<code>angum</code>).",
                {"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]},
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
            [{"text": "🏠 Меню", "callback_data": "m:home"}],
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
                [{"text": "📦 Загрузить свой сайт (.zip / .tar.gz)", "callback_data": "nv:darc"}],
                [{"text": "🐙 Клонировать сайт из Git (URL)", "callback_data": "nv:dgit"}],
                [{"text": "🔁 Проксировать внешний сайт (Reverse Proxy)", "callback_data": "nv:dprx"}],
                [{"text": "⬅️ Назад", "callback_data": "nv:menu"}],
            ]
        }
        return txt, kb

    # ---------- Owner: Routing Constructor Sing-box (TUI Mirror, NO engineering) ----------

    def _load_rt_draft(self, uid: int, fresh_data: dict = None) -> dict:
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
            return f"❌ Ошибка: <code>{html.escape(str(st.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]
            }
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
            {"text": "↩️ Сброс", "callback_data": "rt:reset"},
            {"text": "🎯 Сайты", "callback_data": "st:menu"},
            {"text": "🏠 Меню",  "callback_data": "m:home"},
        ])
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
        for dm in doms[:20]:
            row.append({"text": f"❌ {dm}", "callback_data": f"st:ddel:{dm[:48]}"})
            if len(row) == 2:
                kb.append(row)
                row = []
        if row:
            kb.append(row)
        kb.append([{"text": "➕ Добавить домен", "callback_data": "st:dadd"}])
        kb.append([{"text": "⬅️ Назад к категориям", "callback_data": "st:menu"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    # ---------- Owner: Admins ----------

    def render_admins_view(self, uid: int):
        self.prune_invites()
        owner_id = self.cfg.get("owner_id", 0)
        admins = self.cfg.get("admins", [])
        meta = self.cfg.get("admin_meta", {})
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
        kb.append([{"text": "🏠 Меню", "callback_data": "m:home"}])
        return "\n".join(lines), {"inline_keyboard": kb}

    # ---------- Invite Redemption (/start <token>) ----------

    def handle_invite_token(self, uid: int, sender: dict, token: str) -> bool:
        self.prune_invites()
        inv = self.cfg.get("invites", {}).get(token)
        if not inv:
            return False

        first_name = " ".join(x for x in (sender.get("first_name"), sender.get("last_name")) if x).strip() or f"User {uid}"
        username = sender.get("username") or ""
        role = inv.get("role", "")

        if role == "admin":
            self.cfg["invites"].pop(token, None)
            if uid not in self.cfg["admins"]:
                self.cfg["admins"].append(uid)
            self.cfg["admin_meta"][str(uid)] = {
                "name": first_name,
                "username": username,
                "role": "owner" if uid == self.cfg.get("owner_id") else "admin",
                "added_at": int(time.time()),
            }
            self.save_config()
            self.tg.send_message(
                uid,
                f"✅ <b>Вы добавлены в администраторы Angum!</b>\n\n{self.render_main_text(uid)}",
                reply_markup=self.main_menu_kb(uid),
            )
            owner_id = self.cfg.get("owner_id", 0)
            if owner_id and owner_id != uid:
                uname_s = f" (@{html.escape(username)})" if username else ""
                self.tg.send_message(
                    owner_id,
                    f"🛡 <b>Новый администратор активировал приглашение:</b>\n"
                    f"{html.escape(first_name)}{uname_s} — <code>{uid}</code>",
                )
            return True

        if role == "client":
            c_name = inv.get("client_name", "")
            self.cfg["invites"].pop(token, None)
            self.save_config()
            if c_name:
                self.angum.api("client-set-meta", c_name, "tg_id", str(uid))
                txt, kb = self.render_client_card(c_name, for_client_self=True)
                self.tg.send_message(uid, f"✅ <b>Профиль привязан к вашему Telegram!</b>\n\n{txt}", reply_markup=kb)
                owner_id = self.cfg.get("owner_id", 0)
                if owner_id and owner_id != uid:
                    self.tg.send_message(
                        owner_id,
                        f"👤 Клиент <code>{html.escape(c_name)}</code> привязал Telegram: "
                        f"{html.escape(first_name)} (<code>{uid}</code>)",
                    )
                return True
        return False

    # ---------- Update Dispatch ----------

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
            self.states.pop(uid, None)
            self.clear_ephemeral(uid)
            parts = text.split(maxsplit=1)
            if len(parts) == 2 and parts[1].strip():
                if self.handle_invite_token(uid, sender, parts[1].strip()):
                    return

        if self.is_admin(uid):
            if text in ("/start", "/menu", "/status"):
                self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                self.tg.send_message(uid, self.render_main_text(uid), reply_markup=self.main_menu_kb(uid))
                return
            if text == "/cancel":
                self.states.pop(uid, None)
                self.clear_ephemeral(uid)
                self.tg.send_message(uid, "Действие отменено.", reply_markup=self.main_menu_kb(uid))
                return
            if uid in self.states:
                self.handle_admin_state_input(uid, msg, text)
                return
            self.clear_ephemeral(uid)
            self.tg.send_message(uid, self.render_main_text(uid), reply_markup=self.main_menu_kb(uid))
            return

        my_clients = self.get_clients_for_tg_user(uid)
        if my_clients:
            self.clear_ephemeral(uid)
            if len(my_clients) == 1:
                txt, kb = self.render_client_card(my_clients[0]["name"], for_client_self=True)
                self.tg.send_message(uid, txt, reply_markup=kb)
            else:
                kb = [[{"text": f"👤 {c['name']}", "callback_data": f"me:v:{c['name']}"}] for c in my_clients]
                self.tg.send_message(uid, "👤 <b>Ваши VPN-профили</b>\nВыберите профиль:", reply_markup={"inline_keyboard": kb})
            return

        self.tg.send_message(
            uid,
            f"⛔ <b>Доступ запрещён.</b>\nВаш Telegram ID: <code>{uid}</code>\n"
            f"Обратитесь к администратору сервера для получения приглашения.",
        )

    def handle_admin_state_input(self, uid: int, msg: dict, text: str) -> None:
        st = self.states.pop(uid, {})
        step = st.get("step", "")
        data = st.get("data", {})

        # Admin & Owner client flows
        if step == "new_client_name":
            clean = re.sub(r"[^a-zA-Z0-9_-]", "", text.replace(" ", "_"))[:32]
            if not clean:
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
            txt, kb = self.render_client_card(c_name)
            self.tg.send_message(uid, f"✅ Квота обновлена!\n\n{txt}", reply_markup=kb)
            return

        if step == "client_expire_custom":
            c_name = data.get("name", "")
            res = self.angum.api("client-expire", c_name, text.strip())
            if not res.get("ok"):
                self.tg.send_message(uid, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>")
                return
            txt, kb = self.render_client_card(c_name)
            self.tg.send_message(uid, f"✅ Срок действия обновлён!\n\n{txt}", reply_markup=kb)
            return

        # All remaining interactive inputs are Owner-only
        if not self.is_owner(uid):
            self.tg.send_message(uid, "⛔ Только для Владельца (Owner).")
            return

        if step == "add_admin_id":
            raw_id = text.strip()
            if not raw_id.isdigit():
                self.tg.send_message(uid, "❌ Telegram ID должен состоять только из цифр.")
                return
            new_aid = int(raw_id)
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

        if step == "awg_obf_manual":
            parts = text.strip().split()
            if len(parts) != 7 or not all(p.isdigit() for p in parts):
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
            tmp_file = ""
            src_path = text.strip()
            if doc and doc.get("file_id"):
                fn = os.path.basename(doc.get("file_name") or "decoy.zip")
                tmp_file = os.path.join(tempfile.gettempdir(), f"angum_tg_decoy_{uuid.uuid4().hex}_{fn}")
                if not self.tg.download_file(doc["file_id"], tmp_file):
                    self.tg.send_message(uid, "❌ Не удалось скачать файл из Telegram.")
                    return
                src_path = tmp_file
            if not src_path:
                self.tg.send_message(uid, "❌ Отправьте файл .zip/.tar.gz или укажите путь на сервере.")
                return
            try:
                res = self.angum.api("naive-decoy-archive", src_path, timeout=120)
            finally:
                if tmp_file and os.path.exists(tmp_file):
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

        if step == "wg_add_name":
            slot = data.get("slot", "1")
            clean = re.sub(r"[^a-zA-Z0-9_-]", "", text.replace(" ", "_"))[:32]
            if not clean:
                self.states[uid] = st
                self.tg.send_message(uid, "❌ Некорректное имя профиля (латиница, цифры, дефис). Введите ещё раз или /cancel:")
                return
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

    # ---------- Callback Dispatch ----------

    def handle_callback(self, cb: dict) -> None:
        cb_id = cb.get("id", "")
        sender = cb.get("from") or {}
        uid = int(sender.get("id", 0) or 0)
        msg = cb.get("message") or {}
        chat_id = int((msg.get("chat") or {}).get("id", uid))
        msg_id = int(msg.get("message_id", 0) or 0)
        data = str(cb.get("data", ""))

        # Static header buttons (non-interactive labels)
        if data == "noop":
            self.tg.answer_callback(cb_id)
            return

        # Close single ephemeral message (QR / links / conf)
        if data == "ep:del":
            self.tg.answer_callback(cb_id)
            try:
                self.tg.delete_message(chat_id, msg_id)
            except Exception:
                pass
            if chat_id in self.ephemeral_msgs:
                self.ephemeral_msgs[chat_id] = [m for m in self.ephemeral_msgs[chat_id] if m != msg_id]
            return

        # Client self-service callbacks (me:...)
        if data.startswith("me:"):
            my_clients = {c["name"] for c in self.get_clients_for_tg_user(uid)}
            parts = data.split(":", 2)
            act = parts[1] if len(parts) > 1 else ""
            c_name = parts[2] if len(parts) > 2 else ""
            if act == "home":
                self.tg.answer_callback(cb_id)
                self.clear_ephemeral(chat_id)
                if len(my_clients) == 1:
                    txt, kb = self.render_client_card(next(iter(my_clients)), for_client_self=True)
                    self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
                return
            if c_name not in my_clients:
                self.tg.answer_callback(cb_id, "⛔ Нет доступа к этому профилю", show_alert=True)
                return
            self.tg.answer_callback(cb_id)
            if act == "v":
                self.clear_ephemeral(chat_id)
                txt, kb = self.render_client_card(c_name, for_client_self=True)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "links":
                self.clear_ephemeral(chat_id)
                r = self.tg.send_message(chat_id, self.render_client_links_text(c_name), reply_markup=self.ephemeral_kb())
                self.track_ephemeral(chat_id, r)
            elif act == "conf":
                self.clear_ephemeral(chat_id)
                self._send_awg_conf(chat_id, c_name)
            elif act == "qr":
                self.clear_ephemeral(chat_id)
                self._send_client_qr(chat_id, c_name, "sub")
            return

        # Admin check
        if not self.is_admin(uid):
            self.tg.answer_callback(cb_id, "⛔ Только для администраторов", show_alert=True)
            return

        # Strict Owner-only ACL for restricted prefixes
        owner_only_prefixes = ("awg:", "nv:", "rt:", "tun:", "st:", "bkp:", "adm:")
        if data == "m:diag" or data.startswith(owner_only_prefixes):
            if not self.is_owner(uid):
                self.tg.answer_callback(cb_id, "⛔ Доступно только Владельцу (Owner)", show_alert=True)
                return

        # Channel status/ping popup on blue channel buttons
        if data.startswith("rt:info:"):
            ch_key = data.split(":", 2)[2]
            self.tg.answer_callback(cb_id, self.format_channel_popup(uid, ch_key), show_alert=True)
            return

        self.tg.answer_callback(cb_id)
        self.states.pop(uid, None)
        # Auto-delete any previous QR / links / conf messages on navigation/refresh
        self.clear_ephemeral(chat_id)

        # Home & Diag
        if data in ("m:home", "m:status"):
            self.rt_drafts.pop(uid, None)
            self.tg.edit_message(chat_id, msg_id, self.render_main_text(uid), reply_markup=self.main_menu_kb(uid))
        elif data == "m:diag":
            self.tg.edit_message(chat_id, msg_id, "🩺 <i>Выполняется диагностика сервера...</i>")
            d = self.angum.api("diag", timeout=120)
            if d.get("ok"):
                iss = d.get("issues", 0)
                hdr = f"🩺 <b>Диагностика завершена</b> — проблем: <b>{iss}</b>\n\n"
                rep = html.escape(strip_ansi(str(d.get("report", ""))))[:3500]
                text = f"{hdr}<pre>{rep}</pre>"
            else:
                text = f"❌ Ошибка диагностики: <code>{html.escape(str(d.get('error', '')))}</code>"
            kb = {"inline_keyboard": [[{"text": "🔄 Повторить", "callback_data": "m:diag"}, {"text": "🏠 Меню", "callback_data": "m:home"}]]}
            self.tg.edit_message(chat_id, msg_id, text, reply_markup=kb)

        # Clients pagination
        elif data.startswith("cl:"):
            page = int(data.split(":", 1)[1] or 0)
            txt, kb = self.render_clients_page(page)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        # Create client wizard (reachable from inside Clients menu)
        elif data == "new:start":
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
            txt, kb = self.render_client_card(c_name)
            self.tg.edit_message(chat_id, msg_id, f"✅ <b>Клиент создан!</b>\n\n{txt}", reply_markup=kb)

        # Single client actions
        elif data.startswith("c:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            c_name = parts[2] if len(parts) > 2 else ""
            if act == "v":
                txt, kb = self.render_client_card(c_name)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "links":
                r = self.tg.send_message(chat_id, self.render_client_links_text(c_name), reply_markup=self.ephemeral_kb())
                self.track_ephemeral(chat_id, r)
            elif act == "conf":
                self._send_awg_conf(chat_id, c_name)
            elif act == "qrm":
                kb = {
                    "inline_keyboard": [
                        [{"text": "🔗 Подписка", "callback_data": f"c:qr:{c_name}:sub"},
                         {"text": "📄 AWG .conf", "callback_data": f"c:qr:{c_name}:awg_conf"}],
                        [{"text": "🟣 AmneziaVPN (vpn://)", "callback_data": f"c:qr:{c_name}:awg_vpn"},
                         {"text": "🌐 NaiveProxy", "callback_data": f"c:qr:{c_name}:naive"}],
                        [{"text": "⚡ OpenFlux", "callback_data": f"c:qr:{c_name}:openflux"},
                         {"text": "⬅️ Назад", "callback_data": f"c:v:{c_name}"}],
                    ]
                }
                self.tg.edit_message(chat_id, msg_id, f"📱 <b>QR-коды для <code>{html.escape(c_name)}</code></b>\nВыберите тип:", reply_markup=kb)
            elif act == "qr":
                qtype = parts[3] if len(parts) > 3 else "sub"
                self._send_client_qr(chat_id, c_name, qtype)
            elif act == "pause":
                self.angum.api("client-pause", c_name)
                txt, kb = self.render_client_card(c_name)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "unpause":
                self.angum.api("client-unpause", c_name)
                txt, kb = self.render_client_card(c_name)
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
                txt, kb = self.render_client_card(c_name)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "qc":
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
                txt, kb = self.render_client_card(c_name)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "ec":
                self.states[uid] = {"step": "client_expire_custom", "data": {"name": c_name}}
                self.tg.edit_message(chat_id, msg_id, f"✏️ Введите дату для <code>{html.escape(c_name)}</code> (<code>ГГГГ-ММ-ДД</code>, <code>+60d</code> или <code>0</code>):")
            elif act == "rot":
                self.angum.api("client-rotate-sub", c_name)
                txt, kb = self.render_client_card(c_name)
                self.tg.edit_message(chat_id, msg_id, f"🔑 <b>Токен подписки обновлён!</b>\n\n{txt}", reply_markup=kb)
            elif act == "bind":
                tok = f"cli_{secrets.token_hex(6)}"
                self.cfg["invites"][tok] = {
                    "role": "client",
                    "client_name": c_name,
                    "created_by": uid,
                    "expires_at": int(time.time()) + 86400,
                }
                self.save_config()
                b_user = self.cfg.get("bot_username", "")
                link = f"https://t.me/{b_user}?start={tok}" if b_user else f"/start {tok}"
                r = self.tg.send_message(
                    chat_id,
                    f"👤 <b>Одноразовая ссылка привязки клиента <code>{html.escape(c_name)}</code></b>\n"
                    f"(действует 24 часа):\n\n<code>{html.escape(link)}</code>",
                    reply_markup=self.ephemeral_kb(),
                )
                self.track_ephemeral(chat_id, r)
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
                txt, kb = self.render_clients_page(0)
                self.tg.edit_message(chat_id, msg_id, f"✅ Клиент <code>{html.escape(c_name)}</code> удалён.\n\n{txt}", reply_markup=kb)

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
            elif act == "obfr":
                self.tg.edit_message(chat_id, msg_id, "⏳ <i>Генерация и проверка новых параметров через ядро AWG 3.1...</i>")
                res = self.angum.api("awg-obf-random")
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "awg:obf"}]]})
                    return
                txt, kb = self.render_awg_sync_prompt("✅ <b>Новые случайные параметры применены!</b>")
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "obfm":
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
                self.states[uid] = {"step": "awg_endpoint", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "🌍 Введите новый внешний IP-адрес или домен (Endpoint) для клиентских конфигов (или /cancel):",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "awg:menu"}]]},
                )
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
                self.tg.edit_message(chat_id, msg_id, f"✅ AmneziaWG 3.1 удалён.\n\n{self.render_main_text(uid)}", reply_markup=self.main_menu_kb(uid))

        # ---------- Owner: NaiveProxy & Decoy ----------
        elif data.startswith("nv:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            if act == "menu":
                txt, kb = self.render_naive_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "dom":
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
                self.states[uid] = {"step": "nv_decoy_archive", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "📦 Отправьте архив сайта (<code>.zip</code> или <code>.tar.gz</code>) файлом прямо сюда в чат или напишите путь к папке/архиву на VPS (или /cancel):",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "nv:dec"}]]},
                )
            elif act == "dgit":
                self.states[uid] = {"step": "nv_decoy_git", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "🐙 Введите HTTPS-ссылку на Git-репозиторий статического сайта (например <code>https://github.com/user/site.git</code>) или /cancel:",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "nv:dec"}]]},
                )
            elif act == "dprx":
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
                self.tg.edit_message(chat_id, msg_id, f"✅ NaiveProxy удалён.\n\n{self.render_main_text(uid)}", reply_markup=self.main_menu_kb(uid))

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
                    st["main"] = set(st["saved_main"])
                    st["sites"] = set(st["saved_sites"])
                txt, kb = self.render_routing_constructor(uid)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act in ("tm", "ts"):
                key = parts[2] if len(parts) > 2 else ""
                st = self._load_rt_draft(uid)
                if st.get("ok") and key:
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

        # ---------- Owner: Tunnels Management (Countries / WG Profiles) ----------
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
                self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "opoff":
                res = self.angum.api("tunnel-opera", "off")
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
                self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "psioff":
                res = self.angum.api("tunnel-psiphon", "off")
                self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "warp":
                d = self.angum.api("routing-status")
                is_on = bool(((d.get("tunnels") or {}).get("warp") or {}).get("active")) if d.get("ok") else False
                kb = [
                    [{"text": "▶️ Включить / Обновить WARP", "callback_data": "tun:warpa:on"}],
                    [{"text": "🔎 Подобрать лучший Endpoint (warpscout)", "callback_data": "tun:warpa:reprobe"}],
                ]
                if is_on:
                    kb.append([{"text": "🛑 Отключить WARP", "callback_data": "tun:warpa:off"}])
                kb.append([{"text": "⬅️ Туннели", "callback_data": "tun:menu"}])
                self.tg.edit_message(chat_id, msg_id, f"☁️ <b>Cloudflare WARP</b> — статус: <b>{'🟢 ВКЛ' if is_on else '⚪ ВЫКЛ'}</b>", reply_markup={"inline_keyboard": kb})
            elif act == "warpa":
                w_act = parts[2] if len(parts) > 2 else "on"
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Выполнение WARP ({html.escape(w_act)})...</i>")
                res = self.angum.api("tunnel-warp", w_act, timeout=180)
                self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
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
            elif act == "wga":
                slot, nm = parts[2], parts[3]
                self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Активация профиля <code>{html.escape(nm)}</code> в WG{slot}...</i>")
                res = self.angum.api("tunnel-wg", slot, "activate", nm, timeout=90)
                self.rt_drafts.pop(uid, None)
                if not res.get("ok"):
                    self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": f"tun:wg:{slot}"}]]})
                    return
                txt, kb = self.render_tunnels_menu(res)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "wgd":
                slot, nm = parts[2], parts[3]
                res = self.angum.api("tunnel-wg", slot, "delete", nm)
                self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, f"✅ Профиль <code>{html.escape(nm)}</code> удалён.\n\n{txt}", reply_markup=kb)
            elif act == "wgoff":
                slot = parts[2]
                res = self.angum.api("tunnel-wg", slot, "off")
                self.rt_drafts.pop(uid, None)
                txt, kb = self.render_tunnels_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "wgadd":
                slot = parts[2]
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
                    self.rt_drafts.pop(uid, None)
                    txt, kb = self.render_sites_menu(res if res.get("ok") else None)
                    self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "doms":
                txt, kb = self.render_sites_domains_menu()
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "dadd":
                self.states[uid] = {"step": "sites_domain_add", "data": {}}
                self.tg.edit_message(
                    chat_id, msg_id,
                    "➕ Введите домен для пула «Сайты» (например <code>rezka.ag</code>) или /cancel:",
                    reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "st:doms"}]]},
                )
            elif act == "ddel":
                res = self.angum.api("sites-domain-del", arg)
                self.rt_drafts.pop(uid, None)
                txt, kb = self.render_sites_domains_menu(res if res.get("ok") else None)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        # ---------- Owner: Backups ----------
        elif data == "bkp:menu":
            kb = {
                "inline_keyboard": [
                    [{"text": "📦 Полный бэкап (сервер + клиенты)", "callback_data": "bkp:go:full"}],
                    [{"text": "🌐 Сеть + клиенты", "callback_data": "bkp:go:net"}],
                    [{"text": "👥 Только клиенты", "callback_data": "bkp:go:clients"}],
                    [{"text": "🏠 Меню", "callback_data": "m:home"}],
                ]
            }
            self.tg.edit_message(chat_id, msg_id, "💾 <b>Резервное копирование</b>\nВыберите тип бэкапа (архив придёт файлом в чат):", reply_markup=kb)
        elif data.startswith("bkp:go:"):
            btype = data.split(":", 2)[2]
            self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Создание бэкапа ({html.escape(btype)})...</i>")
            res = self.angum.api("backup", btype, timeout=180)
            if not res.get("ok"):
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"❌ Ошибка бэкапа: <code>{html.escape(str(res.get('error', '')))}</code>",
                    reply_markup={"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]},
                )
                return
            b_path = res.get("path", "")
            b_sz = int(res.get("size_bytes", 0) or 0)
            if b_path and os.path.isfile(b_path) and b_sz <= MAX_TG_FILE_BYTES:
                self.tg.send_document(chat_id, b_path, caption=f"💾 Бэкап <b>{html.escape(btype)}</b> ({fmt_bytes(b_sz)})")
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"✅ Бэкап создан и отправлен!\nПуть на VPS: <code>{html.escape(b_path)}</code>",
                    reply_markup={"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]},
                )
            else:
                self.tg.edit_message(
                    chat_id, msg_id,
                    f"✅ Бэкап создан ({fmt_bytes(b_sz)}), но превышает лимит Telegram (50 МБ).\nПуть на VPS: <code>{html.escape(b_path)}</code>",
                    reply_markup={"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]},
                )

        # ---------- Admin & Owner: Restart Services ----------
        elif data == "rst:menu":
            kb = {
                "inline_keyboard": [
                    [{"text": "🔄 Все службы", "callback_data": "rst:go:all"}],
                    [{"text": "AmneziaWG", "callback_data": "rst:go:awg"},
                     {"text": "NaiveProxy", "callback_data": "rst:go:naive"}],
                    [{"text": "Sing-box", "callback_data": "rst:go:singbox"},
                     {"text": "OpenFlux", "callback_data": "rst:go:openflux"}],
                    [{"text": "🏠 Меню", "callback_data": "m:home"}],
                ]
            }
            self.tg.edit_message(chat_id, msg_id, "🔁 <b>Перезапуск служб</b>\nВыберите компонент:", reply_markup=kb)
        elif data.startswith("rst:go:"):
            tgt = data.split(":", 2)[2]
            self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Перезапуск: <code>{html.escape(tgt)}</code>...</i>")
            res = self.angum.api("restart", tgt)
            if res.get("ok"):
                msg_t = f"✅ Перезапуск <code>{html.escape(tgt)}</code> выполнен!"
            else:
                msg_t = f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>"
            self.tg.edit_message(chat_id, msg_id, msg_t, reply_markup={"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]})

        # ---------- Owner: Admin Management ----------
        elif data == "adm:menu":
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data == "adm:inv":
            tok = f"adm_{secrets.token_hex(6)}"
            self.cfg["invites"][tok] = {
                "role": "admin",
                "created_by": uid,
                "expires_at": int(time.time()) + 600,
            }
            self.save_config()
            b_user = self.cfg.get("bot_username", "")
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
            self.states[uid] = {"step": "add_admin_id", "data": {}}
            self.tg.edit_message(
                chat_id, msg_id,
                "✏️ Введите числовой <b>Telegram ID</b> нового администратора (или /cancel):",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "adm:menu"}]]},
            )
        elif data == "adm:delm":
            owner_id = self.cfg.get("owner_id", 0)
            meta = self.cfg.get("admin_meta", {})
            kb = []
            for aid in self.cfg.get("admins", []):
                if aid == owner_id:
                    continue
                nm = (meta.get(str(aid)) or {}).get("name") or str(aid)
                kb.append([{"text": f"❌ {nm} ({aid})", "callback_data": f"adm:del:{aid}"}])
            kb.append([{"text": "⬅️ Назад", "callback_data": "adm:menu"}])
            self.tg.edit_message(chat_id, msg_id, "❌ Выберите администратора для удаления:", reply_markup={"inline_keyboard": kb})
        elif data.startswith("adm:del:"):
            del_id = int(data.split(":", 2)[2])
            if del_id != self.cfg.get("owner_id", 0):
                self.cfg["admins"] = [a for a in self.cfg.get("admins", []) if a != del_id]
                self.cfg.get("admin_meta", {}).pop(str(del_id), None)
                self.save_config()
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, f"✅ Администратор <code>{del_id}</code> удалён.\n\n{txt}", reply_markup=kb)
        elif data == "adm:notif":
            self.cfg["notifications"] = not bool(self.cfg.get("notifications", True))
            self.save_config()
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

    def _apply_routing_draft(self, uid: int, chat_id: int, msg_id: int) -> None:
        st = self._load_rt_draft(uid)
        if not st.get("ok"):
            return
        self.tg.edit_message(chat_id, msg_id, "⏳ <i>Применение схемы маршрутизации Sing-box...</i>")
        main_csv = ",".join(sorted(st["main"]))
        sites_csv = ",".join(sorted(st["sites"]))
        res = self.angum.api("routing-set", main_csv, sites_csv, timeout=90)
        if not res.get("ok"):
            self.tg.edit_message(chat_id, msg_id, f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", reply_markup={"inline_keyboard": [[{"text": "⬅️ Конструктор", "callback_data": "rt:show"}]]})
            return
        txt, kb = self.render_routing_constructor(uid, fresh_data=res)
        self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

    def _send_awg_conf(self, chat_id: int, c_name: str) -> None:
        res = self.angum.api("client-info", c_name)
        if not res.get("ok"):
            r = self.tg.send_message(chat_id, "❌ Конфигурация не найдена.", reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r)
            return
        conf_p = res["client"].get("awg_conf_path", "")
        if conf_p and os.path.isfile(conf_p):
            r = self.tg.send_document(
                chat_id, conf_p,
                caption=f"📄 Конфигурация AmneziaWG 3.1 для <b>{html.escape(c_name)}</b>",
                filename=f"{c_name}.conf",
                reply_markup=self.ephemeral_kb(),
            )
            self.track_ephemeral(chat_id, r)
        else:
            r = self.tg.send_message(chat_id, "⚠️ У клиента нет файла AmneziaWG (.conf).", reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r)

    def _send_client_qr(self, chat_id: int, c_name: str, qtype: str) -> None:
        res = self.angum.api("client-info", c_name)
        if not res.get("ok"):
            r = self.tg.send_message(chat_id, "❌ Клиент не найден.", reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r)
            return
        c = res["client"]
        payload = ""
        cap = ""
        if qtype == "sub":
            payload = c.get("sub_url") or c.get("naive_uri") or c.get("awg_vpn_uri") or ""
            cap = f"📱 Единая подписка — <b>{html.escape(c_name)}</b>"
        elif qtype == "awg_vpn":
            payload = c.get("awg_vpn_uri") or ""
            cap = f"📱 AmneziaVPN (vpn://) — <b>{html.escape(c_name)}</b>"
        elif qtype == "awg_conf":
            cp = c.get("awg_conf_path", "")
            if cp and os.path.isfile(cp):
                payload = open(cp, "r", encoding="utf-8", errors="ignore").read()
            cap = f"📱 AmneziaWG (.conf) — <b>{html.escape(c_name)}</b>"
        elif qtype == "naive":
            payload = c.get("naive_uri") or ""
            cap = f"📱 NaiveProxy — <b>{html.escape(c_name)}</b>"
        elif qtype == "openflux":
            payload = c.get("openflux_uri") or ""
            cap = f"📱 OpenFlux — <b>{html.escape(c_name)}</b>"

        if not payload:
            r = self.tg.send_message(chat_id, f"⚠️ Данные для QR ({html.escape(qtype)}) отсутствуют у клиента <code>{html.escape(c_name)}</code>.", reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r)
            return
        png = self.angum.make_qr_png(payload)
        if not png:
            r = self.tg.send_message(chat_id, f"⚠️ Не удалось сгенерировать QR (проверьте qrencode).\n<code>{html.escape(payload)}</code>", reply_markup=self.ephemeral_kb())
            self.track_ephemeral(chat_id, r)
            return
        r = self.tg.send_photo_bytes(chat_id, png, caption=cap, filename=f"{c_name}_{qtype}.png", reply_markup=self.ephemeral_kb())
        self.track_ephemeral(chat_id, r)

    def run_forever(self) -> int:
        if not self.cfg.get("token"):
            sys.stderr.write("ERROR: No bot token configured.\n")
            return 1

        def _stop(_sig, _frame):
            self.running = False

        signal.signal(signal.SIGTERM, _stop)
        signal.signal(signal.SIGINT, _stop)

        self.tg.delete_webhook()
        offset = 0
        backoff = 2
        while self.running:
            res = self.tg.get_updates(offset=offset, timeout=25)
            if not res.get("ok"):
                time.sleep(backoff)
                backoff = min(30, backoff * 2)
                continue
            backoff = 2
            for upd in res.get("result", []):
                offset = upd["update_id"] + 1
                try:
                    self.handle_update(upd)
                except Exception as e:
                    sys.stderr.write(f"[ERROR] handle_update failed: {e}\n")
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
    parser.add_argument("--add-admin", default="")
    parser.add_argument("--name", default="")
    parser.add_argument("--remove-admin", default="")
    parser.add_argument("--list-admins", action="store_true")
    args = parser.parse_args()

    if args.pair:
        return run_pairing(args.config, args.token, mode=args.mode, timeout_sec=args.timeout)

    if args.notify:
        return run_notify(args.config, args.notify)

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
