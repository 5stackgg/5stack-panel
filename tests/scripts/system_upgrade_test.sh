#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

render_base() {
    kubectl kustomize "$TEST_ROOT/base" || fail "kubectl kustomize base failed"
}

# The controller only upgrades nodes a Plan selects, and k3s updates are an
# admin's call from the panel, so a Plan in the manifests would upgrade every
# install the moment update.sh applies it.
test_no_plan_ships_with_the_panel() {
    rendered="$(render_base)"
    assert_contains "$rendered" "name: plans.upgrade.cattle.io"
    assert_contains "$rendered" "image: rancher/system-upgrade-controller:v0.20.2"
    if grep -q '^kind: Plan$' <<<"$rendered"; then
        fail "base renders a Plan"
    fi
}

test_the_api_can_manage_plans() {
    assert_contains "$(render_base)" "name: server-creator-upgrades"
    role="$(cat "$TEST_ROOT/base/system-upgrade/api-role.yaml")"
    assert_contains "$role" "namespace: system-upgrade"
    assert_contains "$role" "'upgrade.cattle.io'"
    assert_contains "$role" "- plans"
    for verb in create get list delete; do
        assert_contains "$role" "- $verb"
    done
    binding="$(cat "$TEST_ROOT/base/system-upgrade/api-role-binding.yaml")"
    grep -qx '  name: server-creator' <<<"$binding" || fail "the binding's subject is not server-creator"
    grep -qx '  namespace: 5stack' <<<"$binding" || fail "the binding's subject is not in the 5stack namespace"
}

# One top-level object of the rendered base, picked by kind and name.
rendered_object() {
    awk -v kind="kind: $1" -v name="  name: $2" '
        /^---$/ { if (k && n) printf "%s", doc; doc = ""; k = n = 0; next }
        { doc = doc $0 "\n" }
        $0 == kind { k = 1 }
        $0 == name { n = 1 }
        END { if (k && n) printf "%s", doc }
    ' <<<"$(render_base)"
}

# k3s 1.37's gateway-api-crd chart fails every install on k3s v1.37.3 until
# its forceConflicts is off, and k3s turns it back on at every restart.
test_the_api_can_repair_k3s_gateway_api_chart() {
    role="$(rendered_object Role server-creator-k3s-charts)"
    [ -n "$role" ] || fail "base renders no Role server-creator-k3s-charts"
    grep -qx '  namespace: kube-system' <<<"$role" || fail "the Role is not in kube-system"
    assert_contains "$role" "- helm.cattle.io"
    assert_contains "$role" "- helmcharts"
    assert_contains "$role" "- gateway-api-crd"
    for verb in get patch; do
        assert_contains "$role" "- $verb"
    done
    binding="$(rendered_object RoleBinding server-creator-k3s-charts)"
    [ -n "$binding" ] || fail "base renders no RoleBinding server-creator-k3s-charts"
    grep -qx '  namespace: kube-system' <<<"$binding" || fail "the RoleBinding is not in kube-system"
    [ "$(grep -cx '  name: server-creator-k3s-charts' <<<"$binding")" = 2 ] || fail "the RoleBinding does not refer to the Role"
    grep -qx '  name: server-creator' <<<"$binding" || fail "the binding's subject is not server-creator"
    grep -qx '  namespace: 5stack' <<<"$binding" || fail "the binding's subject is not in the 5stack namespace"
}

# Bumping the controller means replacing both files with a release's assets
# and updating these sums from its sha256sum-amd64.txt.
test_vendored_manifests_match_the_release() {
    cd "$TEST_ROOT/base/system-upgrade" || fail "no base/system-upgrade"
    assert_eq "$(sha256sum crd.yaml | cut -d' ' -f1)" "1fb061e0d8bf9534da0145e614a9e03ca376cd5d1adcca17d13cfa12e211c48c"
    assert_eq "$(sha256sum system-upgrade-controller.yaml | cut -d' ' -f1)" "fd474b662d1f2b74ab150d95b6482869e1fd1f27ceee54b13e94b92292097969"
}

run_tests
