#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

setup_panel() {
    mkdir -p "$WORK_DIR/bin" "$WORK_DIR/panel/utils"
    cp "$TEST_ROOT/install.sh" "$WORK_DIR/panel/install.sh"
    cp "$TEST_ROOT/utils/colors.sh" "$WORK_DIR/panel/utils/colors.sh"
    cat >"$WORK_DIR/panel/utils/utils.sh" <<'EOF'
echo "setup started"
exit 0
EOF
    cat >"$WORK_DIR/bin/uname" <<'EOF'
#!/bin/bash
echo "$FAKE_UNAME_M"
EOF
    chmod +x "$WORK_DIR/bin/uname"
}

run_install() {
    PATH="$WORK_DIR/bin:$PATH" \
        FAKE_UNAME_M="$1" \
        K3S_KUBECONFIG="$WORK_DIR/k3s.yaml" \
        bash "$WORK_DIR/panel/install.sh" >"$WORK_DIR/output" 2>&1
    STATUS=$?
}

test_a_new_arm_server_is_refused_before_setup() {
    local arch
    setup_panel
    for arch in aarch64 arm64 armv7l; do
        run_install "$arch"
        assert_eq "$STATUS" "1"
        assert_contains "$(cat "$WORK_DIR/output")" "ARM servers aren't supported"
        assert_not_contains "$(cat "$WORK_DIR/output")" "setup started"
    done
}

test_an_arm_server_that_already_runs_k3s_goes_on() {
    setup_panel
    touch "$WORK_DIR/k3s.yaml"
    run_install aarch64
    assert_eq "$STATUS" "0"
    assert_contains "$(cat "$WORK_DIR/output")" "setup started"
}

test_an_x86_64_server_goes_on() {
    setup_panel
    run_install x86_64
    assert_eq "$STATUS" "0"
    assert_contains "$(cat "$WORK_DIR/output")" "setup started"
}

run_tests
