#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

make_panel() {
    PANEL="$WORK_DIR/panel"
    mkdir -p "$PANEL"
    cp -R "$TEST_ROOT/utils" "$PANEL/utils"
    local dir
    for dir in overlays/local-secrets overlays/config overlays/mediamtx overlays/coturn; do
        mkdir -p "$PANEL/$dir"
        cp "$TEST_ROOT/$dir"/*.env.example "$PANEL/$dir/"
    done
    printf '#!/bin/sh\n' >"$PANEL/kustomize"
    chmod +x "$PANEL/kustomize"
    printf 'REVERSE_PROXY=false\nCLOUDFLARE=false\nVAULT_MANAGER=false\nKUBECONFIG=/dev/null\n' >"$PANEL/.5stack-env.config"
    set_env overlays/local-secrets/steam-secrets.env STEAM_WEB_API_KEY test
}

set_env() {
    local file="$PANEL/$1"
    if [ ! -f "$file" ]; then
        cp "$file.example" "$file"
    fi
    grep -v "^$2=" "$file" >"$file.tmp" || true
    mv "$file.tmp" "$file"
    printf '%s=%s\n' "$2" "$3" >>"$file"
}

set_sibling_domains() {
    set_env overlays/config/api-config.env WEB_DOMAIN cs-panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api-cs-panel.example.com
    set_env overlays/config/api-config.env WS_DOMAIN ws-cs-panel.example.com
    set_env overlays/config/api-config.env RELAY_DOMAIN tv-cs-panel.example.com
    set_env overlays/config/api-config.env DEMOS_DOMAIN demos-cs-panel.example.com
    set_env overlays/config/api-config.env GAME_STREAM_DOMAIN hls-cs-panel.example.com
    set_env overlays/config/api-config.env MAIL_FROM hello@cs-panel.example.com
}

run_setup_env() {
    bash -c 'source "$1/utils/utils.sh"' _ "$PANEL" </dev/null >"$WORK_DIR/setup-output" 2>&1 &
    local pid=$! ticks=0 status
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$ticks" -ge 600 ]; then
            kill "$pid"
            fail "setup-env.sh did not finish; is it waiting on a prompt? $(tail -n 5 "$WORK_DIR/setup-output")"
        fi
        sleep 0.1
        ticks=$((ticks + 1))
    done
    wait "$pid"
    status=$?
    if [ "$status" -ne 0 ]; then
        fail "setup-env.sh exited $status: $(tail -n 20 "$WORK_DIR/setup-output")"
    fi
}

env_lines() {
    grep "^$2=" "$PANEL/$1" || true
}

test_an_update_leaves_empty_push_keys_for_the_api_to_generate() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    set_env overlays/local-secrets/push-secrets.env WEB_PUSH_PUBLIC_KEY ""
    set_env overlays/local-secrets/push-secrets.env WEB_PUSH_PRIVATE_KEY ""
    run_setup_env
    assert_eq "$(env_lines overlays/local-secrets/push-secrets.env WEB_PUSH_PUBLIC_KEY)" "WEB_PUSH_PUBLIC_KEY="
    assert_eq "$(env_lines overlays/local-secrets/push-secrets.env WEB_PUSH_PRIVATE_KEY)" "WEB_PUSH_PRIVATE_KEY="
}

test_an_install_without_ai_enabled_generates_no_ai_secrets() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    mkdir -p "$PANEL/overlays/ai"
    cp "$TEST_ROOT/overlays/ai/ai-secrets.env.example" "$PANEL/overlays/ai/"
    run_setup_env
    [ ! -e "$PANEL/overlays/ai/ai-secrets.env" ] || fail "ai secrets were generated without AI_ENABLED"
}

test_ai_enabled_without_vault_is_warned_about_and_not_set_up() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    mkdir -p "$PANEL/overlays/ai"
    cp "$TEST_ROOT/overlays/ai/ai-secrets.env.example" "$PANEL/overlays/ai/"
    printf 'AI_ENABLED=true\n' >>"$PANEL/.5stack-env.config"
    run_setup_env
    assert_contains "$(cat "$WORK_DIR/setup-output")" "AI_ENABLED needs VAULT_MANAGER=true"
    [ ! -e "$PANEL/overlays/ai/ai-secrets.env" ] || fail "ai secrets were generated without Vault"
}

test_hosts_beside_the_web_domain_share_its_parent_as_the_cookie_domain() {
    make_panel
    set_sibling_domains
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" "AUTH_COOKIE_DOMAIN=.example.com"
}

test_hosts_under_the_web_domain_leave_the_cookie_domain_alone() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    export FLAT_HOSTS=false
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env API_DOMAIN)" "API_DOMAIN=api.panel.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" ""
}

test_a_subdomain_puts_every_address_one_level_deep_by_default() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env API_DOMAIN)" "API_DOMAIN=panel-api.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" "AUTH_COOKIE_DOMAIN=.example.com"
    assert_contains "$(cat "$WORK_DIR/setup-output")" "Sign-in then covers all of example.com, so other sites on example.com get the panel's sign-in cookie."
}

test_flat_hosts_put_every_address_one_level_deep_beside_the_panel() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    export FLAT_HOSTS=true
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env API_DOMAIN)" "API_DOMAIN=panel-api.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env WS_DOMAIN)" "WS_DOMAIN=panel-ws.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env RELAY_DOMAIN)" "RELAY_DOMAIN=panel-tv.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env DEMOS_DOMAIN)" "DEMOS_DOMAIN=panel-demos.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env GAME_STREAM_DOMAIN)" "GAME_STREAM_DOMAIN=panel-hls.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" "AUTH_COOKIE_DOMAIN=.example.com"
}

test_the_free_cloudflare_plan_puts_every_address_one_level_deep_and_says_so() {
    make_panel
    sed -i.bak 's/^CLOUDFLARE=false$/CLOUDFLARE=true/' "$PANEL/.5stack-env.config"
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    export CLOUDFLARE_PLAN=free
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env API_DOMAIN)" "API_DOMAIN=panel-api.example.com"
    assert_contains "$(cat "$WORK_DIR/setup-output")" "Cloudflare's free plan only covers one level below example.com, so the addresses become panel-api.example.com, panel-ws.example.com, panel-tv.example.com, panel-demos.example.com, panel-hls.example.com."
    assert_contains "$(cat "$WORK_DIR/setup-output")" "Other sites on example.com will receive the panel's sign-in cookie."
}

test_a_paid_cloudflare_plan_keeps_the_default_without_the_free_plan_alert() {
    make_panel
    sed -i.bak 's/^CLOUDFLARE=false$/CLOUDFLARE=true/' "$PANEL/.5stack-env.config"
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    export CLOUDFLARE_PLAN=paid
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env API_DOMAIN)" "API_DOMAIN=panel-api.example.com"
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "Cloudflare's free plan"
    assert_contains "$(cat "$WORK_DIR/setup-output")" "Sign-in then covers all of example.com"
}

test_a_root_domain_keeps_its_addresses_under_it() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    export FLAT_HOSTS=true
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env API_DOMAIN)" "API_DOMAIN=api.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env GAME_STREAM_DOMAIN)" "GAME_STREAM_DOMAIN=hls.example.com"
}

test_a_new_install_gets_no_console_or_search_host() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    run_setup_env
    assert_eq "$(env_lines overlays/config/s3-config.env S3_CONSOLE_HOST)" ""
    [ ! -e "$PANEL/overlays/config/typesense-config.env" ] || fail "typesense-config.env was written: $(cat "$PANEL/overlays/config/typesense-config.env")"
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "S3_CONSOLE_HOST"
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "TYPESENSE_HOST"
}

test_an_older_installs_console_and_search_hosts_are_left_alone() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    set_env overlays/config/s3-config.env S3_CONSOLE_HOST console.example.com
    printf 'TYPESENSE_HOST=search.example.com\n' >"$PANEL/overlays/config/typesense-config.env"
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env API_DOMAIN)" "API_DOMAIN=api.example.com"
    assert_eq "$(env_lines overlays/config/s3-config.env S3_CONSOLE_HOST)" "S3_CONSOLE_HOST=console.example.com"
    assert_eq "$(cat "$PANEL/overlays/config/typesense-config.env")" "TYPESENSE_HOST=search.example.com"
}

test_an_operator_cookie_domain_that_covers_the_hosts_is_kept() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env AUTH_COOKIE_DOMAIN .example.com
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" "AUTH_COOKIE_DOMAIN=.example.com"
}

test_a_cookie_domain_on_a_crlf_line_is_kept() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    printf 'AUTH_COOKIE_DOMAIN=.example.com\r\n' >>"$PANEL/overlays/config/api-config.env"
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" $'AUTH_COOKIE_DOMAIN=.example.com\r'
}

test_a_cookie_domain_left_from_old_hosts_is_replaced() {
    make_panel
    set_sibling_domains
    set_env overlays/config/api-config.env AUTH_COOKIE_DOMAIN .ccentral.xyz
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" "AUTH_COOKIE_DOMAIN=.example.com"
    assert_contains "$(cat "$WORK_DIR/setup-output")" "(was .ccentral.xyz)"
}

test_only_a_stream_host_beside_the_web_domain_is_warned_about() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env GAME_STREAM_DOMAIN hls-panel.example.com
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" ""
    assert_contains "$(cat "$WORK_DIR/setup-output")" "hls-panel.example.com is not under .panel.example.com"
}

test_hosts_on_another_domain_are_warned_about_instead() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.example.net
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" ""
    assert_contains "$(cat "$WORK_DIR/setup-output")" "api.example.net shares no parent domain with panel.example.com"
}

test_domain_case_and_trailing_dots_are_ignored() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN Panel.Example.com.
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    set_env overlays/config/api-config.env WS_DOMAIN WS.Panel.Example.com
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" ""
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "is not under"
}

test_a_config_without_a_final_newline_keeps_its_last_line() {
    make_panel
    set_sibling_domains
    config="$PANEL/overlays/config/api-config.env"
    printf '%s' "$(cat "$config")" >"$config.tmp"
    mv "$config.tmp" "$config"
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env MAIL_FROM)" "MAIL_FROM=hello@cs-panel.example.com"
    assert_eq "$(env_lines overlays/config/api-config.env AUTH_COOKIE_DOMAIN)" "AUTH_COOKIE_DOMAIN=.example.com"
}

test_hasura_only_grants_cors_to_the_web_and_api_hosts() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN Panel.Example.com.
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com"
}

test_hasura_cors_includes_the_extra_cors_origins() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    printf 'EXTRA_CORS_ORIGINS= https://a.trycloudflare.com ,,https://B.Example.net\r\n' >>"$PANEL/overlays/config/api-config.env"
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com, https://a.trycloudflare.com, https://b.example.net"
}

# A kubectl for a cluster whose discord-secrets Secret holds
# $CLUSTER_DISCORD_CLIENT_ID. Unset, the Secret isn't there yet; CLUSTER=none
# means there is no cluster to ask. Calls go to $WORK_DIR/kubectl-calls.
stub_kubectl() {
    mkdir -p "$WORK_DIR/bin"
    cat >"$WORK_DIR/bin/kubectl" <<'EOF'
#!/bin/bash
echo "$*" >>"$WORK_DIR/kubectl-calls"
if [ "${CLUSTER:-}" = none ]; then
    echo "The connection to the server localhost:8080 was refused" >&2
    exit 1
fi
case " $* " in
    *" -n 5stack get secret discord-secrets -o jsonpath={.data.DISCORD_CLIENT_ID} "*)
        if [ -z "${CLUSTER_DISCORD_CLIENT_ID:-}" ]; then
            echo 'Error from server (NotFound): secrets "discord-secrets" not found' >&2
            exit 1
        fi
        printf '%s' "$CLUSTER_DISCORD_CLIENT_ID" | base64
        ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$WORK_DIR/bin/kubectl"
    export PATH="$WORK_DIR/bin:$PATH"
}

test_hasura_cors_includes_the_discord_activity_origin() {
    make_panel
    stub_kubectl
    export CLUSTER_DISCORD_CLIENT_ID=100000000000000009
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    set_env overlays/local-secrets/discord-secrets.env DISCORD_CLIENT_ID 100000000000000002
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com, https://100000000000000002.discordsays.com"
    assert_not_contains "$(cat "$WORK_DIR/kubectl-calls" 2>/dev/null)" "discord-secrets"
}

test_hasura_cors_reads_the_discord_client_id_from_the_cluster_under_vault() {
    make_panel
    stub_kubectl
    export CLUSTER_DISCORD_CLIENT_ID=100000000000000002
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    set_env overlays/local-secrets/discord-secrets.env DISCORD_CLIENT_ID VAULT
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com, https://100000000000000002.discordsays.com"
}

test_hasura_cors_adds_nothing_under_vault_before_the_discord_secret_exists() {
    make_panel
    stub_kubectl
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    set_env overlays/local-secrets/discord-secrets.env DISCORD_CLIENT_ID VAULT
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com"
    assert_contains "$(cat "$WORK_DIR/kubectl-calls" 2>/dev/null)" "get secret discord-secrets"
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "NotFound"
}

test_hasura_cors_adds_nothing_under_vault_without_a_cluster() {
    make_panel
    stub_kubectl
    export CLUSTER=none
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    set_env overlays/local-secrets/discord-secrets.env DISCORD_CLIENT_ID VAULT
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com"
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "refused"
}

test_hasura_cors_includes_the_discord_activity_origin_once() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    printf 'EXTRA_CORS_ORIGINS=https://100000000000000002.discordsays.com\n' >>"$PANEL/overlays/config/api-config.env"
    set_env overlays/local-secrets/discord-secrets.env DISCORD_CLIENT_ID 100000000000000002
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com, https://100000000000000002.discordsays.com"
}

test_hasura_cors_skips_a_discord_client_id_that_is_not_digits() {
    make_panel
    stub_kubectl
    export CLUSTER_DISCORD_CLIENT_ID="evil.example.com/x"
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    set_env overlays/local-secrets/discord-secrets.env DISCORD_CLIENT_ID "evil.example.com/x"
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com"
}

# dev.sh derives the same line into the committed dev config; a hand edit to
# either key there would otherwise drift from what it writes.
test_the_dev_configs_hasura_cors_is_what_dev_sh_derives() {
    local config="$WORK_DIR/dev-api-config.env"
    cp "$TEST_ROOT/overlays/dev/config/api-config.env" "$config"
    bash -c 'source "$1/utils/update_env_var.sh"; source "$1/utils/ensure_auth_cookie_domain.sh"
        source "$1/utils/ensure_hasura_cors_domain.sh"; ensure_hasura_cors_domain_in_env_file "$2"' \
        _ "$TEST_ROOT" "$config"
    assert_eq "$(cat "$config")" "$(cat "$TEST_ROOT/overlays/dev/config/api-config.env")"
}

test_hasura_cors_follows_a_changed_web_domain() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    set_env overlays/config/api-config.env API_DOMAIN api.panel.example.com
    set_env overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN "https://old.example.com"
    run_setup_env
    assert_eq "$(env_lines overlays/config/api-config.env HASURA_GRAPHQL_CORS_DOMAIN)" \
        "HASURA_GRAPHQL_CORS_DOMAIN=https://panel.example.com, https://api.panel.example.com"
}

test_custom_ports_move_from_nginx_config_env_to_traefik_config_env() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN panel.example.com
    printf 'HTTP_PORT=8080\nHTTPS_PORT=8443\n' >"$PANEL/overlays/config/nginx-config.env"
    run_setup_env
    assert_eq "$(env_lines overlays/config/traefik-config.env HTTP_PORT)" "HTTP_PORT=8080"
    assert_eq "$(env_lines overlays/config/traefik-config.env HTTPS_PORT)" "HTTPS_PORT=8443"
    [ ! -e "$PANEL/overlays/config/nginx-config.env" ] || fail "nginx-config.env was left behind"
}

test_a_missing_steam_key_with_no_terminal_stops_instead_of_waiting() {
    make_panel
    set_sibling_domains
    set_env overlays/local-secrets/steam-secrets.env STEAM_WEB_API_KEY ""
    bash -c 'source "$1/utils/utils.sh"' _ "$PANEL" </dev/null >"$WORK_DIR/setup-output" 2>&1 &
    local pid=$! ticks=0 status
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$ticks" -ge 100 ]; then
            kill "$pid"
            fail "setup-env.sh kept waiting for a Steam key with nothing to read from"
        fi
        sleep 0.1
        ticks=$((ticks + 1))
    done
    wait "$pid"
    status=$?
    [ "$status" -ne 0 ] || fail "setup-env.sh carried on without a Steam key"
    assert_contains "$(cat "$WORK_DIR/setup-output")" "has no STEAM_WEB_API_KEY"
}

use_vault() {
    sed 's/^VAULT_MANAGER=false$/VAULT_MANAGER=true/' "$PANEL/.5stack-env.config" >"$PANEL/.5stack-env.config.tmp"
    mv "$PANEL/.5stack-env.config.tmp" "$PANEL/.5stack-env.config"
    mkdir -p "$WORK_DIR/bin"
    printf '#!/bin/sh\necho "$*" >>"%s/vault-calls"\nexit 1\n' "$WORK_DIR" >"$WORK_DIR/bin/vault"
    chmod +x "$WORK_DIR/bin/vault"
    export PATH="$WORK_DIR/bin:$PATH"
}

mediamtx_passwords() {
    grep -E '^MEDIAMTX_(API|STREAMER|RELAY|VIEWER)_PASSWORD=' "$PANEL/overlays/local-secrets/mediamtx-secrets.env" || true
}

test_a_new_install_gets_four_mediamtx_passwords() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    run_setup_env
    assert_eq "$(mediamtx_passwords | cut -d= -f1 | sort | tr '\n' ' ')" \
        "MEDIAMTX_API_PASSWORD MEDIAMTX_RELAY_PASSWORD MEDIAMTX_STREAMER_PASSWORD MEDIAMTX_VIEWER_PASSWORD "
    assert_eq "$(mediamtx_passwords | cut -d= -f2 | grep -cE '^[A-Za-z0-9+_]{32,}$')" 4
    assert_eq "$(mediamtx_passwords | cut -d= -f2 | sort -u | wc -l | tr -d ' ')" 4
}

test_an_update_fills_in_missing_mediamtx_passwords_and_keeps_the_rest() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    printf 'MEDIAMTX_API_PASSWORD=0123456789abcdef0123456789abcdef\nMEDIAMTX_VIEWER_PASSWORD=\n' \
        >"$PANEL/overlays/local-secrets/mediamtx-secrets.env"
    run_setup_env
    assert_eq "$(env_lines overlays/local-secrets/mediamtx-secrets.env MEDIAMTX_API_PASSWORD)" \
        "MEDIAMTX_API_PASSWORD=0123456789abcdef0123456789abcdef"
    assert_eq "$(mediamtx_passwords | cut -d= -f2 | grep -cE '^[A-Za-z0-9+_]{32,}$')" 4
    assert_eq "$(grep -c '^MEDIAMTX_VIEWER_PASSWORD=' "$PANEL/overlays/local-secrets/mediamtx-secrets.env")" 1
    local before
    before="$(mediamtx_passwords)"
    run_setup_env
    assert_eq "$(mediamtx_passwords)" "$before"
}

test_a_vault_install_moves_the_mediamtx_passwords_to_kv_mediamtx() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    use_vault
    # shellcheck disable=SC2016 # expanded by the stub
    printf '#!/bin/sh\necho "$*" >>"%s/vault-calls"\ncase "$1 $2" in "kv get") exit 1 ;; esac\nexit 0\n' "$WORK_DIR" >"$WORK_DIR/bin/vault"
    run_setup_env
    assert_contains "$(cat "$WORK_DIR/vault-calls")" "kv put -cas=0 kv/mediamtx -"
    assert_eq "$(grep -c '^kv patch kv/mediamtx -$' "$WORK_DIR/vault-calls")" 4
    assert_eq "$(mediamtx_passwords | cut -d= -f2 | sort -u)" VAULT
}

test_a_vault_install_never_overwrites_secrets_vault_already_has() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    set_env overlays/local-secrets/api-secrets.env K3S_TOKEN from-this-server
    use_vault
    cat >"$WORK_DIR/bin/vault" <<EOF
#!/bin/sh
echo "\$*" >>"$WORK_DIR/vault-calls"
case "\$*" in
"kv patch "*) cat >>"$WORK_DIR/vault-patches"; echo >>"$WORK_DIR/vault-patches"; exit 0 ;;
"kv get kv/mediamtx"|"kv get kv/api") exit 0 ;;
"kv get -field=MEDIAMTX_API_PASSWORD kv/mediamtx"|"kv get -field=K3S_TOKEN kv/api") echo from-vault; exit 0 ;;
"kv get -field=MEDIAMTX_VIEWER_PASSWORD kv/mediamtx") exit 0 ;;
"kv get -field=MEDIAMTX_RELAY_PASSWORD kv/mediamtx") exit 2 ;;
"kv get -field="*) exit 1 ;;
"kv get "*) exit 2 ;;
esac
exit 0
EOF
    run_setup_env
    assert_not_contains "$(cat "$WORK_DIR/vault-calls")" "kv put -cas=0 kv/mediamtx -"
    assert_eq "$(grep -c '^kv patch kv/mediamtx -$' "$WORK_DIR/vault-calls")" 2
    assert_not_contains "$(cat "$WORK_DIR/vault-patches")" "MEDIAMTX_API_PASSWORD"
    assert_contains "$(cat "$WORK_DIR/vault-patches")" "MEDIAMTX_VIEWER_PASSWORD"
    assert_contains "$(cat "$WORK_DIR/vault-patches")" '"K3S_TOKEN": "from-this-server"'
    assert_contains "$(cat "$WORK_DIR/setup-output")" "MEDIAMTX_API_PASSWORD is already in Vault, kept as it is; this server's value is in overlays/local-secrets/mediamtx-secrets.env.backup"
    assert_contains "$(cat "$WORK_DIR/setup-output")" "Could not read MEDIAMTX_RELAY_PASSWORD from kv/mediamtx, so it was left as it is"
    assert_eq "$(mediamtx_passwords | grep -v '^MEDIAMTX_RELAY_PASSWORD=' | cut -d= -f2 | sort -u)" VAULT
    assert_not_contains "$(env_lines overlays/local-secrets/mediamtx-secrets.env MEDIAMTX_RELAY_PASSWORD)" "=VAULT"
    assert_eq "$(cut -d= -f1 "$PANEL/overlays/local-secrets/mediamtx-secrets.env.backup" | sort | tr '\n' ' ')" \
        "MEDIAMTX_API_PASSWORD MEDIAMTX_STREAMER_PASSWORD MEDIAMTX_VIEWER_PASSWORD "
}

test_a_failed_vault_read_never_empties_an_existing_path() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    use_vault
    cat >"$WORK_DIR/bin/vault" <<EOF
#!/bin/sh
echo "\$*" >>"$WORK_DIR/vault-calls"
case "\$*" in
"kv put -cas=0 kv/mediamtx -") exit 2 ;;
"kv patch "*) cat >/dev/null; exit 0 ;;
"kv get "*) exit 2 ;;
esac
exit 0
EOF
    run_setup_env
    assert_contains "$(cat "$WORK_DIR/vault-calls")" "kv put -cas=0 kv/mediamtx -"
    assert_eq "$(grep -c '^kv patch kv/mediamtx -$' "$WORK_DIR/vault-calls")" 0
    assert_eq "$(mediamtx_passwords | grep -c '=VAULT$')" 0
}

test_the_5stack_service_runs_a_vault_install_without_the_vault_cli() {
    make_panel
    set_sibling_domains
    use_vault
    FIVESTACK_RELEASE=2026.11.1.1 run_setup_env
    [ ! -e "$WORK_DIR/vault-calls" ] || fail "setup-env.sh called vault: $(cat "$WORK_DIR/vault-calls")"
}

test_update_sh_on_a_vault_install_still_checks_the_vault_login() {
    make_panel
    set_sibling_domains
    use_vault
    bash -c 'source "$1/utils/utils.sh"' _ "$PANEL" </dev/null >"$WORK_DIR/setup-output" 2>&1 && fail "setup-env.sh carried on without a Vault login"
    assert_contains "$(cat "$WORK_DIR/vault-calls")" "status"
    assert_contains "$(cat "$WORK_DIR/setup-output")" "Not logged into vault"
}

test_managed_cloudflare_keeps_a_panel_behind_its_own_reverse_proxy_there() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    printf 'REVERSE_PROXY=true\nCLOUDFLARE=true\nCLOUDFLARE_MANAGED=true\nVAULT_MANAGER=false\nKUBECONFIG=/dev/null\n' >"$PANEL/.5stack-env.config"
    run_setup_env
    assert_contains "$(cat "$WORK_DIR/setup-output")" "no API token yet"
    assert_eq "$(env_lines overlays/local-secrets/cloudflare-secrets.env CLOUDFLARE_API_TOKEN)" "CLOUDFLARE_API_TOKEN="
    assert_eq "$(bash -c 'source "$1/utils/utils.sh" >/dev/null 2>&1; echo "$REVERSE_PROXY $CLOUDFLARE"' _ "$PANEL" </dev/null)" "true true"
    assert_eq "$(bash -c 'source "$1/utils/utils.sh" --reverse-proxy=n >/dev/null 2>&1; echo "$REVERSE_PROXY $CLOUDFLARE"' _ "$PANEL" </dev/null)" "false true"
}

test_managed_cloudflare_without_a_reverse_proxy_issues_its_own_certificates() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    printf 'CLOUDFLARE=true\nCLOUDFLARE_MANAGED=true\nVAULT_MANAGER=false\nKUBECONFIG=/dev/null\n' >"$PANEL/.5stack-env.config"
    assert_eq "$(bash -c 'source "$1/utils/utils.sh" >/dev/null 2>&1; echo "$REVERSE_PROXY $CLOUDFLARE"' _ "$PANEL" </dev/null)" "false true"
}

test_the_cloudflare_flag_with_a_reverse_proxy_saves_both() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    bash -c 'source "$1/utils/utils.sh" --cloudflare-managed --reverse-proxy=y' _ "$PANEL" </dev/null >"$WORK_DIR/setup-output" 2>&1 || fail "$(tail -n 20 "$WORK_DIR/setup-output")"
    assert_eq "$(env_lines .5stack-env.config CLOUDFLARE_MANAGED)" "CLOUDFLARE_MANAGED=true"
    assert_eq "$(env_lines .5stack-env.config REVERSE_PROXY)" "REVERSE_PROXY=true"
}

test_a_cloudflare_token_the_5stack_service_passes_is_not_asked_for() {
    make_panel
    set_sibling_domains
    printf 'REVERSE_PROXY=false\nCLOUDFLARE=true\nCLOUDFLARE_MANAGED=true\nVAULT_MANAGER=false\nKUBECONFIG=/dev/null\n' >"$PANEL/.5stack-env.config"
    CLOUDFLARE_API_TOKEN=cf-from-the-service FIVESTACK_RELEASE=2026.11.4.1 run_setup_env
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "no API token yet"
    assert_eq "$(env_lines overlays/local-secrets/cloudflare-secrets.env CLOUDFLARE_API_TOKEN)" "CLOUDFLARE_API_TOKEN="
}

test_a_vault_install_is_never_told_it_has_no_cloudflare_token() {
    make_panel
    set_sibling_domains
    printf 'REVERSE_PROXY=false\nCLOUDFLARE=true\nCLOUDFLARE_MANAGED=true\nVAULT_MANAGER=true\nKUBECONFIG=/dev/null\n' >"$PANEL/.5stack-env.config"
    FIVESTACK_RELEASE=2026.11.4.1 run_setup_env
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "no API token yet"
}

test_the_cloudflare_flag_saves_managed_mode() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    bash -c 'source "$1/utils/utils.sh" --cloudflare-managed' _ "$PANEL" </dev/null >"$WORK_DIR/setup-output" 2>&1 || fail "$(tail -n 20 "$WORK_DIR/setup-output")"
    assert_eq "$(env_lines .5stack-env.config CLOUDFLARE_MANAGED)" "CLOUDFLARE_MANAGED=true"
    assert_eq "$(env_lines .5stack-env.config REVERSE_PROXY)" "REVERSE_PROXY=false"
}

test_the_token_page_asks_for_exactly_what_setup_uses() {
    make_panel
    set_env overlays/config/api-config.env WEB_DOMAIN example.com
    url="$(bash -c 'source "$1/utils/utils.sh" >/dev/null 2>&1; cloudflare_token_url' _ "$PANEL" </dev/null)"
    assert_contains "$url" "https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys="
    assert_contains "$url" "&accountId=*&zoneId=all&name=5Stack%20panel"
    keys="$(python3 -c 'import sys, urllib.parse, json; q = urllib.parse.parse_qs(urllib.parse.urlparse(sys.argv[1]).query); print(" ".join(k["key"] + ":" + k["type"] for k in json.loads(q["permissionGroupKeys"][0])))' "$url")"
    assert_eq "$keys" "zone:read dns:edit zone_settings:edit ssl_and_certificates:read config_settings:edit cache_settings:edit workers_routes:edit workers_scripts:edit bot_management:read dynamic_url_redirects:edit page_rules:read"
}

fake_openssl() {
    mkdir -p "$WORK_DIR/bin"
    printf '#!/bin/sh\n%s\n' "$1" >"$WORK_DIR/bin/openssl"
    chmod +x "$WORK_DIR/bin/openssl"
}

setup_env_stops() {
    if PATH="$WORK_DIR/bin:$PATH" bash -c 'source "$1/utils/utils.sh"; echo "went on"' _ "$PANEL" </dev/null >"$WORK_DIR/setup-output" 2>&1; then
        fail "setup went on without its secrets"
    fi
    assert_contains "$(cat "$WORK_DIR/setup-output")" "is openssl installed"
    assert_not_contains "$(cat "$WORK_DIR/setup-output")" "went on"
    assert_eq "$(env_lines overlays/local-secrets/api-secrets.env ENC_SECRET)" "$(grep '^ENC_SECRET=' "$PANEL/overlays/local-secrets/api-secrets.env.example")"
}

test_setup_stops_when_openssl_fails() {
    make_panel
    set_sibling_domains
    fake_openssl 'exit 1'
    setup_env_stops
}

test_setup_stops_when_openssl_gives_nothing() {
    make_panel
    set_sibling_domains
    fake_openssl 'exit 0'
    setup_env_stops
}

test_setup_stops_when_openssl_gives_too_little() {
    make_panel
    set_sibling_domains
    fake_openssl 'echo abc'
    setup_env_stops
}

test_setup_makes_every_secret_once_openssl_works() {
    make_panel
    set_sibling_domains
    fake_openssl 'exit 1'
    setup_env_stops
    run_setup_env
    if grep -rnF "\$(RAND32)" "$PANEL/overlays/local-secrets" --include='*.env'; then
        fail "a secret was not made"
    fi
    local app enc
    app="$(env_lines overlays/local-secrets/api-secrets.env APP_KEY)"
    enc="$(env_lines overlays/local-secrets/api-secrets.env ENC_SECRET)"
    assert_eq "$(printf '%s' "${enc#*=}" | wc -c | tr -d ' ')" 44
    if [ "${app#*=}" = "${enc#*=}" ]; then
        fail "two secrets are the same"
    fi
}

test_setup_keeps_the_secrets_it_already_has() {
    make_panel
    set_sibling_domains
    run_setup_env
    local before
    before="$(cat "$PANEL"/overlays/local-secrets/*.env)"
    fake_openssl 'exit 1'
    PATH="$WORK_DIR/bin:$PATH" run_setup_env
    if [ "$(cat "$PANEL"/overlays/local-secrets/*.env)" != "$before" ]; then
        fail "a secret changed"
    fi
}

test_a_full_disk_never_empties_the_secrets() {
    make_panel
    set_sibling_domains
    run_setup_env
    printf '%s\n' "NEW_SECRET=\$(RAND32)" >>"$PANEL/overlays/local-secrets/api-secrets.env"
    local before
    before="$(cat "$PANEL/overlays/local-secrets/api-secrets.env")"
    if bash -c 'source "$1/utils/replace_rand32_in_env_files.sh"; printf() { return 1; }; replace_rand32_in_env_files "$1/overlays/local-secrets"' _ "$PANEL" >"$WORK_DIR/setup-output" 2>&1; then
        fail "it went on although nothing could be written"
    fi
    assert_contains "$(cat "$WORK_DIR/setup-output")" "is the disk full"
    assert_eq "$(cat "$PANEL/overlays/local-secrets/api-secrets.env")" "$before"
}

an_update_without() {
    make_panel
    set_sibling_domains
    run_setup_env
    set_env "$1" "$2" ""
    fake_openssl 'exit 1'
    if PATH="$WORK_DIR/bin:$PATH" bash -c 'source "$1/utils/utils.sh"; echo "went on"' _ "$PANEL" </dev/null >"$WORK_DIR/setup-output" 2>&1; then
        fail "the update went on without $2"
    fi
    assert_contains "$(cat "$WORK_DIR/setup-output")" "is openssl installed"
}

test_an_update_stops_when_it_cannot_make_the_turn_secret() {
    an_update_without overlays/local-secrets/coturn-secrets.env TURN_SECRET
}

test_an_update_stops_when_it_cannot_make_a_mediamtx_password() {
    an_update_without overlays/local-secrets/mediamtx-secrets.env MEDIAMTX_API_PASSWORD
}

test_only_the_owner_can_read_the_secrets() {
    make_panel
    set_sibling_domains
    chmod 644 "$PANEL"/overlays/local-secrets/*.env
    run_setup_env
    local private name
    for name in api hasura redis timescaledb; do
        private="$(find "$PANEL/overlays/local-secrets/$name-secrets.env" -perm 600)"
        if [ -z "$private" ]; then
            fail "others can read $name-secrets.env"
        fi
    done
}

test_the_k3s_token_never_joins_the_secret_above_it() {
    make_panel
    set_sibling_domains
    run_setup_env
    local file="$PANEL/overlays/local-secrets/api-secrets.env"
    grep -v "^K3S_TOKEN=\|^ENC_SECRET=" "$file" >"$file.tmp"
    printf 'ENC_SECRET=kept' >>"$file.tmp"
    mv "$file.tmp" "$file"
    K3S_TOKEN=token run_setup_env
    assert_eq "$(env_lines overlays/local-secrets/api-secrets.env ENC_SECRET)" "ENC_SECRET=kept"
    assert_eq "$(env_lines overlays/local-secrets/api-secrets.env K3S_TOKEN)" "K3S_TOKEN=token"
}

run_tests
