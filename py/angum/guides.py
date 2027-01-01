#!/usr/bin/env python3
"""
User VPN Guides loader & GitHub synchronizer (Android, iOS, Windows, macOS, Linux).
Fetches Markdown guides from `https://raw.githubusercontent.com/<ANGUM_REPO>/<branch>/guides/`
into local cache `/opt/angum/guides/` with offline fallback to bundled `${ANGUM_ROOT}/guides/`,
and renders clean Telegram HTML.
"""

import html
import os
import re
import tempfile
import time
import urllib.request

DEFAULT_REPO = "Cloudsvin/angum"
PLATFORMS = (
    ("android", "🤖 Android (Throne / Incy)", "android.md"),
    ("ios",     "🍎 iPhone / iOS (Karing / Incy)", "ios.md"),
    ("windows", "🪟 Windows (Throne)", "windows.md"),
    ("macos",   "🍏 macOS (Throne)", "macos.md"),
    ("linux",   "🐧 Linux (Throne)", "linux.md"),
)
PLATFORM_MAP = {k: (lbl, fn) for k, lbl, fn in PLATFORMS}


def detect_angum_repo() -> str:
    env_repo = (os.environ.get("ANGUM_REPO") or "").strip()
    if env_repo and "YOUR_GITHUB_USER" not in env_repo:
        return env_repo
    repo_conf = "/etc/angum-repo.conf"
    if os.path.isfile(repo_conf):
        try:
            with open(repo_conf, "r", encoding="utf-8", errors="ignore") as f:
                for ln in f:
                    s = ln.strip()
                    if s.startswith("ANGUM_REPO="):
                        val = s.split("=", 1)[1].strip().strip('"').strip("'")
                        if val and "YOUR_GITHUB_USER" not in val:
                            return val
        except OSError:
            pass
    return DEFAULT_REPO


def _atomic_write(path: str, text: str) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    fd, tmp_p = tempfile.mkstemp(dir=parent, prefix=".guide.tmp.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp_p, 0o644)
        os.replace(tmp_p, path)
    except Exception:
        try:
            os.unlink(tmp_p)
        except OSError:
            pass
        raise


def sync_guides_from_github(
    dst_dir: str,
    repo: str = "",
    branch: str = "main",
    base_url: str = "",
    timeout: int = 8,
) -> dict:
    """Download all platform guide markdown files from GitHub into dst_dir."""
    repo = (repo or detect_angum_repo()).strip().strip("/")
    base = (base_url.rstrip("/") if base_url else f"https://raw.githubusercontent.com/{repo}/{branch}/guides")
    os.makedirs(dst_dir, exist_ok=True)
    updated = []
    errors = []

    for plat, _, fn in PLATFORMS:
        url = f"{base}/{fn}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "Angum-Bot/4.10.5"})
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", errors="replace").strip()
            if raw and len(raw) >= 20:
                _atomic_write(os.path.join(dst_dir, fn), raw + "\n")
                updated.append(plat)
        except Exception as e:
            errors.append(f"{plat}: {e}")

    return {"ok": len(updated) > 0, "updated": updated, "errors": errors, "source": base}


def load_guide_markdown(
    platform: str,
    cache_dir: str = "/opt/angum/guides",
    bundled_dir: str = "",
    max_age_sec: int = 259200,
    allow_remote: bool = True,
) -> tuple:
    """Return (markdown_text, source_label) for the requested platform."""
    if platform not in PLATFORM_MAP:
        return "", "unknown"
    _, fn = PLATFORM_MAP[platform]
    cache_p = os.path.join(cache_dir, fn) if cache_dir else ""

    need_fetch = allow_remote and bool(cache_p)
    if need_fetch and os.path.isfile(cache_p):
        try:
            if (time.time() - os.path.getmtime(cache_p)) < max_age_sec:
                need_fetch = False
        except OSError:
            pass

    if need_fetch:
        repo = detect_angum_repo().strip().strip("/")
        url = f"https://raw.githubusercontent.com/{repo}/main/guides/{fn}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "Angum-Bot/4.10.5"})
            with urllib.request.urlopen(req, timeout=5) as resp:
                raw = resp.read().decode("utf-8", errors="replace").strip()
            if raw and len(raw) >= 20:
                _atomic_write(cache_p, raw + "\n")
                return raw, "github"
        except Exception:
            pass

    if cache_p and os.path.isfile(cache_p):
        try:
            txt = open(cache_p, "r", encoding="utf-8", errors="ignore").read().strip()
            if txt:
                return txt, "cache"
        except OSError:
            pass

    if not bundled_dir:
        bundled_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "guides")
    bun_p = os.path.join(bundled_dir, fn)
    if os.path.isfile(bun_p):
        try:
            txt = open(bun_p, "r", encoding="utf-8", errors="ignore").read().strip()
            if txt:
                return txt, "bundled"
        except OSError:
            pass

    return "", "missing"


def markdown_to_telegram_html(md_text: str) -> str:
    """Safely convert simple guide Markdown (#, ##, **bold**, *italic*, `code`, lists) to Telegram HTML."""
    out_lines = []
    for raw_ln in (md_text or "").splitlines():
        ln = raw_ln.rstrip()
        if not ln:
            out_lines.append("")
            continue
        esc = html.escape(ln)

        code_slots = []
        def _save_code(m):
            code_slots.append(f"<code>{m.group(1)}</code>")
            return f"\x00CODE{len(code_slots) - 1}\x00"
        esc = re.sub(r"`([^`]+)`", _save_code, esc)

        if esc.startswith("# "):
            esc = f"<b>{esc[2:].strip()}</b>"
        elif esc.startswith("## "):
            esc = f"\n<b>{esc[3:].strip()}</b>"
        elif esc.startswith("### "):
            esc = f"<b>{esc[4:].strip()}</b>"
        else:
            if esc.startswith("- "):
                esc = "• " + esc[2:]
            elif esc.startswith("  - "):
                esc = "  ◦ " + esc[4:]
            esc = re.sub(r"\*\*([^*]+)\*\*", r"<b>\1</b>", esc)
            esc = re.sub(r"(?<!\w)\*([^*]+)\*(?!\w)", r"<i>\1</i>", esc)

        for idx, val in enumerate(code_slots):
            esc = esc.replace(f"\x00CODE{idx}\x00", val)
        out_lines.append(esc)

    res = "\n".join(out_lines).strip()
    res = re.sub(r"\n{3,}", "\n\n", res)
    return res[:3950]
