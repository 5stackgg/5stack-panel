#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils/utils.sh" "$@"

# Ahead of the timescaledb check: on a node left on its old IP (see
# utils/ensure_node_ip.sh) that check cannot read the volume and stops
# update.sh, and this is the repair. It only annotates the Node.
ensure_node_ip

# First, while the cluster is untouched: a PostgreSQL major upgrade that cannot
# go ahead (no disk, no answer) has to stop update.sh before anything changes.
if ! plan_timescaledb_major_upgrade; then
    exit 1
fi

# Nothing terminates TLS in the cluster in this mode, so any Certificate left
# over from a previous https install keeps retrying HTTP-01 against a server
# that no longer answers the challenge -- silently accumulating failed orders
# against Let's Encrypt's rate limit. watch_ssl_status is skipped below, so
# there is nothing to report it either.
if [ "$REVERSE_PROXY" = true ]; then
    for CERT in 5stack-ssl 5stack-mediamtx-ssl; do
        kubectl --kubeconfig=$KUBECONFIG delete certificate "$CERT" -n 5stack 2>/dev/null
    done
    # Behind a proxy that already terminated TLS, this would loop forever.
    kubectl --kubeconfig=$KUBECONFIG delete httproute https-redirect -n 5stack 2>/dev/null
else
    # A REVERSE_PROXY install's answer on 443; this install's own listeners serve
    # those hosts there now.
    kubectl --kubeconfig=$KUBECONFIG delete gateway 5stack-tls -n 5stack 2>/dev/null
    kubectl --kubeconfig=$KUBECONFIG delete secret 5stack-reverse-proxy-tls -n 5stack 2>/dev/null
fi

if [ "$REVERSE_PROXY" != true ]; then
    step "Installing cert-manager"
    label_cert_manager_node || die "could not label a control-plane node for cert-manager"
    apply_overlay overlays/cert-manager-crds || die "failed to install cert-manager"

    for CRD in certificates.cert-manager.io issuers.cert-manager.io clusterissuers.cert-manager.io; do
        if ! output_redirect kubectl --kubeconfig=$KUBECONFIG wait --for=condition=Established "crd/$CRD" --timeout=120s; then
            die "cert-manager CRD $CRD never became established"
        fi
    done
    ok "cert-manager CRDs ready"

    # The CRDs are Established within a second of the apply, long before any
    # cert-manager pod is running -- which is exactly why this wait exists. The
    # overlay below carries the Certificate and the Issuer, and cert-manager's
    # admission webhook rejects both outright while it is still starting.
    step "Waiting for cert-manager"
    wait_for_cert_manager || die "cert-manager did not become ready; re-run ./update.sh once it settles"
    ok "cert-manager is ready"
fi

# Before the overlay: its Gateway, routes and Middlewares need the CRDs, and
# on an upgrade from ingress-nginx Traefik has to be serving before it is
# handed ports 80/443.
step "Installing Traefik"
install_traefik || die "failed to install Traefik"
ok "Traefik is ready"

if [ "$CLOUDFLARE_MANAGED" = true ]; then
    cloudflare_update_records
fi

step "Building overlay manifests"
# Whether an operator has asked for a TURN relay at all. Read straight from
# coturn's own env file rather than the environment: this is the same file the
# generated ConfigMap is built from, so the two can never disagree.
TURN_DOMAIN="$(grep -s '^TURN_DOMAIN=' "$PANEL_DIR/overlays/coturn/coturn.env" | tail -1 | cut -d= -f2- | tr -d '\r')"
TURN_DOMAIN="${TURN_DOMAIN%\"}"
TURN_DOMAIN="${TURN_DOMAIN#\"}"

write_overlays || die "failed to generate the overlays"
ok "overlays generated"

step "Applying kustomize overlay"
if [ "$VAULT_MANAGER" = true ]; then
    OVERLAY_BASE="vault"
else
    OVERLAY_BASE="local-secrets"
fi

if [ "$REVERSE_PROXY" = true ]; then
    OVERLAY="overlays/${OVERLAY_BASE}-http"
else
    OVERLAY="overlays/${OVERLAY_BASE}-https"
fi

# RustFS replaces MinIO on the *same* volume -- it reads a MinIO data directory
# in place, buckets, objects and IAM users included. That only holds while one
# of them is running: minio-pvc is ReadWriteOnce, but both pods land on the same
# node, and Kubernetes happily lets two pods on one node mount the same RWO
# claim. Two object stores writing one directory corrupts it, so the old
# StatefulSet has to be gone before the apply below creates the new one.
if s3_storage_is_builtin && kubectl --kubeconfig=$KUBECONFIG get statefulset minio -n 5stack >/dev/null 2>&1; then
    step "Migrating MinIO to RustFS"
    kubectl --kubeconfig=$KUBECONFIG delete statefulset minio -n 5stack >/dev/null 2>&1
    kubectl --kubeconfig=$KUBECONFIG wait --for=delete pod -l app=minio -n 5stack --timeout=120s >/dev/null 2>&1
    # Asserted against the live state rather than the wait's exit code: `wait`
    # also fails when the selector matches nothing, which is the case where
    # there is nothing left to wait for.
    if [ -n "$(kubectl --kubeconfig=$KUBECONFIG get pods -l app=minio -n 5stack -o name 2>/dev/null)" ]; then
        die "minio is still running; refusing to start rustfs on the same volume"
    fi
    ok "minio stopped; its volume is now served by rustfs"
fi

if ! upgrade_timescaledb_major; then
    exit 1
fi

# Installs from before demo-parser had its own label carry it on no node, and
# its affinity is requiredDuringScheduling. Only when no node has it, so a
# parser an operator moved stays where they put it.
if [ -z "$(kubectl --kubeconfig=$KUBECONFIG get nodes -l 5stack-demo-parser=true -o name)" ]; then
    kubectl --kubeconfig=$KUBECONFIG label node $(kubectl --kubeconfig=$KUBECONFIG get nodes -l 5stack-api=true -o jsonpath='{.items[0].metadata.name}') 5stack-demo-parser=true --overwrite
fi

# The speech server goes where this label is, off the game servers' nodes unless
# an administrator moves it. The api's node to begin with.
if [ -z "$(kubectl --kubeconfig=$KUBECONFIG get nodes -l 5stack-transcribe=true -o name)" ]; then
    kubectl --kubeconfig=$KUBECONFIG label node $(kubectl --kubeconfig=$KUBECONFIG get nodes -l 5stack-api=true -o jsonpath='{.items[0].metadata.name}') 5stack-transcribe=true --overwrite
fi

# The inventory's files are on the node with this label, so one that has it
# keeps it.
if [ -z "$(kubectl --kubeconfig=$KUBECONFIG get nodes -l 5stack-inventory=true -o name)" ]; then
    kubectl --kubeconfig=$KUBECONFIG label node $(kubectl --kubeconfig=$KUBECONFIG get nodes -l 5stack-api=true -o jsonpath='{.items[0].metadata.name}') 5stack-inventory=true --overwrite
fi

apply_overlay "$OVERLAY" || die "failed to apply $OVERLAY"
ok "overlay applied"

# The RustFS console and Typesense hosts left the overlay, and an apply never
# deletes what it no longer renders.
kubectl --kubeconfig=$KUBECONFIG delete httproute s3-console typesense -n 5stack --ignore-not-found >/dev/null
kubectl --kubeconfig=$KUBECONFIG delete configmap typesense-web-config -n 5stack --ignore-not-found >/dev/null

# Strictly after the apply: it is the apply that removes the cert-manager.io/issuer
# annotation from the ingresses, and until that lands ingress-shim recreates an
# Ingress-owned Certificate as fast as we can let go of one.
if [ "$REVERSE_PROXY" != true ]; then
    disown_shim_owned_certificates
fi

retire_ingress_nginx || die "Traefik did not take over ports 80/443"
move_traefik_to_host_ports || die "Traefik did not take over the host's ports"

if [ "$VAULT_MANAGER" = true ]; then
    step "Syncing Vault secrets"
    if ! resync_vault_secrets; then
        exit 1
    fi
fi

step "Recycling stateful workloads"
kubectl --kubeconfig=$KUBECONFIG delete deployment rustfs -n 5stack 2>/dev/null
kubectl --kubeconfig=$KUBECONFIG delete deployment timescaledb -n 5stack  2>/dev/null
kubectl --kubeconfig=$KUBECONFIG delete deployment typesense -n 5stack  2>/dev/null
kubectl --kubeconfig=$KUBECONFIG delete deployment redis -n 5stack  2>/dev/null

if [ "$TIMESCALEDB_FRESH_INSTALL" != true ]; then
    step "Updating the TimescaleDB extension"
    update_timescaledb_extension
fi
finish_timescaledb_major_upgrade

GIT_SHA="${FIVESTACK_RELEASE:-$(git rev-parse HEAD)}"

kubectl --kubeconfig=$KUBECONFIG label node $(kubectl --kubeconfig=$KUBECONFIG get nodes --selector='node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].metadata.name}') 5stack-panel-version=$GIT_SHA --overwrite

# Must track the mediamtx overlay above: the deployment's node affinity is
# requiredDuringScheduling, so without this label the pod never schedules.
kubectl --kubeconfig=$KUBECONFIG label node $(kubectl --kubeconfig=$KUBECONFIG get nodes --selector='node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].metadata.name}') 5stack-mediamtx=true --overwrite

if [ -n "$TURN_DOMAIN" ]; then
    kubectl --kubeconfig=$KUBECONFIG label node $(kubectl --kubeconfig=$KUBECONFIG get nodes --selector='node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].metadata.name}') 5stack-coturn=true --overwrite
fi

SSL_OK=true
if [ "$REVERSE_PROXY" != true ]; then
    watch_ssl_status || SSL_OK=false
fi

if [ "$CLOUDFLARE_MANAGED" = true ] && [ "$SSL_OK" = true ]; then
    cloudflare_update_proxy
fi

if [ "$SSL_OK" != true ]; then
    banner "5Stack : Updated (SSL incomplete)"
    # install.sh and game-node-server-setup.sh source this file, and an `exit`
    # here would take them down with it -- suppressing the install banner and,
    # on a game node, the Tailscale IP the operator needs to finish joining it.
    # The cluster work all succeeded; only issuance is outstanding. So report a
    # non-zero status when update.sh is what was run, and let a caller finish
    # its own output otherwise.
    if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
        exit 1
    fi
    return 1
fi

banner "5Stack : Updated"
