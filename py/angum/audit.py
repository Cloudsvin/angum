#!/usr/bin/env python3
"""Angum Audit Log (audit.jsonl) helper (v4.10.6)."""

from __future__ import annotations

import argparse
import datetime
import json
import os
import sys
import tempfile
import time

DEFAULT_AUDIT_LOG = "/opt/angum/audit.jsonl"
MAX_AUDIT_ENTRIES = 500

ACTION_LABELS: dict[str, str] = {
    "client_create": "Создан клиент",
    "client_delete": "Удалён клиент",
    "clients_delete_all": "Удалены ВСЕ клиенты",
    "client_pause": "Пауза клиента",
    "client_unpause": "Возобновлён клиент",
    "client_quota": "Изменена квота",
    "client_expire": "Изменён срок",
    "client_bind_link": "Выдана ссылка привязки TG",
    "client_bind": "Привязан Telegram",
    "client_unbind": "Отвязан Telegram",
    "client_reissue_keys": "Перевыпущены все ключи",
    "service_restart": "Перезапуск служб",
    "broadcast_send": "Рассылка / сообщение клиенту",
    "offsite_backup_send": "Оффсайт-бэкап отправлен в TG",
    "offsite_backup_toggle": "Авто-бэкап в TG переключён",
    "offsite_backup_key_rotate": "Сменён ключ оффсайт-бэкапа",
    "admin_add": "Добавлен админ",
    "admin_remove": "Удалён админ",
    "client_support_report": "Запрос помощи от клиента",
    "client_msg_owner": "Сообщение от клиента админу",
    "owner_msg_client": "Ответ админа клиенту",
}


def resolve_audit_path(log_path: str = "") -> str:
    return (log_path or os.environ.get("ANGUM_AUDIT_LOG") or DEFAULT_AUDIT_LOG).strip()


def append_audit(
    actor_id: int | str,
    actor_role: str,
    actor_name: str,
    action: str,
    target: str = "",
    detail: str = "",
    log_path: str = "",
) -> dict:
    p = resolve_audit_path(log_path)
    parent = os.path.dirname(os.path.abspath(p))
    os.makedirs(parent, exist_ok=True)
    entry = {
        "ts": int(time.time()),
        "actor_id": int(actor_id) if str(actor_id).isdigit() else str(actor_id),
        "actor_role": str(actor_role or "system"),
        "actor_name": str(actor_name or "System")[:64],
        "action": str(action or "unknown")[:64],
        "target": str(target or "")[:64],
        "detail": str(detail or "")[:200],
    }

    lines: list[str] = []
    if os.path.isfile(p):
        try:
            with open(p, "r", encoding="utf-8", errors="ignore") as f:
                lines = [ln.strip() for ln in f if ln.strip()]
        except OSError:
            lines = []

    lines.append(json.dumps(entry, ensure_ascii=False, separators=(",", ":")))
    if len(lines) > MAX_AUDIT_ENTRIES:
        lines = lines[-MAX_AUDIT_ENTRIES:]

    try:
        fd, tmp_p = tempfile.mkstemp(dir=parent, prefix=".audit.tmp.")
        with os.fdopen(fd, "w", encoding="utf-8") as tf:
            tf.write("\n".join(lines) + "\n")
        os.chmod(tmp_p, 0o600)
        os.replace(tmp_p, p)
    except OSError:
        pass
    return entry


def read_audit(limit: int = 20, log_path: str = "") -> list[dict]:
    p = resolve_audit_path(log_path)
    if not os.path.isfile(p):
        return []
    entries: list[dict] = []
    try:
        with open(p, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                s = ln.strip()
                if not s:
                    continue
                try:
                    obj = json.loads(s)
                    if isinstance(obj, dict):
                        entries.append(obj)
                except Exception:
                    continue
    except OSError:
        return []
    lim = max(1, min(100, int(limit or 20)))
    return list(reversed(entries[-lim:]))


def fmt_audit_ts(ts: int) -> str:
    try:
        return datetime.datetime.fromtimestamp(int(ts)).strftime("%d.%m %H:%M")
    except Exception:
        return "??.?? ??:??"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Angum Audit Log CLI")
    ap.add_argument("--log", default="")
    ap.add_argument("--limit", type=int, default=20)
    ap.add_argument("--append", action="store_true")
    ap.add_argument("--actor-id", default="0")
    ap.add_argument("--actor-role", default="system")
    ap.add_argument("--actor-name", default="System")
    ap.add_argument("--action", default="")
    ap.add_argument("--target", default="")
    ap.add_argument("--detail", default="")
    args = ap.parse_args(argv)

    if args.append:
        ev = append_audit(
            actor_id=args.actor_id,
            actor_role=args.actor_role,
            actor_name=args.actor_name,
            action=args.action,
            target=args.target,
            detail=args.detail,
            log_path=args.log,
        )
        print(json.dumps({"ok": True, "entry": ev}, ensure_ascii=False))
        return 0

    items = read_audit(limit=args.limit, log_path=args.log)
    print(json.dumps({"ok": True, "entries": items}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
