#!/bin/bash

# shellcheck source=tests/scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# An npx that answers as wrangler does: signed out until `login` is approved,
# with $ACCOUNTS as the login's accounts, and a login that prints $LOGIN_OUTPUT
# and ends with $LOGIN_STATUS. A curl that knows one zone, example.test, in
# account a2. Both keep what they were asked in $WORK_DIR/calls.
stub() {
    mkdir -p "$WORK_DIR/bin"
    cat >"$WORK_DIR/bin/npx" <<'EOF'
#!/bin/bash
shift 2
echo "wrangler $*" >>"$WORK_DIR/calls"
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
cat >/dev/null
for url; do :; done
echo "curl $url" >>"$WORK_DIR/calls"
case "$url" in
    *"/zones?name=example.test&"*) echo '{"success":true,"result":[{"id":"z1","account":{"id":"a2"}}]}' ;;
    *) echo '{"success":true,"result":[]}' ;;
esac
EOF
    chmod +x "$WORK_DIR/bin/npx" "$WORK_DIR/bin/curl"
}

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

# Signs in for cf.example.test with nothing to answer a question with.
sign_in() {
    stub
    (
        unset CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
        export PATH="$WORK_DIR/bin:$PATH" ACCOUNTS="${ACCOUNTS:-$ONE}" LOGIN_OUTPUT="${LOGIN_OUTPUT-$DEVICE}" LOGIN_STATUS="${LOGIN_STATUS:-0}"
        # shellcheck source=utils/colors.sh
        source "$TEST_ROOT/utils/colors.sh"
        # shellcheck source=utils/interactive_select.sh
        source "$TEST_ROOT/utils/interactive_select.sh"
        # shellcheck source=utils/cloudflare_workers.sh
        source "$TEST_ROOT/utils/cloudflare_workers.sh"
        cf_sign_in cf.example.test </dev/null 2>&1
        echo "account $CLOUDFLARE_ACCOUNT_ID"
    )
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

test_deploying_a_worker_asks_for_no_confirmation() {
    local script
    for script in backblaze-proxy.sh playcast-relay.sh stream-relay.sh; do
        assert_contains "$(cat "$TEST_ROOT/$script")" "wrangler deploy"
        assert_not_contains "$(cat "$TEST_ROOT/$script")" "Deploy it?"
    done
}

run_tests
