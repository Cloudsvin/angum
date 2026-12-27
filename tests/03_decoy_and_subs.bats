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
    cp -a "$ANGUM_ROOT/VERSION" "$ANGUM_ROOT/angum.sh" "$ANGUM_ROOT/lib" "$ANGUM_ROOT/py" "$ANGUM_ROOT/decoy" "$ANGUM_RELEASES_DIR/v4.6.0/"
    ln -sfn "$ANGUM_RELEASES_DIR/v4.6.0" "$ANGUM_CURRENT_LINK"
    ln -sfn "$ANGUM_CURRENT_LINK/angum.sh" "$SHORTCUT_BIN"

    # Build a fake v4.6.1 release archive + SHA256SUMS locally
    local mock_dl="$BATS_TEST_TMPDIR/mock_release"
    mkdir -p "$mock_dl/pkg/angum-v4.6.1"
    cp -a "$ANGUM_ROOT/angum.sh" "$ANGUM_ROOT/lib" "$ANGUM_ROOT/py" "$ANGUM_ROOT/decoy" "$mock_dl/pkg/angum-v4.6.1/"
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
