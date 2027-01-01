#!/bin/bash
set -euo pipefail

ROOT_DIR="${1:-.}"
ROOT_DIR="$(cd "$ROOT_DIR" && pwd)"

echo "[1/6] Checking Bash syntax across angum.sh, install.sh, lib/*.sh, scripts/*.sh..."
for f in "$ROOT_DIR/angum.sh" "$ROOT_DIR/install.sh" "$ROOT_DIR"/lib/*.sh "$ROOT_DIR"/scripts/*.sh; do
    [ -f "$f" ] || continue
    bash -n "$f"
done
python3 - "$ROOT_DIR/angum.sh" "$ROOT_DIR/install.sh" << 'PY_TOP_LOCAL'
import os, re, sys
errs = []
for fp in sys.argv[1:]:
    if not os.path.isfile(fp):
        continue
    depth = 0
    in_hd = None
    for idx, ln in enumerate(open(fp, encoding="utf-8"), 1):
        st = ln.strip()
        if in_hd:
            if st == in_hd:
                in_hd = None
            continue
        m_hd = re.search(r"<<-?\s*['\"]?([A-Za-z0-9_]+)['\"]?", ln)
        if m_hd and not st.startswith("#"):
            in_hd = m_hd.group(1)
        if st.startswith("#") or not st:
            continue
        if re.match(r"^(?:function\s+)?[A-Za-z_][A-Za-z0-9_]*\s*\(\)\s*\{", st):
            depth += 1
            continue
        if depth > 0:
            if st == "}":
                depth = max(0, depth - 1)
            continue
        if re.match(r"^local\b", st):
            errs.append(f"{os.path.basename(fp)}:{idx}: top-level 'local' outside function: {st}")
if errs:
    sys.stderr.write("[FAIL] Top-level 'local' usage detected:\n  " + "\n  ".join(errs) + "\n")
    sys.exit(1)
PY_TOP_LOCAL

echo "[2/6] Checking standalone Python modules (py/*.py, py/angum/*.py)..."
for pyf in "$ROOT_DIR"/py/*.py "$ROOT_DIR"/py/angum/*.py; do
    [ -f "$pyf" ] || continue
    python3 -m py_compile "$pyf"
done
python3 - "$ROOT_DIR/py/tg_bot.py" << 'PY_SIG_CHK'
import ast, sys
src = open(sys.argv[1], "r", encoding="utf-8").read()
tree = ast.parse(src, filename=sys.argv[1])
cls_sigs = {}
for node in ast.walk(tree):
    if isinstance(node, ast.ClassDef) and node.name in ("TelegramAPI", "AngumCLI"):
        cls_sigs[node.name] = {}
        for item in node.body:
            if isinstance(item, ast.FunctionDef):
                args = [a.arg for a in item.args.args if a.arg != "self"]
                kwonly = [a.arg for a in item.args.kwonlyargs]
                cls_sigs[node.name][item.name] = (args, kwonly, item.args.kwarg is not None)
errs = []
for node in ast.walk(tree):
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
        mname = node.func.attr
        v = node.func.value
        tcls = None
        if (isinstance(v, ast.Name) and v.id == "tg") or (isinstance(v, ast.Attribute) and isinstance(v.value, ast.Name) and v.value.id == "self" and v.attr == "tg"):
            tcls = "TelegramAPI"
        elif isinstance(v, ast.Attribute) and isinstance(v.value, ast.Name) and v.value.id == "self" and v.attr == "angum":
            tcls = "AngumCLI"
        if tcls and tcls in cls_sigs:
            if mname not in cls_sigs[tcls]:
                errs.append(f"L{node.lineno}: unknown method {tcls}.{mname}")
            else:
                args, kwonly, has_kw = cls_sigs[tcls][mname]
                if not has_kw:
                    for kw in node.keywords:
                        if kw.arg and kw.arg not in args and kw.arg not in kwonly:
                            errs.append(f"L{node.lineno}: invalid kwarg {kw.arg}= in {tcls}.{mname}()")
if errs:
    sys.stderr.write("[FAIL] tg_bot.py AST signature errors:\n  " + "\n  ".join(errs) + "\n")
    sys.exit(1)
PY_SIG_CHK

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
for req in "decoy/index.html" "decoy/.decoy-template.json" "decoy/assets/css/cloud.css" "decoy/assets/svg/logo.svg" "client-routing/manifest.json" "client-routing/throne/rules.json" "client-routing/incy/rules.json" "guides/manifest.json" "guides/android.md" "guides/ios.md" "guides/windows.md" "guides/macos.md" "guides/linux.md"; do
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

echo "[5b/6] Checking TUI menu item line widths (<= 57 chars)..."
python3 - "$ROOT_DIR" << 'PY_TUI_W'
import glob, os, re, sys
root = sys.argv[1]
ansi_re = re.compile(r"\$\{(?:RED|GREEN|YELLOW|CYAN|NC|BLUE|BOLD|GRAY|MAGENTA)\}|\\033\[[0-9;]*m")
var_re = re.compile(r"\$\{[^}]+\}|\$[A-Za-z_][A-Za-z0-9_]*")
files = [os.path.join(root, "angum.sh")] + sorted(glob.glob(os.path.join(root, "lib", "*.sh")))
bad = []
for fp in files:
    rel = os.path.relpath(fp, root)
    in_hd = False
    for idx, ln in enumerate(open(fp, encoding="utf-8"), 1):
        if "<< 'PY" in ln or "<<'PY" in ln or "<< 'GO_" in ln or "<< 'EOF" in ln:
            in_hd = True
        if in_hd:
            if re.match(r"^(PY_|GO_|EOF)", ln.strip()):
                in_hd = False
            continue
        m = re.match(r'^\s*echo(?:\s+-e)?\s+"([^"]+)"', ln)
        if not m:
            continue
        clean = ansi_re.sub("", m.group(1)).replace("\\n", "")
        if re.match(r'^\s*\d+\.\s+', clean):
            vis = var_re.sub("XXXXX", clean)
            if len(vis) > 57:
                bad.append(f"{rel}:{idx} ({len(vis)}): {clean}")
if bad:
    sys.stderr.write("[FAIL] TUI menu items > 57 chars:\n  " + "\n  ".join(bad) + "\n")
    sys.exit(1)
PY_TUI_W

echo "[6/6] Testing modular source load (ANGUM_TESTING=1)..."
bash -c 'ANGUM_TESTING=1 source "$1" && declare -F validate_obfuscation_params _verify_amnezia_ppa_key_fpr _ensure_ufw_ssh_ports_allowed _vps_setup_ipopts_guard self_update_angum rollback_angum deploy_nginx_decoy angum_api_dispatch _angum_emit_event telegram_bot_menu install_telegram_bot ensure_client_routing_rules _awg_detect_cps_preset_name install_xray_server xray_server_menu rebuild_xray_config deploy_xray_decoys >/dev/null' _ "$ROOT_DIR/angum.sh"

echo "[PASS] All preflight checks passed (VERSION=v$(tr -d ' \t\r\n' < "$ROOT_DIR/VERSION"))"
