#!/bin/bash

# Calls the Cloudflare API with CLOUDFLARE_API_TOKEN. The token reaches curl on
# stdin as a config line, never as an argument, so ps and the shell's history
# never see it.

: "${CLOUDFLARE_API:=https://api.cloudflare.com/client/v4}"

# The 5Stack service's sign-in key only lasts an hour, so while a script runs
# the service keeps its current key in FIVESTACK_CLOUDFLARE_TOKEN_FILE. That
# file replaces the key the service handed over, and no other.
if [ -n "$FIVESTACK_CLOUDFLARE_TOKEN_FILE" ] && [ -z "$CF_SERVICE_KEY" ]; then
    CF_SERVICE_KEY="${FIVESTACK_CLOUDFLARE_TOKEN:-$CLOUDFLARE_API_TOKEN}"
fi

cf_fresh_key() {
    local key
    if [ -z "$CF_SERVICE_KEY" ]; then
        return 0
    fi
    key="$(cat "$FIVESTACK_CLOUDFLARE_TOKEN_FILE" 2>/dev/null)"
    if [ -z "$key" ]; then
        return 0
    fi
    if [ "$CLOUDFLARE_API_TOKEN" = "$CF_SERVICE_KEY" ]; then
        CLOUDFLARE_API_TOKEN="$key"
    fi
    if [ "$CF_TOKEN" = "$CF_SERVICE_KEY" ]; then
        CF_TOKEN="$key"
    fi
    CF_SERVICE_KEY="$key"
}

cfa() {
    local method="$1" path="$2" body="${3:-}"
    local args=(-sS --max-time 30 -X "$method" -H "Content-Type: application/json")
    cf_fresh_key
    if [ -n "$body" ]; then
        args+=(--data-binary "$body")
    fi
    printf 'header = "Authorization: Bearer %s"\n' "$CLOUDFLARE_API_TOKEN" |
        curl -K - "${args[@]}" "$CLOUDFLARE_API$path"
}

cfa_ok() {
    jq -e '.success == true' >/dev/null 2>&1
}

# cfa_denied -- whether the response on stdin is Cloudflare turning the token
# away: unknown, expired, or without the permission. An outage is not.
cfa_denied() {
    jq -e '.success == false and any(.errors[]?; .code == 1000 or .code == 6003 or .code == 9103 or .code == 9106 or .code == 9109 or .code == 10000 or .code == 10001)' >/dev/null 2>&1
}

cfa_errors() {
    jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null
}
