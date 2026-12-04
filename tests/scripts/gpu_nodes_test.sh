#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

STUB_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/stub" && pwd)"

label_gpu_nodes_in_stub() {
    (
        export PATH="$STUB_BIN:$PATH" KUBECONFIG=/dev/null
        # shellcheck source=utils/colors.sh
        source "$TEST_ROOT/utils/colors.sh"
        # shellcheck source=utils/gpu_nodes.sh
        source "$TEST_ROOT/utils/gpu_nodes.sh"
        label_gpu_nodes "$@"
    ) >"$WORK_DIR/output" 2>&1
}

run_label_gpu_nodes() {
    label_gpu_nodes_in_stub "$@" || fail "label_gpu_nodes exited $?: $(cat "$WORK_DIR/output")"
}

labels() {
    sed 's/^--kubeconfig=\/dev\/null label node //' "$WORK_DIR/calls" 2>/dev/null || true
}

test_an_amd_node_gets_the_vendor_label_and_loses_nvidia_gpu() {
    run_label_gpu_nodes "gpu-1" "gpu-1" "" "gpu-1" ""
    assert_eq "$(labels)" "gpu-1 5stack-game-streamer=true 5stack-gpu-vendor=amd nvidia-gpu- 5stack-gpu-integrated- --overwrite"
}

test_an_integrated_amd_node_is_opted_in() {
    run_label_gpu_nodes "apu-1 gpu-1" "apu-1 gpu-1" "" "apu-1 gpu-1" "apu-1"
    assert_eq "$(labels)" "apu-1 5stack-game-streamer=true 5stack-gpu-vendor=amd 5stack-gpu-integrated=true nvidia-gpu- --overwrite
gpu-1 5stack-game-streamer=true 5stack-gpu-vendor=amd nvidia-gpu- 5stack-gpu-integrated- --overwrite"
}

test_an_nvidia_node_drops_the_amd_labels() {
    run_label_gpu_nodes "gpu-1" "gpu-1" "gpu-1" "" ""
    assert_eq "$(labels)" "gpu-1 5stack-game-streamer=true nvidia-gpu=true 5stack-gpu-vendor- 5stack-gpu-integrated- --overwrite"
}

test_a_deselected_node_loses_every_gpu_label() {
    run_label_gpu_nodes "gpu-1 gpu-2" "gpu-1" "gpu-1 gpu-2" "gpu-1 gpu-2" ""
    assert_contains "$(labels)" "gpu-2 nvidia-gpu- 5stack-gpu-vendor- 5stack-gpu-integrated- 5stack-game-streamer-"
    assert_contains "$(cat "$WORK_DIR/output")" "gpu-2: GPU labels removed"
}

test_a_node_never_selected_is_left_alone() {
    run_label_gpu_nodes "game-1 gpu-1" "gpu-1" "gpu-1" "gpu-1" ""
    assert_not_contains "$(labels)" "game-1"
}

test_a_node_whose_name_contains_another_is_not_mistaken_for_it() {
    run_label_gpu_nodes "gpu-1 gpu-10" "gpu-10" "" "gpu-10" ""
    assert_not_contains "$(labels)" "gpu-1 "
}

test_an_integrated_node_whose_name_contains_another_does_not_opt_that_one_in() {
    run_label_gpu_nodes "apu-1 apu-10" "apu-1 apu-10" "" "apu-1 apu-10" "apu-10"
    assert_contains "$(labels)" "apu-1 5stack-game-streamer=true 5stack-gpu-vendor=amd nvidia-gpu- 5stack-gpu-integrated- --overwrite"
}

test_one_panel_labels_each_node_with_its_own_vendor() {
    run_label_gpu_nodes "nv-1 amd-1" "nv-1 amd-1" "" "amd-1" ""
    assert_eq "$(labels)" "nv-1 5stack-game-streamer=true nvidia-gpu=true 5stack-gpu-vendor- 5stack-gpu-integrated- --overwrite
amd-1 5stack-game-streamer=true 5stack-gpu-vendor=amd nvidia-gpu- 5stack-gpu-integrated- --overwrite"
}

test_an_amd_node_whose_name_contains_another_does_not_make_that_one_amd() {
    run_label_gpu_nodes "gpu-1 gpu-10" "gpu-1 gpu-10" "" "gpu-10" ""
    assert_contains "$(labels)" "gpu-1 5stack-game-streamer=true nvidia-gpu=true 5stack-gpu-vendor- 5stack-gpu-integrated- --overwrite"
}

test_integrated_graphics_on_an_nvidia_node_is_not_labelled() {
    run_label_gpu_nodes "gpu-1" "gpu-1" "" "" "gpu-1"
    assert_eq "$(labels)" "gpu-1 5stack-game-streamer=true nvidia-gpu=true 5stack-gpu-vendor- 5stack-gpu-integrated- --overwrite"
}

vendor_of() {
    (
        export PATH="$STUB_BIN:$PATH" KUBECONFIG=/dev/null
        # shellcheck source=utils/gpu_nodes.sh
        source "$TEST_ROOT/utils/gpu_nodes.sh"
        gpu_node_vendor "$1"
    )
}

test_a_node_labelled_nvidia_reads_as_nvidia() {
    printf '%s' '{"kubernetes.io/hostname":"gpu-1","nvidia-gpu":"true"}' >"$WORK_DIR/labels-gpu-1"
    assert_eq "$(vendor_of gpu-1)" "nvidia"
}

test_a_node_labelled_amd_reads_as_amd() {
    printf '%s' '{"5stack-gpu-integrated":"true","5stack-gpu-vendor":"amd"}' >"$WORK_DIR/labels-apu-1"
    assert_eq "$(vendor_of apu-1)" "amd"
}

test_a_node_without_gpu_labels_has_no_vendor() {
    printf '%s' '{"kubernetes.io/hostname":"game-1"}' >"$WORK_DIR/labels-game-1"
    assert_eq "$(vendor_of game-1)" ""
}

test_a_node_kubectl_cannot_read_has_no_vendor() {
    vendor_of gone-1 >"$WORK_DIR/vendor" || fail "gpu_node_vendor exited $?"
    assert_eq "$(cat "$WORK_DIR/vendor")" ""
}

test_a_failed_label_stops_with_the_error_instead_of_reporting_success() {
    touch "$WORK_DIR/label-fails"
    label_gpu_nodes_in_stub "gpu-1" "gpu-1" "" "gpu-1" "" && fail "label_gpu_nodes succeeded"
    assert_contains "$(cat "$WORK_DIR/output")" 'gpu-1: Error from server (Forbidden)'
    assert_not_contains "$(cat "$WORK_DIR/output")" "labeled as GPU node"
}

run_tests
