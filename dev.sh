#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils/utils.sh"

cleanup() {
  echo ""
  echo "Stopping k3d cluster to free resources..."
  k3d cluster stop 5stack-dev
  echo "Cluster stopped."
  exit 0
}

trap cleanup SIGINT SIGTERM

checkout_repos

echo "Setup to use Kubernetes..."
setup_kustomize
check_dev_dependencies

CERT_DIR="overlays/dev/certs"
CERT_FILE="${CERT_DIR}/_wildcard.5stack.localhost+1.pem"
KEY_FILE="${CERT_DIR}/_wildcard.5stack.localhost+1-key.pem"

mkdir -p "$CERT_DIR"

if ! [ -f "$CERT_FILE" ]; then
  mkcert -install
  mkcert \
    -cert-file "$CERT_FILE" \
    -key-file "$KEY_FILE" \
    "*.5stack.localhost" 5stack.localhost
fi

if k3d cluster list 5stack-dev 2>/dev/null | grep -q '5stack-dev'; then
  echo "k3d cluster '5stack-dev' already exists."
  if ! k3d cluster list 5stack-dev 2>/dev/null | grep -q 'running'; then
    echo "Cluster is not running. Starting it..."
    k3d cluster start 5stack-dev
  fi
else
  rm ~/.kube/5stack-dev
  k3d cluster create 5stack-dev \
    --k3s-arg "--disable=traefik@server:0" \
    --kubeconfig-switch-context=false \
    --kubeconfig-update-default=false \
    --registry-create 5stack-dev-registry \
    --port "80:80@loadbalancer" \
    --port "443:443@loadbalancer" 
fi

k3d kubeconfig merge 5stack-dev -o ~/.kube/5stack-dev

export KUBECONFIG=~/.kube/5stack-dev

kubectl config use-context k3d-5stack-dev

install_traefik "$PANEL_DIR/overlays/dev/config/traefik-config.env" || exit 1
retire_ingress_nginx --immediately || exit 1
move_traefik_to_host_ports "$PANEL_DIR/overlays/dev/config/traefik-config.env" || exit 1

echo "Labeling node..."
kubectl label node $(kubectl get nodes -o jsonpath='{.items[0].metadata.name}') 5stack-api=true 5stack-hasura=true 5stack-minio=true 5stack-rustfs=true 5stack-timescaledb=true 5stack-redis=true 5stack-typesense=true 5stack-web=true 5stack-dev-server=true 5stack-mediamtx=true 5stack-demo-parser=true 5stack-transcribe=true 5stack-cert-manager=true

copy_config_or_secrets "overlays/local-secrets" "overlays/dev/secrets"

replace_rand32_in_env_files "overlays/dev/secrets" || exit 1
ensure_mediamtx_secrets_in_env_file "overlays/dev/secrets/mediamtx-secrets.env" || exit 1

setup_postgres_connection_string "overlays/dev/secrets/timescaledb-secrets.env"

setup_steam_web_api_key "overlays/dev/secrets/steam-secrets.env"

setup_fixtures "overlays/dev/config/api-config.env"

ensure_hasura_cors_domain_in_env_file "overlays/dev/config/api-config.env"

docker exec -it k3d-5stack-dev-server-0 sh -c "mkdir -p mkdir -p /opt/5stack/dev /opt/5stack/demos /opt/5stack/steamcmd /opt/5stack/serverfiles /opt/5stack/serverfiles-csgo /opt/5stack/serverfiles-css /opt/5stack/serverfiles-cs16 /opt/5stack/timescaledb /opt/5stack/typesense /opt/5stack/minio /opt/5stack/custom-plugins /var/lib/rancher/k3s/agent/pod-manifests && echo Directories created successfully"

# Tilt applies base/timescaledb as it stands, and a new PostgreSQL major only
# crash-loops on a dev volume written by the previous one.
if ! plan_timescaledb_major_upgrade || ! upgrade_timescaledb_major; then
    exit 1
fi
forget_timescaledb_major_upgrade

DEV_GAME_SERVER="$(dev_game_server "$@")"
export DEV_GAME_SERVER
echo "Game servers: $DEV_GAME_SERVER (choose with --simulator or --cs2; SIM_SPEED sets the simulator's pace)"

tilt up
