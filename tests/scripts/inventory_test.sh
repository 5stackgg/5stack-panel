#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# check PYTHON: runs it over the rendered base.
check() {
    kubectl kustomize "$TEST_ROOT/base" >"$WORK_DIR/rendered.yaml" || fail "kubectl kustomize base failed"
    KUBECONFIG=/dev/null kubectl patch --local -o json --type merge -p '{}' -f "$WORK_DIR/rendered.yaml" >"$WORK_DIR/rendered.json" ||
        fail "could not read base as JSON"
    python3 -I -c 'import json, sys
decoder, text, items, at = json.JSONDecoder(), open(sys.argv[1]).read(), [], 0
while text[at:].strip():
    at = len(text) - len(text[at:].lstrip())
    item, at = decoder.raw_decode(text, at)
    items.extend(item["items"] if item["kind"] == "List" else [item])
def one(kind, name):
    [found] = [i for i in items if i["kind"] == kind and i["metadata"]["name"] == name]
    return found
deployment = one("Deployment", "inventory")["spec"]
pod = deployment["template"]["spec"]
[container] = pod["containers"]
'"$1" "$WORK_DIR/rendered.json" || fail "see above"
}

test_every_panel_has_it_and_it_is_off() {
    check '
assert deployment["replicas"] == 0, deployment["replicas"]
assert deployment["strategy"] == {"type": "Recreate"}, deployment["strategy"]
assert container["image"] == "ghcr.io/5stackgg/inventory:latest", container["image"]
assert "imagePullSecrets" not in pod, pod["imagePullSecrets"]
'
}

# Nothing else may pull an image before the inventory is turned on.
test_nothing_else_names_its_image() {
    check '
named = [i["metadata"]["name"] for i in items if "5stackgg/inventory" in json.dumps(i)]
assert named == ["inventory"], named
'
}

# The plugin installs these names into the same namespace.
test_it_takes_no_name_the_plugin_uses() {
    check '
taken = {"inventory-frontend", "inventory-backend", "inventory-api", "inventory-config", "inventory-secrets"}
clash = [i["kind"] + "/" + i["metadata"]["name"] for i in items if i["metadata"]["name"] in taken]
assert not clash, clash
assert one("Service", "inventory")["spec"]["selector"] == {"app": "inventory"}
assert deployment["selector"]["matchLabels"] == {"app": "inventory"}, deployment["selector"]
'
}

test_the_api_may_turn_it_on_and_change_only_the_plugins_services() {
    check '
api = one("Deployment", "api")["spec"]["template"]["spec"]
deployments, services = set(), []
for binding in (i for i in items if i["kind"] == "RoleBinding"):
    if {"kind": "ServiceAccount", "name": api["serviceAccountName"]}.items() <= binding["subjects"][0].items():
        for rule in one(binding["roleRef"]["kind"], binding["roleRef"]["name"])["rules"]:
            if "deployments" in rule["resources"] and "resourceNames" not in rule:
                deployments.update(rule["verbs"])
            if "services" in rule["resources"] and {"patch", "update"} & set(rule["verbs"]):
                services.append((rule.get("resourceNames"), rule["verbs"]))
assert {"get", "watch", "patch"} <= deployments, deployments
assert services == [(["inventory-frontend", "inventory-backend"], ["patch"])], services
'
}

test_it_asks_the_api_who_someone_is_for_its_own_feature() {
    check '
variables = {variable["name"]: variable for variable in container["env"]}
assert variables["FIVESTACK_AUTH_URL"]["value"] == "http://api:5585/plugins/authorize?feature=inventory", variables
assert variables["DATABASE_URL"]["valueFrom"]["secretKeyRef"] == {"name": "timescaledb-secrets", "key": "POSTGRES_CONNECTION_STRING"}, variables
assert pod["automountServiceAccountToken"] is False, pod
'
}

# labels LABELLED runs update.sh's own lines for it. LABELLED is the node that already has it.
labels() {
    local block
    block="$(awk '/get nodes -l 5stack-inventory=true/ { on = 1 } on { print } on && /^fi$/ { exit }' "$TEST_ROOT/update.sh")"
    [ -n "$block" ] || fail "update.sh never looks for the label"
    mkdir -p "$WORK_DIR/bin"
    cat >"$WORK_DIR/bin/kubectl" <<'EOF'
#!/bin/bash
case "$*" in
    *"get nodes -l 5stack-inventory=true"*) [ -z "$LABELLED" ] || echo "node/$LABELLED" ;;
    *"get nodes -l 5stack-api=true"*) echo panel ;;
    *"label node"*) echo "$*" >>"$WORK_DIR/labelled" ;;
esac
EOF
    chmod +x "$WORK_DIR/bin/kubectl"
    PATH="$WORK_DIR/bin:$PATH" LABELLED="$1" KUBECONFIG=/dev/null bash -c "$block" || fail "the lines failed"
}

test_an_update_labels_the_apis_node_when_no_node_has_it() {
    labels ""
    assert_eq "$(cat "$WORK_DIR/labelled")" "--kubeconfig=/dev/null label node panel 5stack-inventory=true --overwrite"
}

test_an_update_leaves_a_label_that_is_there() {
    labels games
    [ ! -f "$WORK_DIR/labelled" ] || fail "it was labelled again: $(cat "$WORK_DIR/labelled")"
}

test_a_new_install_labels_its_first_node() {
    local script
    for script in install.sh dev.sh; do
        grep -E '^kubectl label node .* 5stack-api=true .*5stack-inventory=true' "$TEST_ROOT/$script" >/dev/null ||
            fail "$script does not label its first node for it"
    done
    check '
[term] = pod["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
assert term["matchExpressions"] == [{"key": "5stack-inventory", "operator": "In", "values": ["true"]}], term
'
}

run_tests
