#!/bin/bash

# Hasura's default CORS policy echoes back any Origin with credentials allowed,
# so any site the browser counts as same-site with the panel could read a
# signed-in player's GraphQL data. HASURA_GRAPHQL_CORS_DOMAIN narrows it to the
# origins the panel is served from: the web host, the api host (HUD bundles
# under /huds open their own subscriptions) and whatever EXTRA_CORS_ORIGINS
# names for the api. All three are read from the env file written to, so it
# follows the domains on every run, for the panel's config and dev's alike.
# An optional second env file holds DISCORD_CLIENT_ID: the Discord Activity
# runs on https://<client id>.discordsays.com and subscribes from there. With
# Vault that file holds a placeholder, so the id comes from the cluster.
#
# Needs cookie_host from ensure_auth_cookie_domain.sh.
ensure_hasura_cors_domain_in_env_file() {
    local env_file=$1 discord_file=${2:-}
    local web api extra origin origins client_id
    local -a extra_origins=()

    if [ ! -f "$env_file" ]; then
        return
    fi

    web=$(cookie_host "$(env_file_value "$env_file" WEB_DOMAIN)")
    api=$(cookie_host "$(env_file_value "$env_file" API_DOMAIN)")
    if [ -z "$web" ] || [ -z "$api" ]; then
        return
    fi
    origins="https://$web, https://$api"

    # Browsers send an Origin in lower case and Hasura compares it exactly.
    extra=$(env_file_value "$env_file" EXTRA_CORS_ORIGINS | tr '[:upper:]' '[:lower:]')

    local IFS=','
    for origin in $extra; do
        origin=$(printf '%s' "$origin" | tr -d '[:space:]')
        if [ -n "$origin" ]; then
            extra_origins+=("$origin")
        fi
    done
    unset IFS

    if [ -n "$discord_file" ]; then
        client_id=$(env_file_value "$discord_file" DISCORD_CLIENT_ID)
        if ! [[ "$client_id" =~ ^[0-9]+$ ]]; then
            client_id=$(cluster_discord_client_id)
        fi
        if [[ "$client_id" =~ ^[0-9]+$ ]]; then
            extra_origins+=("https://$client_id.discordsays.com")
        fi
    fi

    for origin in "${extra_origins[@]}"; do
        case ", $origins, " in
            *", $origin, "*) ;;
            *) origins="$origins, $origin" ;;
        esac
    done

    update_env_var "$env_file" "HASURA_GRAPHQL_CORS_DOMAIN" "$origins"
}

cluster_discord_client_id() {
    if ! command -v kubectl >/dev/null 2>&1; then
        return
    fi
    kubectl --kubeconfig="$KUBECONFIG" --request-timeout=10s -n 5stack get secret discord-secrets \
        -o 'jsonpath={.data.DISCORD_CLIENT_ID}' 2>/dev/null | base64 --decode 2>/dev/null
}

env_file_value() {
    local value
    value=$(grep -h "^$2=" "$1" 2>/dev/null | tail -n 1 | cut -d '=' -f2-)
    printf '%s' "${value%$'\r'}"
}
