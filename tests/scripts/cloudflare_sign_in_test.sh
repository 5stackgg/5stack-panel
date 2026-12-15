#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# An npx that answers as wrangler does: signed out until `login` is approved,
# with $ACCOUNTS as the login's accounts, and a login that prints $LOGIN_OUTPUT
# and ends with $LOGIN_STATUS. A curl that knows one zone, example.test, in
# account a2, and refuses the key bad-key, and dns-only for Workers. Both keep
# what they were asked in $WORK_DIR/calls.
stub() {
    mkdir -p "$WORK_DIR/bin"
    cat >"$WORK_DIR/bin/npx" <<'EOF'
#!/bin/bash
shift 2
echo "wrangler $*" >>"$WORK_DIR/calls"
[ -z "${CLOUDFLARE_API_TOKEN:-}" ] || echo "wrangler was given a key: $CLOUDFLARE_API_TOKEN" >>"$WORK_DIR/calls"
case "$*" in
    "whoami --json")
        if [ -e "$WORK_DIR/signed-in" ]; then
            echo "{\"loggedIn\":true,\"authType\":\"OAuth Token\",\"email\":\"me@example.test\",\"accounts\":$ACCOUNTS}"
        else
            echo '{"loggedIn":false}'
        fi
        ;;
    login*)
        printf '%s\n' "$LOGIN_OUTPUT"
        [ "$LOGIN_STATUS" != 0 ] || touch "$WORK_DIR/signed-in"
        exit "$LOGIN_STATUS"
        ;;
    "auth token --json") echo '{"type":"oauth","token":"oauth-1"}' ;;
esac
EOF
    cat >"$WORK_DIR/bin/curl" <<'EOF'
#!/bin/bash
auth="$(cat)"
for url; do :; done
echo "curl $*" >>"$WORK_DIR/calls"
refuse() { echo "{\"success\":false,\"errors\":[{\"message\":\"$1\"}]}"; }
case "$auth:$url" in
    *bad-key* | *expired-key*) refuse "Invalid API Token" ;;
    *dns-only*/workers/scripts) refuse "Authentication error" ;;
    *"/zones?name=example.test&"*) echo '{"success":true,"result":[{"id":"z1","account":{"id":"a2","name":"Team"}}]}' ;;
    *) echo '{"success":true,"result":[]}' ;;
esac
EOF
    chmod +x "$WORK_DIR/bin/npx" "$WORK_DIR/bin/curl"
}

unset CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID FIVESTACK_CLOUDFLARE_TOKEN FIVESTACK_CLOUDFLARE_TOKEN_FILE CF_SERVICE_KEY

ONE='[{"id":"a1","name":"Mine"}]'
TWO='[{"id":"a1","name":"Mine"},{"id":"a2","name":"Team"}]'
DEVICE='
 ⛅️ wrangler 4.173.1
────────────────────
Attempting to login via OAuth Device Authorization Grant...
To authorize Wrangler, please visit:

  https://dash.cloudflare.com/oauth2/device/verify

and enter the code:

  6gXDUqne

You have 5 minutes to approve this request.
Successfully logged in.'

# Runs a command with the workers' functions loaded and wrangler and Cloudflare
# stubbed.
workers() {
    stub
    (
        export PATH="$WORK_DIR/bin:$PATH" ACCOUNTS="${ACCOUNTS:-$ONE}" LOGIN_OUTPUT="${LOGIN_OUTPUT-$DEVICE}" LOGIN_STATUS="${LOGIN_STATUS:-0}"
        # shellcheck source=utils/colors.sh
        source "$TEST_ROOT/utils/colors.sh"
        # shellcheck source=utils/interactive_select.sh
        source "$TEST_ROOT/utils/interactive_select.sh"
        # shellcheck source=utils/cloudflare_workers.sh
        source "$TEST_ROOT/utils/cloudflare_workers.sh"
        "$@" 2>&1
    )
}

# Signs in for cf.$DOMAIN, example.test unless set, with nothing to answer a
# question with.
sign_in() {
    workers sign_in_and_name_the_account </dev/null
}

# $KEY stands for a Cloudflare key: unexported, as cf_load_token leaves the
# panel's, or exported with EXPORTED set, as the operator's own is.
sign_in_and_name_the_account() {
    CLOUDFLARE_API_TOKEN="${KEY:-}"
    if [ -n "${EXPORTED:-}" ]; then
        export CLOUDFLARE_API_TOKEN
    fi
    cf_sign_in "cf.${DOMAIN:-example.test}"
    echo "account $(printenv CLOUDFLARE_ACCOUNT_ID)"
    echo "key for wrangler $(printenv CLOUDFLARE_API_TOKEN)"
}

turn_tiered_cache_on() {
    CF_ZONE_ID=z1 CF_ZONE_NAME=example.test CF_AUTH_TYPE="API Token" CF_TOKEN=token-1 cf_offer_tiered_cache
}

test_signing_in_is_one_link_that_carries_the_code() {
    local out
    out="$(sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "https://dash.cloudflare.com/oauth2/device/verify?user_code=6gXDUqne"
    assert_contains "$out" "You have 5 minutes to approve this request."
    assert_contains "$out" "Signed in as me@example.test, account Mine"
    assert_not_contains "$out" "enter the code"
    assert_not_contains "$out" "API token"
    assert_contains "$(cat "$WORK_DIR/calls")" "wrangler login --device --browser=false"
}

test_a_sign_in_wrangler_words_differently_is_shown_as_it_is() {
    local out
    out="$(LOGIN_OUTPUT=$'  https://dash.cloudflare.com/oauth2/device/verify\nType this in: 6gXDUqne' sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "https://dash.cloudflare.com/oauth2/device/verify"
    assert_contains "$out" "Type this in: 6gXDUqne"
    assert_not_contains "$out" "user_code="
}

test_a_link_with_nothing_after_it_is_still_shown() {
    local out
    out="$(LOGIN_OUTPUT='  https://dash.cloudflare.com/oauth2/device/verify' sign_in)" || fail "signing in failed: $out"
    assert_contains "$out" "https://dash.cloudflare.com/oauth2/device/verify"
}

test_a_sign_in_that_is_not_approved_stops() {
    local out status=0
    out="$(LOGIN_STATUS=1 LOGIN_OUTPUT="Device code expired before the request was approved." sign_in)" || status=$?

    assert_eq "$status" "1"
    assert_contains "$out" "Device code expired before the request was approved."
    assert_contains "$out" "Run this again for a new link."
}

test_with_several_accounts_the_one_with_the_domain_is_used() {
    local out
    out="$(ACCOUNTS="$TWO" sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "account a2"
    assert_contains "$out" "Signed in as me@example.test, account Team"
    assert_not_contains "$out" "Which Cloudflare account"
}

test_a_code_the_link_cannot_carry_is_shown_with_what_to_do_with_it() {
    local out
    out="$(LOGIN_OUTPUT="${DEVICE/6gXDUqne/AB.12}" sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "and enter the code:"
    assert_contains "$out" "AB.12"
    assert_not_contains "$out" "user_code="
}

test_a_last_line_without_a_line_ending_is_shown() {
    assert_eq "$(printf 'fatal: boom' | workers cf_device_link)" "fatal: boom"
}

test_with_several_accounts_and_no_domain_it_asks_which() {
    local out
    out="$(ACCOUNTS="$TWO" DOMAIN=other.test sign_in)" || fail "signing in failed: $out"
    assert_contains "$out" "Which Cloudflare account is cf.other.test's domain in?"
}

# The only yes or no left in these files is offer_update's, which runs the whole
# panel update.
test_deploying_a_worker_asks_for_no_confirmation() {
    local script
    for script in playcast-relay.sh stream-relay.sh utils/panel_settings.sh; do
        assert_eq "$(grep -cE 'read .*-p|interactive_menu ' "$TEST_ROOT/$script")" "0"
    done
    assert_eq "$(grep -E '\[[Yy]/[Nn]\]' "$TEST_ROOT/backblaze-proxy.sh" | grep -cv 'Run ./update.sh now')" "0"
    assert_eq "$(grep -cE '\[[Yy]/[Nn]\]' "$TEST_ROOT/utils/cloudflare_workers.sh")" "0"
}

test_an_api_token_turns_smart_tiered_cache_on_without_asking() {
    local out
    out="$(echo n | workers turn_tiered_cache_on)" || fail "the step failed: $out"

    assert_contains "$out" "Smart Tiered Cache is on for example.test"
    assert_contains "$(grep -e "-X PATCH" "$WORK_DIR/calls")" "/zones/z1/cache/tiered_cache_smart_topology_enable"
}

test_a_key_that_can_deploy_the_worker_is_used_without_signing_in() {
    local out
    out="$(KEY=good-key sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "Using the Cloudflare key, account Team"
    assert_contains "$out" "account a2"
    assert_contains "$out" "key for wrangler good-key"
    assert_contains "$(cat "$WORK_DIR/calls")" "/accounts/a2/workers/scripts"
    assert_contains "$(cat "$WORK_DIR/calls")" "/zones/z1/workers/routes"
    assert_not_contains "$(cat "$WORK_DIR/calls")" "wrangler"
}

test_a_key_cloudflare_refuses_falls_back_to_the_link() {
    local out
    out="$(KEY=bad-key EXPORTED=1 sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "The Cloudflare key can't deploy a Worker on cf.example.test (Invalid API Token)."
    assert_contains "$out" "Signing in instead."
    assert_contains "$out" "verify?user_code=6gXDUqne"
    assert_contains "$out" "account a1"
    assert_eq "$(tail -n 1 <<<"$out")" "key for wrangler "
    assert_not_contains "$(cat "$WORK_DIR/calls")" "wrangler was given a key"
}

test_a_key_that_cannot_deploy_workers_falls_back_to_the_link() {
    local out
    out="$(KEY=dns-only sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "(it can't deploy Workers: Authentication error)."
    assert_contains "$out" "verify?user_code=6gXDUqne"
}

test_a_key_that_cannot_reach_the_domain_falls_back_to_the_link() {
    local out
    out="$(KEY=good-key DOMAIN=other.test sign_in)" || fail "signing in failed: $out"

    assert_contains "$out" "(it can't reach cf.other.test's domain)."
    assert_contains "$out" "verify?user_code=6gXDUqne"
}

test_the_worker_scripts_try_the_panel_s_key_before_signing_in() {
    local script
    for script in backblaze-proxy.sh playcast-relay.sh; do
        assert_contains "$(cat "$TEST_ROOT/$script")" "source \"\$PANEL_DIR/utils/cloudflare_setup.sh\""
        assert_contains "$(grep -A1 '^cf_load_token$' "$TEST_ROOT/$script")" "cf_sign_in"
    done
}

deploy_with_the_service_key() {
    export PANEL_DIR="$WORK_DIR/panel"
    # shellcheck source=utils/cloudflare_setup.sh
    source "$TEST_ROOT/utils/cloudflare_setup.sh"
    cf_load_token
    cf_sign_in cf.example.test
    wrangler deploy
}

test_the_worker_scripts_take_the_key_the_5stack_service_renewed_from_its_file() {
    local out
    printf 'renewed-key' >"$WORK_DIR/key"
    out="$(FIVESTACK_CLOUDFLARE_TOKEN=expired-key FIVESTACK_CLOUDFLARE_TOKEN_FILE="$WORK_DIR/key" workers deploy_with_the_service_key </dev/null)" ||
        fail "deploying failed: $out"

    assert_contains "$out" "Using the Cloudflare key, account Team"
    assert_contains "$(cat "$WORK_DIR/calls")" "wrangler was given a key: renewed-key"
    assert_not_contains "$(cat "$WORK_DIR/calls")" "expired-key"
}

load_token() {
    (
        export PANEL_DIR="$WORK_DIR/panel"
        # shellcheck source=utils/cloudflare_setup.sh
        source "$TEST_ROOT/utils/cloudflare_setup.sh"
        cf_load_token
        echo "token $CLOUDFLARE_API_TOKEN, left for children: $(printenv FIVESTACK_CLOUDFLARE_TOKEN)"
    )
}

test_the_key_the_5stack_service_hands_over_is_used_unless_the_operator_gave_one() {
    mkdir -p "$WORK_DIR/panel"
    assert_eq "$(FIVESTACK_CLOUDFLARE_TOKEN=service-key load_token)" "token service-key, left for children: "
    assert_eq "$(CLOUDFLARE_API_TOKEN=mine FIVESTACK_CLOUDFLARE_TOKEN=service-key load_token)" "token mine, left for children: service-key"
}

run_tests
