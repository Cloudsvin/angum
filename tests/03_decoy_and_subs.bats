load test_helper

setup() {
    setup_angum_env
}

@test "bundled decoy/ personalizes uniquely under target domain with anti-FOUC" {
    cp -a "${ANGUM_ROOT}/decoy"/. "$NGINX_DECOY_DIR/"
    run personalize_decoy_for_domain "$NGINX_DECOY_DIR" "nordic-edge.example.com"
    [ "$status" -eq 0 ]
    [ ! -f "$NGINX_DECOY_DIR/.decoy-template.json" ]
    grep -q 'id="anti-fouc"' "$NGINX_DECOY_DIR/index.html"
    grep -q "nordic-edge.example.com" "$NGINX_DECOY_DIR/index.html"
    grep -q "Cloud Nordi" "$NGINX_DECOY_DIR/index.html"
    ! grep -q "angum.cloud" "$NGINX_DECOY_DIR/index.html"
    compgen -G "$NGINX_DECOY_DIR/assets/css/cloud.*.css" >/dev/null
    [ -f "$NGINX_DECOY_DIR/status.html" ]
    [ -f "$NGINX_DECOY_DIR/api.html" ]
    [ -f "$NGINX_DECOY_DIR/telemetry.html" ]
    grep -q "nordic-edge.example.com" "$NGINX_DECOY_DIR/status.html"
}

@test "rebuild_client_subscriptions builds SVG QR portal without singbox.json and uses safe data-copy" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat << 'QR' > "$BATS_TEST_TMPDIR/bin/qrencode"
#!/bin/sh
echo '<svg viewBox="0 0 21 21" xmlns="http://www.w3.org/2000/svg"><path d="M0 0h21v21H0z"/></svg>'
QR
    chmod 755 "$BATS_TEST_TMPDIR/bin/qrencode"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="subtest.example.org"
NAIVE_PORT="443"
SET
    touch "$NGINX_DECOY_CONF"
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    printf "# Client: alice\n[Peer]\n" > "$WG_CONF"
    cat << 'AWG' > "$CLIENTS_DIR/alice.conf"
[Interface]
Address = 10.90.0.2/32
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
MTU = 1280
DNS = 1.1.1.1, 1.0.0.1

[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
Endpoint = 1.2.3.4:51820
AllowedIPs = 0.0.0.0/0
AWG

    run rebuild_client_subscriptions
    [ "$status" -eq 0 ]
    [ -f "$NGINX_SUBS_INC" ]
    ! grep -q "singbox.json" "$NGINX_SUBS_INC"

    local portal_file
    portal_file=$(find "$SUBS_DIR" -maxdepth 2 -name "portal.html" | head -n 1)
    [ -f "$portal_file" ]
    grep -q 'id="qr-sub"' "$portal_file"
    grep -q "<svg" "$portal_file"
    grep -q 'data-copy=' "$portal_file"
    grep -q 'onclick="cpBtn(this)"' "$portal_file"
}

@test "self_update_angum and rollback_angum atomically switch releases with SHA-256 verification" {
    # Seed an existing release v4.6.0
    mkdir -p "$ANGUM_RELEASES_DIR/v4.6.0"
    cp -a "$ANGUM_ROOT/VERSION" "$ANGUM_ROOT/angum.sh" "$ANGUM_ROOT/lib" "$ANGUM_ROOT/py" "$ANGUM_ROOT/decoy" "$ANGUM_ROOT/client-routing" "$ANGUM_RELEASES_DIR/v4.6.0/"
    ln -sfn "$ANGUM_RELEASES_DIR/v4.6.0" "$ANGUM_CURRENT_LINK"
    ln -sfn "$ANGUM_CURRENT_LINK/angum.sh" "$SHORTCUT_BIN"

    # Build a fake v4.6.1 release archive + SHA256SUMS locally
    local mock_dl="$BATS_TEST_TMPDIR/mock_release"
    mkdir -p "$mock_dl/pkg/angum-v4.6.1"
    cp -a "$ANGUM_ROOT/angum.sh" "$ANGUM_ROOT/lib" "$ANGUM_ROOT/py" "$ANGUM_ROOT/decoy" "$ANGUM_ROOT/client-routing" "$mock_dl/pkg/angum-v4.6.1/"
    echo "4.6.1" > "$mock_dl/pkg/angum-v4.6.1/VERSION"
    tar -czf "$mock_dl/angum-v4.6.1.tar.gz" -C "$mock_dl/pkg" "angum-v4.6.1"
    (cd "$mock_dl" && sha256sum "angum-v4.6.1.tar.gz" > SHA256SUMS)

    ANGUM_REPO="testorg/angum"
    ANGUM_DOWNLOAD_BASE="file://${mock_dl}"

    # Mock curl so the test is hermetic and works even offline / without curl
    curl() {
        local url="" out=""
        while [ $# -gt 0 ]; do
            case "$1" in
                -o) out="$2"; shift 2 ;;
                --connect-timeout|--max-time) shift 2 ;;
                -*) shift ;;
                *) url="$1"; shift ;;
            esac
        done
        local src_f="${url#file://}"
        [ -f "$src_f" ] && cp -f "$src_f" "$out"
    }

    run self_update_angum "v4.6.1" "cli"
    [ "$status" -eq 0 ]
    [ "$(basename "$(readlink -f "$ANGUM_CURRENT_LINK")")" = "v4.6.1" ]
    [ "$(tr -d ' \t\r\n' < "$ANGUM_CURRENT_LINK/VERSION")" = "4.6.1" ]

    run rollback_angum "cli"
    [ "$status" -eq 0 ]
    [ "$(basename "$(readlink -f "$ANGUM_CURRENT_LINK")")" = "v4.6.0" ]
}

@test "rebuild_client_subscriptions generates Throne JSON, Incy Base64 (incy.txt), themed portal with deeplinks, UA map without Shadowrocket, and syncs routing rules" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat << 'QR' > "$BATS_TEST_TMPDIR/bin/qrencode"
#!/bin/sh
echo '<svg viewBox="0 0 21 21" xmlns="http://www.w3.org/2000/svg"><path d="M0 0h21v21H0z"/></svg>'
QR
    chmod 755 "$BATS_TEST_TMPDIR/bin/qrencode"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="multi.example.org"
NAIVE_PORT="443"
NODE_LABEL="DE-Test"
SET
    touch "$NGINX_DECOY_CONF"
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    printf "# Client: alice\n[Peer]\n" > "$WG_CONF"
    cat << 'AWG' > "$CLIENTS_DIR/alice.conf"
[Interface]
Address = 10.90.0.2/32
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
MTU = 1280
Jc = 6
Jmin = 20
Jmax = 80
S1 = 18
S2 = 18
S3 = 18
S4 = 18
H1 = 1
H2 = 2
H3 = 3
H4 = 4
HeaderProtectionKey = CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=
DNS = 1.1.1.1, 1.0.0.1

[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
Endpoint = 1.2.3.4:51820
AllowedIPs = 0.0.0.0/0
AWG

    # Sync custom Throne & Incy routing rules from local mock GitHub HTTP server
    python3 - "${ANGUM_ROOT}/py/angum/routing_rules.py" "$CLIENT_ROUTING_DIR" "$BATS_TEST_TMPDIR" << 'PY_SYNC_TEST'
import http.server, json, os, subprocess, sys, threading

rr_py, dst_dir, tmpd = sys.argv[1:4]
files = dict([
    ("/manifest.json", {
        "schema": 1, "version": "2.0.0",
        "clients": {
            "throne": {"file": "throne/rules.json", "format": "sing-box-route"},
            "incy": {"file": "incy/rules.json", "format": "incy-routing"},
        }
    }),
    ("/throne/rules.json", {
        "schema": 1, "client": "throne", "rule_set": [],
        "rules": [{"domain_suffix": ["ru", "gosuslugi.ru"], "outbound": "direct"}],
        "final": "proxy",
    }),
    ("/incy/rules.json", {
        "schema": 1, "client": "incy", "mode": "bypass_direct",
        "direct_domains": ["ru", "gosuslugi.ru"], "proxy_domains": ["youtube.com"],
        "block_domains": [], "direct_cidrs": ["10.0.0.0/8"], "proxy_cidrs": [], "rules": [],
    }),
])

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path in files:
            raw = json.dumps(files[self.path]).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        else:
            self.send_response(404)
            self.end_headers()

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
r = subprocess.run(
    [sys.executable, rr_py, "--sync", "--base-url", f"http://127.0.0.1:{srv.server_address[1]}", "--dst", dst_dir],
    capture_output=True, text=True
)
srv.shutdown()
assert r.returncode == 0, r.stderr
res = json.loads(r.stdout)
assert res["ok"] and res["version"] == "2.0.0"
PY_SYNC_TEST

    run rebuild_client_subscriptions
    [ "$status" -eq 0 ]
    [ -f "$NGINX_SUBS_MAP" ]
    grep -q 'Throne|NekoRay' "$NGINX_SUBS_MAP"
    grep -q 'Incy' "$NGINX_SUBS_MAP"
    grep -q '"incy.txt"' "$NGINX_SUBS_MAP"
    ! grep -qi 'Shadowrocket' "$NGINX_SUBS_MAP"
    grep -q '\$angum_sub_file' "$NGINX_SUBS_INC"
    grep -q '/throne' "$NGINX_SUBS_INC"
    grep -q '/incy' "$NGINX_SUBS_INC"
    ! grep -qi 'shadowrocket' "$NGINX_SUBS_INC"
    [ -f "$SUBS_DIR/.qr_cache.json" ]

    local tok_dir
    tok_dir=$(dirname "$(find "$SUBS_DIR" -maxdepth 2 -name "sub.txt" | head -n 1)")
    [ -f "$tok_dir/sub.txt" ]
    [ -f "$tok_dir/incy.txt" ]
    [ ! -f "$tok_dir/throne.json" ]
    [ ! -f "$tok_dir/incy.json" ]
    [ ! -f "$tok_dir/shadowrocket.txt" ]
    grep -q 'add_header routing "happ://routing/onadd/' "$NGINX_SUBS_INC"

    python3 - "$tok_dir" "${ANGUM_ROOT}/py" "$NGINX_SUBS_INC" << 'PY_CHK_SUBS'
import base64, json, os, re, sys
td, py_root, ngx_inc = sys.argv[1:4]
sys.path.insert(0, py_root)
from decoy_personalize import generate_palette

# Verify `routing` HTTP header carries synced gosuslugi.ru direct rule for Throne/Happ
inc_txt = open(ngx_inc, encoding="utf-8").read()
m_rt = re.search(r'add_header routing "happ://routing/onadd/([A-Za-z0-9+/=]+)"', inc_txt)
assert m_rt, "Missing Throne/Happ routing HTTP header in angum-subs.inc"
rt_obj = json.loads(base64.b64decode(m_rt.group(1)).decode("utf-8"))
assert "domain:gosuslugi.ru" in rt_obj["DirectSites"], f"Missing synced rule in routing header: {rt_obj}"

inc_lines = base64.b64decode(open(os.path.join(td, "incy.txt")).read().strip()).decode("utf-8").splitlines()
assert len(inc_lines) == 1 and inc_lines[0].startswith("amneziawg://"), f"Unexpected incy.txt: {inc_lines}"
awg_b64_part = inc_lines[0].split("://", 1)[1].split("#", 1)[0]
awg_b64_part += "=" * (-len(awg_b64_part) % 4)
awg_decoded = base64.urlsafe_b64decode(awg_b64_part).decode("utf-8")
assert "Jc = 6" in awg_decoded and "S1 = 18" in awg_decoded and "HeaderProtectionKey" in awg_decoded

portal = open(os.path.join(td, "portal.html"), encoding="utf-8").read()
assert "Open in Karing" in portal and "karing://install-config?url=" in portal
assert "Open in Throne" in portal and "throne://addsub/" in portal
assert "Open in Incy" in portal and "incy://import/https://multi.example.org/s/" in portal
assert "Shadowrocket" not in portal and "shadowrocket" not in portal
assert "Unified Subscription" not in portal and "Auto-detects" not in portal
pal = generate_palette("multi.example.org")
assert pal["bg_950"] in portal and pal["a500"] in portal
PY_CHK_SUBS
}

@test "decoy_personalize.py builds unique Direct & CDN subdomain sections sharing parent brand identity" {
    cp -a "${ANGUM_ROOT}/decoy"/. "$NGINX_DECOY_DIR/"
    cp -a "${ANGUM_ROOT}/decoy"/. "$NGINX_DECOY_XRAY_DIR/"
    cp -a "${ANGUM_ROOT}/decoy"/. "$NGINX_DECOY_CDN_DIR/"

    python3 "${ANGUM_ROOT}/py/decoy_personalize.py" "$NGINX_DECOY_DIR" "nordic.example.com" >/dev/null
    python3 "${ANGUM_ROOT}/py/decoy_personalize.py" "$NGINX_DECOY_XRAY_DIR" "api.nordic.example.com" --parent-domain "nordic.example.com" --section direct >/dev/null
    python3 "${ANGUM_ROOT}/py/decoy_personalize.py" "$NGINX_DECOY_CDN_DIR" "cdn.nordic.example.com" --parent-domain "nordic.example.com" --section cdn >/dev/null

    # Same parent brand "Cloud Nordi" across main + subdomains
    grep -q "Cloud Nordi" "$NGINX_DECOY_DIR/index.html"
    grep -q "Cloud Nordi" "$NGINX_DECOY_XRAY_DIR/index.html"
    grep -q "Cloud Nordi" "$NGINX_DECOY_CDN_DIR/index.html"

    # Distinct section titles, domains, parent portal links & hashed CSS filenames
    grep -q "API & Protocol Gateway" "$NGINX_DECOY_XRAY_DIR/index.html"
    grep -q "api.nordic.example.com" "$NGINX_DECOY_XRAY_DIR/index.html"
    grep -q "https://nordic.example.com/" "$NGINX_DECOY_XRAY_DIR/index.html"

    grep -q "Edge Telemetry & Distribution" "$NGINX_DECOY_CDN_DIR/index.html"
    grep -q "cdn.nordic.example.com" "$NGINX_DECOY_CDN_DIR/index.html"
    grep -q "https://nordic.example.com/" "$NGINX_DECOY_CDN_DIR/index.html"

    local css_main css_dir css_cdn
    css_main=$(basename "$(compgen -G "$NGINX_DECOY_DIR/assets/css/cloud.*.css" | head -n1)")
    css_dir=$(basename "$(compgen -G "$NGINX_DECOY_XRAY_DIR/assets/css/cloud.*.css" | head -n1)")
    css_cdn=$(basename "$(compgen -G "$NGINX_DECOY_CDN_DIR/assets/css/cloud.*.css" | head -n1)")
    [ "$css_main" != "$css_dir" ]
    [ "$css_dir" != "$css_cdn" ]
    [ "$css_main" != "$css_cdn" ]
}

@test "rebuild_client_subscriptions embeds VLESS XHTTP (Direct + CDN, packet-up + xmux) into sub.txt, incy.txt and portal.html" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat << 'QR' > "$BATS_TEST_TMPDIR/bin/qrencode"
#!/bin/sh
echo '<svg viewBox="0 0 21 21" xmlns="http://www.w3.org/2000/svg"><path d="M0 0h21v21H0z"/></svg>'
QR
    chmod 755 "$BATS_TEST_TMPDIR/bin/qrencode"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
XRAY_ENABLED="on"
XRAY_DOMAIN="api.example.org"
XRAY_CDN_DOMAIN="cdn.example.org"
XRAY_PATH="/api/v2/sync-aabbcc"
XRAY_CDN_PATH="/api/v2/edge-112233"
XRAY_MODE="packet-up"
XRAY_XMUX="on"
SET
    touch "$NGINX_DECOY_CONF" "$XRAY_CONF"
    printf "alice:Pass123456\n" > "$NAIVE_USERS"

    run rebuild_client_subscriptions
    [ "$status" -eq 0 ]

    local tok_dir
    tok_dir=$(dirname "$(find "$SUBS_DIR" -maxdepth 2 -name "sub.txt" | head -n 1)")
    python3 - "$tok_dir" << 'PY_CHK_XRAY_SUBS'
import base64, json, os, sys, urllib.parse
td = sys.argv[1]
sub_lines = base64.b64decode(open(os.path.join(td, "sub.txt")).read().strip()).decode("utf-8").splitlines()
incy_lines = base64.b64decode(open(os.path.join(td, "incy.txt")).read().strip()).decode("utf-8").splitlines()
portal = open(os.path.join(td, "portal.html"), encoding="utf-8").read()

vless_lines = [l for l in sub_lines if l.startswith("vless://")]
assert len(vless_lines) == 2, f"Expected 2 vless:// links (Direct + CDN), got {vless_lines}"
assert any("api.example.org:443" in l for l in vless_lines)
assert any("cdn.example.org:443" in l for l in vless_lines)

for vl in vless_lines:
    u = urllib.parse.urlparse(vl)
    qs = urllib.parse.parse_qs(u.query)
    assert qs["type"] == ["xhttp"]
    assert qs["security"] == ["tls"]
    assert qs["mode"] == ["packet-up"]
    extra = json.loads(qs["extra"][0])
    assert extra["scMaxEachPostBytes"] == 1000000
    assert extra["xmux"]["maxConcurrency"] == "16-32"
    assert extra["xmux"]["maxConnections"] == 0

assert len([l for l in incy_lines if l.startswith("vless://")]) == 2
assert not os.path.exists(os.path.join(td, "shadowrocket.txt"))
assert "Xray VLESS + XHTTP" in portal and "Copy XHTTP Direct" in portal and "Copy XHTTP CDN" in portal
PY_CHK_XRAY_SUBS
}

@test "v4.9.5: Throne JSON includes VLESS XHTTP (Direct + CDN), protocol tags follow 'Proto - host', and /open/{karing,throne,incy} redirect pages are built" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat << 'QR' > "$BATS_TEST_TMPDIR/bin/qrencode"
#!/bin/sh
echo '<svg viewBox="0 0 21 21" xmlns="http://www.w3.org/2000/svg"><path d="M0 0h21v21H0z"/></svg>'
QR
    chmod 755 "$BATS_TEST_TMPDIR/bin/qrencode"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
XRAY_ENABLED="on"
XRAY_DOMAIN="api.example.org"
XRAY_CDN_DOMAIN="cdn.example.org"
XRAY_PATH="/api/v2/sync-112233"
XRAY_CDN_PATH="/api/v2/edge-445566"
XRAY_MODE="packet-up"
XRAY_XMUX="on"
SET
    touch "$NGINX_DECOY_CONF" "$XRAY_CONF"
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    printf "# Client: alice\n[Peer]\n" > "$WG_CONF"
    cat << 'AWG' > "$CLIENTS_DIR/alice.conf"
[Interface]
Address = 10.90.0.2/32
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
MTU = 1280
Jc = 6
S1 = 18
S2 = 18
S3 = 18
S4 = 18
DNS = 1.1.1.1, 1.0.0.1

[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
Endpoint = 1.2.3.4:51820
AllowedIPs = 0.0.0.0/0
AWG

    run rebuild_client_subscriptions
    [ "$status" -eq 0 ]

    local tok_dir
    tok_dir=$(dirname "$(find "$SUBS_DIR" -maxdepth 2 -name "sub.txt" | head -n 1)")
    [ -f "$tok_dir/open-karing.html" ]
    [ -f "$tok_dir/open-throne.html" ]
    [ -f "$tok_dir/open-incy.html" ]
    [ ! -f "$tok_dir/throne.json" ]
    grep -q '/open/karing' "$NGINX_SUBS_INC"
    grep -q '/open/throne' "$NGINX_SUBS_INC"
    grep -q '/open/incy' "$NGINX_SUBS_INC"
    grep -q 'alias .*/sub.txt;' "$NGINX_SUBS_INC"
    ! grep -q 'throne.json' "$NGINX_SUBS_MAP"

    python3 - "$tok_dir" << 'PY_CHK_V495_SUBS'
import base64, json, os, sys, urllib.parse
td = sys.argv[1]

sub_lines = base64.b64decode(open(os.path.join(td, "sub.txt")).read().strip()).decode("utf-8").splitlines()
assert any(l.startswith("naive+https://") for l in sub_lines)
assert any(l.startswith("vless://") and "type=xhttp" in l and "api.example.org:443" in l for l in sub_lines)
assert any(l.startswith("vless://") and "type=xhttp" in l and "cdn.example.org:443" in l for l in sub_lines)
assert any(l.startswith("vpn://") for l in sub_lines)
frags = [urllib.parse.unquote(l.split("#", 1)[1]) for l in sub_lines if "#" in l]
assert "Naive - main.example.org" in frags
assert "XHTTP - api.example.org" in frags
assert "XHTTP CDN - cdn.example.org" in frags

incy_lines = base64.b64decode(open(os.path.join(td, "incy.txt")).read().strip()).decode("utf-8").splitlines()
incy_frags = [urllib.parse.unquote(l.split("#", 1)[1]) for l in incy_lines if "#" in l]
assert "XHTTP - api.example.org" in incy_frags
assert "AWG - main.example.org" in incy_frags

assert "karing://install-config?url=" in open(os.path.join(td, "open-karing.html"), encoding="utf-8").read()
assert "throne://addsub/" in open(os.path.join(td, "open-throne.html"), encoding="utf-8").read()
assert "incy://import/https://main.example.org/s/" in open(os.path.join(td, "open-incy.html"), encoding="utf-8").read()
PY_CHK_V495_SUBS
}

@test "v4.9.8: Nginx subscription rate-limit (limit_req_zone angum_subs 15r/m, burst=20) generated in map & subs.inc" {
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
SET
    touch "$NGINX_DECOY_CONF"
    printf "alice:Pass123456\n" > "$NAIVE_USERS"

    run rebuild_client_subscriptions
    [ "$status" -eq 0 ]
    grep -q 'limit_req_zone \$binary_remote_addr zone=angum_subs:10m rate=15r/m;' "$NGINX_SUBS_MAP"
    grep -q 'limit_req zone=angum_subs burst=20 nodelay;' "$NGINX_SUBS_INC"
}

@test "v4.10.0: Cloudflare country detection -> 'Proto - Country' tags (Naive/XHTTP/AWG - Finland), live status.json & paused web portal" {
    # 1. Mock local Cloudflare /cdn-cgi/trace HTTP endpoint returning loc=FI and verify detect_server_country
    python3 - "$ANGUM_ROOT/py/angum/country.py" << 'PY_CF_MOCK'
import http.server, importlib.util, sys, threading
spec = importlib.util.spec_from_file_location("country", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

class MockCF(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        body = b"fl=123f4\nh=1.1.1.1\nip=1.2.3.4\nloc=FI\ntls=TLSv1.3\n"
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockCF)
threading.Thread(target=srv.serve_forever, daemon=True).start()
try:
    cc, cname = mod.detect_server_country(trace_urls=[f"http://127.0.0.1:{srv.server_address[1]}/cdn-cgi/trace"])
    assert cc == "FI" and cname == "Finland", f"Got {(cc, cname)}"
    assert mod.iso_to_country_name("DE") == "Germany"
    assert mod.iso_to_country_name("NL") == "Netherlands"
finally:
    srv.shutdown()
PY_CF_MOCK

    # 2. Rebuild subscriptions with SERVER_COUNTRY="Finland", bot username, 1 active client + 1 paused client
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
SERVER_COUNTRY="Finland"
SERVER_COUNTRY_CODE="FI"
XRAY_ENABLED="on"
XRAY_DOMAIN="api.example.org"
XRAY_CDN_DOMAIN="cdn.example.org"
XRAY_PATH="/api/v2/sync-111"
XRAY_CDN_PATH="/cdn/v2/sync-222"
SET
    touch "$NGINX_DECOY_CONF"
    printf '{"bot_username":"angum_test_bot"}\n' > "$BOT_CONF"
    printf "alice:Pass123456\n#PAUSED#bob:Pass654321\n" > "$NAIVE_USERS"
    printf "# Client: alice\n[Peer]\nPublicKey = AAA\nAllowedIPs = 10.90.0.2/32\n# Client: bob [PAUSED]\n#PAUSED# [Peer]\n" > "$WG_CONF"
    printf "[Interface]\nPrivateKey = AAAA\nAddress = 10.90.0.2/32\n[Peer]\nPublicKey = BBBB\nEndpoint = 1.2.3.4:51820\nAllowedIPs = 0.0.0.0/0\n" > "$CLIENTS_DIR/alice.conf"
    printf '{"schema":1,"clients":{"alice":{"sub_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","xray_uuid":"11111111-1111-1111-1111-111111111111","limit_gb":100,"expire_date":"2027-06-01"},"bob":{"sub_token":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","auto_paused_reason":"quota","limit_gb":50}}}\n' > "$CLIENT_META"
    touch "$XRAY_CONF"
    rebuild_xray_config

    run rebuild_client_subscriptions
    [ "$status" -eq 0 ]

    python3 - "$SUBS_DIR" "$NGINX_SUBS_INC" << 'PY_SUB_V410'
import base64, json, os, sys, urllib.parse
subs_d, inc_p = sys.argv[1:3]

a_dir = os.path.join(subs_d, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
sub_lines = base64.b64decode(open(os.path.join(a_dir, "sub.txt")).read().strip()).decode().splitlines()
frags = [urllib.parse.unquote(u.split("#", 1)[1]) for u in sub_lines if "#" in u]
assert "Naive - Finland - main.example.org" in frags, f"Missing Naive tag in {frags}"
assert "XHTTP - Finland - api.example.org" in frags, f"Missing XHTTP tag in {frags}"
assert "XHTTP CDN - Finland - cdn.example.org" in frags, f"Missing XHTTP CDN tag in {frags}"

incy_lines = base64.b64decode(open(os.path.join(a_dir, "incy.txt")).read().strip()).decode().splitlines()
incy_frags = [urllib.parse.unquote(u.split("#", 1)[1]) for u in incy_lines if "#" in u]
assert "AWG - Finland - main.example.org" in incy_frags, f"Missing AWG tag in {incy_frags}"

st_a = json.load(open(os.path.join(a_dir, "status.json")))
assert st_a["client"] == "alice" and st_a["paused"] is False and st_a["server_country"] == "Finland" and st_a["limit_gb"] == 100

portal_a = open(os.path.join(a_dir, "portal.html"), encoding="utf-8").read()
assert "/s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/status.json" in portal_a
assert "qbar-fill" in portal_a and "https://t.me/angum_test_bot" in portal_a

b_dir = os.path.join(subs_d, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
st_b = json.load(open(os.path.join(b_dir, "status.json")))
assert st_b["paused"] is True and "квота" in st_b["pause_reason"]
assert not os.path.exists(os.path.join(b_dir, "sub.txt"))
inc_txt = open(inc_p, encoding="utf-8").read()
assert "location = /s/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/portal" in inc_txt
assert "location = /s/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/status.json" in inc_txt
assert "location = /s/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb {" not in inc_txt
PY_SUB_V410
}

@test "v4.10.6: Country+Domain tags (including AWG vpn:// description), duplicate server numbering & Announce/isp-* subscription headers" {
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="angum.top"
NAIVE_PORT="443"
XRAY_DOMAIN="a.angum.top"
XRAY_PATH="/api/v2/x1"
SERVER_COUNTRY="Latvia"
SERVER_COUNTRY_CODE="LV"
SET
    touch "$NGINX_DECOY_CONF"
    printf '{"bot_username":"angum_test_bot"}\n' > "$BOT_CONF"
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    printf "# Client: alice\n[Peer]\nPublicKey = AAA\nAllowedIPs = 10.90.0.2/32\n" > "$WG_CONF"
    printf "[Interface]\nPrivateKey = AAAA\nAddress = 10.90.0.2/32\nMTU = 1280\n[Peer]\nPublicKey = BBBB\nEndpoint = 217.60.2.5:21316\nAllowedIPs = 0.0.0.0/0\n" > "$CLIENTS_DIR/alice.conf"
    printf '{"schema":1,"clients":{"alice":{"sub_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","xray_uuid":"11111111-1111-1111-1111-111111111111"}}}\n' > "$CLIENT_META"
    touch "$XRAY_CONF"
    rebuild_xray_config

    run rebuild_client_subscriptions
    [ "$status" -eq 0 ]

    python3 - "$ANGUM_ROOT/py" "$SUBS_DIR" "$NGINX_SUBS_INC" << 'PY_V4106_SUBS'
import base64, json, os, sys, urllib.parse, zlib
sys.path.insert(0, sys.argv[1])
subs_d, inc_p = sys.argv[2:4]
from angum.subs import format_node_tag, build_incy_sub_lines

a_dir = os.path.join(subs_d, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
sub_lines = base64.b64decode(open(os.path.join(a_dir, "sub.txt")).read().strip()).decode().splitlines()
frags = [urllib.parse.unquote(u.split("#", 1)[1]) for u in sub_lines if "#" in u]
assert "Naive - Latvia - angum.top" in frags, frags
assert "XHTTP - Latvia - a.angum.top" in frags, frags

vpn_u = [u for u in sub_lines if u.startswith("vpn://")][0]
raw_b = base64.urlsafe_b64decode(vpn_u[6:] + "===")
awg_j = json.loads(zlib.decompress(raw_b[4:]).decode("utf-8"))
assert awg_j["description"] == "AWG - Latvia - angum.top", awg_j["description"]

raw_cfg = "[Interface]\nPrivateKey = AAAA\n[Peer]\nPublicKey = BBBB\nEndpoint = 9.9.9.9:51820\n"
incy_dups = build_incy_sub_lines("alice", [
    {"country_label": "", "naive_domain": "", "xray_domain": "", "awg_conf_raw": raw_cfg, "awg_parsed": {"endpoint": "9.9.9.9"}},
    {"country_label": "", "naive_domain": "", "xray_domain": "", "awg_conf_raw": raw_cfg, "awg_parsed": {"endpoint": "9.9.9.9"}},
])
dup_frags = [urllib.parse.unquote(u.split("#", 1)[1]) for u in incy_dups]
assert dup_frags == ["AWG - 9.9.9.9", "AWG - 9.9.9.9 - 2"], dup_frags

inc = open(inc_p, encoding="utf-8").read()
exp_ann = base64.b64encode("Профиль: alice".encode("utf-8")).decode("ascii")
assert f'add_header Announce "base64:{exp_ann}" always;' in inc, inc
assert 'add_header Announce-Url "https://angum.top/s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/portal" always;' in inc
assert 'add_header isp-name "Angum%20-%20alice" always;' in inc
assert 'add_header isp-url "https://angum.top/s/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/portal" always;' in inc
assert 'add_header isp-faq "https://t.me/angum_test_bot" always;' in inc
PY_V4106_SUBS
}
