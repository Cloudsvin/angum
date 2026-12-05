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
