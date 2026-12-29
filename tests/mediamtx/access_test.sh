#!/bin/bash
# The ways in (hls, whep, whip), the Deployment's env and its command and args
# are split into words on purpose.
# shellcheck disable=SC2046,SC2086

# MediaMTX started as its Deployment starts it, on the pinned images with the
# panel's config and the Deployment's password env, in a "node" container
# standing in for the hostNetwork host. A client on several Docker networks
# reaches it from private ranges a cluster's pods and nodes use, and from
# public ones standing in for the internet, as each of MediaMTX's users or as
# nobody. Test names on the command line run just those.

# shellcheck source=tests/mediamtx/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PREFIX=mediamtx-access-test
DEPLOYMENT="$TEST_ROOT/overlays/mediamtx/deployment.yaml"
PYTHON_IMAGE=python:3.15.3-alpine3.24@sha256:550c6ac9dec1fe3330ce2d0e5532f1455f3ef81b16a4b0c23f41e7ea19edf919
MATCH=0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d
VOICE="voice-$MATCH-76561198000000001"
CAMERA="camera-$MATCH-76561198000000001"
FEED=feed-Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb7dEf0h
PRIVATE_NETWORKS="10.253.47.0/24 172.31.247.0/24 192.168.247.0/24 100.87.247.0/24"
PUBLIC_NETWORKS="198.51.100.0/24 172.32.247.0/24 100.128.247.0/24"
PRIVATE=10.253.47.0/24
PUBLIC=198.51.100.0/24
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mediamtx-test.XXXXXX")"

# The password a test install has under each mediamtx-secrets key, in
# $(RAND32)'s alphabet, + and _ included.
password() {
    local hash
    hash="$(printf '%s' "$1" | shasum -a 256 | cut -c 1-40)"
    printf '%s+%s_%s' "${hash:0:20}" "${hash:20:10}" "${hash:30:10}"
}

network_name() {
    printf '%s-%s' "$PREFIX" "${1//[.\/]/-}"
}

cleanup() {
    local subnet
    docker rm -f -v "$PREFIX-mediamtx" "$PREFIX-node" "$PREFIX-client" >/dev/null 2>&1
    docker volume rm "$PREFIX-config" "$PREFIX-recordings" >/dev/null 2>&1
    for subnet in $PRIVATE_NETWORKS $PUBLIC_NETWORKS; do
        docker network rm "$(network_name "$subnet")" >/dev/null 2>&1
    done
}
trap 'cleanup; rm -rf "$WORK_DIR"' EXIT

# The Deployment's init and MediaMTX containers, as shell assignments: their
# images, command or args, and which mediamtx-secrets key each MTX_ env takes.
# A Deployment without the init container mounts mediamtx.yml as it is.
read_deployment() {
    KUBECONFIG=/dev/null kubectl patch --local -o json --type merge -p '{}' -f "$DEPLOYMENT" >"$WORK_DIR/deployment.json" ||
        return 1
    python3 -I - "$WORK_DIR/deployment.json" >"$WORK_DIR/deployment.env" <<'PY' || return 1
import json, shlex, sys
spec = json.load(open(sys.argv[1]))["spec"]["template"]["spec"]
init = next((c for c in spec.get("initContainers", []) if c["name"] == "node-addresses"), {"image": "", "command": []})
mediamtx = next(c for c in spec["containers"] if c["name"] == "mediamtx")
passwords = [f"{e['name']}={e['valueFrom']['secretKeyRef']['key']}" for e in mediamtx.get("env", [])
             if e["name"].startswith("MTX_") and "secretKeyRef" in e.get("valueFrom", {})]
tidy = next((c["command"] for c in spec.get("initContainers", []) if c["name"] == "recordings"), ["true"])
print(f"RECORDINGS_INIT=({shlex.join(tidy)})")
recordings = next(v for v in spec["volumes"] if v["name"] == "recordings")
for name, value in [("RECORDINGS_ON_NODE", "yes" if "hostPath" in recordings else ""), ("INIT_IMAGE", init["image"]), ("INIT_COMMAND", " ".join(init["command"])),
                    ("MEDIAMTX_IMAGE", mediamtx["image"]),
                    ("MEDIAMTX_ARGS", " ".join(mediamtx.get("args", []))), ("MEDIAMTX_PASSWORDS", " ".join(passwords))]:
    print(f"{name}={shlex.quote(value)}")
PY
    # shellcheck source=/dev/null
    source "$WORK_DIR/deployment.env"
}

# The -e flags that give a container mediamtx-secrets the way the Deployment does.
secret_env() {
    local key
    for key in MEDIAMTX_API_PASSWORD MEDIAMTX_STREAMER_PASSWORD MEDIAMTX_RELAY_PASSWORD MEDIAMTX_VIEWER_PASSWORD; do
        printf -- '-e\n%s=%s\n' "$key" "$(password "$key")"
    done
}

mediamtx_env() {
    local entry
    for entry in $MEDIAMTX_PASSWORDS; do
        printf -- '-e\n%s=%s\n' "${entry%%=*}" "$(password "${entry#*=}")"
    done
}

# The node's address on the network of $1.
node_on() {
    docker inspect -f "{{(index .NetworkSettings.Networks \"$(network_name "$1")\").IPAddress}}" "$PREFIX-node"
}

# request FROM SUBNET USER METHOD PORT PATH [BODY [HEADER...]]: the status
# MediaMTX answers container FROM on its address on SUBNET's network, signed
# in as USER (api, streamer, relay or viewer) or as nobody (-).
request() {
    local from="$1" subnet="$2" user="$3" method="$4" port="$5" path="$6" body="${7:-}" key=""
    shift 6
    [ "$#" -gt 0 ] && shift
    case "$user" in
        api) key=MEDIAMTX_API_PASSWORD ;;
        streamer) key=MEDIAMTX_STREAMER_PASSWORD ;;
        relay) key=MEDIAMTX_RELAY_PASSWORD ;;
        viewer) key=MEDIAMTX_VIEWER_PASSWORD ;;
    esac
    docker exec "$PREFIX-$from" python3 -I -c '
import base64, sys, urllib.error, urllib.request
method, url, body, user, password, *headers = sys.argv[1:]
request = urllib.request.Request(url, method=method, data=body.encode() if body else None)
if user != "-":
    request.add_header("Authorization", "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode())
for header in headers:
    name, value = header.split(": ", 1)
    request.add_header(name, value)
try:
    print(urllib.request.urlopen(request, timeout=10).status)
except urllib.error.HTTPError as error:
    print(error.code)
' "$method" "http://$(node_on "$subnet"):$port$path" "$body" "$user" "${key:+$(password "$key")}" "$@"
}

# expect FROM WANT SUBNET USER METHOD PORT PATH [BODY [HEADER...]]
expect() {
    local from="$1" want="$2" got
    shift 2
    got="$(request "$from" "$@")"
    [ "$got" = "$want" ] || fail "$3 :$4$5 from $from on $1 as $2: expected $want, got $got"
}

# The ways in, as METHOD PORT PATH [BODY HEADER] for request: read over HLS
# and WHEP, publish over WHIP, and the API.
hls() { printf 'GET 8888 /%s/index.m3u8' "$1"; }
whep() { printf 'POST 8889 /%s/whep' "$1"; }
whip() { printf 'POST 8889 /%s/whip' "$1"; }
SDP=(v=0 "Content-Type: application/sdp")

start() {
    local subnet first="" container
    cleanup
    for subnet in $PRIVATE_NETWORKS $PUBLIC_NETWORKS; do
        docker network create --subnet "$subnet" "$(network_name "$subnet")" >/dev/null || return 1
        first="${first:-$subnet}"
    done
    for container in node client; do
        docker create --name "$PREFIX-$container" --network "$(network_name "$first")" \
            "$PYTHON_IMAGE" sleep infinity >/dev/null || return 1
        for subnet in $PRIVATE_NETWORKS $PUBLIC_NETWORKS; do
            [ "$subnet" = "$first" ] && continue
            docker network connect "$(network_name "$subnet")" "$PREFIX-$container" || return 1
        done
    done
    docker start "$PREFIX-node" "$PREFIX-client" >/dev/null || return 1
    docker volume create "$PREFIX-config" >/dev/null || return 1
    local config="$TEST_ROOT/overlays/mediamtx/mediamtx.yml:/mediamtx.yml:ro"
    if [ -n "$INIT_IMAGE" ]; then
        run_init "$PREFIX-config" $(secret_env) || return 1
        config="$PREFIX-config:/config:ro"
    fi
    MEDIAMTX_CONFIG="$config"
    start_mediamtx
}

# A pod of the Deployment: a hostPath outlives it, an emptyDir is new each time.
start_mediamtx() {
    local recordings=/recordings first="${PRIVATE_NETWORKS%% *}"
    if [ -n "$RECORDINGS_ON_NODE" ]; then
        recordings="$PREFIX-recordings:/recordings"
        docker run --rm -v "$recordings" "$INIT_IMAGE" "${RECORDINGS_INIT[@]}" || return 1
    fi
    docker run -d --name "$PREFIX-mediamtx" --network "container:$PREFIX-node" -v "$MEDIAMTX_CONFIG" -v "$recordings" \
        $(mediamtx_env) "$MEDIAMTX_IMAGE" $MEDIAMTX_ARGS >/dev/null || return 1
    for _ in $(seq 1 30); do
        [ "$(request client "$first" api GET 9997 /v3/paths/list)" = 200 ] && return 0
        sleep 1
    done
    docker logs "$PREFIX-mediamtx" 2>&1 | tail -n 20
    return 1
}

# run_init VOLUME [DOCKER FLAGS...]: the Deployment's init container, writing
# the config into VOLUME.
run_init() {
    local volume="$1"
    shift
    docker run --rm --network "container:$PREFIX-node" -v "$volume:/config" "$@" \
        -v "$TEST_ROOT/overlays/mediamtx/mediamtx.yml:/etc/mediamtx/mediamtx.yml:ro" \
        -v "$TEST_ROOT/overlays/mediamtx/node-addresses.sh:/etc/mediamtx/node-addresses.sh:ro" \
        "$INIT_IMAGE" $INIT_COMMAND
}

test_without_credentials_nobody_gets_in_from_anywhere() {
    local subnet way
    for subnet in $PRIVATE_NETWORKS $PUBLIC_NETWORKS; do
        expect client 401 "$subnet" - GET 9997 /v3/paths/list
        expect client 401 "$subnet" - GET 9998 /metrics
        for way in "$(hls "$MATCH")" "$(hls "$VOICE")"; do
            expect client 401 "$subnet" - $way
        done
        for way in "$(whep "$MATCH")" "$(whep "$CAMERA")" "$(whip "$MATCH")" "$(whip "$CAMERA")"; do
            expect client 401 "$subnet" - $way "${SDP[@]}"
        done
    done
}

test_a_turn_relayed_source_on_the_node_needs_credentials_too() {
    local subnet way
    for subnet in $PUBLIC_NETWORKS $PRIVATE; do
        expect node 401 "$subnet" - GET 9997 /v3/paths/list
        expect node 401 "$subnet" - $(hls "$MATCH")
        for way in "$(whip "$MATCH")" "$(whip "$VOICE")" "$(whep "$CAMERA")"; do
            expect node 401 "$subnet" - $way "${SDP[@]}"
        done
    done
}

test_the_api_user_reaches_the_api_from_private_and_node_addresses_only() {
    local subnet
    for subnet in $PRIVATE_NETWORKS; do
        expect client 200 "$subnet" api GET 9997 /v3/paths/list
        expect client 200 "$subnet" api GET 9998 /metrics
    done
    for subnet in $PUBLIC_NETWORKS; do
        expect client 401 "$subnet" api GET 9997 /v3/paths/list
        expect client 401 "$subnet" api GET 9997 /v3/paths/list "" "X-Forwarded-For: 10.0.0.1" "X-Real-IP: 10.0.0.1"
        expect node 200 "$subnet" api GET 9997 /v3/paths/list
    done
}

test_no_credential_but_the_api_users_reaches_the_api() {
    local user
    for user in streamer relay viewer; do
        expect client 401 "$PRIVATE" "$user" GET 9997 /v3/paths/list
        expect client 401 "$PRIVATE" "$user" GET 9998 /metrics
        expect client 401 "$PRIVATE" "$user" POST 9997 /v3/config/paths/add/probe '{}' "Content-Type: application/json"
    done
    expect client 404 "$PRIVATE" api GET 9997 /v3/config/paths/get/probe
}

# Past authentication the playback server answers 404 for a path with nothing
# recorded.
test_recorded_voice_is_played_back_by_the_api_user_alone_and_only_voice() {
    local subnet user path query="duration=1&format=mp4&start=2026-01-01T00:00:00Z"
    for subnet in $PRIVATE_NETWORKS; do
        expect client 404 "$subnet" api GET 9996 "/list?path=$VOICE"
    done
    for subnet in $PUBLIC_NETWORKS; do
        expect client 401 "$subnet" api GET 9996 "/list?path=$VOICE"
        expect client 401 "$subnet" api GET 9996 "/list?path=$VOICE" "" "X-Forwarded-For: 10.0.0.1" "X-Real-IP: 10.0.0.1"
        expect node 404 "$subnet" api GET 9996 "/list?path=$VOICE"
        for user in - relay viewer; do
            expect client 401 "$subnet" "$user" GET 9996 "/list?path=$VOICE"
        done
    done
    for user in - relay viewer streamer; do
        expect client 401 "$PRIVATE" "$user" GET 9996 "/list?path=$VOICE"
        expect client 401 "$PRIVATE" "$user" GET 9996 "/get?path=$VOICE&$query"
    done
    for path in "$MATCH" "$CAMERA" "voicecam-$MATCH-76561198000000001" "camera-talk-$MATCH" "studio-$STUDIO" \
        "$FEED" "x$VOICE" "${VOICE}x" "voice-$MATCH"; do
        expect client 401 "$PRIVATE" api GET 9996 "/list?path=$path"
        expect client 401 "$PRIVATE" api GET 9996 "/get?path=$path&$query"
    done
}

# Past authentication MediaMTX answers 404 to a read, since nothing publishes,
# and 400 to a publish, since "v=0" is no offer.
test_the_viewer_reads_match_streams_and_nothing_else() {
    local path
    expect client 404 "$PRIVATE" viewer $(hls "$MATCH")
    expect client 404 "$PUBLIC" viewer $(hls "$MATCH")
    expect client 404 "$PRIVATE" viewer $(whep "$MATCH") "${SDP[@]}"
    for path in "$VOICE" "$CAMERA" "voicecam-$MATCH-76561198000000001" "camera-talk-$MATCH"; do
        expect client 401 "$PRIVATE" viewer $(hls "$path")
        expect client 401 "$PRIVATE" viewer $(whep "$path") "${SDP[@]}"
    done
    expect client 401 "$PRIVATE" viewer $(whip "$MATCH") "${SDP[@]}"
}

test_the_streamer_publishes_match_streams_and_nothing_else() {
    local path
    expect client 400 "$PRIVATE" streamer $(whip "$MATCH") "${SDP[@]}"
    expect client 400 "$PUBLIC" streamer $(whip "$MATCH") "${SDP[@]}"
    for path in "$VOICE" "$CAMERA" "voicecam-$MATCH-76561198000000001" "x$MATCH"; do
        expect client 401 "$PRIVATE" streamer $(whip "$path") "${SDP[@]}"
    done
    expect client 401 "$PRIVATE" streamer $(hls "$MATCH")
    expect client 401 "$PRIVATE" streamer $(whep "$MATCH") "${SDP[@]}"
}

test_the_relay_has_voice_and_cameras_and_no_match_stream() {
    local path
    for path in "$VOICE" "$CAMERA" "voicecam-$MATCH-76561198000000001" "camera-talk-$MATCH"; do
        expect client 400 "$PRIVATE" relay $(whip "$path") "${SDP[@]}"
        expect client 404 "$PRIVATE" relay $(whep "$path") "${SDP[@]}"
    done
    expect client 401 "$PRIVATE" relay $(whip "$MATCH") "${SDP[@]}"
    expect client 401 "$PRIVATE" relay $(whep "$MATCH") "${SDP[@]}"
    expect client 401 "$PRIVATE" relay $(hls "$MATCH")
}

STUDIO=7a8b9c0d-1e2f-4a3b-8c4d-5e6f7a8b9c0d
STUDIO_CAM="studio-cam-$STUDIO-8b9c0d1e-2f3a-4b4c-9d5e-6f7a8b9c0d1e"
STUDIO_TALK="studio-talk-$STUDIO-8b9c0d1e-2f3a-4b4c-9d5e-6f7a8b9c0d1e"
STUDIO_BACK="studio-back-$STUDIO-8b9c0d1e-2f3a-4b4c-9d5e-6f7a8b9c0d1e"

test_a_studio_program_is_the_streamers_to_publish_and_the_viewers_to_read() {
    expect client 400 "$PRIVATE" streamer $(whip "studio-$STUDIO") "${SDP[@]}"
    expect client 404 "$PRIVATE" streamer $(whep "studio-$STUDIO") "${SDP[@]}"
    expect client 404 "$PRIVATE" viewer $(hls "studio-$STUDIO")
    expect client 404 "$PRIVATE" viewer $(whep "studio-$STUDIO") "${SDP[@]}"
    expect client 401 "$PRIVATE" viewer $(whip "studio-$STUDIO") "${SDP[@]}"
    expect client 401 "$PRIVATE" - $(hls "studio-$STUDIO")
    expect client 401 "$PRIVATE" - $(whep "studio-$STUDIO") "${SDP[@]}"
    expect client 401 "$PRIVATE" streamer $(whip "studio-x$STUDIO") "${SDP[@]}"
    expect client 401 "$PRIVATE" streamer $(whip "$STUDIO_CAM") "${SDP[@]}"
}

test_studio_cameras_and_talkback_are_the_relays_alone() {
    local path user
    for path in "$STUDIO_CAM" "$STUDIO_TALK" "$STUDIO_BACK"; do
        expect client 400 "$PRIVATE" relay $(whip "$path") "${SDP[@]}"
        expect client 404 "$PRIVATE" relay $(whep "$path") "${SDP[@]}"
        for user in viewer streamer -; do
            expect client 401 "$PRIVATE" "$user" $(whep "$path") "${SDP[@]}"
            expect client 401 "$PRIVATE" "$user" $(hls "$path")
        done
    done
    expect client 404 "$PRIVATE" relay $(whep "studio-$STUDIO") "${SDP[@]}"
    expect client 401 "$PRIVATE" relay $(whip "studio-$STUDIO") "${SDP[@]}"
}

test_a_studio_replay_camera_is_the_streamers_to_publish_and_the_relays_to_read() {
    local replay="studio-$STUDIO-replay" user
    expect client 400 "$PRIVATE" streamer $(whip "$replay") "${SDP[@]}"
    expect client 401 "$PRIVATE" streamer $(whep "$replay") "${SDP[@]}"
    expect client 404 "$PRIVATE" relay $(whep "$replay") "${SDP[@]}"
    expect client 401 "$PRIVATE" relay $(whip "$replay") "${SDP[@]}"
    for user in viewer -; do
        expect client 401 "$PRIVATE" "$user" $(whep "$replay") "${SDP[@]}"
        expect client 401 "$PRIVATE" "$user" $(hls "$replay")
    done
    expect client 401 "$PRIVATE" streamer $(whip "studio-$STUDIO-replayx") "${SDP[@]}"
}

test_the_replay_camera_publishes_over_srt_with_the_streamers_password() {
    local path="studio-$STUDIO-replay" seen=""
    srt client "$PRIVATE" "publish:$path:streamer:$(password MEDIAMTX_STREAMER_PASSWORD)" 8 &
    for _ in $(seq 1 15); do
        seen="$(ready "$path")"
        [ "$seen" = true ] && break
        sleep 1
    done
    wait
    [ "$seen" = true ] || fail "$path never went live over SRT: $seen $(cat "$WORK_DIR/srt.log")"
}

# srt FROM SUBNET STREAMID SECONDS: publishes a test picture over SRT, as a
# game streamer's srtsink does, for SECONDS; the status is ffmpeg's.
srt() {
    docker exec "$PREFIX-$1" sh -c 'command -v ffmpeg >/dev/null || apk add -q --no-cache ffmpeg >/dev/null' || return 1
    # ffmpeg reads a + in the URL's stream id as a space, and srtsink, which the
    # streamers publish with, keeps it, so only this test spells it %2B.
    docker exec "$PREFIX-$1" timeout 20 ffmpeg -hide_banner -loglevel error -re -f lavfi \
        -i testsrc=size=160x120:rate=10 -t "$4" -c:v libx264 -preset ultrafast -tune zerolatency -g 10 -f mpegts \
        "srt://$(node_on "$2"):8890?streamid=${3//+/%2B}&pkt_size=1316" >"$WORK_DIR/srt.log" 2>&1
}

# ready PATH: whether MediaMTX's API says something publishes PATH.
ready() {
    docker exec "$PREFIX-client" python3 -I -c '
import base64, json, sys, urllib.error, urllib.request
request = urllib.request.Request(sys.argv[1])
request.add_header("Authorization", "Basic " + base64.b64encode(f"api:{sys.argv[2]}".encode()).decode())
try:
    print(str(json.load(urllib.request.urlopen(request, timeout=10)).get("ready")).lower())
except urllib.error.HTTPError as error:
    print(error.code)
' "http://$(node_on "$PRIVATE"):9997/v3/paths/get/$1" "$(password MEDIAMTX_API_PASSWORD)"
}

test_the_streamer_publishes_a_match_over_srt_with_its_password() {
    local path=1f2e3d4c-5b6a-4978-8a9b-0c1d2e3f4a5b seen=""
    case "$(password MEDIAMTX_STREAMER_PASSWORD)" in
        *+*_*) ;;
        *) fail "the test password has no + and _" ;;
    esac
    srt client "$PRIVATE" "publish:$path:streamer:$(password MEDIAMTX_STREAMER_PASSWORD)" 8 &
    for _ in $(seq 1 15); do
        seen="$(ready "$path")"
        [ "$seen" = true ] && break
        sleep 1
    done
    wait
    [ "$seen" = true ] || fail "$path never went live over SRT: $seen $(cat "$WORK_DIR/srt.log")"
}

test_srt_without_the_right_credentials_is_refused() {
    local entry from subnet streamid path refusals
    for entry in "client $PRIVATE publish:2a3b4c5d-6e7f-4a8b-9c0d-1e2f3a4b5c6d" \
        "client $PRIVATE publish:3b4c5d6e-7f8a-4b9c-8d0e-1f2a3b4c5d6e:streamer:0123456789abcdef0123456789abcdef" \
        "client $PRIVATE publish:4c5d6e7f-8a9b-4c0d-9e1f-2a3b4c5d6e7f:relay:$(password MEDIAMTX_RELAY_PASSWORD)" \
        "client $PRIVATE publish:$VOICE:streamer:$(password MEDIAMTX_STREAMER_PASSWORD)" \
        "client $PUBLIC publish:5d6e7f8a-9b0c-4d1e-8f2a-3b4c5d6e7f8a" \
        "node $PUBLIC publish:6e7f8a9b-0c1d-4e2f-9a3b-4c5d6e7f8a9b"; do
        read -r from subnet streamid <<<"$entry"
        refusals="$(docker logs "$PREFIX-mediamtx" 2>&1 | grep -c '\[SRT\].*authentication failed')"
        if srt "$from" "$subnet" "$streamid" 3; then
            fail "SRT from $from on $subnet with ${streamid%:*:*}:… was let in"
        fi
        [ "$(docker logs "$PREFIX-mediamtx" 2>&1 | grep -c '\[SRT\].*authentication failed')" -gt "$refusals" ] ||
            fail "MediaMTX did not refuse SRT from $from: $(docker logs "$PREFIX-mediamtx" 2>&1 | grep '\[SRT\]' | tail -n 2)"
        path="${streamid#publish:}"
        path="${path%%:*}"
        [ "$(ready "$path")" != true ] || fail "$path went live"
    done
}

# Past authentication a read of a path nobody publishes is a 404.
test_anyone_reads_a_feed_path_and_nothing_else() {
    local subnet path
    for subnet in $PRIVATE $PUBLIC; do
        expect client 404 "$subnet" - $(hls "$FEED")
        expect client 404 "$subnet" - $(whep "$FEED") "${SDP[@]}"
        expect client 401 "$subnet" - $(whip "$FEED") "${SDP[@]}"
        for path in feed-short "feed-$MATCH" "${FEED}x" "x$FEED"; do
            expect client 401 "$subnet" - $(hls "$path")
        done
    done
}

# api_post PATH JSON: a config change as the api user, the status MediaMTX answers.
api_post() {
    docker exec "$PREFIX-client" python3 -I -c '
import base64, sys, urllib.error, urllib.request
request = urllib.request.Request(sys.argv[1], method="POST", data=sys.argv[3].encode())
request.add_header("Authorization", "Basic " + base64.b64encode(f"api:{sys.argv[2]}".encode()).decode())
request.add_header("Content-Type", "application/json")
try:
    print(urllib.request.urlopen(request, timeout=10).status)
except urllib.error.HTTPError as error:
    print(error.code)
' "http://$(node_on "$PRIVATE"):9997/v3/config/paths/$1" "$(password MEDIAMTX_API_PASSWORD)" "$2"
}

# path_source PATH: the source MediaMTX lists for PATH's config.
path_source() {
    docker exec "$PREFIX-client" python3 -I -c '
import base64, json, sys, urllib.request
request = urllib.request.Request(sys.argv[1])
request.add_header("Authorization", "Basic " + base64.b64encode(f"api:{sys.argv[2]}".encode()).decode())
items = json.load(urllib.request.urlopen(request, timeout=10))["items"]
print(next((item["source"] for item in items if item["name"] == sys.argv[3]), "missing"))
' "http://$(node_on "$PRIVATE"):9997/v3/config/paths/list?itemsPerPage=1000" "$(password MEDIAMTX_API_PASSWORD)" "$1"
}

# What the api does for a feed: a path that pulls the match over SRT as the
# viewer, on demand, from the address MediaMTX reports for SRT. A reader with no
# credentials then gets the picture by the feed's name alone.
test_a_feed_pulls_its_match_as_the_viewer_and_anyone_reads_it_over_srt() {
    local match=7a8b9c0d-1e2f-4a3b-8c4d-5e6f7a8b9c0d source status
    source="srt://127.0.0.1:8890?streamid=read%3A$match%3Aviewer%3A$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$(password MEDIAMTX_VIEWER_PASSWORD)")&path=$match&key=0123456789abcdef"
    assert_eq "$(api_post "add/$FEED" "{\"source\": \"$source\", \"sourceOnDemand\": true}")" 200
    # The api compares this to decide a feed is unchanged; a rewritten source
    # would make every poll replace the path and drop its readers. MediaMTX hides
    # the stream id, so path and key say what it held.
    assert_eq "$(path_source "$FEED")" "srt://127.0.0.1:8890?streamid=<redacted>&path=$match&key=0123456789abcdef"
    srt client "$PRIVATE" "publish:$match:streamer:$(password MEDIAMTX_STREAMER_PASSWORD)" 15 &
    for _ in $(seq 1 10); do
        [ "$(ready "$match")" = true ] && break
        sleep 1
    done
    status=0
    docker exec "$PREFIX-client" timeout 20 ffmpeg -hide_banner -loglevel error \
        -i "srt://$(node_on "$PUBLIC"):8890?streamid=read:$FEED" -t 2 -f null - >"$WORK_DIR/feed.log" 2>&1 || status=$?
    wait
    [ "$status" = 0 ] || fail "reading $FEED over SRT failed ($status): $(cat "$WORK_DIR/feed.log") $(docker logs "$PREFIX-mediamtx" 2>&1 | tail -n 10)"
    docker exec "$PREFIX-client" python3 -I -c '
import base64, sys, urllib.request
request = urllib.request.Request(sys.argv[1], method="DELETE")
request.add_header("Authorization", "Basic " + base64.b64encode(f"api:{sys.argv[2]}".encode()).decode())
urllib.request.urlopen(request, timeout=10)
' "http://$(node_on "$PRIVATE"):9997/v3/config/paths/delete/$FEED" "$(password MEDIAMTX_API_PASSWORD)" ||
        fail "could not delete $FEED"
    expect client 404 "$PUBLIC" - $(hls "$FEED")
}

# srt_publish_for MATCH SECONDS: the streamer publishing MATCH for SECONDS, past
# srt's own 20 second cap.
srt_publish_for() {
    docker exec "$PREFIX-client" sh -c 'command -v ffmpeg >/dev/null || apk add -q --no-cache ffmpeg >/dev/null' || return 1
    docker exec "$PREFIX-client" timeout "$(($2 + 10))" ffmpeg -hide_banner -loglevel error -re -f lavfi \
        -i testsrc=size=160x120:rate=10 -t "$2" -c:v libx264 -preset ultrafast -tune zerolatency -g 10 -f mpegts \
        "srt://$(node_on "$PRIVATE"):8890?streamid=publish:$1:streamer:$(password MEDIAMTX_STREAMER_PASSWORD | sed 's/+/%2B/g')&pkt_size=1316" >"$WORK_DIR/publisher.log" 2>&1
}

# delete_path PATH: what the api does when a feed is revoked.
delete_path() {
    docker exec "$PREFIX-client" python3 -I -c '
import base64, sys, urllib.request
request = urllib.request.Request(sys.argv[1], method="DELETE")
request.add_header("Authorization", "Basic " + base64.b64encode(f"api:{sys.argv[2]}".encode()).decode())
urllib.request.urlopen(request, timeout=10)
' "http://$(node_on "$PRIVATE"):9997/v3/config/paths/delete/$1" "$(password MEDIAMTX_API_PASSWORD)"
}

# Revoking a feed deletes its path, and whoever is already watching it, over SRT
# or HLS, loses the picture then rather than at their next reconnect.
test_deleting_a_feed_cuts_off_readers_already_watching() {
    local match=8b9c0d1e-2f3a-4b4c-9d5e-6f7a8b9c0d1e source code reader publisher deleted_at ended_at
    source="srt://127.0.0.1:8890?streamid=read%3A$match%3Aviewer%3A$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$(password MEDIAMTX_VIEWER_PASSWORD)")&path=$match&key=0123456789abcdef"
    assert_eq "$(api_post "add/$FEED" "{\"source\": \"$source\", \"sourceOnDemand\": true}")" 200
    srt_publish_for "$match" 40 &
    publisher=$!
    for _ in $(seq 1 10); do
        [ "$(ready "$match")" = true ] && break
        sleep 1
    done
    docker exec "$PREFIX-client" timeout 30 ffmpeg -hide_banner -loglevel error \
        -i "srt://$(node_on "$PUBLIC"):8890?streamid=read:$FEED" -t 25 -f null - >"$WORK_DIR/reader.log" 2>&1 &
    reader=$!
    for _ in $(seq 1 15); do
        code="$(request client "$PUBLIC" - $(hls "$FEED"))"
        [ "$code" = 200 ] && break
        sleep 1
    done
    [ "$code" = 200 ] || fail "$FEED never played over HLS: $code"
    sleep 2
    kill -0 "$reader" 2>/dev/null || fail "the SRT reader of $FEED ended before the revoke: $(cat "$WORK_DIR/reader.log")"
    kill -0 "$publisher" 2>/dev/null || fail "the publisher of $match ended before the revoke, so it can't show the revoke cut the reader"
    [ "$(ready "$match")" = true ] || fail "$match stopped publishing before the revoke"
    deleted_at="$(date +%s)"
    delete_path "$FEED" || fail "could not delete $FEED"
    wait "$reader"
    ended_at="$(date +%s)"
    [ $((ended_at - deleted_at)) -lt 8 ] ||
        fail "the SRT reader kept $FEED for $((ended_at - deleted_at))s after its path was deleted"
    expect client 404 "$PUBLIC" - $(hls "$FEED")
    kill "$publisher" 2>/dev/null
    wait
}

# recorded_spans PATH: how many stretches the playback server has of PATH.
recorded_spans() {
    docker exec "$PREFIX-client" python3 -I -c '
import base64, json, sys, urllib.error, urllib.request
request = urllib.request.Request(sys.argv[1])
request.add_header("Authorization", "Basic " + base64.b64encode(f"api:{sys.argv[2]}".encode()).decode())
try:
    print(len(json.load(urllib.request.urlopen(request, timeout=10))))
except urllib.error.HTTPError:
    print(0)
' "http://$(node_on "$PRIVATE"):9996/list?path=$1" "$(password MEDIAMTX_API_PASSWORD)"
}

# An update replaces the pod while a map is played, and the api only fetches a
# map's voice once it is over.
test_recorded_voice_outlives_the_pod() {
    local path=voice-9c0d1e2f-3a4b-4c5d-8e6f-7a8b9c0d1e2f-76561198000000001
    assert_eq "$(api_post "add/$path" '{"record": true}')" 200
    srt client "$PRIVATE" "publish:$path:relay:$(password MEDIAMTX_RELAY_PASSWORD)" 5 || fail "could not publish $path: $(cat "$WORK_DIR/srt.log")"
    assert_eq "$(recorded_spans "$path")" 1
    docker stop "$PREFIX-mediamtx" >/dev/null
    docker rm -v "$PREFIX-mediamtx" >/dev/null
    docker run --rm -v "$PREFIX-recordings:/recordings" "$INIT_IMAGE" mkdir /recordings/left-behind
    start_mediamtx || fail "MediaMTX did not start again"
    assert_eq "$(docker run --rm -v "$PREFIX-recordings:/recordings" "$INIT_IMAGE" sh -c 'stat -c %a /recordings; ls /recordings')" "700
$path"
    assert_eq "$(recorded_spans "$path")" 1
}

test_nobody_is_granted_pprof() {
    local actions
    actions="$(docker exec "$PREFIX-client" python3 -I -c '
import base64, json, sys, urllib.request
request = urllib.request.Request(sys.argv[1])
request.add_header("Authorization", "Basic " + base64.b64encode(f"api:{sys.argv[2]}".encode()).decode())
config = json.load(urllib.request.urlopen(request, timeout=10))
print(" ".join(sorted({p["action"] for u in config["authInternalUsers"] for p in u["permissions"]})))
' "http://$(node_on "$PRIVATE"):9997/v3/config/global/get" "$(password MEDIAMTX_API_PASSWORD)")"
    assert_eq "$actions" "api metrics playback publish read"
}

test_an_empty_password_keeps_mediamtx_from_starting() {
    local key
    [ -n "$INIT_IMAGE" ] || fail "the Deployment has no init container to refuse an empty password"
    for key in MEDIAMTX_API_PASSWORD MEDIAMTX_STREAMER_PASSWORD MEDIAMTX_RELAY_PASSWORD MEDIAMTX_VIEWER_PASSWORD; do
        docker volume create "$PREFIX-empty" >/dev/null || return 1
        if run_init "$PREFIX-empty" $(secret_env) -e "$key=" >"$WORK_DIR/init.log" 2>&1; then
            docker volume rm "$PREFIX-empty" >/dev/null
            fail "the init container wrote a config with $key empty"
        fi
        assert_eq "$(docker run --rm -v "$PREFIX-empty:/config" "$INIT_IMAGE" ls /config)" ""
        docker volume rm "$PREFIX-empty" >/dev/null
    done
}

read_deployment || fail "could not read $DEPLOYMENT"
for image in "$MEDIAMTX_IMAGE" ${INIT_IMAGE:+"$INIT_IMAGE"} "$PYTHON_IMAGE"; do
    docker pull -q "$image" >/dev/null || exit 1
done
start || exit 1
run_tests "$@"
