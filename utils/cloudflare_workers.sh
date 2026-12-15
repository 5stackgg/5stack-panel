#!/bin/bash

# Shared by the scripts that deploy the panel's Cloudflare Workers
# (playcast-relay.sh, backblaze-proxy.sh).
#
# Routes are created through the Cloudflare API instead of wrangler's --route:
# wrangler replaces every route a worker already has with the ones it is given,
# so moving a worker to a new hostname would silently drop the old one, along
# with every link that still points there.

# shellcheck source=utils/cloudflare_api.sh
source "$(dirname "${BASH_SOURCE[0]}")/cloudflare_api.sh"

CF_WRANGLER="wrangler@^4.139"
CF_API="https://api.cloudflare.com/client/v4"

# The Node.js wrangler runs on when this machine has none new enough: an LTS
# release from nodejs.org, checked against the sums its SHASUMS256.txt lists.
CF_NODE_VERSION="22.23.4"
CF_NODE_SHA256_X64="b8492284c76a54baf58d61668dd0e41ee0fc98adabf9503d30f05d08f55b4406"
CF_NODE_SHA256_ARM64="f7a1e486dbc8b286847815b477d4fb5e9fb963ed4489c3e1588853d685f589f9"

wrangler() {
    cf_fresh_key
    npx --yes "$CF_WRANGLER" "$@"
}

# cf_json EXPR [ARG...] -- prints EXPR evaluated against the JSON on stdin,
# which it sees as `j`; extra arguments are passed in as the array `a`.
cf_json() {
    node -e '
        let input = "";
        process.stdin.on("data", (chunk) => (input += chunk));
        process.stdin.on("end", () => {
            try {
                const j = JSON.parse(input.slice(input.indexOf("{")));
                const out = new Function("j", "a", "return (" + process.argv[1] + ")")(j, process.argv.slice(2));
                if (out !== undefined && out !== null) {
                    process.stdout.write(String(out));
                }
            } catch {}
        });
    ' "$@"
}

cf_link() {
    echo "${C_STEP}    $1${C_RESET}"
}

# wrangler needs Node.js 22 or newer. A Linux server without it fetches the
# pinned release into its cache once and runs the rest of the script on it,
# since these scripts run from the 5Stack service dashboard too, where nobody
# can install anything.
cf_require_node() {
    local arch dir
    if cf_has_node; then
        return
    fi
    if ! arch="$(cf_node_arch)"; then
        if ! command -v node >/dev/null 2>&1 || ! command -v npx >/dev/null 2>&1; then
            err "Node.js is needed to run wrangler, Cloudflare's deploy tool."
            err "Install Node.js 22 or newer (https://nodejs.org/en/download), then run this again."
        else
            err "wrangler needs Node.js 22 or newer, and this machine has $(node --version)."
            err "Update it (https://nodejs.org/en/download), then run this again."
        fi
        exit 1
    fi
    dir="$(cf_node_cache)/node-v$CF_NODE_VERSION-linux-$arch"
    if ! cf_node_verified "$dir" "$arch"; then
        step "Fetching Node.js $CF_NODE_VERSION for wrangler (once)"
        cf_fetch_node "$dir" "$arch" || exit 1
    fi
    export PATH="$dir/bin:$PATH"
    hash -r
}

cf_has_node() {
    local major
    if ! command -v node >/dev/null 2>&1 || ! command -v npx >/dev/null 2>&1; then
        return 1
    fi
    major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null)"
    [[ "$major" =~ ^[0-9]+$ ]] && [ "$major" -ge 22 ]
}

# nodejs.org's name for this machine, on the systems a release is pinned for.
cf_node_arch() {
    [ "$(uname -s)" = Linux ] || return 1
    case "$(uname -m)" in
        x86_64 | amd64) echo x64 ;;
        aarch64 | arm64) echo arm64 ;;
        *) return 1 ;;
    esac
}

cf_node_sha256() {
    case "$1" in
        x64) echo "$CF_NODE_SHA256_X64" ;;
        arm64) echo "$CF_NODE_SHA256_ARM64" ;;
    esac
}

# Kept between runs. The service runs scripts as root without HOME, so the home
# then comes from the passwd entry, and the panel's own directory is the last
# resort.
cf_node_cache() {
    local home="${HOME:-}"
    if [ -n "${XDG_CACHE_HOME:-}" ]; then
        echo "$XDG_CACHE_HOME/5stack"
        return
    fi
    if [ -z "$home" ]; then
        home="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)"
    fi
    if [ -n "$home" ]; then
        echo "$home/.cache/5stack"
    else
        echo "$PANEL_DIR/.cache/5stack"
    fi
}

# A release moved into place only after its tarball matched the pinned sum,
# which it carries with it.
cf_node_verified() {
    local dir="$1" arch="$2"
    [ "$(cat "$dir/.5stack-sha256" 2>/dev/null)" = "$(cf_node_sha256 "$arch")" ] &&
        [ -x "$dir/bin/npx" ] &&
        [ "$("$dir/bin/node" --version 2>/dev/null)" = "v$CF_NODE_VERSION" ]
}

# cf_fetch_node DIR ARCH -- downloads and unpacks the pinned release beside DIR,
# then renames it into place, so a download cut short is never used.
cf_fetch_node() {
    local dir="$1" arch="$2" cache name url tmp sum
    cache="$(dirname "$dir")"
    name="node-v$CF_NODE_VERSION-linux-$arch"
    url="https://nodejs.org/dist/v$CF_NODE_VERSION/$name.tar.gz"
    if ! mkdir -p "$cache" || ! tmp="$(mktemp -d "$cache/.node-XXXXXX")"; then
        err "Could not make room for Node.js in $cache."
        return 1
    fi
    find "$cache" -maxdepth 1 -name '.node-*' ! -path "$tmp" -mmin +60 -exec rm -rf {} + 2>/dev/null
    if ! curl -fsSL --retry 2 --connect-timeout 20 --max-time 600 -o "$tmp/$name.tar.gz" "$url"; then
        rm -rf "$tmp"
        err "Could not download Node.js $CF_NODE_VERSION from $url."
        err "Check that this server can reach nodejs.org, then run this again."
        return 1
    fi
    sum="$(sha256sum "$tmp/$name.tar.gz" | cut -d ' ' -f 1)"
    if [ "$sum" != "$(cf_node_sha256 "$arch")" ]; then
        rm -rf "$tmp"
        err "The Node.js $CF_NODE_VERSION download does not match the checksum nodejs.org publishes for it, so it was not used."
        err "Run this again. If it keeps happening, something between this server and nodejs.org is changing it."
        return 1
    fi
    # Run as root, tar would keep the owner the release was packed with.
    if ! tar --no-same-owner -xzf "$tmp/$name.tar.gz" -C "$tmp" || [ ! -x "$tmp/$name/bin/node" ]; then
        rm -rf "$tmp"
        err "Could not unpack Node.js $CF_NODE_VERSION into $cache."
        return 1
    fi
    if [ "$("$tmp/$name/bin/node" --version 2>/dev/null)" != "v$CF_NODE_VERSION" ]; then
        rm -rf "$tmp"
        err "Node.js $CF_NODE_VERSION from nodejs.org does not run on this server (it needs glibc 2.28 or newer)."
        err "Install Node.js 22 or newer (https://nodejs.org/en/download), then run this again."
        return 1
    fi
    printf '%s\n' "$sum" >"$tmp/$name/.5stack-sha256"
    if ! rm -rf "$dir" || ! mv "$tmp/$name" "$dir" || ! cf_node_verified "$dir" "$arch"; then
        rm -rf "$tmp"
        err "Could not move Node.js $CF_NODE_VERSION into $dir."
        return 1
    fi
    rm -rf "$tmp"
}

# Signs wrangler in from any machine: prints a link that already carries the
# code wrangler asks for, and waits for it to be approved. Anything wrangler
# words differently than expected is printed as it is.
cf_device_login() {
    wrangler login --device --browser=false 2>&1 | cf_device_link
    return "${PIPESTATUS[0]}"
}

cf_device_link() {
    local line url="" ask=""
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ "$line" =~ ^[[:space:]]*(https://[^[:space:]]+/device/verify)[[:space:]]*$ ]]; then
            url="${BASH_REMATCH[1]}"
        elif [ -z "$url" ]; then
            case "$line" in
                "" | "Attempting to login via "* | "To authorize "*", please visit:") ;;
                *) printf '%s\n' "$line" ;;
            esac
        elif [[ "$line" =~ ^[[:space:]]+([A-Za-z0-9-]+)[[:space:]]*$ ]]; then
            echo "    Open this link and approve it:"
            echo "${C_STEP}$url?user_code=${BASH_REMATCH[1]}${C_RESET}"
            url=""
        elif [ "$line" = "and enter the code:" ]; then
            ask="$line"
        elif [ -n "$line" ]; then
            cf_link "$url"
            [ -z "$ask" ] || printf '%s\n' "$ask"
            printf '%s\n' "$line"
            url=""
        fi
    done
    if [ -n "$url" ]; then
        cf_link "$url"
    fi
}

# cf_account_of HOST -- the account HOST's domain is active in, of those this
# login can use.
cf_account_of() {
    local candidate="$1" id
    while [[ "$candidate" == *.* ]]; do
        id="$(cf_api GET "/zones?name=$candidate&status=active" | cf_json 'j.result[0]?.account.id')"
        if [ -n "$id" ]; then
            echo "$id"
            return
        fi
        candidate="${candidate#*.}"
    done
}

# cf_key_works HOST -- whether CLOUDFLARE_API_TOKEN can put a Worker on HOST:
# it finds HOST's domain and can read the account's Workers and the domain's
# Worker routes. Sets CLOUDFLARE_ACCOUNT_ID and CF_ACCOUNT_NAME, or says why
# not in CF_KEY_PROBLEM.
cf_key_works() {
    local candidate="$1" response errors zone="" zone_id account_id

    CF_TOKEN="$CLOUDFLARE_API_TOKEN"
    while [[ "$candidate" == *.* ]]; do
        response="$(cf_api GET "/zones?name=$candidate&status=active")"
        errors="$(cf_api_errors "$response")"
        if [ -n "$errors" ]; then
            CF_KEY_PROBLEM="$errors"
            return 1
        fi
        zone="$(echo "$response" | cf_json '[j.result[0].id, j.result[0].account.id, j.result[0].account.name].join("\n")')"
        if [ -n "$zone" ]; then
            break
        fi
        candidate="${candidate#*.}"
    done
    if [ -z "$zone" ]; then
        CF_KEY_PROBLEM="it can't reach $1's domain"
        return 1
    fi
    { read -r zone_id; read -r account_id; read -r CF_ACCOUNT_NAME; } <<<"$zone"
    errors="$(cf_api_errors "$(cf_api GET "/accounts/$account_id/workers/scripts")")"
    if [ -n "$errors" ]; then
        CF_KEY_PROBLEM="it can't deploy Workers: $errors"
        return 1
    fi
    errors="$(cf_api_errors "$(cf_api GET "/zones/$zone_id/workers/routes")")"
    if [ -n "$errors" ]; then
        CF_KEY_PROBLEM="it can't add Worker routes on $candidate: $errors"
        return 1
    fi
    CLOUDFLARE_ACCOUNT_ID="$account_id"
}

# cf_sign_in HOST -- picks the account HOST's domain is in and sets CF_TOKEN for
# the API calls below. A CLOUDFLARE_API_TOKEN that can put the Worker on HOST,
# the panel's own or one in the environment, is used as it is; otherwise
# wrangler is signed in when it is not.
cf_sign_in() {
    local host="$1" given_account="$CLOUDFLARE_ACCOUNT_ID" whoami count names=() name index

    step "Signing in to Cloudflare"
    if [ -n "$CLOUDFLARE_API_TOKEN" ]; then
        if cf_key_works "$host"; then
            export CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
            CF_AUTH_TYPE="API Token"
            ok "Using the Cloudflare key, account $CF_ACCOUNT_NAME"
            return
        fi
        warn "The Cloudflare key can't deploy a Worker on $host ($CF_KEY_PROBLEM)."
        warn "Signing in instead."
        unset CLOUDFLARE_API_TOKEN CF_TOKEN
        CLOUDFLARE_ACCOUNT_ID="$given_account"
    fi

    whoami="$(wrangler whoami --json 2>/dev/null)"
    if [ "$(echo "$whoami" | cf_json 'j.loggedIn')" != "true" ]; then
        cf_device_login || die "Signing in to Cloudflare failed. Run this again for a new link."
        whoami="$(wrangler whoami --json 2>/dev/null)"
        if [ "$(echo "$whoami" | cf_json 'j.loggedIn')" != "true" ]; then
            die "Still not signed in to Cloudflare. Run this again to retry."
        fi
    fi

    count="$(echo "$whoami" | cf_json 'j.accounts.length')"
    if [ -z "$count" ] || [ "$count" -eq 0 ]; then
        die "This Cloudflare login has no accounts it can use."
    fi
    CF_TOKEN="$(wrangler auth token --json 2>/dev/null | cf_json 'j.token')"
    if [ -z "$CF_TOKEN" ]; then
        die "Could not read the Cloudflare token wrangler signed in with."
    fi
    if [ -z "$CLOUDFLARE_ACCOUNT_ID" ] && [ "$count" -gt 1 ]; then
        CLOUDFLARE_ACCOUNT_ID="$(cf_account_of "$host")"
    fi
    if [ -z "$CLOUDFLARE_ACCOUNT_ID" ]; then
        index=0
        if [ "$count" -gt 1 ]; then
            while IFS= read -r name; do
                names+=("$name")
            done < <(echo "$whoami" | cf_json 'j.accounts.map((account) => account.name).join("\n")')
            interactive_menu index "Which Cloudflare account is $host's domain in?" 0 "${names[@]}"
        fi
        CLOUDFLARE_ACCOUNT_ID="$(echo "$whoami" | cf_json 'j.accounts[Number(a[0])].id' "$index")"
    fi
    export CLOUDFLARE_ACCOUNT_ID
    CF_ACCOUNT_NAME="$(echo "$whoami" | cf_json 'j.accounts.find((account) => account.id === a[0])?.name' "$CLOUDFLARE_ACCOUNT_ID")"
    if [ -z "$CF_ACCOUNT_NAME" ]; then
        die "CLOUDFLARE_ACCOUNT_ID ($CLOUDFLARE_ACCOUNT_ID) is not an account this login can use."
    fi

    CF_AUTH_TYPE="$(echo "$whoami" | cf_json 'j.authType')"

    ok "Signed in as $(echo "$whoami" | cf_json 'j.email || "an API token"'), account $CF_ACCOUNT_NAME"
}

# cf_api METHOD PATH [BODY] -- the token goes in through curl's config on stdin
# so it never shows up in the process list.
cf_api() {
    local args=(-sS -K - -X "$1" -H "Content-Type: application/json")
    cf_fresh_key
    if [ -n "$3" ]; then
        args+=(--data "$3")
    fi
    printf 'header = "Authorization: Bearer %s"\n' "$CF_TOKEN" | curl "${args[@]}" "$CF_API$2"
}

cf_api_errors() {
    local errors
    if [ "$(echo "$1" | cf_json 'j.success')" = "true" ]; then
        return
    fi
    errors="$(echo "$1" | cf_json '(j.errors || []).map((e) => e.message).join("; ")')"
    echo "${errors:-no usable response from the Cloudflare API}"
}

# cf_find_zone HOST -- sets CF_ZONE_ID, CF_ZONE_NAME and CF_ZONE_NS for the
# domain HOST is on, or explains how to get the domain onto Cloudflare.
cf_find_zone() {
    local host="$1" candidate="$1" response errors status

    while [[ "$candidate" == *.* ]]; do
        response="$(cf_api GET "/zones?name=$candidate&account.id=$CLOUDFLARE_ACCOUNT_ID")"
        errors="$(cf_api_errors "$response")"
        if [ -n "$errors" ]; then
            die "Cloudflare did not let us look up $candidate: $errors"
        fi
        CF_ZONE_ID="$(echo "$response" | cf_json 'j.result[0]?.id')"
        if [ -n "$CF_ZONE_ID" ]; then
            CF_ZONE_NAME="$(echo "$response" | cf_json 'j.result[0].name')"
            CF_ZONE_NS="$(echo "$response" | cf_json 'j.result[0].name_servers.join(" ")')"
            status="$(echo "$response" | cf_json 'j.result[0].status')"
            if [ "$status" != "active" ]; then
                err "$CF_ZONE_NAME is in Cloudflare but not active yet (status: $status)."
                err "Cloudflare is waiting for its nameservers to be changed at your registrar to:"
                err "  $CF_ZONE_NS"
                err "Once the dashboard shows it as Active, run this again."
                cf_link "https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/$CF_ZONE_NAME"
                exit 1
            fi
            ok "$host is on $CF_ZONE_NAME in Cloudflare"
            return 0
        fi
        candidate="${candidate#*.}"
    done

    err "$host is not on a domain in the Cloudflare account $CF_ACCOUNT_NAME."
    err "Add your domain to Cloudflare and change its nameservers at your registrar to the"
    err "ones Cloudflare gives you. Once the dashboard shows it as Active, run this again."
    cf_link "https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/add-site"
    exit 1
}

# Asks the zone's own nameservers first: a resolver that looked the name up
# before its record existed can keep answering "no such host" for half an hour.
cf_resolve() {
    local host="$1" ns ip
    if command -v dig >/dev/null 2>&1; then
        for ns in $CF_ZONE_NS; do
            ip="$(dig +short +time=3 +tries=1 A "$host" "@$ns" 2>/dev/null | grep -E '^[0-9.]+$' | head -n 1)"
            if [ -n "$ip" ]; then
                echo "$ip"
                return 0
            fi
        done
    fi
    curl -s --max-time 10 -H "accept: application/dns-json" \
        "https://cloudflare-dns.com/dns-query?name=$host&type=A" \
        | cf_json '(j.Answer || []).filter((answer) => answer.type === 1).map((answer) => answer.data)[0]'
}

# cf_curl HOST [CURL ARGS...] -- curl pinned to the address cf_resolve found.
cf_curl() {
    local host="$1" ip
    shift
    ip="$(cf_resolve "$host")"
    if [ -n "$ip" ]; then
        curl --resolve "$host:443:$ip" "$@"
    else
        curl "$@"
    fi
}

cf_wait_to_retry() {
    local answer
    if ! read -r -p "    Press Enter to check again, or type skip to carry on anyway: " answer; then
        echo
        die "Stopped."
    fi
    if [ "$answer" = "skip" ]; then
        warn "Carrying on without this check."
        return 1
    fi
    return 0
}

# cf_wait_for_proxied HOST [placeholder] -- waits until HOST is served through
# Cloudflare, telling the admin what to change in the dashboard until it is.
# With "placeholder", HOST is only ever answered by a worker, so a record with
# a placeholder address is all it needs.
cf_wait_for_proxied() {
    local host="$1" placeholder="$2" name="@" ip

    if [ "$host" != "$CF_ZONE_NAME" ]; then
        name="${host%".$CF_ZONE_NAME"}"
    fi

    step "Checking that $host goes through Cloudflare"
    while true; do
        ip="$(cf_resolve "$host")"
        if [ -n "$ip" ] && curl -sI --max-time 10 --resolve "$host:443:$ip" "https://$host/" | grep -qi '^server: cloudflare'; then
            ok "$host is proxied through Cloudflare"
            return 0
        fi

        if [ -z "$ip" ] && [ "$placeholder" = "placeholder" ]; then
            warn "$host has no DNS record yet. Add this one in Cloudflare's DNS records:"
            warn "  Type: AAAA   Name: $name   IPv6 address: 100::   Proxy status: Proxied"
            warn "The worker answers every request on it, so 100:: is only a placeholder."
        elif [ -z "$ip" ]; then
            warn "$host has no DNS record in Cloudflare. Add one pointing at your panel's"
            warn "server, the same as your other panel hostnames, with Proxy status: Proxied."
        else
            warn "$host is in DNS but is not proxied through Cloudflare. Edit its record in"
            warn "Cloudflare's DNS records and turn Proxy status on (the orange cloud)."
        fi
        cf_link "https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/$CF_ZONE_NAME/dns/records"
        warn "DNS changes can take a minute to show up here."
        cf_wait_to_retry || return 0
    done
}

# cf_check_origin HOST -- makes sure Cloudflare can reach the panel behind
# HOST, which a proxied hostname breaks when SSL/TLS is on Flexible.
cf_check_origin() {
    local host="$1" code location

    step "Checking that Cloudflare can reach your panel on $host"
    while true; do
        read -r code location < <(cf_curl "$host" -s -o /dev/null --max-time 15 \
            -w '%{http_code} %{redirect_url}\n' "https://$host/")
        case "$code" in
            525|526)
                warn "Cloudflare cannot make a secure connection to your panel (HTTP $code)."
                warn "Set SSL/TLS encryption mode to Full. Full (strict) only works when your"
                warn "panel's certificate is valid."
                cf_link "https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/$CF_ZONE_NAME/ssl-tls"
                ;;
            52[0-4]|530)
                warn "Cloudflare cannot reach your panel on $host (HTTP $code)."
                warn "Check that its DNS record points at your server and that ports 80 and 443"
                warn "are open, or that your Cloudflare Tunnel is running."
                cf_link "https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/$CF_ZONE_NAME/dns/records"
                ;;
            301|302|307|308)
                if [ "$location" != "https://$host/" ]; then
                    ok "Cloudflare reaches your panel"
                    return 0
                fi
                warn "$host redirects to itself, which is what SSL/TLS encryption mode Flexible"
                warn "does to a panel. Set it to Full."
                cf_link "https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/$CF_ZONE_NAME/ssl-tls"
                ;;
            000|"")
                warn "https://$host did not answer."
                ;;
            *)
                ok "Cloudflare reaches your panel"
                return 0
                ;;
        esac
        cf_wait_to_retry || return 0
    done
}

# cf_ensure_routes SCRIPT FAIL_OPEN PATTERN... -- points each PATTERN at
# SCRIPT, leaving the worker's other routes alone. FAIL_OPEN=true lets
# requests skip the worker, instead of failing, once the Workers Free daily
# request limit is reached.
cf_ensure_routes() {
    local script="$1" fail_open="$2" routes errors pattern id owner body response
    shift 2

    routes="$(cf_api GET "/zones/$CF_ZONE_ID/workers/routes")"
    errors="$(cf_api_errors "$routes")"
    if [ -n "$errors" ]; then
        die "Could not list $CF_ZONE_NAME's worker routes: $errors"
    fi

    for pattern in "$@"; do
        id="$(echo "$routes" | cf_json 'j.result.find((route) => route.pattern === a[0])?.id' "$pattern")"
        owner="$(echo "$routes" | cf_json 'j.result.find((route) => route.pattern === a[0])?.script' "$pattern")"
        body="$(node -p 'JSON.stringify({ pattern: process.argv[1], script: process.argv[2], request_limit_fail_open: process.argv[3] === "true" })' \
            "$pattern" "$script" "$fail_open")"

        if [ -n "$id" ] && [ -n "$owner" ] && [ "$owner" != "$script" ]; then
            err "The route $pattern already sends requests to the worker \"$owner\"."
            err "Remove it from $CF_ZONE_NAME's Workers Routes, then run this again."
            cf_link "https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/$CF_ZONE_NAME/workers"
            exit 1
        fi

        if [ -z "$id" ]; then
            response="$(cf_api POST "/zones/$CF_ZONE_ID/workers/routes" "$body")"
            errors="$(cf_api_errors "$response")"
            if [ -n "$errors" ]; then
                die "Could not add the route $pattern: $errors"
            fi
            id="$(echo "$response" | cf_json 'j.result.id')"
            ok "Added route $pattern -> $script"
            if [ "$fail_open" != "true" ]; then
                continue
            fi
        fi

        # Also run for a route just added: the fail-open flag is only
        # documented on the update endpoint.
        response="$(cf_api PUT "/zones/$CF_ZONE_ID/workers/routes/$id" "$body")"
        errors="$(cf_api_errors "$response")"
        if [ -n "$errors" ]; then
            die "Could not update the route $pattern: $errors"
        fi
        ok "Route $pattern -> $script"
    done

    CF_OTHER_ROUTES="$(echo "$routes" | cf_json \
        'j.result.filter((route) => route.script === a[0] && !a.slice(1).includes(route.pattern)).map((route) => route.pattern).join("\n")' \
        "$script" "$@")"
}

# cf_offer_tiered_cache -- Smart Tiered Cache lets Cloudflare locations fill
# from each other, so a file is fetched from the origin once instead of once per
# location. It is a zone setting wrangler's sign-in has no permission for, so
# it can only be switched on here when signed in with an API token.
cf_offer_tiered_cache() {
    local link="https://dash.cloudflare.com/$CLOUDFLARE_ACCOUNT_ID/$CF_ZONE_NAME/caching/tiered-cache"
    local response errors setting

    step "Smart Tiered Cache"
    if [ "$(cf_api GET "/zones/$CF_ZONE_ID/cache/tiered_cache_smart_topology_enable" | cf_json 'j.result?.value')" = "on" ]; then
        ok "Already on for $CF_ZONE_NAME"
        return
    fi
    echo "    With it on, each file is fetched from your bucket once rather than once per"
    echo "    Cloudflare location."

    if [ "$CF_AUTH_TYPE" = "OAuth Token" ]; then
        echo "    Signing in through wrangler can't change cache settings, so turn it on in the"
        echo "    dashboard: Tiered Cache, then Smart Tiered Caching."
        cf_link "$link"
        return
    fi

    for setting in argo/tiered_caching cache/tiered_cache_smart_topology_enable; do
        response="$(cf_api PATCH "/zones/$CF_ZONE_ID/$setting" '{"value":"on"}')"
        errors="$(cf_api_errors "$response")"
        if [ -n "$errors" ]; then
            warn "Cloudflare did not let this token change it ($errors). Turn it on in the"
            warn "dashboard instead: Tiered Cache, then Smart Tiered Caching."
            cf_link "$link"
            return
        fi
    done
    ok "Smart Tiered Cache is on for $CF_ZONE_NAME"
}
