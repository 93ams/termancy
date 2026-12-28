//! End-to-end tests for SSH:
//!
//! - `termancy ssh run` (our client) into `termancy serve`: an unknown host key is
//!   refused, `--accept-new` records it, a changed one is refused, a stranger's key is
//!   refused, and the command's output and exit status come back. Needs only `sh`.
//! - `termancy ssh put` and `ssh get` with `termancy serve --sftp`, the host named by an
//!   OpenSSH configuration.
//! - OpenSSH's `ssh` into `termancy serve` with a key `termancy ssh keygen` made.
//!   Skipped without `ssh`.
//! - OpenSSH's `ssh` re-keying every kilobyte into `termancy serve`, its data intact.
//!   Skipped without `ssh`.
//! - OpenSSH's `ssh -L` and `ssh -R` against `sys.ssh.Server` with forwarding
//!   allowed, each tunnel carrying our client back to the server itself, and `ssh -W` as
//!   our client's ProxyCommand (this file's `main`). Skipped without `ssh`.
//! - OpenSSH's `ssh` with a key, then a code `sys.ssh.Server` asks for (`main` too).
//!
//! All are skipped on systems without pseudo-terminals.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// The script's start: `termancy serve <serve>` running, its standard error in serve.log.
fn setupServing(comptime serve: []const u8) []const u8 {
    return setupServingAfter("", serve);
}

/// `setupServing`, with the shell commands `before` run once the client's key is made.
fn setupServingAfter(comptime before: []const u8, comptime serve: []const u8) []const u8 {
    return
    \\# Absolute, since the script moves to a scratch directory.
    \\case $1 in /*) termancy=$1 ;; *) termancy=$PWD/$1 ;; esac
    \\dir=$(mktemp -d) || exit 90
    \\pid=
    \\# Quietly: bash as `sh` (macOS's) reports the killed server on standard error.
    \\trap 'exec 2>/dev/null; [ -n "$pid" ] && kill "$pid"; rm -rf "$dir"' EXIT
    \\cd "$dir" || exit 91
    \\export HOME="$dir"
    \\"$termancy" ssh keygen -f client -C e2e >/dev/null 2>&1 || exit 92
    \\
    ++ before ++
        \\"$termancy" serve -l 127.0.0.1:0 --host-key host -k client.pub
    ++ serve ++ " 2>serve.log &\n" ++
        \\pid=$!
        \\i=0
        \\until grep -q serving serve.log 2>/dev/null; do
        \\    i=$((i + 1)); [ $i -gt 200 ] && { cat serve.log >&2; exit 93; }
        \\    sleep 0.05
        \\done
        \\port=$(sed -n 's/^serving .* on [^ ]*:\([0-9]*\) .*/\1/p' serve.log)
        \\
    ;
}

const setup = setupServing(
    \\ -- sh -c 'echo "hi $SSH_USER: $SSH_ORIGINAL_COMMAND"; echo oops >&2; exit 7'
);

/// A program that ignores the signals that ask it to end, its client gone: the server
/// ends it all the same (SIGKILL after a grace), and keeps serving.
const stubborn = setupServing(
    \\ -v -- sh -c 'trap "" HUP TERM; exec sleep 30'
) ++
    \\"$termancy" ssh run -i client --accept-new --known-hosts known -p $port \
    \\    alice@127.0.0.1 -- x >/dev/null 2>&1 &
    \\client=$!
    \\i=0
    \\until grep -q "connected from" serve.log; do
    \\    i=$((i + 1)); [ $i -gt 200 ] && { cat serve.log >&2; exit 95; }
    \\    sleep 0.05
    \\done
    \\kill "$client"
    \\i=0
    \\until grep -q "left (exit status" serve.log; do
    \\    i=$((i + 1)); [ $i -gt 200 ] && { cat serve.log >&2; exit 96; }
    \\    sleep 0.05
    \\done
    \\echo "ended"
    \\kill -0 "$pid" && echo "still serving"
;

/// The server told to stop, with a program running that has started another: both end with it.
const stopped = setupServing(
    \\ -- sh -c 'sleep 300 & echo $! >child; echo $$ >parent; wait'
) ++
    \\"$termancy" ssh run -i client --accept-new --known-hosts known -p $port \
    \\    alice@127.0.0.1 -- x >/dev/null 2>&1 &
    \\client=$!
    \\i=0
    \\until [ -s parent ]; do
    \\    i=$((i + 1)); [ $i -gt 200 ] && { cat serve.log >&2; kill $client; exit 95; }
    \\    sleep 0.05
    \\done
    \\kill "$pid"
    \\wait "$pid"
    \\echo "server $?"
    \\pid=
    \\wait "$client"
    \\for one in parent child; do
    \\    # A zombie nobody has reaped yet has ended too.
    \\    kill -0 "$(cat $one)" 2>/dev/null && ! ps -o stat= -p "$(cat $one)" | grep -q Z || echo "$one gone"
    \\done
;

/// A program that does not read what it is sent, its client gone in the middle of sending: on
/// pipes, then on a terminal.
const unread = leaving("exec sleep 30");
/// One that closes its output and runs on.
const mute = leaving("exec >&- 2>&-; exec sleep 30");

fn leaving(comptime program: []const u8) []const u8 {
    return setupServing(" -v -- sh -c '" ++ program ++ "'") ++
        \\for tty in -T -tt; do
        \\    ssh $tty -i client -p $port -o StrictHostKeyChecking=no \
        \\        -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes \
        \\        -o IdentitiesOnly=yes alice@127.0.0.1 </dev/zero >/dev/null 2>&1 &
        \\    client=$!
        \\    n=$(grep -c "left (exit status" serve.log)
        \\    i=0
        \\    until [ "$(grep -c "connected from" serve.log)" -gt "$n" ]; do
        \\        i=$((i + 1)); [ $i -gt 200 ] && { cat serve.log >&2; exit 95; }
        \\        sleep 0.05
        \\    done
        \\    sleep 0.5 # for the buffers to fill
        \\    kill "$client"
        \\    i=0
        \\    until [ "$(grep -c "left (exit status" serve.log)" -gt "$n" ]; do
        \\        i=$((i + 1)); [ $i -gt 200 ] && { cat serve.log >&2; exit 96; }
        \\        sleep 0.05
        \\    done
        \\    echo "ended $tty"
        \\done
    ;
}

const openssh = setup ++
    \\ssh -T -i client -p $port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    \\    -o LogLevel=ERROR -o BatchMode=yes -o IdentitiesOnly=yes alice@127.0.0.1 hello \
    \\    </dev/null 2>/dev/null
    \\echo "status $?"
    \\ssh -T -i host -p $port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    \\    -o LogLevel=ERROR -o BatchMode=yes -o IdentitiesOnly=yes mallory@127.0.0.1 hello \
    \\    </dev/null 2>/dev/null
    \\echo "stranger $?"
;

/// OpenSSH re-keys after every kilobyte (`RekeyLimit`) while 300 KB goes through `cat` and
/// back.
const rekeying = setupServing(" -- cat") ++
    \\head -c 300000 /dev/urandom >sent
    \\ssh -T -i client -p $port -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    \\    -o LogLevel=ERROR -o BatchMode=yes -o IdentitiesOnly=yes -o RekeyLimit=1K \
    \\    alice@127.0.0.1 x <sent >got 2>/dev/null
    \\echo "status $?"
    \\cmp -s sent got && echo same
;

const ours = setup ++
    \\# Not the machine's own file.
    \\echo 'GlobalKnownHostsFile global' >config
    \\run() { "$termancy" ssh run -F config -p $port "$@"; }
    \\run -i client alice@127.0.0.1 -- hello 2>/dev/null
    \\echo "unknown $?"
    \\run -i client --accept-new alice@127.0.0.1 -- hello there 2>err.log
    \\echo "status $?"
    \\grep -q "^termancy: warning: added 127.0.0.1" err.log && grep -q "^oops" err.log && echo "stderr ok"
    \\run -i client alice@127.0.0.1 -- again 2>/dev/null
    \\echo "status $?"
    \\run -i host mallory@127.0.0.1 -- hello 2>/dev/null
    \\echo "stranger $?"
    \\"$termancy" ssh keygen -f other -C other >/dev/null 2>&1 || exit 94
    \\mv .ssh/known_hosts kept
    \\printf '[127.0.0.1]:%s %s\n' $port "$(cut -d' ' -f1,2 other.pub)" >.ssh/known_hosts
    \\run -i client --accept-new alice@127.0.0.1 -- hello 2>/dev/null
    \\echo "changed $?"
    \\mv kept global && rm .ssh/known_hosts
    \\run -i client alice@127.0.0.1 -- global 2>/dev/null
    \\echo "status $?"
    \\# A new host, and nowhere to record it: neither trusted nor put into the machine's file.
    \\echo 'UserKnownHostsFile none' >>config
    \\: >global
    \\run -i client --accept-new alice@127.0.0.1 -- nowhere 2>/dev/null
    \\echo "nowhere $?"
    \\[ -e .ssh/known_hosts ] || [ -s global ] || echo "nothing recorded"
;

/// Files sent and fetched, the host as an OpenSSH configuration names it.
const copies = setupServing(" --sftp .") ++
    \\echo 'GlobalKnownHostsFile none' >config
    \\printf 'Host box\n HostName 127.0.0.1\n Port %s\n User alice\n' $port >>config
    \\printf ' IdentityFile ~/client\n UserKnownHostsFile %s/known\n' "$dir" >>config
    \\printf ' StrictHostKeyChecking accept-new\n Tunnel yes\n' >>config
    \\echo 'echo "$1" >ran; read x; exit 0' >proxy
    \\printf 'Host odd\n User x\n ProxyCommand sh proxy %%h\n' >>config
    \\printf 'Host a* -*\n ProxyCommand touch no; nc %%h\n' >>config
    \\head -c 300000 /dev/urandom >sent
    \\mkdir there back
    \\"$termancy" ssh put -F config sent box:there/ 2>err.log
    \\echo "put $?"
    \\grep -q "config:9: Tunnel: not followed" err.log && echo "warned"
    \\"$termancy" ssh get -q -F config box:there/sent back
    \\echo "get $?"
    \\cmp sent back/sent && cmp sent there/sent && ls there
    \\sed "s|/known|/none $dir/known|;s/accept-new/yes/" config >two
    \\"$termancy" ssh get -q -F two box:there/sent again 2>/dev/null
    \\echo "known from the second file $?"
    \\"$termancy" ssh get -q -F config box:none 2>&1
    \\"$termancy" ssh get -F config odd:x 2>&1
    \\echo "ran for $(cat ran)"
    \\"$termancy" ssh get -F config 'a$(touch no):x' 2>&1
    \\"$termancy" ssh get -F config -- '-oX:x' 2>&1
    \\[ -e no ] || echo "not run"
;

/// OpenSSH's options for every client below: no configuration, no host key checks.
const ssh_options = "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null " ++
    "-o LogLevel=ERROR -o BatchMode=yes -o IdentitiesOnly=yes -F /dev/null";

/// `ssh-keygen -s` certificates: a good one, one for another principal, an expired one, one
/// from a CA the server does not trust, and a host certificate. The server takes no plain
/// keys (its authorized_keys is empty).
const certificates = setupServingAfter(
    \\ssh-keygen -q -t ed25519 -N '' -f ca && ssh-keygen -q -t ed25519 -N '' -f rogue || exit 97
    \\: >empty.pub
    \\sign() {
    \\    ca=$1 name=$2; shift 2
    \\    ssh-keygen -q -s "$ca" -I "$name" "$@" client.pub && mv client-cert.pub "$name.pub"
    \\}
    \\sign ca good -n alice -V +1h
    \\sign ca other -n bob -V +1h
    \\sign ca old -n alice -V 20000101:20000102
    \\sign rogue rogue -n alice -V +1h
    \\sign ca host -h -n alice -V +1h
    \\sign ca forced -n alice -V +1h -O force-command=true
    \\sign ca bare -n alice -V +1h -O clear
    \\mkdir root && echo ls >batch
    \\
,
    \\ --trusted-user-ca ca.pub -k empty.pub --sftp root --
++ " sh -c 'echo \"in as $SSH_USER, $SSH_CERT_ID\"; [ ! -t 1 ] || echo terminal'") ++
    \\for cert in good other old rogue host; do
    \\    ssh -T -i client -o CertificateFile=$cert.pub -p $port
++ " " ++ ssh_options ++ " " ++
    \\alice@127.0.0.1 x </dev/null 2>/dev/null
    \\    echo "$cert $?"
    \\done
    \\# Without permit-pty, no terminal (which ssh -tt takes as fatal).
    \\for cert in good bare; do
    \\    ssh -tt -i client -o CertificateFile=$cert.pub -p $port
++ " " ++ ssh_options ++ " " ++
    \\alice@127.0.0.1 x </dev/null >out 2>/dev/null
    \\    echo "-tt $cert $?"
    \\    tr -d '\r' <out
    \\done
    \\# A certificate held to one command gets no files.
    \\for cert in good forced; do
    \\    sftp -q -b batch -i client -o CertificateFile=$cert.pub -P $port
++ " " ++ ssh_options ++ " " ++
    \\alice@127.0.0.1 >/dev/null 2>&1
    \\    echo "sftp $cert $?"
    \\done
    \\
;

/// `ssh -A` with a running `ssh-agent` holding the client's key: the command lists the
/// keys through the forwarded socket; without -A it has none.
const agent_forwarding = setupServing(
    \\ --agent-forwarding -- sh -c 'ssh-add -l >/dev/null 2>&1; echo "agent $?"'
) ++
    \\eval "$(ssh-agent -s -a "$dir/agent.sock")" >/dev/null || exit 98
    \\trap 'exec 2>/dev/null; kill "$pid" "$SSH_AGENT_PID"; rm -rf "$dir"' EXIT
    \\ssh-add -q client 2>/dev/null || exit 99
    \\ssh -T -A -i client -p $port
++ " " ++ ssh_options ++ " " ++
    \\alice@127.0.0.1 x </dev/null
    \\ssh -T -i client -p $port
++ " " ++ ssh_options ++ " " ++
    \\alice@127.0.0.1 x </dev/null
    \\
;

/// `sftp` and `scp` against `--sftp root`: 3 MB both ways, directories, renames, the root's
/// walls (`..` and a symbolic link out), and `--sftp-read-only`.
const sftp_case = setupServingAfter(
    \\mkdir root && echo outside >secret && ln -s ../secret root/escape || exit 97
    \\head -c 3000000 /dev/urandom >big
    \\
,
    \\ --sftp root
) ++
    \\cat >batch <<'EOF'
    \\put big
    \\get big got
    \\mkdir d
    \\rename big d/moved
    \\-get /../../secret leaked
    \\-get escape leaked
    \\rm d/moved
    \\rmdir d
    \\EOF
    \\sftp -q -b batch -i client -P $port
++ " " ++ ssh_options ++ " " ++
    \\alice@127.0.0.1 >/dev/null 2>&1
    \\echo "sftp $?"
    \\cmp -s big got && echo same
    \\[ -e leaked ] || echo "walls hold"
    \\ls root
    \\scp -q -i client -P $port
++ " " ++ ssh_options ++ " " ++
    \\big alice@127.0.0.1:/copied && cmp -s big root/copied && echo "scp same"
    \\kill "$pid"
    \\# Else the wait below can find the first server's line, before the second truncates it.
    \\rm serve.log
    \\"$termancy" serve -l 127.0.0.1:0 --host-key host -k client.pub \
    \\    --sftp root --sftp-read-only 2>serve.log &
    \\pid=$!
    \\i=0
    \\until grep -q serving serve.log 2>/dev/null; do
    \\    i=$((i + 1)); [ $i -gt 200 ] && { cat serve.log >&2; exit 93; }
    \\    sleep 0.05
    \\done
    \\port=$(sed -n 's/^serving .* on [^ ]*:\([0-9]*\) .*/\1/p' serve.log)
    \\printf 'get copied again\nput big nope\n' >batch
    \\sftp -q -b batch -i client -P $port
++ " " ++ ssh_options ++ " " ++
    \\alice@127.0.0.1 >/dev/null 2>&1
    \\echo "read-only $?"
    \\cmp -s big again && [ ! -e root/nope ] && echo "read, not written"
    \\
;

pub fn addCases(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    sys: *std.Build.Module,
    step: *std.Build.Step,
) void {
    const os = builtin.os.tag;
    if (os != .linux and !os.isDarwin()) return;
    const sh = b.findProgram(.{ .names = &.{"sh"} }) orelse return;
    const client = shell(b, exe, sh, "e2e: termancy ssh run into termancy serve", ours);
    client.expectStdOutEqual(
        \\unknown 1
        \\hi alice: hello there
        \\status 7
        \\stderr ok
        \\hi alice: again
        \\status 7
        \\stranger 1
        \\changed 1
        \\hi alice: global
        \\status 7
        \\nowhere 1
        \\nothing recorded
        \\
    );
    step.dependOn(&client.step);

    const copying = shell(b, exe, sh, "e2e: termancy ssh put and get, with an ssh_config", copies);
    const unsafe = "termancy: config:14: ProxyCommand: the host or user name has characters a " ++
        "shell could take for a command\n";
    copying.expectStdOutEqual("put 0\nwarned\nget 0\nsent\n" ++
        "known from the second file 0\n" ++
        "termancy: box:none: FileNotFound\n" ++
        "termancy: odd: Disconnected\nran for odd\n" ++
        unsafe ++ unsafe ++ "not run\n");
    step.dependOn(&copying.step);

    const ignoring = shell(b, exe, sh, "e2e: termancy serve ends a program ignoring SIGHUP", stubborn);
    ignoring.expectStdOutEqual("ended\nstill serving\n");
    step.dependOn(&ignoring.step);

    const ending = shell(b, exe, sh, "e2e: termancy serve ends all it started when told to stop", stopped);
    ending.expectStdOutEqual("server 143\nparent gone\nchild gone\n");
    step.dependOn(&ending.step);

    _ = b.findProgram(.{ .names = &.{"ssh"} }) orelse return;
    const blocked = shell(b, exe, sh, "e2e: termancy serve and a program that does not read", unread);
    blocked.expectStdOutEqual("ended -T\nended -tt\n");
    step.dependOn(&blocked.step);
    const muted = shell(b, exe, sh, "e2e: termancy serve and a program without output", mute);
    muted.expectStdOutEqual("ended -T\nended -tt\n");
    step.dependOn(&muted.step);

    const run = shell(b, exe, sh, "e2e: ssh into termancy serve", openssh);
    run.expectStdOutEqual("hi alice: hello\nstatus 7\nstranger 255\n");
    step.dependOn(&run.step);

    const rekey_name = "e2e: ssh re-keying every kilobyte into termancy serve";
    const rekey = shell(b, exe, sh, rekey_name, rekeying);
    rekey.expectStdOutEqual("status 0\nsame\n");
    step.dependOn(&rekey.step);

    if (b.findProgram(.{ .names = &.{"ssh-keygen"} }) != null) {
        const certs = shell(b, exe, sh, "e2e: ssh with ssh-keygen certificates into " ++
            "termancy serve", certificates);
        certs.expectStdOutEqual("in as alice, good\ngood 0\nother 255\nold 255\nrogue 255\n" ++
            "host 255\n-tt good 0\nin as alice, good\nterminal\n-tt bare 255\n" ++
            "sftp good 0\nsftp forced 255\n");
        step.dependOn(&certs.step);
    }
    if (b.findProgram(.{ .names = &.{"ssh-agent"} }) != null and
        b.findProgram(.{ .names = &.{"ssh-add"} }) != null)
    {
        const name = "e2e: ssh -A with ssh-agent into termancy serve";
        const agent = shell(b, exe, sh, name, agent_forwarding);
        agent.expectStdOutEqual("agent 0\nagent 2\n");
        step.dependOn(&agent.step);
    }
    if (b.findProgram(.{ .names = &.{"sftp"} }) != null and
        b.findProgram(.{ .names = &.{"scp"} }) != null)
    {
        const files = shell(b, exe, sh, "e2e: sftp and scp into termancy serve --sftp", sftp_case);
        files.expectStdOutEqual("sftp 0\nsame\nwalls hold\nescape\nscp same\nread-only 1\n" ++
            "read, not written\n");
        step.dependOn(&files.step);
    }

    const forwarding = b.addExecutable(.{
        .name = "e2e-ssh-forward",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e_ssh.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "sys", .module = sys }},
        }),
    });
    const tunnels = b.addRunArtifact(forwarding);
    tunnels.setName("e2e: ssh -L, -R, and -W through sys.ssh.Server, and a key with codes");
    tunnels.expectStdOutEqual("-L: through -L 0\n-R: through -R 0\n" ++
        "ProxyCommand: through -W 0\n" ++
        "key and codes: in 0\nkey and codes:  255\n");
    tunnels.expectExitCode(0);
    step.dependOn(&tunnels.step);
}

fn shell(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    sh: []const u8,
    name: []const u8,
    script: []const u8,
) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, name);
    run.addArgs(&.{ sh, "-c", script, "sh" });
    run.addArtifactArg(exe);
    run.clearEnvironment();
    if (b.graph.environ_map.get("PATH")) |path| run.setEnvironmentVariable("PATH", path);
    run.expectExitCode(0);
    return run;
}

fn handler(_: ?*anyopaque, session: *Session) anyerror!void {
    try session.write(session.command orelse "no command");
}

const Session = @import("sys").ssh.Session;

fn allow(_: ?*anyopaque, _: []const u8, _: []const u8, _: u16) bool {
    return true;
}

var host_blob: [51]u8 = undefined;

/// Only the server this test runs.
fn isOurs(_: ?*anyopaque, key: @import("sys").ssh.keys.PublicKey) bool {
    return std.mem.eql(u8, key.blob, &host_blob);
}

pub fn main(init: std.process.Init) !void {
    const ssh = @import("sys").ssh;
    const io = init.io;
    const gpa = init.gpa;
    var watchdog = try io.concurrent(giveUp, .{io});
    defer watchdog.cancel(io);

    const host_key: ssh.keys.KeyPair = .generate(io);
    host_blob = host_key.publicBlob();
    const config: ssh.Server.Config = .{
        .host_key = host_key,
        .handler = handler,
        .anyone = true,
        .direct_tcpip = allow,
        .tcpip_forward = allow,
        // The server re-keys too, with OpenSSH and with our client through the tunnel.
        .rekey = .{ .bytes = 1024 },
    };
    const loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var serving = try io.concurrent(ssh.Server.serve, .{ gpa, io, &listener, &config });
    defer _ = serving.cancel(io) catch {};

    var out_buffer: [256]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buffer);
    const out = &stdout.interface;
    for ([_][]const u8{ "-L", "-R" }) |flag| {
        const tunnel = try freePort(io);
        var spec_buffer: [64]u8 = undefined;
        const spec = try std.fmt.bufPrint(&spec_buffer, "127.0.0.1:{d}:127.0.0.1:{d}", .{
            tunnel,
            port,
        });
        var port_buffer: [8]u8 = undefined;
        const port_text = try std.fmt.bufPrint(&port_buffer, "{d}", .{port});
        var child = try std.process.spawn(io, .{
            .argv = &.{
                "ssh",           "-N",
                "-F",            "/dev/null",
                "-o",            "BatchMode=yes",
                "-o",            "StrictHostKeyChecking=no",
                "-o",            "UserKnownHostsFile=/dev/null",
                "-o",            "LogLevel=ERROR",
                "-o",            "ExitOnForwardFailure=yes",
                "-o",            "RekeyLimit=1K",
                flag,            spec,
                "-p",            port_text,
                "e2e@127.0.0.1",
            },
            .stdin = .ignore,
            .stdout = .ignore,
        });
        defer child.kill(io);
        // Through the tunnel (once ssh has set it up) to the server again.
        const address = try Io.net.IpAddress.parse("127.0.0.1", tunnel);
        const client = for (0..200) |_| {
            if (connectThrough(gpa, io, address)) |c| break c else |_| {}
            try io.sleep(.fromMilliseconds(50), .awake);
        } else return error.NoTunnel;
        defer client.close();
        var command_buffer: [16]u8 = undefined;
        const command = try std.fmt.bufPrint(&command_buffer, "through {s}", .{flag});
        const result = try client.run(gpa, command);
        defer result.deinit(gpa);
        try out.print("{s}: {s} {d}\n", .{ flag, result.stdout, result.status orelse 255 });
    }
    var command_buffer: [256]u8 = undefined;
    const command = try std.fmt.bufPrint(&command_buffer, "exec ssh -F /dev/null " ++
        "-o BatchMode=yes " ++
        "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR " ++
        "-p {d} -W 127.0.0.1:{d} e2e@127.0.0.1", .{ port, port });
    const client = try ssh.Client.connectCommand(gpa, io, &.{ "sh", "-c", command }, .{
        .user = "e2e",
        .verify_host_key = isOurs,
    });
    defer client.close();
    const result = try client.run(gpa, "through -W");
    defer result.deinit(gpa);
    try out.print("ProxyCommand: {s} {d}\n", .{ result.stdout, result.status orelse 255 });
    try withCode(init, out);
    try out.flush();
}

fn isAlice(_: ?*anyopaque, user: []const u8, key: @import("sys").ssh.keys.PublicKey) bool {
    return std.mem.eql(u8, user, "alice") and std.mem.eql(u8, key.blob, &host_blob);
}

fn checkCode(_: ?*anyopaque, c: *@import("sys").ssh.Server.Conversation) anyerror!bool {
    const first = try c.ask("Two steps", "One code, then another", &.{.{ .text = "First code: " }});
    if (!std.mem.eql(u8, first[0], "one\\ \"$1\"")) return false;
    const more = try c.ask("", "", &.{
        .{ .text = "Second code: " },
        .{ .text = "Third code: ", .echo = true },
    });
    return std.mem.eql(u8, more[0], "") and std.mem.eql(u8, more[1], "3");
}

/// `ssh` logs in to a server that wants a key and codes, which a program gives it.
fn withCode(init: std.process.Init, out: *Io.Writer) !void {
    const sys = @import("sys");
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const parent = try sys.dirs.tempDir(arena, init.environ_map, sys.dirs.native);
    const temp: sys.files.TempDir = try .make(io, arena, parent, "e2e-ssh-");
    defer temp.remove(io) catch {};
    var dir = try Io.Dir.cwd().openDir(io, temp.path, .{});
    defer dir.close(io);

    const key: sys.ssh.keys.KeyPair = .generate(io);
    host_blob = key.publicBlob();
    var text: Io.Writer.Allocating = .init(arena);
    try key.writePrivate(gpa, io, &text.writer, "", "", 0);
    const private: sys.files.WriteOptions = .{ .permissions = sys.files.private_file };
    try sys.files.create(io, dir, "key", text.written(), private);
    const script = "#!/bin/sh\ncase $1 in\n" ++
        "*First*) printf '%s\\n' 'one\\ \"$1\"' ;;\n*Second*) echo ;;\n" ++
        "*) echo \"$THIRD\" ;;\nesac\n";
    const program: sys.files.WriteOptions = .{ .permissions = sys.files.private_dir };
    try sys.files.create(io, dir, "askpass", script, program);

    const config: sys.ssh.Server.Config = .{
        .host_key = key,
        .handler = handler,
        .public_key = isAlice,
        .interactive = .{ .check = checkCode, .second = true },
    };
    const loopback = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var serving = try io.concurrent(sys.ssh.Server.serve, .{ gpa, io, &listener, &config });
    defer _ = serving.cancel(io) catch {};
    const port = try std.fmt.allocPrint(arena, "{d}", .{listener.socket.address.getPort()});
    for ([_][]const u8{ "3", "4" }) |third| {
        var environ: std.process.Environ.Map = .init(arena);
        if (init.environ_map.get("PATH")) |path| try environ.put("PATH", path);
        try environ.put("SSH_ASKPASS", try std.fs.path.join(arena, &.{ temp.path, "askpass" }));
        try environ.put("SSH_ASKPASS_REQUIRE", "force");
        try environ.put("THIRD", third);
        const result = try std.process.run(gpa, io, .{
            .argv = &.{
                "ssh",                          "-F",
                "/dev/null",                    "-i",
                "key",                          "-o",
                "LogLevel=ERROR",               "-o",
                "IdentityAgent=none",           "-o",
                "IdentitiesOnly=yes",           "-o",
                "StrictHostKeyChecking=no",     "-o",
                "UserKnownHostsFile=/dev/null", "-o",
                "NumberOfPasswordPrompts=1",    "-p",
                port,                           "alice@127.0.0.1",
                "in",
            },
            .cwd = .{ .dir = dir },
            .environ_map = &environ,
        });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try out.print("key and codes: {s} {d}\n", .{ result.stdout, result.term.exited });
    }
}

fn connectThrough(
    gpa: std.mem.Allocator,
    io: Io,
    address: Io.net.IpAddress,
) !*@import("sys").ssh.Client {
    const stream = try address.connect(io, .{ .mode = .stream });
    return @import("sys").ssh.Client.connect(gpa, io, stream, .{
        .user = "e2e",
        .verify_host_key = isOurs,
    });
}

/// A port nothing listens on just now.
fn freePort(io: Io) !u16 {
    const any = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try any.listen(io, .{});
    defer server.deinit(io);
    return server.socket.address.getPort();
}

fn giveUp(io: Io) void {
    io.sleep(.fromSeconds(30), .awake) catch return;
    std.debug.print("e2e-ssh-forward: no answer in 30 seconds\n", .{});
    std.process.exit(1);
}
