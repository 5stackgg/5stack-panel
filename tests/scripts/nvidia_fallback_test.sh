#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE="$TEST_ROOT/base/game-server-node-connector/daemonset.yaml"
NVIDIA="$TEST_ROOT/overlays/nvidia/game-server-node-connector-nvidia.yaml"
FALLBACK="$TEST_ROOT/overlays/nvidia/game-server-node-connector-nvidia-fallback.yaml"
NVIDIA_PLUGIN="$TEST_ROOT/overlays/nvidia/nvidia-plugin.yaml"
STUDIO_PROGRAM="$TEST_ROOT/overlays/studio-program/daemonset.yaml"

require_fallback() {
    [ -f "$FALLBACK" ] || fail "no fallback DaemonSet at $FALLBACK"
}

mounts() {
    sed -n '/^ *volumeMounts:/,$p' "$1"
}

test_the_fallback_mounts_what_the_connector_does() {
    require_fallback
    assert_eq "$(mounts "$FALLBACK")" "$(mounts "$NVIDIA")"
    assert_eq "$(mounts "$FALLBACK")" "$(mounts "$BASE")"
}

test_a_node_that_is_off_never_holds_back_the_others() {
    for manifest in "$BASE" "$NVIDIA" "$FALLBACK" "$NVIDIA_PLUGIN" "$STUDIO_PROGRAM"; do
        assert_contains "$(cat "$manifest")" "maxUnavailable: 1000"
    done
}

# The NVIDIA runtime hook fails on NVML when the driver isn't loaded.
test_the_fallback_starts_without_the_nvidia_runtime() {
    require_fallback
    assert_not_contains "$(cat "$FALLBACK")" "runtimeClassName"
    assert_not_contains "$(cat "$FALLBACK")" "NVIDIA_VISIBLE_DEVICES"
}

# On hostNetwork a containerPort is a hostPort, and the NVIDIA connector's pod
# holds 8585 on the node even when it can't start.
test_the_fallback_claims_no_host_port() {
    require_fallback
    assert_not_contains "$(cat "$FALLBACK")" "containerPort"
}

test_the_fallback_runs_only_on_nvidia_gpu_nodes_as_the_fallback() {
    require_fallback
    assert_contains "$(cat "$FALLBACK")" 'key: nvidia-gpu
                    operator: In
                    values: ["true"]'
    assert_contains "$(cat "$FALLBACK")" '- name: NVIDIA_DRIVER_FALLBACK
              value: "true"'
    assert_contains "$(cat "$FALLBACK")" "image: ghcr.io/5stackgg/game-server-node-connector:latest"
}

# Unprivileged containers get /sys/firmware masked, so the Secure Boot check
# would never fire.
test_the_fallback_reads_the_host_like_the_connector() {
    require_fallback
    assert_contains "$(cat "$FALLBACK")" "hostNetwork: true"
    assert_contains "$(cat "$FALLBACK")" "privileged: true"
    assert_contains "$(cat "$FALLBACK")" "serviceAccountName: game-server-node-connector"
}

rendered_fallback() {
    kubectl kustomize "$TEST_ROOT/overlays/nvidia" | awk '
        function emit() {
            if (doc ~ /\nkind: DaemonSet\n/ && doc ~ /\n  name: game-server-node-connector-nvidia-fallback\n/) {
                print doc
            }
            doc = ""
        }
        /^---$/ { emit(); next }
        { doc = doc "\n" $0 }
        END { doc = doc "\n"; emit() }
    '
}

test_the_fallback_runs_only_on_gpu_nodes_the_api_labels_for_it() {
    require_fallback
    rendered="$(rendered_fallback)"
    [ -n "$rendered" ] || fail "kubectl kustomize overlays/nvidia rendered no fallback DaemonSet"
    assert_contains "$rendered" '- matchExpressions:
              - key: nvidia-gpu
                operator: In
                values:
                - "true"
              - key: 5stack-nvidia-fallback
                operator: In
                values:
                - "true"'
}

test_the_nvidia_overlay_deploys_the_fallback() {
    assert_contains "$(cat "$TEST_ROOT/overlays/nvidia/kustomization.yaml")" "- game-server-node-connector-nvidia-fallback.yaml"
}

run_tests
