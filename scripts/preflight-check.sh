#!/bin/bash
set -euo pipefail

ROOT_DIR="${1:-.}"
ROOT_DIR="$(cd "$ROOT_DIR" && pwd)"

echo "[1/6] Checking Bash syntax across angum.sh, install.sh, lib/*.sh, scripts/*.sh..."
for f in "$ROOT_DIR/angum.sh" "$ROOT_DIR/install.sh" "$ROOT_DIR"/lib/*.sh "$ROOT_DIR"/scripts/*.sh; do
    [ -f "$f" ] || continue
    bash -n "$f"
done

echo "[2/6] Checking standalone Python modules (py/*.py, py/angum/*.py)..."
for pyf in "$ROOT_DIR"/py/*.py "$ROOT_DIR"/py/angum/*.py; do
    [ -f "$pyf" ] || continue
    python3 -m py_compile "$pyf"
done

echo "[3/6] Checking embedded Python & Bash heredocs in lib/*.sh..."
python3 - "$ROOT_DIR" << 'PY_PREFLIGHT'
import ast, glob, os, re, subprocess, sys, tempfile

root = sys.argv[1]
py_cnt = 0
sh_cnt = 0

for fp in sorted([os.path.join(root, "angum.sh")] + glob.glob(os.path.join(root, "lib", "*.sh"))):
    src = open(fp, "r", encoding="utf-8").read()
    for m in re.finditer(r"<<\s*'(PY_[A-Z0-9_]+)'[^\n]*\n(.*?)\n\1\b", src, re.DOTALL):
        py_cnt += 1
        try:
            ast.parse(m.group(2))
        except SyntaxError as e:
            sys.stderr.write(f"[FAIL] {os.path.basename(fp)} -> {m.group(1)} line {e.lineno}: {e.msg}\n")
            sys.exit(1)
    for m in re.finditer(r"<<\s*'([A-Z0-9_]*EOF)'\n(#!/bin/bash\n.*?)\n\1\b", src, re.DOTALL):
        sh_cnt += 1
        with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as tf:
            tf.write(m.group(2))
            tp = tf.name
        r = subprocess.run(["bash", "-n", tp], capture_output=True, text=True)
        os.unlink(tp)
        if r.returncode != 0:
            sys.stderr.write(f"[FAIL] {os.path.basename(fp)} embedded bash ({m.group(1)}): {r.stderr}\n")
            sys.exit(1)

print(f"  OK: {py_cnt} Python heredocs, {sh_cnt} embedded Bash scripts")
PY_PREFLIGHT

echo "[4/6] Checking bundled decoy template (decoy/)..."
for req in "decoy/index.html" "decoy/.decoy-template.json" "decoy/assets/css/cloud.css" "decoy/assets/svg/logo.svg" "client-routing/manifest.json" "client-routing/throne/rules.json" "client-routing/incy/rules.json"; do
    if [ ! -f "$ROOT_DIR/$req" ]; then
        echo "[FAIL] Missing required decoy asset: $req" >&2
        exit 1
    fi
done

echo "[5/6] Checking security invariants..."
if grep -rn "0x57290828" "$ROOT_DIR/lib" "$ROOT_DIR/angum.sh" >/dev/null 2>&1; then
    echo "[FAIL] Short 32-bit GPG key ID 0x57290828 detected!" >&2
    exit 1
fi
if grep -rnE 'ufw allow "\$(PORT|p)/tcp"' "$ROOT_DIR/lib" "$ROOT_DIR/angum.sh" >/dev/null 2>&1; then
    echo "[FAIL] Raw ufw allow on SSH port detected!" >&2
    exit 1
fi
if ! grep -q 'AMNEZIA_PPA_FPR="75C9DD72C799870E310542E24166F2C257290828"' "$ROOT_DIR/lib/core.sh"; then
    echo "[FAIL] Missing pinned 40-char AMNEZIA_PPA_FPR in lib/core.sh!" >&2
    exit 1
fi

echo "[6/6] Testing modular source load (ANGUM_TESTING=1)..."
bash -c 'ANGUM_TESTING=1 source "$1" && declare -F validate_obfuscation_params _verify_amnezia_ppa_key_fpr _ensure_ufw_ssh_ports_allowed _vps_setup_ipopts_guard self_update_angum rollback_angum deploy_nginx_decoy angum_api_dispatch _angum_emit_event telegram_bot_menu install_telegram_bot ensure_client_routing_rules _awg_detect_cps_preset_name install_xray_server xray_server_menu rebuild_xray_config deploy_xray_decoys >/dev/null' _ "$ROOT_DIR/angum.sh"

echo "[PASS] All preflight checks passed (VERSION=v$(tr -d ' \t\r\n' < "$ROOT_DIR/VERSION"))"
