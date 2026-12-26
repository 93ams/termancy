# An MCP server of an earlier revision, for the tests of ../Client.zig. The ids it answers with
# are those the client gives its requests, in the order of the test.
say() { printf '%s\n' "$1"; }
while read -r line; do
    case "$line" in
    *'"server/discover"'*) say '{"id":1,"error":{"code":-32601,"message":"what?"}}' ;;
    *'"initialize"'*)
        say '{"id":2,"result":{"protocolVersion":"2025-06-18","capabilities":{},"instructions":"Be kind."}}'
        ;;
    *'"notifications/initialized"'*)
        # Nothing of this is an answer.
        say 'npm warn'
        say ''
        say '[1]'
        say '{"id":3}'
        ;;
    *'"cursor":"b"'*)
        say '{"id":4,"result":{"tools":[{"name":"two","inputSchema":{}},{"name":"bad"},7]}}'
        ;;
    *'"tools/list"'*)
        say '{"id":99,"result":{}}'
        say '{"id":3,"result":{"nextCursor":"b","tools":[{"name":"one","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}]}}'
        ;;
    *'"name":"one"'*)
        say '{"id":"q","method":"ping"}'
        read -r pong
        [ "$pong" = '{"jsonrpc":"2.0","id":"q","result":{}}' ] || exit 1
        say '{"id":8,"method":"roots/list"}'
        read -r refused
        say '{"method":"notifications/progress","params":{"progressToken":9,"progress":1}}'
        say '{"method":"notifications/progress","params":{"progressToken":5,"progress":0.5,"total":2}}'
        say '{"id":5,"result":{"structuredContent":{"n":12345678901234567890,"more":1},"content":[{"type":"text","text":"a\u001b[31mb"},{"type":"image","mimeType":"image/png","data":"AA=="}]}}'
        ;;
    *'"name":"two"'*) say '{"id":6,"error":{"code":-32602,"message":"no\u001b\n such"}}' ;;
    *'"requestId":3}'*) say '{"id":3,"result":{}}' ;;
    *'"name":"next"'*) say '{"id":4,"result":{"isError":true}}' ;;
    *'"name":"end"'*) exit ;;
    *'"resources/list"'*)
        n=$((${n:-2} + 1))
        [ $n -lt 5 ] && cursor=same || cursor=$n
        say '{"id":'$n',"result":{"nextCursor":"'$cursor'","resources":[{"uri":"a"},{"uri":"b"},{"uri":"c"}]}}'
        ;;
    *'"name":"pings"'*)
        i=0
        while [ $((i += 1)) -le 1000 ]; do
            say '{"id":"0123456789012345678901234567890123456789","method":"ping"}'
            read -r pong
        done
        say '{"id":'$((n + 1))',"result":{"isError":true}}'
        ;;
    esac
done
