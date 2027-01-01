load test_helper

setup() {
    setup_angum_env
}

@test "_ensure_ufw_ssh_ports_allowed preserves existing LIMIT and adds missing ports" {
    get_ssh_ports() { printf "2222\n22\n"; }
    ufw() {
        if [ "$1" = "status" ]; then
            printf "Status: active\n2222/tcp                   LIMIT       Anywhere\n"
            return 0
        fi
        printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/ufw.calls"
    }

    run _ensure_ufw_ssh_ports_allowed
    [ "$status" -eq 0 ]
    grep -qxF "allow 22/tcp" "$BATS_TEST_TMPDIR/ufw.calls"
    ! grep -q "2222" "$BATS_TEST_TMPDIR/ufw.calls"
}

@test "_is_safe_tar_archive rejects Path Traversal and accepts safe archives" {
    mkdir -p "$BATS_TEST_TMPDIR/tar_src"
    echo "ok" > "$BATS_TEST_TMPDIR/tar_src/hello.txt"

    tar -czf "$BATS_TEST_TMPDIR/safe.tar.gz" -C "$BATS_TEST_TMPDIR/tar_src" hello.txt
    run _is_safe_tar_archive "$BATS_TEST_TMPDIR/safe.tar.gz"
    [ "$status" -eq 0 ]

    tar -czf "$BATS_TEST_TMPDIR/evil.tar.gz" -C "$BATS_TEST_TMPDIR/tar_src" --transform='s|^|../|' hello.txt
    run _is_safe_tar_archive "$BATS_TEST_TMPDIR/evil.tar.gz"
    [ "$status" -ne 0 ]
}

@test "_verify_amnezia_ppa_key_fpr supports subkeys and rejects wrong or multi-pub keys" {
    echo "dummy-key" > "$BATS_TEST_TMPDIR/key.asc"

    # Valid primary + subkey -> PASS
    gpg() {
        printf "pub:u:4096:1:4166F2C257290828:::::::\nfpr:::::::::75C9DD72C799870E310542E24166F2C257290828:\nsub:u:4096:1:1111222233334444:::::::\nfpr:::::::::1111111111111111111111111111111111111111:\n"
    }
    run _verify_amnezia_ppa_key_fpr "$BATS_TEST_TMPDIR/key.asc"
    [ "$status" -eq 0 ]

    # Wrong primary FPR -> FAIL
    gpg() {
        printf "pub:u:4096:1:4166F2C257290828:::::::\nfpr:::::::::AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA:\n"
    }
    run _verify_amnezia_ppa_key_fpr "$BATS_TEST_TMPDIR/key.asc"
    [ "$status" -ne 0 ]

    # Two pub keys bundled -> FAIL
    gpg() {
        printf "pub:u:4096:1:4166F2C257290828:::::::\nfpr:::::::::75C9DD72C799870E310542E24166F2C257290828:\npub:u:4096:1:9999888877776666:::::::\nfpr:::::::::BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB:\n"
    }
    run _verify_amnezia_ppa_key_fpr "$BATS_TEST_TMPDIR/key.asc"
    [ "$status" -ne 0 ]
}

@test "uninstall aborts when mandatory safety backup fails" {
    run bash -c '
        export BATS_TEST_TMPDIR="'"$BATS_TEST_TMPDIR"'"
        export BATS_TEST_DIRNAME="'"$BATS_TEST_DIRNAME"'"
        source "'"$BATS_TEST_DIRNAME"'/test_helper.bash"
        setup_angum_env
        touch "$WG_CONF"
        warn_if_ssh_over_vpn() { :; }
        create_backup() { return 1; }
        _purge_system_core() { touch "$BATS_TEST_TMPDIR/PURGED"; }
        printf "y\n\n" | uninstall
    '
    [ "$status" -ne 0 ]
    [ ! -f "$BATS_TEST_TMPDIR/PURGED" ]
}

@test "_vps_setup_ipopts_guard installs guard and rolls back on failure" {
    systemctl() { return 1; }
    nft() { return 1; }
    iptables() { return 1; }
    run _vps_setup_ipopts_guard
    [ "$status" -ne 0 ]
    [ ! -e "$IPOPTS_GUARD_BIN" ]
    [ ! -e "$IPOPTS_GUARD_SVC" ]

    systemctl() { return 0; }
    run _vps_setup_ipopts_guard
    [ "$status" -eq 0 ]
    [ -x "$IPOPTS_GUARD_BIN" ]
    [ -f "$IPOPTS_GUARD_SVC" ]
}

@test "naive decoy API blocks Nginx proxy injection, git flag injection, and arbitrary VPS file paths" {
    touch "$NAIVE_CADDYFILE"
    deploy_nginx_decoy() { return 0; }

    run _api_cmd_naive_decoy_proxy "https://evil.com;include /etc/passwd;"
    [ "$status" -ne 0 ]

    run _api_cmd_naive_decoy_proxy "https://example.org/app"
    [ "$status" -eq 0 ]

    run _api_cmd_naive_decoy_git "https://evil.com/repo --upload-pack=id"
    [ "$status" -ne 0 ]

    run _api_cmd_naive_decoy_git "https://evil.com/../../etc/passwd"
    [ "$status" -ne 0 ]

    run _api_cmd_naive_decoy_archive "/etc/passwd" "--uploaded-only"
    [ "$status" -ne 0 ]
}

@test "self_update_angum fails closed when SHA256SUMS is missing" {
    local mock_dl="$BATS_TEST_TMPDIR/mock_nosha"
    mkdir -p "$mock_dl/pkg/angum-v4.9.9"
    cp -a "$ANGUM_ROOT/angum.sh" "$ANGUM_ROOT/lib" "$ANGUM_ROOT/py" "$ANGUM_ROOT/decoy" "$mock_dl/pkg/angum-v4.9.9/"
    echo "4.9.9" > "$mock_dl/pkg/angum-v4.9.9/VERSION"
    tar -czf "$mock_dl/angum-v4.9.9.tar.gz" -C "$mock_dl/pkg" "angum-v4.9.9"

    ANGUM_REPO="testorg/angum"
    ANGUM_DOWNLOAD_BASE="file://${mock_dl}"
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

    run self_update_angum "v4.9.9" "cli"
    [ "$status" -ne 0 ]
    [[ "$output" == *"SHA256SUMS"* ]]
}

@test "_get_disk_build_base avoids tmpfs and NaiveProxy/OpenFlux builds isolate Go temp dirs on disk" {
    stat() { echo "tmpfs"; }
    run _get_disk_build_base
    [ "$status" -eq 0 ]
    [ "$output" = "${WORKDIR}/.build" ]
    [ -d "${WORKDIR}/.build" ]

    ! grep -q 'temp_swap="/tmp/angum_build.swap"' "$ANGUM_ROOT/lib/naive.sh" "$ANGUM_ROOT/lib/openflux.sh"
    grep -q 'GOTMPDIR=' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'GOMODCACHE=' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'GOGC=50' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'GOTMPDIR=' "$ANGUM_ROOT/lib/openflux.sh"
}

@test "v4.10.8: _is_safe_tar_archive rejects symlinks/hardlinks/tar-bombs in strict mode while allowing extwg backup symlinks" {
    mkdir -p "$BATS_TEST_TMPDIR/sym_src"
    ln -s /etc/passwd "$BATS_TEST_TMPDIR/sym_src/index.html"
    tar -czf "$BATS_TEST_TMPDIR/evil_sym.tar.gz" -C "$BATS_TEST_TMPDIR/sym_src" index.html

    run _is_safe_tar_archive "$BATS_TEST_TMPDIR/evil_sym.tar.gz" "strict"
    [ "$status" -ne 0 ]
    run _is_safe_tar_archive "$BATS_TEST_TMPDIR/evil_sym.tar.gz"
    [ "$status" -ne 0 ]

    mkdir -p "$BATS_TEST_TMPDIR/bkp_src/etc/wireguard"
    ln -s /etc/amnezia/amneziawg/extwg1.conf "$BATS_TEST_TMPDIR/bkp_src/etc/wireguard/extwg1.conf"
    tar -czf "$BATS_TEST_TMPDIR/valid_bkp.tar.gz" -C "$BATS_TEST_TMPDIR/bkp_src" etc/wireguard/extwg1.conf

    run _is_safe_tar_archive "$BATS_TEST_TMPDIR/valid_bkp.tar.gz"
    [ "$status" -eq 0 ]
    run _is_safe_tar_archive "$BATS_TEST_TMPDIR/valid_bkp.tar.gz" "strict"
    [ "$status" -ne 0 ]
}
