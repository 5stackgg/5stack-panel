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

test_the_api_may_turn_it_on_and_label_its_node_but_change_no_service() {
    check '
api = one("Deployment", "api")["spec"]["template"]["spec"]
allowed = {"deployments": set(), "nodes": set(), "services": set()}
for binding in (i for i in items if i["kind"] in ("RoleBinding", "ClusterRoleBinding")):
    if {"kind": "ServiceAccount", "name": api["serviceAccountName"]}.items() <= binding["subjects"][0].items():
        for rule in one(binding["roleRef"]["kind"], binding["roleRef"]["name"])["rules"]:
            for resource in set(rule.get("resources", [])) & set(allowed):
                if resource == "services" or "resourceNames" not in rule:
                    allowed[resource].update(rule["verbs"])
assert {"get", "watch", "patch"} <= allowed["deployments"], allowed
assert {"list", "patch"} <= allowed["nodes"], allowed
assert not {"patch", "update"} & allowed["services"], allowed
'
}

test_turning_it_on_never_starts_an_extraction() {
    check '
[auto] = [variable for variable in container["env"] if variable["name"] == "INVENTORY_AUTO_EXTRACT"]
assert auto["value"] == "0", auto
'
}

# The figures are the extraction's own: SCENE_MAP_MAX_MB and DECOMPILE_WORKER_MB.
test_a_whole_extraction_fits_in_its_memory_limit() {
    check '
limit = container["resources"]["limits"]
assert set(limit) == {"memory"} and limit["memory"].endswith("Gi"), limit
room = int(limit["memory"][:-2]) * 1024 - 2048
[jobs] = [int(variable["value"]) for variable in container["env"] if variable["name"] == "INVENTORY_EXTRACT_MAX_JOBS"]
assert 7680 <= room, "the largest step does not fit"
assert jobs * 3300 <= room, "%d workers do not fit" % jobs
assert container["resources"]["requests"]["memory"] == "256Mi", "a node must hold the limit before it starts"
'
}

# AppArmor stays off: containerd's profile refuses the signals an extraction is
# watched and stopped with.
test_it_has_only_the_rights_it_needs() {
    check '
assert container["securityContext"] == {
    "allowPrivilegeEscalation": False,
    "capabilities": {"drop": ["ALL"], "add": ["CHOWN", "DAC_OVERRIDE", "FOWNER"]},
    "seccompProfile": {"type": "RuntimeDefault"},
}, container["securityContext"]
assert pod["securityContext"] == {"appArmorProfile": {"type": "Unconfined"}}, pod["securityContext"]
assert not {"hostNetwork", "hostPID", "hostIPC"} & set(pod), pod
[game] = [mount for mount in container["volumeMounts"] if mount["name"] == "cs2-game"]
assert game["readOnly"] is True, game
'
}

# apply_with LIVE: what apply_overlay applies of base when the cluster answers
# LIVE for the inventory's replicas, as "name replicas" lines.
apply_with() {
    kubectl kustomize "$TEST_ROOT/base" >"$WORK_DIR/base.yaml" || fail "kubectl kustomize base failed"
    mkdir -p "$WORK_DIR/panel/base" "$WORK_DIR/bin"
    printf '#!/bin/sh\ncat "%s"\n' "$WORK_DIR/base.yaml" >"$WORK_DIR/panel/kustomize"
    cat >"$WORK_DIR/bin/kubectl" <<EOF
#!/bin/sh
case "\$*" in
    *"get deployment inventory --ignore-not-found"*) $1 ;;
    "apply -f "*) cp "\$3" "$WORK_DIR/applied.yaml" ;;
esac
EOF
    chmod +x "$WORK_DIR/panel/kustomize" "$WORK_DIR/bin/kubectl"
    (
        export PATH="$WORK_DIR/bin:$PATH" PANEL_DIR="$WORK_DIR/panel" KUBECONFIG=""
        # shellcheck source=utils/colors.sh
        source "$TEST_ROOT/utils/colors.sh"
        # shellcheck source=utils/apply_overlay.sh
        source "$TEST_ROOT/utils/apply_overlay.sh"
        apply_overlay base 1 0
    ) >"$WORK_DIR/output" 2>&1
}

test_an_update_leaves_a_running_inventory_running() {
    apply_with 'printf 1' || fail "apply_overlay failed: $(cat "$WORK_DIR/output")"
    assert_eq "$(diff "$WORK_DIR/base.yaml" "$WORK_DIR/applied.yaml" | grep '^[<>]')" "<   replicas: 0
>   replicas: 1"
    assert_contains "$(grep -A 12 '^  name: inventory$' "$WORK_DIR/applied.yaml")" "replicas: 1"
}

test_a_new_install_and_one_that_is_off_start_none() {
    local live
    for live in ':' 'printf 0'; do
        apply_with "$live" || fail "apply_overlay failed: $(cat "$WORK_DIR/output")"
        cmp "$WORK_DIR/base.yaml" "$WORK_DIR/applied.yaml" || fail "the base was changed"
    done
}

test_nothing_is_applied_when_the_cluster_does_not_say_if_it_runs() {
    apply_with 'echo "Forbidden" >&2; exit 1' && fail "apply_overlay carried on"
    [ ! -e "$WORK_DIR/applied.yaml" ] || fail "it was applied"
    assert_contains "$(cat "$WORK_DIR/output")" "Forbidden"
}

test_it_asks_the_api_who_someone_is_for_its_own_feature() {
    check '
variables = {variable["name"]: variable for variable in container["env"]}
assert variables["FIVESTACK_AUTH_URL"]["value"] == "http://api:5585/plugins/authorize?feature=inventory", variables
assert variables["DATABASE_URL"]["valueFrom"]["secretKeyRef"] == {"name": "inventory-database", "key": "DATABASE_URL"}, variables
assert "timescaledb-secrets" not in json.dumps(deployment), "the inventory gets the main database user"
assert pod["automountServiceAccountToken"] is False, pod
'
}

# Listing data here would put it back over the api's on every update.
test_the_api_alone_fills_in_its_database_address() {
    check '
secret = one("Secret", "inventory-database")
assert not secret.get("data") and not secret.get("stringData"), secret
rules = one("Role", "server-creator-role")["rules"]
[verbs] = [r["verbs"] for r in rules if "inventory-database" in r.get("resourceNames", [])]
assert "patch" in verbs and "create" not in verbs, verbs
'
}

# plugin.sh takes a node that has this label without asking, so only the api
# gives it, once the inventory is turned on.
test_no_script_labels_a_node_for_it() {
    local script
    for script in install.sh update.sh dev.sh; do
        ! grep -n '5stack-inventory' "$TEST_ROOT/$script" || fail "$script labels a node for it"
    done
    check '
[term] = pod["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
assert term["matchExpressions"] == [{"key": "5stack-inventory", "operator": "In", "values": ["true"]}], term
'
}

run_tests
