#!/bin/sh
# Has the clients that `termancy cli init --from` writes (gRPC, Connect, REST) talk to a server
# that is not ours (main.go), and compares what they print with expected.txt.
#
#     sh test/interop/run.sh zig-out/bin/termancy [options for zig build...]
#
# Needs Go, and the network for the server's modules (pinned by go.sum).
set -eu
case $1 in /*) termancy=$1 ;; *) termancy=$PWD/$1 ;; esac
shift
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
server=
trap '[ -z "$server" ] || kill "$server" 2>/dev/null || :; rm -rf "$work"' EXIT
export TERMANCY_NO_UPDATE_NOTICE=1

(cd "$here" && go build -o "$work/server" .)
for protocol in grpc connect http; do
    "$termancy" cli init "depot_$protocol" --force --module-path="$root" \
        --protocol="$protocol" --from="$root/test/api/proto" --dir="$work/$protocol" >"$work/log" 2>&1 ||
        { cat "$work/log"; exit 1; }
    (cd "$work/$protocol" && zig build "$@")
done
mkfifo "$work/url"
"$work/server" "$root/test/api/proto" >"$work/url" &
server=$!
read -r url <"$work/url"

# call <protocol> <arguments>: one line, with the status when it fails.
call() {
    client=$1
    shift
    echo "\$ $client $*"
    status=0
    "$work/$client/zig-out/bin/depot_$client" depot "$@" --server "$url" -o json \
        >"$work/out" 2>&1 || status=$?
    sed "s|$url|<server>|" "$work/out" | tr -s ' \n' ' '
    echo "[$status]"
}
messages='{"name":"a","stock":"9007199254740993"}
{"name":"b","labels":{"ü":"\n"}}'
{
    for client in grpc connect; do
        call $client get-item --name shelves/1/items/2
        call $client get-item --name shelves/1/items/gone
        call $client list-items --parent shelves/1 --all
        call $client update-item --item-name x --item-stock 9007199254740993 --item-labels a=b
        call $client move-item --name x --to-shelf y
        call $client watch-items --parent p
    done
    printf '%s\n' "$messages" | call grpc put-items
    printf '%s\n' "$messages" | call grpc swap-items
    call http get-item shelves/1/items/2
    call http get-item shelves/1/items/gone
    call http list-items shelves/1 --all
    call http update-item shelves/1/items/3 --stock 9007199254740993 --labels a=b
    call http move-item shelves/1/items/3 --to-shelf shelves/9
    # vanguard does not stream over REST, so tail-items has no counterpart here.
} >"$work/seen"
diff -u "$here/expected.txt" "$work/seen"
echo "ok: $(grep -c '^\$' "$work/seen") calls"
