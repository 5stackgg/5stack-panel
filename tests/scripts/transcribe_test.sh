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
deployment = one("Deployment", "transcribe")["spec"]
pod = deployment["template"]["spec"]
[container] = pod["containers"]
'"$1" "$WORK_DIR/rendered.json" || fail "see above"
}

test_every_panel_has_it_and_it_is_off() {
    check '
assert deployment["replicas"] == 0, deployment["replicas"]
assert container["image"] == "ghcr.io/5stackgg/transcribe:large-v3-turbo", container["image"]
assert container["imagePullPolicy"] == "Always", container
assert "imagePullSecrets" not in pod, pod["imagePullSecrets"]
'
}

test_the_api_may_turn_it_on_and_say_why_it_does_not_start() {
    check '
api = one("Deployment", "api")["spec"]["template"]["spec"]
granted = {}
for binding in (i for i in items if i["kind"] == "RoleBinding"):
    if {"kind": "ServiceAccount", "name": api["serviceAccountName"]}.items() <= binding["subjects"][0].items():
        for rule in one(binding["roleRef"]["kind"], binding["roleRef"]["name"])["rules"]:
            if "transcribe" in rule.get("resourceNames", ["transcribe"]):
                for resource in rule["resources"]:
                    granted.setdefault(resource, set()).update(rule["verbs"])
assert {"get", "patch"} <= granted["deployments"], granted
assert "list" in granted["pods"], granted
'
}

test_only_the_api_reaches_it_and_it_reaches_nothing() {
    check '
labels = deployment["template"]["metadata"]["labels"]
policy = one("NetworkPolicy", "transcribe")["spec"]
assert policy["podSelector"]["matchLabels"].items() <= labels.items(), policy
assert sorted(policy["policyTypes"]) == ["Egress", "Ingress"], policy
assert policy.get("egress", []) == [], policy
port = container["ports"][0]["containerPort"]
assert policy["ingress"] == [{
    "from": [{"podSelector": {"matchLabels": {"app": "api"}}}],
    "ports": [{"protocol": "TCP", "port": port}],
}], policy
assert one("Deployment", "api")["spec"]["template"]["metadata"]["labels"]["app"] == "api"
service = one("Service", "transcribe")["spec"]
assert service["type"] == "ClusterIP" and service["selector"].items() <= labels.items(), service
assert [p["port"] for p in service["ports"]] == [5100], service
assert not [i for i in items if i["kind"] in ("HTTPRoute", "Ingress") and "transcribe" in json.dumps(i)]
'
}

test_it_runs_only_where_the_label_puts_it() {
    check '
[term] = pod["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
assert term["matchExpressions"] == [{"key": "5stack-transcribe", "operator": "In", "values": ["true"]}], term
'
    grep -q 'get nodes -l 5stack-transcribe=true' "$TEST_ROOT/update.sh" ||
        fail "update.sh never looks for the label"
    grep -q "5stack-api=true -o jsonpath='{.items\[0\].metadata.name}') 5stack-transcribe=true" "$TEST_ROOT/update.sh" ||
        fail "update.sh does not give the label to the api's node"
    for script in install.sh dev.sh; do
        grep -E '^kubectl label node .* 5stack-api=true .*5stack-transcribe=true' "$TEST_ROOT/$script" >/dev/null ||
            fail "$script does not label its first node for it"
    done
}

# Under memory pressure the kubelet evicts first what uses more than it asked
# for, and of those the lowest priority. Game servers ask for nothing, and the
# smallest model holds 0.38 GB idle.
test_game_servers_come_first() {
    check '
def gib(value):
    return float(value[:-2]) / (1024 if value.endswith("Mi") else 1)
assert gib(container["resources"]["requests"]["memory"]) <= 0.25, container["resources"]
'
    check '
def cores(value):
    return float(value[:-1]) / 1000 if value.endswith("m") else float(value)
resources = container["resources"]
assert cores(resources["requests"]["cpu"]) <= 0.05, resources
assert cores(resources["limits"]["cpu"]) <= 4, resources
assert resources["limits"]["memory"], resources
assert not [name for part in resources.values() for name in part if "gpu" in name], resources
assert "runtimeClassName" not in pod, pod
assert deployment["strategy"] == {"type": "Recreate"}, deployment["strategy"]
priority = one("PriorityClass", pod["priorityClassName"])
assert priority["value"] < 0 and priority["preemptionPolicy"] == "Never", priority
assert not priority.get("globalDefault"), priority
'
}

# The panel's own scripts are run as ./update.sh, and by each other.
test_every_panel_script_can_be_run() {
    local script
    for script in "$TEST_ROOT"/*.sh; do
        [ -x "$script" ] || fail "$(basename "$script") is not executable"
    done
}

test_it_holds_no_key_and_can_write_nothing_to_disk() {
    check '
assert "volumes" not in pod and "volumeMounts" not in container, pod
assert pod["automountServiceAccountToken"] is False, pod
assert "envFrom" not in container, container
assert all("valueFrom" not in variable for variable in container["env"]), container["env"]
security = container["securityContext"]
assert security["readOnlyRootFilesystem"] is True, security
assert security["allowPrivilegeEscalation"] is False, security
assert security["capabilities"] == {"drop": ["ALL"]}, security
assert pod["securityContext"]["runAsNonRoot"] is True, pod["securityContext"]
'
}

run_tests
