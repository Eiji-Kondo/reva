#!/usr/bin/env bash
# verify-postgres-store.sh
#
# Checks, with curl only, that the localfs store (ACLs, favorites, metadata,
# share references, recycle bin) lives in postgres and is shared by two revad
# instances over one tree. No sudo, no docker, no reva CLI.
#
#   STAGE=all       every check (default): store, control, ACL
#   STAGE=metadata  only the store check (favorite written on A, read on B)
#   STAGE=share     only the ACL check (share on A, read through B)
#   STAGE=live      the same checks against two nodes that already run, given
#                   A_URL and B_URL; nothing is started, nothing is written
#                   outside the two user homes, and what the run created is
#                   deleted again (localfs moves it to the recycle bin, so each
#                   run leaves one entry there per user). Use this one on a
#                   deployment:
#
#                     STAGE=live A_URL=http://nas:19001 B_URL=http://nas2:19001 \
#                       USER_A=marie PASS_A=... USER_B=einstein PASS_B=... \
#                       ./verify-postgres-store.sh
#
#   For the self-contained stages PGDB must exist already; create it once with
#   `createdb reva_store` (or the equivalent psql/whatever the server offers).
#   The script only reads and writes the localfs tables of that database.
#
# Env: REVAD, WORK, PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDB, STAGE, KEEP
#      A_GRPC A_HTTP B_GRPC B_HTTP C_GRPC C_HTTP   ports of the self-contained run
#      A_URL B_URL                                 base urls for STAGE=live
#      USER_A PASS_A USER_B PASS_B                 the two accounts for STAGE=live
#   KEEP=1 leaves the work directory and the logs in place.

set -u

case "${1:-}" in
        -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

REVAD=${REVAD:-$(command -v revad 2>/dev/null || true)}
WORK=${WORK:-$HOME/reva-pg-store-test}
PGHOST=${PGHOST:-127.0.0.1}
PGPORT=${PGPORT:-5432}
PGUSER=${PGUSER:-reva}
PGPASSWORD=${PGPASSWORD:-}
PGDB=${PGDB:-reva_store}
STAGE=${STAGE:-all}
KEEP=${KEEP:-0}

A_GRPC=${A_GRPC:-19142} A_HTTP=${A_HTTP:-19001}
B_GRPC=${B_GRPC:-19143} B_HTTP=${B_HTTP:-19002}
C_GRPC=${C_GRPC:-19144} C_HTTP=${C_HTTP:-19003}

A_URL=${A_URL:-http://127.0.0.1:$A_HTTP}
B_URL=${B_URL:-http://127.0.0.1:$B_HTTP}
USER_A=${USER_A:-einstein} PASS_A=${PASS_A:-relativity}
USER_B=${USER_B:-marie} PASS_B=${PASS_B:-radioactivity}

PASS=0 FAIL=0

say()  { printf '\n== %s\n' "$*"; }
ok()   { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
note() { printf '        %s\n' "$*"; }

cleanup() {
        live_cleanup
        if [ "$STAGE" = "live" ]; then
                return 0
        fi
        for n in A B C; do
                local pid
                pid=$(cat "$WORK/$n.pid" 2>/dev/null || true)
                [ -n "${pid:-}" ] && kill "$pid" 2>/dev/null && wait "$pid" 2>/dev/null
                rm -f "$WORK/$n.pid"
        done
        if [ "$KEEP" = "1" ]; then
                note "kept $WORK (logs: $WORK/node*.log)"
        else
                rm -rf "$WORK"
        fi
}
trap cleanup EXIT

# live_cleanup deletes what STAGE=live created on the running nodes. The share
# goes first: the fork drops the recipient's reference with it.
live_cleanup() {
        [ -z "${LIVE_RUN:-}" ] && return 0
        if [ -n "${LIVE_SHARE:-}" ]; then
                curl -s -o /dev/null -u "$USER_A:$PASS_A" -X DELETE \
                        "$A_URL/ocs/v1.php/apps/files_sharing/api/v1/shares/$LIVE_SHARE" \
                        -H 'OCS-APIRequest: true'
                note "deleted share $LIVE_SHARE again"
        fi
        if [ -n "${LIVE_FILE:-}" ]; then
                curl -s -o /dev/null -u "$USER_A:$PASS_A" -X DELETE "$A_URL$LIVE_FILE"
                note "deleted $LIVE_FILE again"
        fi
        LIVE_RUN=
}

# ---------------------------------------------------------------- environment

probe() {
        say "environment"
        note "$(uname -m) $(uname -sr)"
        note "mem: $(awk '/MemTotal/ {printf "%d MB total", $2/1024}' /proc/meminfo), $(awk '/MemAvailable/ {printf "%d MB available", $2/1024}' /proc/meminfo)"
        if [ "$STAGE" = "live" ]; then
                note "nodes: A=$A_URL ($USER_A) B=$B_URL ($USER_B)"
                return 0
        fi
        if [ -z "$REVAD" ] || [ ! -x "$REVAD" ]; then
                note "revad not found; set REVAD=/path/to/revad"
                exit 1
        fi
        note "revad: $REVAD"
        "$REVAD" --version 2>&1 | sed 's/^/        /' | head -3
        if command -v psql >/dev/null 2>&1; then
                note "psql: $(command -v psql)"
        else
                note "psql: absent (only needed to create PGDB)"
        fi
}

pg_reachable() {
        (exec 3<>"/dev/tcp/$PGHOST/$PGPORT") >/dev/null 2>&1
}

# ---------------------------------------------------------------- fixtures

# The sql share manager stores the grantee's opaque id in shares.share_with and
# matches it against the username when it lists the received shares, the way an
# LDAP deployment with uid == username does. The fixtures follow that.
write_fixtures() {
        mkdir -p "$WORK/tree"
        cat > "$WORK/users.json" <<'JSON'
[
  {
    "id": {"opaque_id": "einstein", "idp": "http://localhost:19001", "type": 1},
    "username": "einstein",
    "uid_number": 10,
    "gid_number": 1000,
    "secret": "relativity",
    "mail": "einstein@example.org",
    "display_name": "Albert Einstein",
    "groups": []
  },
  {
    "id": {"opaque_id": "marie", "idp": "http://localhost:19001", "type": 1},
    "username": "marie",
    "uid_number": 20,
    "gid_number": 2000,
    "secret": "radioactivity",
    "mail": "marie@example.org",
    "display_name": "Marie Curie",
    "groups": []
  }
]
JSON
        printf '[]\n' > "$WORK/groups.json"
}

# write_conf <node> <grpc port> <http port> <engine>
#
# The engine is written to [shared] as well: the localhome driver hands only
# root/share_folder/user_layout to localfs, so on this tree the db_* keys under
# the driver are accepted but ignored and [shared] is what localfs reads.
write_conf() {
        local node=$1 grpc=$2 http=$3 engine=$4
        cat > "$WORK/$node.toml" <<TOML
[log]
level = "info"

[shared]
gatewaysvc = "127.0.0.1:$grpc"
jwt_secret = "pg-store-test-secret-$node"
skip_user_groups_in_token = true
db_engine = "$engine"
db_username = "$PGUSER"
db_password = "$PGPASSWORD"
db_host = "$PGHOST"
db_port = $PGPORT
db_name = "$PGDB"

[grpc]
address = "127.0.0.1:$grpc"

[grpc.services.gateway]
home_layout = "/localfs"
commit_share_to_storage_grant = true
commit_share_to_storage_ref = true
transfer_shared_secret = "pg-store-test-transfer"
transfer_expires = 86400
etag_cache_ttl = 0
create_home_cache_ttl = 1
resource_info_cache_ttl = 0
resource_info_cache_type = "memory"
ocm_enabled = false
authregistrysvc = "127.0.0.1:$grpc"
storageregistrysvc = "127.0.0.1:$grpc"
appregistrysvc = "127.0.0.1:$grpc"
preferencessvc = "127.0.0.1:$grpc"
userprovidersvc = "127.0.0.1:$grpc"
groupprovidersvc = "127.0.0.1:$grpc"
usershareprovidersvc = "127.0.0.1:$grpc"
publicshareprovidersvc = "127.0.0.1:$grpc"
spacessvc = "127.0.0.1:$grpc"
datagateway = "http://127.0.0.1:$http/data"

[grpc.services.gateway.token_managers.jwt]
expires = 86400

[grpc.services.preferences]
driver = "sql"

[grpc.services.preferences.drivers.sql]

[grpc.services.spacesregistry]
driver = "sql"
user_space = "/localfs"
machine_secret = "pg-store-test-machine"
resource_info_cache_ttl = 0
resource_info_cache_type = "memory"

[grpc.services.spacesregistry.drivers.sql]

[grpc.services.storageregistry]
driver = "static"

[grpc.services.storageregistry.drivers.static]
home_provider = "/localfs"

[grpc.services.storageregistry.drivers.static.rules]
"/localfs" = { address = "127.0.0.1:$grpc" }
"localfs" = { address = "127.0.0.1:$grpc" }

[grpc.services.storageprovider]
driver = "localhome"
mount_path = "/localfs"
mount_id = "localfs"
space_depth = 1
data_server_url = "http://127.0.0.1:$http/data"
minimum_allowed_path_level_for_share = 0
expose_data_server = true

[grpc.services.storageprovider.drivers.localhome]
root = "$WORK/tree"
share_folder = "/MyShares"
user_layout = "{{.Username}}"
db_engine = "$engine"
db_username = "$PGUSER"
db_password = "$PGPASSWORD"
db_host = "$PGHOST"
db_port = $PGPORT
db_name = "$PGDB"

[grpc.services.authregistry]
driver = "static"

[grpc.services.authregistry.drivers.static.rules]
basic = "127.0.0.1:$grpc"
bearer = "127.0.0.1:$grpc"

[grpc.services.authprovider]
auth_manager = "json"

[grpc.services.authprovider.auth_managers.json]
users = "$WORK/users.json"

[grpc.services.userprovider]
driver = "json"

[grpc.services.userprovider.drivers.json]
users = "$WORK/users.json"

[grpc.services.groupprovider]
driver = "json"

[grpc.services.groupprovider.drivers.json]
groups = "$WORK/groups.json"

[grpc.services.usershareprovider]
driver = "sql"

[grpc.services.usershareprovider.drivers.sql]

[grpc.services.publicshareprovider]
driver = "sql"

[grpc.services.publicshareprovider.drivers.sql]

[grpc.services.labelsprovider]
driver = "memory"

[http]
address = "127.0.0.1:$http"

[http.services.dataprovider]
driver = "localhome"

[http.services.dataprovider.drivers.localhome]
root = "$WORK/tree"
user_layout = "{{.Username}}"

[http.services.ocdav]
webdav_namespace = "/localfs"

[http.services.ocs]
gatewaysvc = "127.0.0.1:$grpc"
home_namespace = "/localfs"
TOML
}

# The nodes run from the work directory: the sqlite fallback of the services
# that share the config names its file after db_name and would otherwise leave
# it in the caller's directory.
start_node() {
        local node=$1
        ( cd "$WORK" && exec "$REVAD" -c "$WORK/$node.toml" ) > "$WORK/node$node.log" 2>&1 &
        echo $! > "$WORK/$node.pid"
        sleep 1
        if ! kill -0 "$(cat "$WORK/$node.pid")" 2>/dev/null; then
                note "node $node exited at startup; last lines of $WORK/node$node.log:"
                tail -5 "$WORK/node$node.log" | sed 's/^/        /'
                return 1
        fi
        return 0
}

stop_node() {
        local node=$1 pid
        pid=$(cat "$WORK/$node.pid" 2>/dev/null || true)
        [ -n "${pid:-}" ] && kill "$pid" 2>/dev/null && wait "$pid" 2>/dev/null
        rm -f "$WORK/$node.pid"
}

# dav <port> <user> <password> <method> <path> [curl args...]
dav() {
        local port=$1 user=$2 pass=$3 method=$4 path=$5
        shift 5
        curl -s -u "$user:$pass" -X "$method" "http://127.0.0.1:$port$path" "$@"
}

dav_status() {
        local port=$1 user=$2 pass=$3 method=$4 path=$5
        shift 5
        curl -s -o /dev/null -w '%{http_code}' -u "$user:$pass" -X "$method" \
                "http://127.0.0.1:$port$path" "$@"
}

PROPFIND_FAVORITE='<?xml version="1.0"?>
<d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
  <d:prop><oc:favorite/></d:prop>
</d:propfind>'

PROPPATCH_FAVORITE='<?xml version="1.0"?>
<d:propertyupdate xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
  <d:set><d:prop><oc:favorite>1</oc:favorite></d:prop></d:set>
</d:propertyupdate>'

wait_ready() {
        local port=$1 user=$2 pass=$3 i
        for i in $(seq 1 40); do
                if [ "$(dav_status "$port" "$user" "$pass" PROPFIND "/remote.php/dav/files/$user/" \
                        -H 'Depth: 0' -H 'Content-Type: application/xml' --data-binary "$PROPFIND_FAVORITE")" = "207" ]; then
                        return 0
                fi
                sleep 0.5
        done
        return 1
}

# ---------------------------------------------------------------- the checks

stage_metadata() {
        say "store check: a favorite written through node A is read through node B"
        start_node A || return 1
        start_node B || return 1
        wait_ready "$A_HTTP" einstein relativity || { bad "node A did not answer PROPFIND"; return 1; }
        wait_ready "$B_HTTP" einstein relativity || { bad "node B did not answer PROPFIND"; return 1; }

        local path=/remote.php/dav/files/einstein/pg-store.txt code
        code=$(dav_status "$A_HTTP" einstein relativity PUT "$path" --data-binary 'store test')
        [ "$code" = "201" ] || [ "$code" = "204" ] && ok "PUT through A ($code)" || bad "PUT through A answered $code"

        code=$(dav_status "$A_HTTP" einstein relativity PROPPATCH "$path" \
                -H 'Content-Type: application/xml' --data-binary "$PROPPATCH_FAVORITE")
        case "$code" in
                200|207) ok "PROPPATCH favorite through A ($code)" ;;
                *)       bad "PROPPATCH through A answered $code" ;;
        esac

        local a b
        a=$(dav "$A_HTTP" einstein relativity PROPFIND "$path" -H 'Depth: 0' \
                -H 'Content-Type: application/xml' --data-binary "$PROPFIND_FAVORITE")
        case "$a" in
                *'<oc:favorite>1</oc:favorite>'*) ok "node A reads the favorite" ;;
                *) bad "node A does not read the favorite it wrote" ;;
        esac

        b=$(dav "$B_HTTP" einstein relativity PROPFIND "$path" -H 'Depth: 0' \
                -H 'Content-Type: application/xml' --data-binary "$PROPFIND_FAVORITE")
        case "$b" in
                *'<oc:favorite>1</oc:favorite>'*) ok "node B reads the favorite written through node A (the store is shared)" ;;
                *) bad "node B does not see the store of node A" ;;
        esac
}

stage_control() {
        say "control: the state is in postgres, not in the tree"
        stop_node A
        stop_node B
        start_node C || return 1
        wait_ready "$C_HTTP" einstein relativity || { bad "node C did not answer PROPFIND"; return 1; }

        local c
        c=$(dav "$C_HTTP" einstein relativity PROPFIND /remote.php/dav/files/einstein/pg-store.txt \
                -H 'Depth: 0' -H 'Content-Type: application/xml' --data-binary "$PROPFIND_FAVORITE")
        case "$c" in
                *'<oc:favorite>1</oc:favorite>'*)
                        bad "a node on sqlite sees the favorite: the tree carries it, the check above proves nothing" ;;
                *)
                        ok "a node on sqlite does not see it, so the favorite lives in postgres" ;;
        esac
        stop_node C
}

stage_share() {
        say "ACL check: a share created through node A is seen through node B"
        stop_node A
        stop_node B
        stop_node C
        start_node A || return 1
        start_node B || return 1
        wait_ready "$A_HTTP" einstein relativity || { bad "node A did not answer PROPFIND"; return 1; }
        wait_ready "$B_HTTP" marie radioactivity || { bad "node B did not answer PROPFIND"; return 1; }

        local name=shared-$$.txt
        local path=/remote.php/dav/files/einstein/$name code
        code=$(dav_status "$A_HTTP" einstein relativity PUT "$path" --data-binary 'shared body')
        [ "$code" = "201" ] || [ "$code" = "204" ] && ok "PUT through A ($code)" || bad "PUT through A answered $code"

        local res id
        res=$(curl -s -u einstein:relativity -X POST \
                "http://127.0.0.1:$A_HTTP/ocs/v1.php/apps/files_sharing/api/v1/shares" \
                -H 'OCS-APIRequest: true' \
                -d path=/$name -d shareType=0 -d shareWith=marie -d permissions=1)
        id=$(printf '%s' "$res" | sed -n 's:.*<id>\([0-9]*\)</id>.*:\1:p' | head -1)
        if [ -n "$id" ]; then
                ok "share created through A (id $id)"
        else
                bad "share creation through A failed: $(printf '%s' "$res" | tr -d '\n' | cut -c1-160)"
                return 1
        fi

        local acc
        acc=$(curl -s -u marie:radioactivity -X POST \
                "http://127.0.0.1:$A_HTTP/ocs/v1.php/apps/files_sharing/api/v1/shares/pending/$id" \
                -H 'OCS-APIRequest: true')
        case "$acc" in
                *'<statuscode>100</statuscode>'*) ok "marie accepts the share through A" ;;
                *) note "accept answered $(printf '%s' "$acc" | tr -d '\n' | cut -c1-120)" ;;
        esac

        # The grant is written by A and read by B, so it is in the shared store
        # only if both nodes point at the same database.
        local received
        received=$(curl -s -u marie:radioactivity \
                "http://127.0.0.1:$B_HTTP/ocs/v1.php/apps/files_sharing/api/v1/shares?shared_with_me=true" \
                -H 'OCS-APIRequest: true')
        case "$received" in
                *"<id>$id</id>"*) ok "node B lists the share node A created, so the grant is in the shared store" ;;
                *) bad "node B does not list the share node A created" ;;
        esac

        # commit_share_to_storage_ref also puts the file in the recipient's
        # MyShares folder, which is what a client browses.
        code=$(dav_status "$B_HTTP" marie radioactivity PROPFIND "/remote.php/dav/files/marie/MyShares/$name" -H 'Depth: 0')
        if [ "$code" = "207" ]; then
                ok "node B serves the shared file to marie (207)"
                local body
                body=$(dav "$B_HTTP" marie radioactivity GET "/remote.php/dav/files/marie/MyShares/$name")
                [ "$body" = "shared body" ] && ok "the body read through node B is the one node A stored" \
                        || bad "body through node B is '$body'"
        else
                note "node B answered $code for MyShares/$name"
        fi
}

# ---------------------------------------------------------------- live

# stage_live runs the same checks against two nodes that already serve traffic.
# It starts nothing and needs neither revad nor psql: only the two base urls and
# one account per node. Everything it creates is deleted again on exit.
stage_live() {
        say "live: the store of $A_URL and $B_URL"
        local u code body
        for u in "$A_URL" "$B_URL"; do
                code=$(curl -s -o /dev/null -w '%{http_code}' -u "$USER_A:$PASS_A" -X PROPFIND \
                        -H 'Depth: 0' "$u/remote.php/dav/files/$USER_A/")
                if [ "$code" != "207" ]; then
                        bad "$u answers $code for PROPFIND $USER_A"
                        return 1
                fi
        done
        ok "both nodes answer for $USER_A"

        LIVE_RUN=1
        LIVE_FILE="/remote.php/dav/files/$USER_A/reva-store-check-$$.txt"
        local body_expected="store check $$"

        code=$(curl -s -o /dev/null -w '%{http_code}' -u "$USER_A:$PASS_A" -X PUT \
                "$A_URL$LIVE_FILE" --data-binary "$body_expected")
        if [ "$code" = "201" ] || [ "$code" = "204" ]; then
                ok "PUT through A ($code)"
        else
                bad "PUT through A answered $code"
                return 1
        fi

        code=$(curl -s -o /dev/null -w '%{http_code}' -u "$USER_A:$PASS_A" -X PROPPATCH \
                "$A_URL$LIVE_FILE" -H 'Content-Type: application/xml' --data-binary "$PROPPATCH_FAVORITE")
        case "$code" in
                200|207) ok "PROPPATCH favorite through A ($code)" ;;
                *)       bad "PROPPATCH through A answered $code" ;;
        esac

        for u in "$A_URL" "$B_URL"; do
                body=$(curl -s -u "$USER_A:$PASS_A" -X PROPFIND "$u$LIVE_FILE" -H 'Depth: 0' \
                        -H 'Content-Type: application/xml' --data-binary "$PROPFIND_FAVORITE")
                case "$body" in
                        *'<oc:favorite>1</oc:favorite>'*) ok "$u reads the favorite" ;;
                        *)                                bad "$u does not read the favorite" ;;
                esac
        done

        local name=${LIVE_FILE##*/} res id
        res=$(curl -s -u "$USER_A:$PASS_A" -X POST \
                "$A_URL/ocs/v1.php/apps/files_sharing/api/v1/shares" -H 'OCS-APIRequest: true' \
                -d "path=/$name" -d shareType=0 -d "shareWith=$USER_B" -d permissions=1)
        id=$(printf '%s' "$res" | sed -n 's:.*<id>\([0-9]*\)</id>.*:\1:p' | head -1)
        if [ -z "$id" ]; then
                bad "share creation through A failed: $(printf '%s' "$res" | tr -d '\n' | cut -c1-160)"
                return 1
        fi
        LIVE_SHARE=$id
        ok "share created through A (id $id)"

        res=$(curl -s -u "$USER_B:$PASS_B" -X POST \
                "$A_URL/ocs/v1.php/apps/files_sharing/api/v1/shares/pending/$id" -H 'OCS-APIRequest: true')
        case "$res" in
                *'<statuscode>100</statuscode>'*) ok "$USER_B accepts the share through A" ;;
                *) note "accept answered $(printf '%s' "$res" | tr -d '\n' | cut -c1-120)" ;;
        esac

        res=$(curl -s -u "$USER_B:$PASS_B" \
                "$B_URL/ocs/v1.php/apps/files_sharing/api/v1/shares?shared_with_me=true" \
                -H 'OCS-APIRequest: true')
        case "$res" in
                *"<id>$id</id>"*) ok "node B lists the share node A created, so the grant is in the shared store" ;;
                *)                bad "node B does not list the share node A created" ;;
        esac

        code=$(curl -s -o /dev/null -w '%{http_code}' -u "$USER_B:$PASS_B" -X PROPFIND \
                "$B_URL/remote.php/dav/files/$USER_B/MyShares/$name" -H 'Depth: 0')
        if [ "$code" = "207" ]; then
                ok "node B serves the shared file to $USER_B (207)"
                body=$(curl -s -u "$USER_B:$PASS_B" "$B_URL/remote.php/dav/files/$USER_B/MyShares/$name")
                [ "$body" = "$body_expected" ] && ok "the body read through node B is the one node A stored" \
                        || bad "body through node B is '$body'"
        else
                note "node B answered $code for MyShares/$name"
        fi
}

# ---------------------------------------------------------------- main

probe
case "$STAGE" in
        live) ;;
        *)
                if ! pg_reachable; then
                        say "postgres"
                        note "nothing listens on $PGHOST:$PGPORT; start the server (or set PGHOST/PGPORT)"
                        exit 1
                fi
                note "postgres at $PGHOST:$PGPORT, database $PGDB, user $PGUSER"

                rm -rf "$WORK"
                mkdir -p "$WORK"
                write_fixtures
                write_conf A "$A_GRPC" "$A_HTTP" postgres
                write_conf B "$B_GRPC" "$B_HTTP" postgres
                write_conf C "$C_GRPC" "$C_HTTP" sqlite
                ;;
esac

case "$STAGE" in
        metadata) stage_metadata; stage_control ;;
        share)    stage_share ;;
        all)      stage_metadata; stage_control; stage_share ;;
        live)     stage_live ;;
        *)        note "unknown STAGE=$STAGE (metadata|share|all|live)"; exit 2 ;;
esac

say "result"
printf '  %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
