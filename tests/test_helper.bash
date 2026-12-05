#!/bin/bash

setup_angum_env() {
    export ANGUM_TESTING=1
    local repo_root="${BATS_TEST_DIRNAME}/.."

    # shellcheck source=../angum.sh
    source "${repo_root}/angum.sh"

    # Override paths to isolated BATS temp directories
    SESSION_TMP="$BATS_TEST_TMPDIR/session"
    WORKDIR="$BATS_TEST_TMPDIR/opt_angum"
    CONF_DIR="$BATS_TEST_TMPDIR/awg"
    CLIENTS_DIR="$WORKDIR/clients"
    BACKUP_DIR="$BATS_TEST_TMPDIR/backups"
    LOG_FILE="$BATS_TEST_TMPDIR/angum.log"
    SETTINGS_CONF="$WORKDIR/settings.conf"
    WG_CONF="$CONF_DIR/wg0.conf"
    NAIVE_DIR="$WORKDIR/naive"
    NAIVE_USERS="$NAIVE_DIR/users.conf"
    NAIVE_CADDYFILE="$BATS_TEST_TMPDIR/Caddyfile"
    OPENFLUX_DIR="$BATS_TEST_TMPDIR/openflux"
    OPENFLUX_CONF="$OPENFLUX_DIR/server.conf"
    OPENFLUX_CLIENTS_DIR="$OPENFLUX_DIR/clients"
    NGINX_DECOY_DIR="$BATS_TEST_TMPDIR/decoy_www"
    NGINX_DECOY_CONF="$BATS_TEST_TMPDIR/angum-decoy.conf"
    CLIENT_META="$WORKDIR/client_meta.json"
    SUBS_DIR="$BATS_TEST_TMPDIR/subs"
    NGINX_SUBS_INC="$BATS_TEST_TMPDIR/angum-subs.inc"
    IPOPTS_GUARD_BIN="$BATS_TEST_TMPDIR/angum-ipopts-guard"
    IPOPTS_GUARD_SVC="$BATS_TEST_TMPDIR/angum-ipopts-guard.service"
    ANGUM_INSTALL_BASE="$BATS_TEST_TMPDIR/install_base"
    ANGUM_RELEASES_DIR="$ANGUM_INSTALL_BASE/releases"
    ANGUM_CURRENT_LINK="$ANGUM_INSTALL_BASE/current"
    SHORTCUT_BIN="$BATS_TEST_TMPDIR/bin_angum"

    mkdir -p "$SESSION_TMP" "$WORKDIR" "$CONF_DIR" "$CLIENTS_DIR" "$BACKUP_DIR" \
             "$NAIVE_DIR" "$OPENFLUX_CLIENTS_DIR" "$NGINX_DECOY_DIR" "$SUBS_DIR"
}
