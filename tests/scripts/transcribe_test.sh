#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# check PYTHON: runs it over the rendered base and NVIDIA overlay. deployment,
# pod and container are the CPU server's; servers holds both.
check() {
    kubectl kustomize "$TEST_ROOT/base" >"$WORK_DIR/rendered.yaml" || fail "kubectl kustomize base failed"
    echo --- >>"$WORK_DIR/rendered.yaml"
    kubectl kustomize "$TEST_ROOT/overlays/nvidia" >>"$WORK_DIR/rendered.yaml" || fail "kubectl kustomize overlays/nvidia failed"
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
def server(name):
    spec = one("Deployment", name)["spec"]
    [container] = spec["template"]["spec"]["containers"]
    return spec, spec["template"]["spec"], container
servers = [server("transcribe"), server("transcribe-gpu")]
deployment, pod, container = servers[0]
gpu, gpu_pod, gpu_container = servers[1]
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

# Only the NVIDIA overlay has it, so a panel without such a GPU never pulls it.
test_a_panel_with_nvidia_gpus_has_one_for_them_and_it_is_off() {
    check '
assert gpu["replicas"] == 0, gpu["replicas"]
assert gpu_container["image"] == "ghcr.io/5stackgg/transcribe:large-v3-turbo-cuda", gpu_container["image"]
assert gpu_container["imagePullPolicy"] == "Always", gpu_container
assert "imagePullSecrets" not in gpu_pod, gpu_pod["imagePullSecrets"]
'
    assert_not_contains "$(kubectl kustomize "$TEST_ROOT/base")" "transcribe:large-v3-turbo-cuda"
}

# The api moves it from node to node by name, and stops it there the moment a
# stream, render or match takes the node: it must not hold the GPU for itself.
test_on_a_gpu_it_holds_no_slot_and_gives_way_at_once() {
    check '
[term] = gpu_pod["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
assert term["matchExpressions"] == [{"key": "nvidia-gpu", "operator": "In", "values": ["true"]}], term
assert gpu_pod["runtimeClassName"] == "nvidia", gpu_pod
assert {"key": "nvidia.com/gpu", "operator": "Exists", "effect": "NoSchedule"} in gpu_pod["tolerations"], gpu_pod
assert not [name for part in gpu_container["resources"].values() for name in part if "gpu" in name], gpu_container["resources"]
assert gpu_pod["terminationGracePeriodSeconds"] <= 5, gpu_pod
assert gpu["strategy"] == {"type": "Recreate"}, gpu["strategy"]
assert gpu_pod["priorityClassName"] == pod["priorityClassName"], gpu_pod
variables = {variable["name"]: variable["value"] for variable in gpu_container["env"]}
assert variables["NVIDIA_DRIVER_CAPABILITIES"] == "compute,utility", variables
def gib(value):
    return float(value[:-2]) / (1024 if value.endswith("Mi") else 1)
assert gib(gpu_container["resources"]["requests"]["memory"]) <= 0.25, gpu_container["resources"]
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
    check '
api = one("Deployment", "api")["spec"]["template"]["spec"]
granted = set()
for binding in (i for i in items if i["kind"] == "RoleBinding"):
    if {"kind": "ServiceAccount", "name": api["serviceAccountName"]}.items() <= binding["subjects"][0].items():
        for rule in one(binding["roleRef"]["kind"], binding["roleRef"]["name"])["rules"]:
            if "deployments" in rule["resources"] and "transcribe-gpu" in rule.get("resourceNames", ["transcribe-gpu"]):
                granted.update(rule["verbs"])
assert {"get", "patch"} <= granted, granted
'
}

test_only_the_api_reaches_it_and_it_reaches_nothing() {
    check '
def chosen(selector):
    return sorted(i["metadata"]["name"] for i in items if i["kind"] == "Deployment"
                  and selector.items() <= i["spec"]["template"]["metadata"]["labels"].items())
policy = one("NetworkPolicy", "transcribe")["spec"]
assert chosen(policy["podSelector"]["matchLabels"]) == ["transcribe", "transcribe-gpu"], policy
assert sorted(policy["policyTypes"]) == ["Egress", "Ingress"], policy
assert policy.get("egress", []) == [], policy
port = container["ports"][0]["containerPort"]
assert policy["ingress"] == [{
    "from": [{"podSelector": {"matchLabels": {"app": "api"}}}],
    "ports": [{"protocol": "TCP", "port": port}],
}], policy
assert one("Deployment", "api")["spec"]["template"]["metadata"]["labels"]["app"] == "api"
service = one("Service", "transcribe")["spec"]
assert service["type"] == "ClusterIP" and chosen(service["selector"]) == ["transcribe", "transcribe-gpu"], service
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
for _, pod, container in servers:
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
