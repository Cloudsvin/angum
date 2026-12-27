#!/usr/bin/env python3
"""
Client-side routing rules loader & GitHub synchronizer (Throne & Incy).
Fetches JSON rule files from `https://raw.githubusercontent.com/<ANGUM_REPO>/<branch>/client-routing/`
with offline fallback to bundled `${ANGUM_ROOT}/client-routing/`.
"""

import argparse
import json
import os
import sys
import tempfile
import urllib.request

DEFAULT_REPO = "Cloudsvin/angum"
SUPPORTED_CLIENTS = ("throne", "incy")


def _default_rules_for(client: str) -> dict:
    if client == "throne":
        return {
            "schema": 1,
            "client": "throne",
            "rule_set": [],
            "rules": [{"ip_is_private": True, "outbound": "direct"}],
            "final": "proxy",
        }
    return {
        "schema": 1,
        "client": "incy",
        "mode": "bypass_direct",
        "direct_domains": [],
        "proxy_domains": [],
        "block_domains": [],
        "direct_cidrs": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"],
        "proxy_cidrs": [],
        "rules": [],
    }


def _atomic_write_json(path: str, data: dict) -> None:
    d_dir = os.path.dirname(os.path.abspath(path))
    os.makedirs(d_dir, exist_ok=True)
    fd, tmp_p = tempfile.mkstemp(dir=d_dir, prefix=".crules.tmp.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.chmod(tmp_p, 0o600)
        os.replace(tmp_p, path)
    except Exception:
        try:
            os.unlink(tmp_p)
        except OSError:
            pass
        raise


def _fetch_json(url: str, timeout: int = 12) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": "Angum-ClientRouting/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError(f"Expected JSON object from {url}")
    return data


def _safe_rel_path(rel: str) -> str:
    norm = os.path.normpath(rel).replace("\\", "/")
    if norm.startswith("/") or norm.startswith("..") or "/../" in norm:
        raise ValueError(f"Unsafe relative path in manifest: {rel}")
    return norm


def load_client_routing_rules(client: str, local_dir: str = "", bundled_dir: str = "") -> dict:
    """Load routing rules for `throne` or `incy` from synced dir, falling back to bundled dir."""
    rel = f"{client}/rules.json"
    for base in (local_dir, bundled_dir):
        if not base:
            continue
        fp = os.path.join(base, rel)
        if os.path.isfile(fp):
            try:
                with open(fp, "r", encoding="utf-8") as f:
                    data = json.load(f)
                if isinstance(data, dict):
                    return data
            except Exception:
                continue
    return _default_rules_for(client)


def sync_client_routing_from_github(
    repo: str,
    dst_dir: str,
    branch: str = "main",
    base_url: str = "",
    bundled_dir: str = "",
) -> dict:
    """
    Download manifest.json and client rule files from GitHub into dst_dir.
    Falls back to bundled_dir when GitHub is unreachable and dst_dir has no files yet.
    """
    use_base = (base_url or f"https://raw.githubusercontent.com/{repo or DEFAULT_REPO}/{branch}/client-routing").rstrip("/")
    os.makedirs(dst_dir, exist_ok=True)
    os.chmod(dst_dir, 0o700)

    updated = []
    version = ""
    try:
        manifest = _fetch_json(f"{use_base}/manifest.json")
        version = str(manifest.get("version", "") or "")
        clients_cfg = manifest.get("clients")
        if not isinstance(clients_cfg, dict):
            raise ValueError("manifest.json missing 'clients' dict")

        fetched = {}
        for cname in SUPPORTED_CLIENTS:
            entry = clients_cfg.get(cname)
            if not isinstance(entry, dict) or not entry.get("file"):
                continue
            rel = _safe_rel_path(str(entry["file"]))
            rule_obj = _fetch_json(f"{use_base}/{rel}")
            fetched[rel] = rule_obj

        if not fetched:
            raise ValueError("No supported client rules found in manifest.json")

        for rel, rule_obj in fetched.items():
            _atomic_write_json(os.path.join(dst_dir, rel), rule_obj)
            updated.append(rel)
        _atomic_write_json(os.path.join(dst_dir, "manifest.json"), manifest)
        return {"ok": True, "source": use_base, "version": version, "updated": updated}
    except Exception as exc:
        # Seed from bundled directory if local files are missing
        seeded = []
        if bundled_dir and os.path.isdir(bundled_dir):
            for rel in ("manifest.json", "throne/rules.json", "incy/rules.json"):
                src_p = os.path.join(bundled_dir, rel)
                dst_p = os.path.join(dst_dir, rel)
                if os.path.isfile(src_p) and not os.path.isfile(dst_p):
                    with open(src_p, "r", encoding="utf-8") as sf:
                        _atomic_write_json(dst_p, json.load(sf))
                    seeded.append(rel)
        return {
            "ok": False,
            "error": str(exc),
            "source": use_base,
            "seeded_from_bundle": seeded,
        }


def main() -> int:
    parser = argparse.ArgumentParser(description="Angum Client Routing Rules Synchronizer")
    parser.add_argument("--sync", action="store_true")
    parser.add_argument("--repo", default=os.environ.get("ANGUM_REPO", DEFAULT_REPO))
    parser.add_argument("--branch", default=os.environ.get("ANGUM_CLIENT_ROUTING_BRANCH", "main"))
    parser.add_argument("--base-url", default=os.environ.get("ANGUM_CLIENT_ROUTING_BASE", ""))
    parser.add_argument("--dst", required=True)
    parser.add_argument("--bundled", default="")
    args = parser.parse_args()

    if args.sync:
        res = sync_client_routing_from_github(
            repo=args.repo,
            dst_dir=args.dst,
            branch=args.branch,
            base_url=args.base_url,
            bundled_dir=args.bundled,
        )
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    parser.print_help()
    return 1


if __name__ == "__main__":
    sys.exit(main())
