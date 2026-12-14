#!/bin/bash

# The site's own image and Deployment behind Traefik, restarted the way a
# release restarts it while visitors keep asking for pages. Unlike the stub
# backends, it stops as the site really does: at once when it is told to.

# shellcheck source=tests/gateway/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
trap cleanup EXIT

deploy_web() {
    kubectl label node --all 5stack-web=true >/dev/null || return 1
    python3 -I - "$WORK_DIR/overlay.yaml" >"$WORK_DIR/web.yaml" <<'PY' || return 1
import re, sys
docs = open(sys.argv[1]).read().split("\n---\n")
field = lambda d, pattern: (re.search(pattern, d, re.M) or [None, None])[1]
kind = lambda d: field(d, r"^kind: (\S+)$")
name = lambda d: field(d, r"^metadata:\n(?:  .*\n)*?  name: (\S+)$")
web = {kind(d): d for d in docs if name(d) == "web"}
named = set(re.findall(r"KeyRef:\n(?: +.*\n)*? +name: (\S+)$", web["Deployment"], re.M))
config = [d for d in docs if kind(d) in ("ConfigMap", "Secret") and name(d) in named]
print("\n---\n".join([*config, web["Service"], web["Deployment"]]))
PY
    kubectl apply -f "$WORK_DIR/web.yaml" >/dev/null || return 1
    kubectl -n 5stack rollout status deployment/web --timeout=300s >/dev/null
}

test_restarting_the_site_fails_no_requests() {
    wait_for 200 https "$DOMAIN" /favicon.ico
    client rm -f /tmp/stop
    docker exec -d "$PREFIX-client" sh -c "python3 /client.py poll $NODE_IP $DOMAIN /favicon.ico /tmp/stop >/tmp/poll.json"
    sleep 2
    for _ in 1 2 3; do
        kubectl -n 5stack rollout restart deployment/web >/dev/null || fail "could not restart web"
        kubectl -n 5stack rollout status deployment/web --timeout=180s >/dev/null || fail "web did not come back"
        sleep 15
    done
    client touch /tmp/stop
    for _ in $(seq 1 10); do
        client test -s /tmp/poll.json && break
        sleep 1
    done
    POLL="$(client cat /tmp/poll.json)"
    echo "      $(jq -r '"\(.failed) of \(.requests) requests failed over 3 restarts, longest outage \(.longest_outage)s"' <<<"$POLL")"
    jq -e '.requests > 100 and .failed == 0' <<<"$POLL" >/dev/null || fail "$POLL"
}

start_cluster || exit 1
make_panel || exit 1
install_traefik "$PANEL_DIR/overlays/config/traefik-config.env" || exit 1
routing_layer https || exit 1
tls_secret 5stack-ssl "$DOMAIN" "api.$DOMAIN" "demos.$DOMAIN" "ws.$DOMAIN" "tv.$DOMAIN" || exit 1
deploy_web || exit 1

run_test test_restarting_the_site_fails_no_requests

summary
