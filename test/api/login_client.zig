//! `src/client.zig` of the project `club`, whose login the tests keep on this machine.

const cli = @import("cli");
const sys = @import("sys");
const Login = @import("api/login.zig").Login;

pub fn configure(_: *cli.Context, client: *sys.http.Client) !void {
    client.timeout = .fromSeconds(20);
}

pub const client_id = "club-cli";

pub fn configureLogin(_: *cli.Context, login: *Login) !void {
    try @import("login_hooks").configure(login);
}
