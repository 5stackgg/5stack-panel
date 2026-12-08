#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PROGRAM="$TEST_ROOT/overlays/studio-program"
BUSYBOX="busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
STREAMER="ghcr.io/5stackgg/game-streamer:latest"

# render DIR: $WORK_DIR/rendered.json, the kustomization as one JSON list.
render() {
    kubectl kustomize "$1" >"$WORK_DIR/rendered.yaml" || fail "kubectl kustomize $1 failed"
    KUBECONFIG=/dev/null kubectl patch --local -o json --type merge -p '{}' -f "$WORK_DIR/rendered.yaml" |
        python3 -I -c 'import json, sys
decoder, text, items, at = json.JSONDecoder(), sys.stdin.read(), [], 0
while text[at:].strip():
    item, end = decoder.raw_decode(text[at:].lstrip())
    at = len(text) - len(text[at:].lstrip()) + end
    items.extend(item.get("items", [item]) if item.get("kind") == "List" else [item])
json.dump(items, sys.stdout)' >"$WORK_DIR/rendered.json" || fail "could not read $1 as JSON"
}

query() {
    python3 -I -c "import json, sys
items = json.load(open(sys.argv[1]))
$1" "$WORK_DIR/rendered.json"
}

needs_docker() {
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        return 0
    fi
    [ -z "${CI:-}" ] || fail "docker is required in CI"
    echo "skipped: no docker"
    return 1
}

# sandbox [DOCKER_ARGS...]: what Chromium's namespace sandbox asks for, as the
# program pod's user with every capability dropped.
sandbox() {
    docker run --rm --user 10001:10001 --cap-drop ALL --read-only "$@" "$BUSYBOX" \
        unshare -U -p -n -f -r sh -c 'chroot / true && echo SANDBOX-OK' 2>&1
}

test_the_program_service_account_has_no_roles() {
    render "$TEST_ROOT/base"
    assert_eq "$(query 'print([i.get("automountServiceAccountToken") for i in items if i["kind"] == "ServiceAccount" and i["metadata"]["name"] == "studio-program"])')" "[False]"
    assert_eq "$(query 'print([i["metadata"]["name"] for i in items if i["kind"] in ("RoleBinding", "ClusterRoleBinding") and any(s.get("name") == "studio-program" for s in i.get("subjects", []))])')" "[]"
}

test_the_api_reviews_tokens_and_creates_no_secrets() {
    render "$TEST_ROOT/base"
    rules='[r for i in items if i["kind"] in ("Role", "ClusterRole") and i["metadata"]["name"].startswith("server-creator") for r in i["rules"]]'
    assert_eq "$(query "print([r['verbs'] for r in $rules if 'tokenreviews' in r['resources']])")" "[['create']]"
    assert_eq "$(query "print([r for r in $rules if 'secrets' in r['resources'] and 'create' in r['verbs']])")" "[]"
    assert_eq "$(query "print([r for r in $rules if 'serviceaccounts/token' in r['resources']])")" "[]"
}

test_the_program_pod_reaches_only_dns_web_api_mediamtx_and_public_outputs() {
    render "$TEST_ROOT/base"
    query '
[policy] = [i for i in items if i["kind"] == "NetworkPolicy" and i["metadata"]["name"] == "studio-program"]
spec = policy["spec"]
assert spec["podSelector"]["matchLabels"] == {"app": "game-streamer", "role": "studio-program"}, spec["podSelector"]
assert spec["policyTypes"] == ["Ingress", "Egress"] and spec["ingress"] == [], spec
private = {"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16", "127.0.0.0/8", "10.42.0.0/16", "10.43.0.0/16"}
for rule in spec["egress"]:
    ports = {(p["protocol"], p["port"]) for p in rule["ports"]}
    for peer in rule["to"]:
        block = peer.get("ipBlock")
        if block is None:
            continue
        assert block["cidr"] == "0.0.0.0/0", block
        if ports <= {("UDP", 8890), ("UDP", 8189)}:
            continue
        assert ports <= {("TCP", 443), ("TCP", 1935)}, ports
        assert private <= set(block.get("except", [])), block
def pods(labels):
    return [r for r in spec["egress"] if any(p.get("podSelector", {}).get("matchLabels") == labels for p in r["to"])]
assert [p["port"] for r in pods({"app": "api"}) for p in r["ports"]] == [5585], pods({"app": "api"})
assert [p["port"] for r in pods({"app": "web"}) for p in r["ports"]] == [3000], pods({"app": "web"})
selected = [p for r in spec["egress"] for p in r["to"] if "ipBlock" not in p]
assert all(p.get("podSelector", {}).get("matchLabels") in ({"app": "api"}, {"app": "web"}, {"k8s-app": "kube-dns"}) for p in selected), selected
dns = [r for r in spec["egress"] if any(p.get("podSelector", {}).get("matchLabels") == {"k8s-app": "kube-dns"} for p in r["to"])]
assert len(dns) == 1, dns
' || fail "the studio-program NetworkPolicy is wrong"
}

test_the_profiles_daemonset_runs_on_nvidia_and_amd_gpu_nodes() {
    render "$PROGRAM"
    query '
[ds] = [i for i in items if i["kind"] == "DaemonSet" and i["metadata"]["name"] == "studio-program-profiles"]
spec = ds["spec"]["template"]["spec"]
assert ds["metadata"]["namespace"] == "5stack"
assert "nodeSelector" not in spec, spec["nodeSelector"]
terms = spec["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
assert terms == [
    {"matchExpressions": [{"key": "nvidia-gpu", "operator": "In", "values": ["true"]}]},
    {"matchExpressions": [{"key": "5stack-gpu-vendor", "operator": "In", "values": ["amd"]}]},
], terms
assert spec["automountServiceAccountToken"] is False
[install] = spec["initContainers"]
assert install["securityContext"] == {"privileged": True}
[hold] = spec["containers"]
assert hold["securityContext"]["capabilities"] == {"drop": ["ALL"]} and "privileged" not in hold["securityContext"]
[volume] = [v for v in spec["volumes"] if v["name"] == "profiles"]
[config] = [i for i in items if i["kind"] == "ConfigMap" and i["metadata"]["name"] == volume["configMap"]["name"]]
assert sorted(config["data"]) == ["apparmor", "apparmor-publisher", "install.sh", "seccomp.json"], sorted(config["data"])
' || fail "the studio-program-profiles DaemonSet is wrong"
}

# A mixed panel installs both overlays, so only one of them may carry it.
test_the_nvidia_overlay_leaves_the_profiles_to_their_own() {
    render "$TEST_ROOT/overlays/nvidia"
    assert_eq "$(query 'print([i["metadata"]["name"] for i in items if "studio-program" in i["metadata"]["name"]])')" "[]"
}

# Bumping the upstream profile means replacing upstream-default.json with
# moby/profiles' seccomp/default.json, updating this sum, and regenerating.
test_the_seccomp_profile_is_made_from_the_vendored_upstream() {
    assert_eq "$(sha256sum "$PROGRAM/upstream-default.json" | cut -d' ' -f1)" "3320527d4568265ac97a077609b1bfd4cfd0d789eeb9239b7e094b1526675406"
    python3 -I "$PROGRAM/make-seccomp.py" "$PROGRAM/upstream-default.json" >"$WORK_DIR/seccomp.json" || fail "make-seccomp.py failed"
    diff -u "$PROGRAM/seccomp.json" "$WORK_DIR/seccomp.json" || fail "seccomp.json is stale: rerun make-seccomp.py"
}

test_the_seccomp_profile_lets_only_the_sandbox_namespaces_through() {
    needs_docker || return 0
    assert_not_contains "$(sandbox)" "SANDBOX-OK"
    assert_contains "$(sandbox --security-opt "seccomp=$PROGRAM/seccomp.json")" "SANDBOX-OK"
    for flags in -m -u -i; do
        output="$(docker run --rm --user 10001:10001 --cap-drop ALL --security-opt "seccomp=$PROGRAM/seccomp.json" "$BUSYBOX" unshare -U -r "$flags" true 2>&1)" &&
            fail "unshare $flags passed: $output"
        assert_contains "$output" "Operation not permitted"
    done
}

# Ubuntu 23.10+ hands an unconfined or docker-default process's new user
# namespace no capabilities; only a profile with the userns rule escapes that.
test_the_apparmor_profile_lets_the_sandbox_make_user_namespaces() {
    needs_docker || return 0
    if [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" != "1" ] || ! command -v apparmor_parser >/dev/null 2>&1; then
        [ -z "${CI:-}" ] || fail "CI's runner should restrict unprivileged user namespaces"
        echo "skipped: this host does not restrict unprivileged user namespaces"
        return 0
    fi
    sed 's/5stack-studio-program/5stack-studio-program-nouserns/g; /^  userns,$/d' "$PROGRAM/apparmor" >"$WORK_DIR/nouserns"
    sudo apparmor_parser -r "$PROGRAM/apparmor" || fail "the profile does not load"
    sudo apparmor_parser -r "$WORK_DIR/nouserns" || fail "the userns-less profile does not load"
    seccomp="seccomp=$PROGRAM/seccomp.json"
    assert_not_contains "$(sandbox --security-opt "$seccomp" --security-opt apparmor=5stack-studio-program-nouserns)" "SANDBOX-OK"
    assert_contains "$(sandbox --security-opt "$seccomp" --security-opt apparmor=5stack-studio-program)" "SANDBOX-OK"
}

# The publisher runs privileged on AMD: every host device and capability, no seccomp.
test_the_publisher_profile_confines_a_privileged_container() {
    needs_docker || return 0
    if ! command -v apparmor_parser >/dev/null 2>&1 || [ ! -d /sys/kernel/security/apparmor ]; then
        [ -z "${CI:-}" ] || fail "CI's runner should have AppArmor"
        echo "skipped: this host has no AppArmor"
        return 0
    fi
    sudo apparmor_parser -r "$PROGRAM/apparmor-publisher" || fail "the publisher's profile does not load"
    script='echo x >/dev/null && echo NULL-OK
head -c 1 /dev/urandom >/dev/null && echo RANDOM-OK
echo x >/dev/shm/t && echo SHM-OK
cat /sys/devices/system/cpu/online >/dev/null && echo CPUS-READ
cat /sys/fs/cgroup/cgroup.controllers >/dev/null && echo CGROUP-READ
cat /sys/bus/pci/devices/*/vendor >/dev/null && echo PCI-READ
cat /sys/kernel/uevent_seqnum >/dev/null && echo OTHER-SYSFS-READ
cat /proc/timer_list >/dev/null && echo TIMER-LIST-READ
cat /proc/sched_debug >/dev/null && echo SCHED-DEBUG-READ
echo 5stack-test >/dev/kmsg && echo KMSG-WRITTEN
cat /proc/sys/kernel/shmmni >/tmp/shmmni && cat /tmp/shmmni >/proc/sys/kernel/shmmni && echo SYSCTL-WRITTEN
echo 0 >/sys/fs/cgroup/cgroup.procs && echo CGROUP-WRITTEN
mkdir -p /tmp/x && cp /bin/busybox /tmp/x/busybox && /tmp/x/busybox true && echo TMP-EXEC
touch /tmp/f && chown 10001 /tmp/f && echo CHOWNED
mkdir -p /tmp/m && mount -t tmpfs none /tmp/m && echo MOUNTED'
    unconfined="$(docker run --rm --privileged --security-opt apparmor=unconfined "$BUSYBOX" sh -c "$script" 2>&1)"
    for line in NULL-OK RANDOM-OK SHM-OK CPUS-READ CGROUP-READ OTHER-SYSFS-READ TIMER-LIST-READ KMSG-WRITTEN SYSCTL-WRITTEN CGROUP-WRITTEN TMP-EXEC CHOWNED MOUNTED; do
        assert_contains "$unconfined" "$line"
    done
    confined="$(docker run --rm --privileged --security-opt apparmor=5stack-studio-publisher "$BUSYBOX" sh -c "$script" 2>&1)"
    for line in NULL-OK RANDOM-OK SHM-OK CPUS-READ CGROUP-READ; do
        assert_contains "$confined" "$line"
    done
    if [[ $unconfined == *PCI-READ* ]]; then
        assert_contains "$confined" "PCI-READ"
    fi
    # Kernels from 5.13 keep sched_debug in debugfs, so only older ones have it.
    if [[ $unconfined == *SCHED-DEBUG-READ* ]]; then
        assert_not_contains "$confined" "SCHED-DEBUG-READ"
    fi
    for line in OTHER-SYSFS-READ TIMER-LIST-READ KMSG-WRITTEN SYSCTL-WRITTEN CGROUP-WRITTEN TMP-EXEC CHOWNED MOUNTED; do
        assert_not_contains "$confined" "$line"
    done
    assert_contains "$(docker run --rm --privileged --user 10001:10001 --security-opt apparmor=5stack-studio-publisher "$BUSYBOX" sh -c "$script" 2>&1)" "SHM-OK"
}

# The game-streamer image's own publisher start, as the program pod runs it but
# with no GPU, so its capture encodes with x264enc into an SRT receiver here.
# The kernel logs what the profile denied; the one denial expected is ORC's
# executable temp file (pulsesrc's), after which ORC maps anonymous memory.
test_the_real_publisher_runs_under_its_profile() {
    if [ -z "${CI:-}" ]; then
        echo "skipped: pulls the game-streamer image, so CI only"
        return 0
    fi
    needs_docker || return 0
    sudo apparmor_parser -r "$PROGRAM/apparmor-publisher" || fail "the publisher's profile does not load"
    docker pull -q "$STREAMER" >/dev/null || fail "could not pull $STREAMER"
    sudo sysctl -q -w kernel.printk_ratelimit_burst=10000
    marker="5stack-publisher-check-$$-$RANDOM"
    echo "$marker" | sudo tee /dev/kmsg >/dev/null
    output="$(docker run --rm -i --privileged --security-opt apparmor=5stack-studio-publisher \
        --user 10001:10001 --read-only --tmpfs /tmp:mode=1777 --tmpfs /home/program:mode=1777 \
        --tmpfs /run/program-share:mode=1777 --tmpfs /run/program-audio:mode=1777 \
        -e HOME=/home/program -e GS_GPU_VENDOR=amd --entrypoint bash "$STREAMER" -s 2>&1 <<'SCRIPT'
export LOG_DIR=/tmp/game-streamer XDG_RUNTIME_DIR=/tmp/xdg-runtime DISPLAY=:99
export DISPLAY_SIZEW=1280 DISPLAY_SIZEH=720 LIVE_OUTPUT_DIMS=1280x720
export MEDIAMTX_SRT_BASE=srt://127.0.0.1:9000 SRT_LATENCY_MS=200 STREAM_WATCH_URL=0
mkdir -p -m 700 "$XDG_RUNTIME_DIR"
. /opt/game-streamer/src/lib/common.sh
. "$LIB_DIR/audio.sh"
. "$LIB_DIR/stream.sh"
. "$LIB_DIR/program.sh"
mkdir -p "$PROGRAM_DIR"
start_program_display && echo DISPLAY-UP
start_program_pulseaudio && echo AUDIO-UP
timeout 40 ffmpeg -hide_banner -loglevel error -nostdin -f mpegts -i 'srt://127.0.0.1:9000?mode=listener' \
    -t 3 -c copy -f mpegts /tmp/received.ts &
receiver=$!
sleep 1
start_capture program 30 2000 false 1 && echo CAPTURE-UP
stream_running program && echo CAPTURE-SEEN
wait "$receiver"
ffprobe -v error -show_entries stream=codec_name -of csv=p=0 /tmp/received.ts | sort | tr '\n' ' '
echo
printf 'rtmp://1.1.1.1:1935/live/key' | node "$PROGRAM_LIB_DIR/program-dest-check.mjs" && echo DEST-CHECKED
program_stop_all
SCRIPT
)"
    for line in DISPLAY-UP AUDIO-UP CAPTURE-UP CAPTURE-SEEN "h264 opus" DEST-CHECKED; do
        assert_contains "$output" "$line"
    done
    denied="$(sudo dmesg | sed -n "/$marker/,\$p" | grep 'apparmor="DENIED"' | grep 'profile="5stack-studio-publisher"' | grep -v 'name="[^"]*orcexec' || true)"
    assert_eq "$denied" ""
}

# The game-streamer image's program browser as the program pod runs it: the
# browser-fetch init container's fetch, then Chrome for Testing launched by
# Playwright with its sandbox on, under the program's seccomp and AppArmor
# profiles. Images from before the fetch (game-streamer#173) fail it.
test_the_real_program_browser_runs_sandboxed_under_its_profiles() {
    if [ -z "${CI:-}" ]; then
        echo "skipped: pulls the game-streamer image, so CI only"
        return 0
    fi
    needs_docker || return 0
    sudo apparmor_parser -r "$PROGRAM/apparmor" || fail "the profile does not load"
    docker pull -q "$STREAMER" >/dev/null || fail "could not pull $STREAMER"
    output="$(docker run --rm -i --user 10001:10001 --read-only --cap-drop ALL --cap-add MAC_OVERRIDE \
        --security-opt no-new-privileges --security-opt "seccomp=$PROGRAM/seccomp.json" \
        --security-opt apparmor=5stack-studio-program --shm-size=1g \
        --tmpfs /tmp:mode=1777,exec --tmpfs /home/program:uid=10001,gid=10001,mode=0700,exec \
        -e HOME=/home/program --entrypoint bash "$STREAMER" -s 2>&1 <<'SCRIPT'
bash /opt/game-streamer/src/lib/program-browser.sh fetch
CHROME="$(. /opt/game-streamer/src/lib/program-browser.sh && program_browser)" || exit 1
echo FETCHED
export CHROME DISPLAY=:99
Xvfb :99 -screen 0 1280x720x24 -nolisten tcp >/dev/null 2>&1 &
for _ in $(seq 1 50); do [ -e /tmp/.X11-unix/X99 ] && break; sleep 0.1; done
node --input-type=module <<'JS'
import { readdirSync, readFileSync } from "node:fs";
import { chromium } from "/opt/program-runner/node_modules/playwright/index.mjs";

const browser = await chromium.launch({ executablePath: process.env.CHROME, headless: false, chromiumSandbox: true });
const page = await browser.newPage();
await page.goto("data:text/html,<title>program</title>");
const codecs = await page.evaluate(() => RTCRtpReceiver.getCapabilities("video").codecs.map((codec) => codec.mimeType));
if (codecs.includes("video/H264")) {
  console.log("H264-OK");
}
await page.goto("chrome://sandbox");
console.log(await page.evaluate(() => document.body.innerText));
for (const pid of readdirSync("/proc").filter((name) => /^\d+$/.test(name))) {
  let args = "";
  try {
    args = readFileSync(`/proc/${pid}/cmdline`, "utf8");
  } catch {
    continue;
  }
  if (args.includes("--no-sandbox")) {
    console.log("NO-SANDBOX");
  }
}
await browser.close();
JS
SCRIPT
)"
    echo "$output"
    for line in FETCHED H264-OK "You are adequately sandboxed."; do
        assert_contains "$output" "$line"
    done
    assert_not_contains "$output" "NO-SANDBOX"
}

# fake_host [apparmor] [parser] [abi4] [restricted] [unconfined]: a host for
# install.sh under $WORK_DIR/host, with nsenter running its command here and a
# parser that rejects a profile with broken-rule in it.
# shellcheck disable=SC2016 # the stubs expand their own arguments
fake_host() {
    HOST="$WORK_DIR/host"
    mkdir -p "$HOST" "$WORK_DIR/bin"
    for part in "$@"; do
        case "$part" in
            apparmor) mkdir -p "$HOST/sys/kernel/security/apparmor" ;;
            restricted) mkdir -p "$HOST/proc/sys/kernel" && echo 1 >"$HOST/proc/sys/kernel/apparmor_restrict_unprivileged_userns" ;;
            abi4) mkdir -p "$HOST/etc/apparmor.d/abi" && : >"$HOST/etc/apparmor.d/abi/4.0" ;;
            unconfined) mkdir -p "$HOST/proc/sys/kernel" && echo 1 >"$HOST/proc/sys/kernel/apparmor_restrict_unprivileged_unconfined" ;;
            parser) printf '#!/bin/sh\necho "$@" >>"%s/parser-calls"\nfor file; do :; done\n! grep -q broken-rule "$file"\n' "$WORK_DIR" >"$WORK_DIR/bin/apparmor_parser" && chmod +x "$WORK_DIR/bin/apparmor_parser" ;;
        esac
    done
    printf '#!/bin/sh\nwhile [ "$1" != "--" ]; do shift; done\nshift\nexec "$@"\n' >"$WORK_DIR/bin/nsenter"
    chmod +x "$WORK_DIR/bin/nsenter"
}

# broken_profile FILE: the profiles, with one the host's parser rejects.
broken_profile() {
    PROFILES="$WORK_DIR/profiles"
    cp -R "$PROGRAM" "$PROFILES"
    printf '  broken-rule,\n' >>"$PROFILES/$1"
}

run_install() {
    PATH="$WORK_DIR/bin:/usr/bin:/bin" HOST_ROOT="$HOST" PROFILES_DIR="${PROFILES:-$PROGRAM}" TERMINATION_LOG="$WORK_DIR/termination" \
        sh "$PROGRAM/install.sh" >"$WORK_DIR/install-output" 2>&1
}

install_profiles() {
    run_install || fail "install.sh failed: $(cat "$WORK_DIR/install-output")"
    cmp -s "$PROGRAM/seccomp.json" "$HOST/var/lib/kubelet/seccomp/profiles/5stack-studio-program.json" || fail "the seccomp profile was not installed"
}

test_install_reports_no_apparmor_where_the_host_has_none() {
    fake_host
    install_profiles
    assert_eq "$(cat "$WORK_DIR/termination")" "seccomp=installed apparmor=absent publisher_apparmor=absent restrict_userns=absent restrict_unconfined=absent"
    [ ! -e "$HOST/etc/apparmor.d" ] || fail "wrote AppArmor policy to a host without AppArmor"
}

test_install_reports_apparmor_unavailable_without_a_parser() {
    fake_host apparmor
    install_profiles
    assert_eq "$(cat "$WORK_DIR/termination")" "seccomp=installed apparmor=unavailable publisher_apparmor=unavailable restrict_userns=absent restrict_unconfined=absent"
}

test_install_loads_the_userns_rule_where_the_parser_knows_abi_4() {
    fake_host apparmor parser abi4 restricted
    install_profiles
    assert_eq "$(cat "$WORK_DIR/termination")" "seccomp=installed apparmor=loaded publisher_apparmor=loaded restrict_userns=1 restrict_unconfined=absent"
    cmp -s "$PROGRAM/apparmor" "$HOST/etc/apparmor.d/5stack-studio-program" || fail "the profile was not installed as is"
    cmp -s "$PROGRAM/apparmor-publisher" "$HOST/etc/apparmor.d/5stack-studio-publisher" || fail "the publisher's profile was not installed as is"
    assert_eq "$(cat "$WORK_DIR/parser-calls")" "-r -K $HOST/etc/apparmor.d/.5stack-studio-program
-r -K $HOST/etc/apparmor.d/.5stack-studio-publisher"
    assert_eq "$(ls -A "$HOST/etc/apparmor.d")" "5stack-studio-program
5stack-studio-publisher
abi"
}

# apparmor.service loads every profile in /etc/apparmor.d at boot and fails on
# one the parser rejects, so a rejected profile must not be left there.
test_install_reports_a_publisher_profile_that_did_not_load() {
    fake_host apparmor parser abi4
    broken_profile apparmor-publisher
    install_profiles
    assert_eq "$(cat "$WORK_DIR/termination")" "seccomp=installed apparmor=loaded publisher_apparmor=failed restrict_userns=absent restrict_unconfined=absent"
    assert_eq "$(ls -A "$HOST/etc/apparmor.d")" "5stack-studio-program
abi"
}

test_install_fails_on_a_program_profile_that_did_not_load() {
    fake_host apparmor parser abi4
    broken_profile apparmor
    ! run_install || fail "install.sh went on without the program's profile"
    assert_eq "$(ls -A "$HOST/etc/apparmor.d")" "abi"
}

test_install_reports_the_groups_of_the_hosts_render_nodes() {
    fake_host
    mkdir -p "$HOST/dev/dri"
    : >"$HOST/dev/dri/renderD128"
    : >"$HOST/dev/dri/renderD129"
    : >"$HOST/dev/dri/card1"
    install_profiles
    assert_eq "$(cat "$WORK_DIR/termination")" "seccomp=installed apparmor=absent publisher_apparmor=absent restrict_userns=absent restrict_unconfined=absent render_gid=$(id -g)"
}

# The program pod's browser-fetch init container runs as 10001 and keeps the
# browser it fetched there; a host where that cannot be set up still installs.
test_install_makes_the_browser_cache_for_the_program_user() {
    fake_host
    printf '#!/bin/sh\necho "$@" >>"%s/chown-calls"\n' "$WORK_DIR" >"$WORK_DIR/bin/chown"
    chmod +x "$WORK_DIR/bin/chown"
    install_profiles
    [ -d "$HOST/opt/5stack/studio-program/browser" ] || fail "no browser cache directory"
    assert_eq "$(cat "$WORK_DIR/chown-calls")" "10001:10001 $HOST/opt/5stack/studio-program/browser"

    printf '#!/bin/sh\nexit 1\n' >"$WORK_DIR/bin/chown"
    install_profiles
}

# Ubuntu 26.04 restricts unconfined processes too; the api's pod spec
# answers that with MAC_OVERRIDE, and the message says which host it was.
test_install_reports_the_unconfined_restriction() {
    fake_host apparmor parser abi4 restricted unconfined
    install_profiles
    assert_eq "$(cat "$WORK_DIR/termination")" "seccomp=installed apparmor=loaded publisher_apparmor=loaded restrict_userns=1 restrict_unconfined=1"
}

# Ubuntu 22.04 with an HWE kernel has the restrict_userns sysctl but a 3.0
# parser, which rejects abi 4.0 and userns.
test_install_drops_the_userns_rule_for_older_parsers() {
    fake_host apparmor parser restricted
    install_profiles
    assert_eq "$(cat "$WORK_DIR/termination")" "seccomp=installed apparmor=loaded publisher_apparmor=loaded restrict_userns=1 restrict_unconfined=absent"
    installed="$(cat "$HOST/etc/apparmor.d/5stack-studio-program")"
    assert_not_contains "$installed" "userns"
    assert_not_contains "$installed" "abi <abi/4.0>"
    assert_contains "$installed" "profile 5stack-studio-program"
    installed="$(cat "$HOST/etc/apparmor.d/5stack-studio-publisher")"
    assert_not_contains "$installed" "abi <abi/4.0>"
    assert_contains "$installed" "profile 5stack-studio-publisher"
}

run_tests
