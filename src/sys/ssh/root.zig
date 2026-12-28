//! SSH: keys, and a server that runs programs (terminal user interfaces above all) for
//! the people who connect, as Charm's wish does.
//!
//! | name | |
//! |---|---|
//! | `keys` | public keys, fingerprints, `authorized_keys`, signatures; private key files |
//! | `Server`, `Session` | the server: logins, sessions with terminals, forwarding |
//! | `Client` | the client: host key checks, logins, commands, shells, `ssh -L`, `-R`, `-D` |
//! | `forwarding` | what `-L`, `-R`, and `-D` take, parsed |
//! | `socks` | the proxy's side of SOCKS 5, 4, and 4a, for `-D` |
//! | `Agent` | an ssh-agent's keys and signatures, over `$SSH_AUTH_SOCK` |
//! | `known_hosts` | OpenSSH's `known_hosts`: host keys checked and recorded |
//! | `config` | OpenSSH's `~/.ssh/config`: what it says of a host, jump hosts included |
//! | `keys.MldsaEd25519` | post-quantum keys: ML-DSA-44 and Ed25519 at once |
//! | `keys.SecurityKey` | keys that a security key holds (`sk-`), and signing with them |
//! | `certificate` | OpenSSH certificates, of users and of hosts, checked |
//! | `sftp` | an SFTP v3 server, rooted at a directory |
//! | `SftpClient` | the client's side of SFTP: files and directories, `Client.sftp` |
//! | `connection` | channels and their windows, for either side |
//! | `transport` | the transport layer: key exchange (ML-KEM hybrid), ciphers |
//! | `wire` | SSH's data types, read and written |

const std = @import("std");

pub const keys = @import("keys.zig");
pub const wire = @import("wire.zig");
pub const transport = @import("transport.zig");
pub const connection = @import("connection.zig");
pub const known_hosts = @import("known_hosts.zig");
pub const config = @import("config.zig");
pub const certificate = @import("certificate.zig");
pub const sftp = @import("sftp.zig");
pub const SftpClient = @import("SftpClient.zig");
pub const Server = @import("Server.zig");
pub const Session = Server.Session;
pub const Client = @import("Client.zig");
pub const Agent = @import("Agent.zig");
pub const forwarding = @import("forwarding.zig");
pub const socks = @import("socks.zig");

test {
    std.testing.refAllDecls(keys);
    std.testing.refAllDecls(wire);
    std.testing.refAllDecls(transport);
    std.testing.refAllDecls(Server);
    std.testing.refAllDecls(Client);
    std.testing.refAllDecls(Agent);
    std.testing.refAllDecls(known_hosts);
    std.testing.refAllDecls(config);
    std.testing.refAllDecls(keys.MldsaEd25519);
    std.testing.refAllDecls(keys.SecurityKey);
    std.testing.refAllDecls(certificate);
    std.testing.refAllDecls(sftp);
    std.testing.refAllDecls(SftpClient);
    std.testing.refAllDecls(connection);
    std.testing.refAllDecls(forwarding);
    std.testing.refAllDecls(socks);
    std.testing.refAllDecls(@import("Outbox.zig"));
    _ = @import("tests.zig");
}
