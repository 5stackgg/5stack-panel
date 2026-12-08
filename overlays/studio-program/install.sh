#!/bin/sh
# Runs in a privileged init container with the host's PID namespace. Its
# termination message is what the api reads before it schedules a program on
# this node: "seccomp=installed apparmor=loaded|unavailable|absent", the
# publisher's own profile as publisher_apparmor (failed when only it did not
# load), the host's restrict_userns and restrict_unconfined sysctls (or absent),
# then, where the host has DRM render nodes, render_gid: their groups. An AMD
# program's privileged publisher needs both to get the GPU.
# Hosts that restrict unprivileged user namespaces (Ubuntu 23.10+) need the
# userns rule, which only an AppArmor 4 parser takes; a 3.0 parser, as on
# Ubuntu 22.04 even with an HWE kernel that has the sysctl, rejects it and
# abi 4.0, so both are dropped where the host has no abi/4.0.
set -eu

ROOT="${HOST_ROOT:-}"
PROFILES="${PROFILES_DIR:-/profiles}"
SECCOMP="$ROOT/var/lib/kubelet/seccomp/profiles"

host() {
    nsenter -t 1 -m -- "$@"
}

host sh -c "mkdir -p '$SECCOMP' && cat > '$SECCOMP/.5stack-studio-program.json' && mv '$SECCOMP/.5stack-studio-program.json' '$SECCOMP/5stack-studio-program.json'" <"$PROFILES/seccomp.json"

# The program pod's browser-fetch init container (uid 10001) keeps the browser
# it fetched here for the node's next program. Without it, each program fetches
# its own, so this never fails the install.
host sh -c "mkdir -p '$ROOT/opt/5stack/studio-program/browser' && chown 10001:10001 '$ROOT/opt/5stack/studio-program/browser'" || true

# load_apparmor FILE NAME
load_apparmor() {
    profile="$(mktemp)"
    if host test -e "$ROOT/etc/apparmor.d/abi/4.0"; then
        cat "$PROFILES/$1" >"$profile"
    else
        grep -v -e '^abi <abi/4.0>,$' -e '^  userns,$' "$PROFILES/$1" >"$profile"
    fi
    # apparmor.service skips dotfiles, so a profile the host would not parse
    # or load never fails it at boot.
    dir="$ROOT/etc/apparmor.d"
    if ! host sh -c "mkdir -p '$dir' && cat > '$dir/.$2' && apparmor_parser -r -K '$dir/.$2'" <"$profile"; then
        host rm -f "$dir/.$2"
        return 1
    fi
    host mv "$dir/.$2" "$dir/$2"
}

apparmor=absent
if host test -d "$ROOT/sys/kernel/security/apparmor"; then
    apparmor=unavailable
    if host sh -c 'command -v apparmor_parser' >/dev/null 2>&1; then
        load_apparmor apparmor 5stack-studio-program
        apparmor=loaded
    fi
fi
publisher_apparmor=$apparmor
if [ "$apparmor" = loaded ] && ! load_apparmor apparmor-publisher 5stack-studio-publisher; then
    publisher_apparmor=failed
fi

restriction() {
    host cat "$ROOT/proc/sys/kernel/apparmor_restrict_unprivileged_$1" 2>/dev/null || echo absent
}

render_gid="$(host sh -c "stat -c %g '$ROOT'/dev/dri/renderD* 2>/dev/null" | sort -un | tr '\n' ',')"

echo "seccomp=installed apparmor=${apparmor} publisher_apparmor=${publisher_apparmor} restrict_userns=$(restriction userns) restrict_unconfined=$(restriction unconfined)${render_gid:+ render_gid=${render_gid%,}}" |
    tee "${TERMINATION_LOG:-/dev/termination-log}"
