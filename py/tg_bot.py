#!/usr/bin/env python3
"""
Angum Telegram Bot — Zero-Dependency Python 3 Management Bot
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
MAX_TG_FILE_BYTES = 49 * 1024 * 1024  # 49 MiB
CLIENTS_PER_PAGE = 8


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


def fmt_uptime(sec: int) -> str:
    sec = max(0, int(sec or 0))
    d, rem = divmod(sec, 86400)
    h, rem = divmod(rem, 3600)
    m = rem // 60
    if d > 0:
        return f"{d} дн. {h} ч. {m} м."
    if h > 0:
        return f"{h} ч. {m} м."
    return f"{m} м."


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
        base = (api_base or os.environ.get("ANGUM_TG_API_BASE") or "https://api.telegram.org").rstrip("/")
        self.base_url = f"{base}/bot{self.token}"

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
        return self.call("sendMessage", params)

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
        if not res.get("ok") and "message is not modified" not in str(res.get("description", "")).lower():
            return self.send_message(chat_id, text, reply_markup=reply_markup, parse_mode=parse_mode)
        return res

    def answer_callback(self, cb_id: str, text: str = "", show_alert: bool = False) -> dict:
        params = {"callback_query_id": cb_id}
        if text:
            params["text"] = text[:190]
        if show_alert:
            params["show_alert"] = True
        return self.call("answerCallbackQuery", params, timeout=10)

    def send_document(self, chat_id: int, file_path: str, caption: str = "", filename: str = "") -> dict:
        with open(file_path, "rb") as f:
            raw = f.read()
        fn = filename or os.path.basename(file_path)
        fields = {"chat_id": chat_id, "parse_mode": "HTML"}
        if caption:
            fields["caption"] = caption[:1024]
        return self.call_multipart("sendDocument", fields, "document", fn, raw)

    def send_photo_bytes(self, chat_id: int, png_bytes: bytes, caption: str = "", filename: str = "qr.png") -> dict:
        fields = {"chat_id": chat_id, "parse_mode": "HTML"}
        if caption:
            fields["caption"] = caption[:1024]
        return self.call_multipart("sendPhoto", fields, "photo", filename, png_bytes, content_type="image/png")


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
            return {"ok": False, "error": str(e)}

        out = (p.stdout or "").strip()
        for line in reversed(out.splitlines()):
            s = line.strip()
            if s.startswith("{") and s.endswith("}"):
                try:
                    return json.loads(s)
                except Exception:
                    pass
        err = (p.stderr or out or f"exit code {p.returncode}").strip()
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
        self.states = {}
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

    def get_clients_for_tg_user(self, uid: int) -> list:
        res = self.angum.api("clients")
        if not res.get("ok"):
            return []
        s_uid = str(uid)
        return [c for c in res.get("clients", []) if str(c.get("tg_id", "")) == s_uid]

    def main_menu_kb(self, uid: int) -> dict:
        rows = [
            [{"text": "📊 Статус сервера", "callback_data": "m:status"},
             {"text": "👥 Клиенты", "callback_data": "cl:0"}],
            [{"text": "➕ Создать клиента", "callback_data": "new:start"},
             {"text": "🔀 Маршрутизация", "callback_data": "rt:show"}],
            [{"text": "💾 Бэкап", "callback_data": "bkp:menu"},
             {"text": "🩺 Диагностика", "callback_data": "m:diag"}],
            [{"text": "🔄 Рестарт служб", "callback_data": "rst:menu"},
             {"text": "👑 Админы", "callback_data": "adm:menu"}],
        ]
        return {"inline_keyboard": rows}

    def render_main_text(self, uid: int) -> str:
        role = "Владелец (Owner)" if self.is_owner(uid) else "Администратор"
        return (
            f"🛡 <b>Angum Control Panel</b>\n"
            f"Роль: <i>{role}</i> · Админов: <b>{len(self.cfg.get('admins', []))}</b>\n\n"
            f"Выберите раздел:"
        )

    def render_status_text(self) -> str:
        d = self.angum.api("status")
        if not d.get("ok"):
            return f"❌ Ошибка получения статуса: <code>{html.escape(str(d.get('error', 'unknown')))}</code>"

        p = d.get("protocols", {})
        awg = p.get("awg", {})
        nv = p.get("naive", {})
        of = p.get("openflux", {})
        sb = p.get("singbox", {})
        tr = d.get("traffic_month", {})

        lines = [
            f"📊 <b>Статус сервера</b> (<code>{html.escape(str(d.get('version', '')))}</code>)",
            f"🖥 Хост: <code>{html.escape(str(d.get('hostname', '')))}</code> · Аптайм: {fmt_uptime(d.get('uptime_sec', 0))}",
            f"💽 Диск свободно: <b>{d.get('disk_free_mb', 0)} МБ</b>" + (" · ⚠️ <b>Требуется Reboot</b>" if d.get("reboot_required") else ""),
            "",
        ]
        if awg.get("installed"):
            st = "🟢 Работает" if awg.get("active") else "🔴 Остановлен"
            lines.append(
                f"<b>AmneziaWG 3.1:</b> {st} (<code>{html.escape(str(awg.get('endpoint', '')))}:{awg.get('port', 0)}</code>)\n"
                f"  └ Клиенты: {awg.get('clients_total', 0)} | Онлайн: {awg.get('clients_online', 0)} | Пауза: {awg.get('clients_paused', 0)}"
            )
        if nv.get("installed"):
            st = "🟢 Работает" if nv.get("active") else "🔴 Остановлен"
            lines.append(
                f"<b>NaiveProxy:</b> {st} (<code>{html.escape(str(nv.get('domain', '')))}:{nv.get('port', 443)}</code>)\n"
                f"  └ TLS: {html.escape(str(nv.get('cert_message', '')))} | Клиенты: {nv.get('clients_total', 0)}"
            )
        if of.get("installed"):
            st = "🟢 Работает" if of.get("enabled") and of.get("running_channels", 0) > 0 else ("🟡 Отключен" if not of.get("enabled") else "🔴 Остановлен")
            lines.append(
                f"<b>OpenFlux:</b> {st} (каналов: {of.get('running_channels', 0)}/{of.get('clients_total', 0)})"
            )

        sb_st = "🟢 Активен" if sb.get("active") else "🔴 Остановлен"
        m_pool = "+".join(sb.get("main_pool", [])) or "Kill Switch"
        s_pool = "+".join(sb.get("sites_pool", [])) or "как Основной"
        lines.extend([
            f"<b>Sing-box:</b> {sb_st} (Осн.: <code>{html.escape(m_pool)}</code> | Сайты: <code>{html.escape(s_pool)}</code>)",
            "",
            f"🌍 IP выхода: <code>{html.escape(str(d.get('exit_ip', 'Н/Д')))}</code>",
        ])
        if d.get("sites_exit_ip"):
            lines.append(f"🎯 IP сайтов: <code>{html.escape(str(d.get('sites_exit_ip')))}</code>")
        lines.append(
            f"📈 Трафик (мес): ↓ {fmt_bytes(tr.get('dl_bytes', 0))} | ↑ {fmt_bytes(tr.get('ul_bytes', 0))} | Σ <b>{fmt_bytes(tr.get('total_bytes', 0))}</b>"
        )
        return "\n".join(lines)

    def render_clients_page(self, page: int = 0):
        res = self.angum.api("clients")
        if not res.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "⬅️ Назад", "callback_data": "m:home"}]]
            }
        clients = res.get("clients", [])
        total = len(clients)
        if total == 0:
            return "👥 <b>Клиенты</b>\n\nСписок клиентов пока пуст.", {
                "inline_keyboard": [
                    [{"text": "➕ Создать клиента", "callback_data": "new:start"}],
                    [{"text": "⬅️ В меню", "callback_data": "m:home"}],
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

    def render_routing_view(self):
        rt = self.angum.api("routing-status")
        if not rt.get("ok"):
            return f"❌ Ошибка: <code>{html.escape(str(rt.get('error', '')))}</code>", {
                "inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]
            }
        mp = rt.get("main_pool", [])
        sp = rt.get("sites_pool", [])
        tuns = rt.get("tunnels", {})

        def t_line(key, label):
            info = tuns.get(key, {})
            st = "🟢 ВКЛ" if info.get("active") else "⚪ ВЫКЛ"
            extra = info.get("country") or info.get("profile") or ""
            extra_s = f" ({extra})" if extra else ""
            return f"• <b>{label}:</b> {st}{html.escape(extra_s)}"

        lines = [
            "🔀 <b>Маршрутизация Sing-box</b>\n",
            f"Пул <b>Основной</b>: <code>{'+'.join(mp) or 'Kill Switch'}</code>",
            f"Пул <b>Сайты</b>: <code>{'+'.join(sp) or 'как Основной'}</code>\n",
            t_line("opera", "Opera Proxy"),
            t_line("psiphon", "Psiphon VPN"),
            t_line("warp", "Cloudflare WARP"),
            t_line("wg1", "Внешний WG1"),
            t_line("wg2", "Внешний WG2"),
            "\nБыстрое переключение <b>Основного</b> пула:",
        ]

        kb = []
        active_tuns = [k for k in ("opera", "psiphon", "warp", "wg1", "wg2") if tuns.get(k, {}).get("active")]
        if len(active_tuns) >= 2:
            all_s = ",".join(active_tuns)
            kb.append([{"text": f"⚡ Сплит ({'+'.join(active_tuns)})", "callback_data": f"rt:set:{all_s}"}])
        row = []
        for k in active_tuns:
            mark = "✅ " if mp == [k] else ""
            row.append({"text": f"{mark}{k.upper()}", "callback_data": f"rt:set:{k}"})
            if len(row) == 3:
                kb.append(row)
                row = []
        if row:
            kb.append(row)

        dir_mark = "✅ " if mp == ["direct"] else ""
        kb.append([{"text": f"{dir_mark}⚠️ Direct (Открытый IP)", "callback_data": "rt:set:direct"}])
        kb.append([
            {"text": "🔄 Обновить", "callback_data": "rt:show"},
            {"text": "🏠 Меню", "callback_data": "m:home"},
        ])
        return "\n".join(lines), {"inline_keyboard": kb}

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

        kb = []
        if self.is_owner(uid):
            kb.append([
                {"text": "➕ Пригласить админа (ссылка)", "callback_data": "adm:inv"},
                {"text": "➕ По ID", "callback_data": "adm:addid"},
            ])
            removable = [a for a in admins if a != owner_id]
            if removable:
                kb.append([{"text": "❌ Удалить администратора", "callback_data": "adm:delm"}])
            kb.append([{"text": f"🔔 Уведомления: {'Выключить' if notif_on else 'Включить'}", "callback_data": "adm:notif"}])
        kb.append([{"text": "🏠 Меню", "callback_data": "m:home"}])
        return "\n".join(lines), {"inline_keyboard": kb}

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
            parts = text.split(maxsplit=1)
            if len(parts) == 2 and parts[1].strip():
                if self.handle_invite_token(uid, sender, parts[1].strip()):
                    return

        if self.is_admin(uid):
            if text in ("/start", "/menu"):
                self.states.pop(uid, None)
                self.tg.send_message(uid, self.render_main_text(uid), reply_markup=self.main_menu_kb(uid))
                return
            if text == "/status":
                self.tg.send_message(uid, self.render_status_text(), reply_markup={"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]})
                return
            if text == "/cancel":
                self.states.pop(uid, None)
                self.tg.send_message(uid, "Действие отменено.", reply_markup=self.main_menu_kb(uid))
                return
            if uid in self.states:
                self.handle_admin_state_input(uid, text)
                return
            self.tg.send_message(uid, self.render_main_text(uid), reply_markup=self.main_menu_kb(uid))
            return

        my_clients = self.get_clients_for_tg_user(uid)
        if my_clients:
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

    def handle_admin_state_input(self, uid: int, text: str) -> None:
        st = self.states.pop(uid, {})
        step = st.get("step", "")
        data = st.get("data", {})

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

        if step == "add_admin_id" and self.is_owner(uid):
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

    def handle_callback(self, cb: dict) -> None:
        cb_id = cb.get("id", "")
        sender = cb.get("from") or {}
        uid = int(sender.get("id", 0) or 0)
        msg = cb.get("message") or {}
        chat_id = int((msg.get("chat") or {}).get("id", uid))
        msg_id = int(msg.get("message_id", 0) or 0)
        data = str(cb.get("data", ""))

        if data.startswith("me:"):
            my_clients = {c["name"] for c in self.get_clients_for_tg_user(uid)}
            parts = data.split(":", 2)
            act = parts[1] if len(parts) > 1 else ""
            c_name = parts[2] if len(parts) > 2 else ""
            if act == "home":
                self.tg.answer_callback(cb_id)
                if len(my_clients) == 1:
                    txt, kb = self.render_client_card(next(iter(my_clients)), for_client_self=True)
                    self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
                return
            if c_name not in my_clients:
                self.tg.answer_callback(cb_id, "⛔ Нет доступа к этому профилю", show_alert=True)
                return
            self.tg.answer_callback(cb_id)
            if act == "v":
                txt, kb = self.render_client_card(c_name, for_client_self=True)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "links":
                self.tg.send_message(chat_id, self.render_client_links_text(c_name))
            elif act == "conf":
                self._send_awg_conf(chat_id, c_name)
            elif act == "qr":
                self._send_client_qr(chat_id, c_name, "sub")
            return

        if not self.is_admin(uid):
            self.tg.answer_callback(cb_id, "⛔ Только для администраторов", show_alert=True)
            return

        self.tg.answer_callback(cb_id)
        self.states.pop(uid, None)

        if data == "m:home":
            self.tg.edit_message(chat_id, msg_id, self.render_main_text(uid), reply_markup=self.main_menu_kb(uid))
        elif data == "m:status":
            kb = {"inline_keyboard": [[{"text": "🔄 Обновить", "callback_data": "m:status"}, {"text": "🏠 Меню", "callback_data": "m:home"}]]}
            self.tg.edit_message(chat_id, msg_id, self.render_status_text(), reply_markup=kb)
        elif data == "m:diag":
            self.tg.edit_message(chat_id, msg_id, "🩺 <i>Выполняется диагностика сервера...</i>")
            d = self.angum.api("diag", timeout=120)
            if d.get("ok"):
                iss = d.get("issues", 0)
                hdr = f"🩺 <b>Диагностика завершена</b> — проблем: <b>{iss}</b>\n\n"
                rep = html.escape(str(d.get("report", "")))[:3500]
                text = f"{hdr}<pre>{rep}</pre>"
            else:
                text = f"❌ Ошибка диагностики: <code>{html.escape(str(d.get('error', '')))}</code>"
            kb = {"inline_keyboard": [[{"text": "🔄 Повторить", "callback_data": "m:diag"}, {"text": "🏠 Меню", "callback_data": "m:home"}]]}
            self.tg.edit_message(chat_id, msg_id, text, reply_markup=kb)

        elif data.startswith("cl:"):
            page = int(data.split(":", 1)[1] or 0)
            txt, kb = self.render_clients_page(page)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

        elif data == "new:start":
            self.states[uid] = {"step": "new_client_name", "data": {}}
            self.tg.edit_message(
                chat_id, msg_id,
                "➕ <b>Создание нового клиента</b>\n\nОтправьте имя клиента (латиница, цифры, дефис, до 32 символов) или /cancel:",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "m:home"}]]},
            )
        elif data.startswith("new:q:"):
            _, _, c_name, lim_gb = data.split(":", 3)
            kb = {
                "inline_keyboard": [
                    [{"text": "♾ Бессрочно", "callback_data": f"new:go:{c_name}:{lim_gb}:0"},
                     {"text": "+30 дн.", "callback_data": f"new:go:{c_name}:{lim_gb}:+30d"}],
                    [{"text": "+90 дн.", "callback_data": f"new:go:{c_name}:{lim_gb}:+90d"},
                     {"text": "+365 дн.", "callback_data": f"new:go:{c_name}:{lim_gb}:+365d"}],
                    [{"text": "❌ Отмена", "callback_data": "m:home"}],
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
                    reply_markup={"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]},
                )
                return
            txt, kb = self.render_client_card(c_name)
            self.tg.edit_message(chat_id, msg_id, f"✅ <b>Клиент создан!</b>\n\n{txt}", reply_markup=kb)

        elif data.startswith("c:"):
            parts = data.split(":")
            act = parts[1] if len(parts) > 1 else ""
            c_name = parts[2] if len(parts) > 2 else ""
            if act == "v":
                txt, kb = self.render_client_card(c_name)
                self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
            elif act == "links":
                self.tg.send_message(chat_id, self.render_client_links_text(c_name))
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
                self.tg.send_message(
                    chat_id,
                    f"👤 <b>Одноразовая ссылка привязки клиента <code>{html.escape(c_name)}</code></b>\n"
                    f"(действует 24 часа):\n\n<code>{html.escape(link)}</code>\n\n"
                    f"Отправьте эту ссылку пользователю — после нажатия Start он получит личный кабинет со своими конфигами и уведомлениями.",
                )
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

        elif data == "rt:show":
            txt, kb = self.render_routing_view()
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data.startswith("rt:set:"):
            new_main = data.split(":", 2)[2]
            self.tg.edit_message(chat_id, msg_id, "⏳ <i>Применение маршрутизации Sing-box...</i>")
            rt = self.angum.api("routing-status")
            cur_sites = ",".join(rt.get("sites_pool", [])) if rt.get("ok") else ""
            self.angum.api("routing-set", new_main, cur_sites)
            txt, kb = self.render_routing_view()
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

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
            self.tg.edit_message(chat_id, msg_id, "🔄 <b>Перезапуск служб</b>\nВыберите компонент:", reply_markup=kb)
        elif data.startswith("rst:go:"):
            tgt = data.split(":", 2)[2]
            self.tg.edit_message(chat_id, msg_id, f"⏳ <i>Перезапуск: <code>{html.escape(tgt)}</code>...</i>")
            res = self.angum.api("restart", tgt)
            if res.get("ok"):
                msg_t = f"✅ Перезапуск <code>{html.escape(tgt)}</code> выполнен!"
            else:
                msg_t = f"❌ Ошибка: <code>{html.escape(str(res.get('error', '')))}</code>"
            self.tg.edit_message(chat_id, msg_id, msg_t, reply_markup={"inline_keyboard": [[{"text": "🏠 Меню", "callback_data": "m:home"}]]})

        elif data == "adm:menu":
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)
        elif data == "adm:inv" and self.is_owner(uid):
            tok = f"adm_{secrets.token_hex(6)}"
            self.cfg["invites"][tok] = {
                "role": "admin",
                "created_by": uid,
                "expires_at": int(time.time()) + 600,
            }
            self.save_config()
            b_user = self.cfg.get("bot_username", "")
            link = f"https://t.me/{b_user}?start={tok}" if b_user else f"/start {tok}"
            self.tg.send_message(
                chat_id,
                f"🛡 <b>Одноразовая ссылка-приглашение администратора</b>\n"
                f"(действует 10 минут):\n\n<code>{html.escape(link)}</code>\n\n"
                f"Перешлите эту ссылку человеку — после нажатия Start он автоматически получит права администратора.",
            )
        elif data == "adm:addid" and self.is_owner(uid):
            self.states[uid] = {"step": "add_admin_id", "data": {}}
            self.tg.edit_message(
                chat_id, msg_id,
                "✏️ Введите числовой <b>Telegram ID</b> нового администратора (или /cancel):",
                reply_markup={"inline_keyboard": [[{"text": "❌ Отмена", "callback_data": "adm:menu"}]]},
            )
        elif data == "adm:delm" and self.is_owner(uid):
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
        elif data.startswith("adm:del:") and self.is_owner(uid):
            del_id = int(data.split(":", 2)[2])
            if del_id != self.cfg.get("owner_id", 0):
                self.cfg["admins"] = [a for a in self.cfg.get("admins", []) if a != del_id]
                self.cfg.get("admin_meta", {}).pop(str(del_id), None)
                self.save_config()
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, f"✅ Администратор <code>{del_id}</code> удалён.\n\n{txt}", reply_markup=kb)
        elif data == "adm:notif" and self.is_owner(uid):
            self.cfg["notifications"] = not bool(self.cfg.get("notifications", True))
            self.save_config()
            txt, kb = self.render_admins_view(uid)
            self.tg.edit_message(chat_id, msg_id, txt, reply_markup=kb)

    def _send_awg_conf(self, chat_id: int, c_name: str) -> None:
        res = self.angum.api("client-info", c_name)
        if not res.get("ok"):
            self.tg.send_message(chat_id, "❌ Конфигурация не найдена.")
            return
        conf_p = res["client"].get("awg_conf_path", "")
        if conf_p and os.path.isfile(conf_p):
            self.tg.send_document(chat_id, conf_p, caption=f"📄 Конфигурация AmneziaWG 3.1 для <b>{html.escape(c_name)}</b>", filename=f"{c_name}.conf")
        else:
            self.tg.send_message(chat_id, "⚠️ У клиента нет файла AmneziaWG (.conf).")

    def _send_client_qr(self, chat_id: int, c_name: str, qtype: str) -> None:
        res = self.angum.api("client-info", c_name)
        if not res.get("ok"):
            self.tg.send_message(chat_id, "❌ Клиент не найден.")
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
            self.tg.send_message(chat_id, f"⚠️ Данные для QR ({html.escape(qtype)}) отсутствуют у клиента <code>{html.escape(c_name)}</code>.")
            return
        png = self.angum.make_qr_png(payload)
        if not png:
            self.tg.send_message(chat_id, f"⚠️ Не удалось сгенерировать QR (проверьте qrencode).\n<code>{html.escape(payload)}</code>")
            return
        self.tg.send_photo_bytes(chat_id, png, caption=cap, filename=f"{c_name}_{qtype}.png")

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
