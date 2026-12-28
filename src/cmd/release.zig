//! `termancy release`: the publishing side of `sys.update`. Signing keys and
//! signatures in the form `update.verifySignature` checks, package-manager manifests from a
//! release's checksum file, `.deb` and `.rpm` packages, and a bill of materials.

const std = @import("std");
const cfg = @import("cfg");
const cli = @import("cli");
const field = @import("field");
const sys = @import("sys");

const Ed25519 = std.crypto.sign.Ed25519;
const base64 = std.base64.standard;
const manifests = sys.manifests;
const packages = sys.packages;
const update = sys.update;

/// Where `sign` reads the secret key when `--key` is not given, so CI can pass it as a
/// secret without writing it to disk.
pub const key_variable = "TERMANCY_SIGNING_KEY";

pub const command = cli.command(.{
    .name = "release",
    .summary = "Sign release assets, and make packages and manifests",
    .description =
    \\Tools for publishing releases that sys.update installs: an Ed25519 signing key,
    \\a signature beside each asset (<asset>.sig, base64), patches from earlier versions,
    \\Homebrew, Scoop, winget, and Arch Linux manifests generated from the release's
    \\SHA256SUMS, .deb and .rpm packages, and a software bill of materials.
    ,
    .subcommands = .{ keygen, sign, verify, diff, package_command, manifest, sbom },
});

const keygen = cli.command(.{
    .name = "keygen",
    .summary = "Make a signing key",
    .description =
    \\Write a new Ed25519 secret key to <file>, readable only by its owner, and print the
    \\public key, base64, for the program that verifies updates (update.Options.public_key).
    \\Refuses to replace a file that exists. Keep the secret key out of the repository; in
    \\CI, pass its contents in $TERMANCY_SIGNING_KEY.
    ,
    .args = .{ .min = 1, .max = 1, .usage = "<file>" },
    .examples =
    \\termancy release keygen release.key
    ,
    .run = runKeygen,
});

fn runKeygen(ctx: *cli.Context) !void {
    const path = ctx.args[0];
    const pair = Ed25519.KeyPair.generate(ctx.io);
    var seed = pair.secret_key.seed();
    defer std.crypto.secureZero(u8, &seed);
    var text: [base64.Encoder.calcSize(Ed25519.KeyPair.seed_length) + 1]u8 = undefined;
    _ = base64.Encoder.encode(text[0 .. text.len - 1], &seed);
    text[text.len - 1] = '\n';
    defer std.crypto.secureZero(u8, &text);
    // Whole or not at all, and never in place of a key.
    sys.files.create(ctx.io, .cwd(), path, &text, .{
        .permissions = sys.files.private_file,
    }) catch |err| return if (err == error.PathAlreadyExists)
        ctx.fail("{s}: exists; not replacing a key", .{path})
    else
        ctx.fail("{s}: cannot create: {t}", .{ path, err });
    try writeBase64Line(ctx.out, &pair.public_key.toBytes());
}

const SignFlags = struct {
    key: ?[]const u8 = null,
};
const sign_flags = cli.flags(SignFlags, field.Set(.{field.Spec(SignFlags){ .fields = .{
    .key = .{ .help = "The secret key file (default: $TERMANCY_SIGNING_KEY)" },
} }}), .{ .fields = .{
    .key = .{ .value_name = "file" },
} });

const sign = cli.command(.{
    .name = "sign",
    .summary = "Sign release assets",
    .description =
    \\Sign each <file> with the Ed25519 secret key and write the signature, base64, to
    \\<file>.sig, which sys.update downloads and checks when a public key is set.
    ,
    .flags = sign_flags,
    .args = .{ .min = 1, .max = null, .usage = "<file>..." },
    .examples =
    \\termancy release sign --key release.key termancy-linux-x86_64.tar.gz
    \\TERMANCY_SIGNING_KEY=... termancy release sign *.tar.gz *.zip
    ,
    .run = runSign,
});

fn runSign(ctx: *cli.Context, flags: SignFlags) !void {
    const text = if (flags.key) |path|
        sys.files.readPrivate(ctx.arena, ctx.io, .cwd(), path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadableByOthers => return ctx.fail(
                "{s}: others can read this signing key, so it is not used (chmod 600 it, or " ++
                    "make another if they may have)",
                .{path},
            ),
            else => return ctx.fail("{s}: cannot read: {t}", .{ path, err }),
        }
    else
        ctx.environ.get(key_variable) orelse
            return ctx.usageError("no key: pass --key or set ${s}", .{key_variable});
    var pair = parseSecretKey(text) orelse {
        return ctx.fail("{s}: not a signing key made by keygen", .{flags.key orelse
            "$" ++ key_variable});
    };
    defer std.crypto.secureZero(u8, &pair.secret_key.bytes);
    for (ctx.args) |path| {
        const data = try readFile(ctx, path, .unlimited);
        const signature = try pair.sign(data, null);
        var line: std.Io.Writer.Allocating = .init(ctx.arena);
        try writeBase64Line(&line.writer, &signature.toBytes());
        const sig_path = try std.fmt.allocPrint(ctx.arena, "{s}.sig", .{path});
        const written = sys.files.writeAtomic(ctx.io, std.Io.Dir.cwd(), sig_path, line.written(), .{});
        written catch |err| return ctx.fail("{s}: cannot write: {t}", .{ sig_path, err });
        try ctx.out.print("{s}\n", .{sig_path});
    }
}

/// A secret key file: the base64 Ed25519 seed on one line.
fn parseSecretKey(text: []const u8) ?Ed25519.KeyPair {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    const size = base64.Decoder.calcSizeForSlice(trimmed) catch return null;
    if (size != seed.len) return null;
    base64.Decoder.decode(&seed, trimmed) catch return null;
    return Ed25519.KeyPair.generateDeterministic(seed) catch null;
}

const DiffFlags = struct {
    output: []const u8 = "",
};
const diff_flags = cli.flags(DiffFlags, field.Set(.{field.Spec(DiffFlags){ .fields = .{
    .output = .{ .help = "Where to write the patch" },
} }}), .{ .fields = .{
    .output = .{ .short = 'o', .value_name = "file" },
} });

const diff = cli.command(.{
    .name = "diff",
    .summary = "Make a patch from one executable to the next",
    .description =
    \\Write a patch (sys.delta) that rebuilds <new> from <old>, for sys.update to download
    \\instead of the whole asset. Publish it as <asset>.from-<old version>.patch, signed
    \\like the asset, with a SHA256SUMS line for <new> named <asset>.unpacked (an archive's
    \\executable; a bare asset's own line serves). The patch is applied once before it is
    \\written, and refused if it does not rebuild <new>. Prints the patch's size and
    \\<new>'s.
    ,
    .flags = diff_flags,
    .args = .{ .min = 2, .max = 2, .usage = "<old> <new>" },
    .examples =
    \\termancy release diff old/termancy termancy \
    \\    -o termancy-linux-x86_64.tar.gz.from-0.3.0.patch
    ,
    .run = runDiff,
});

fn runDiff(ctx: *cli.Context, flags: DiffFlags) !void {
    if (flags.output.len == 0) return ctx.usageError("--output is required", .{});
    const old = try readFile(ctx, ctx.args[0], .unlimited);
    const new = try readFile(ctx, ctx.args[1], .unlimited);
    const patch = try sys.delta.diff(ctx.gpa, old, new);
    defer ctx.gpa.free(patch);
    const rebuilt = sys.delta.apply(ctx.gpa, old, patch, new.len) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail("the patch does not rebuild {s}: {t}", .{ ctx.args[1], err }),
    };
    defer ctx.gpa.free(rebuilt);
    if (!std.mem.eql(u8, rebuilt, new)) {
        return ctx.fail("the patch does not rebuild {s}", .{ctx.args[1]});
    }
    const written = sys.files.writeAtomic(ctx.io, std.Io.Dir.cwd(), flags.output, patch, .{});
    written catch |err| return ctx.fail("{s}: cannot write: {t}", .{ flags.output, err });
    try ctx.out.print("{s}: {d} bytes, for {d}\n", .{ flags.output, patch.len, new.len });
}

const VerifyFlags = struct {
    public_key: []const u8 = "",
};
const verify_flags = cli.flags(VerifyFlags, field.Set(.{field.Spec(VerifyFlags){ .fields = .{
    .public_key = .{ .help = "The public key keygen printed (base64)" },
} }}), .{ .fields = .{
    .public_key = .{ .value_name = "key" },
} });

const verify = cli.command(.{
    .name = "verify",
    .summary = "Check release assets against their signatures",
    .description =
    \\Check each <file> against <file>.sig with the public key, as sys.update does
    \\before it installs. Exit status 1 when any signature is missing or does not verify.
    ,
    .flags = verify_flags,
    .args = .{ .min = 1, .max = null, .usage = "<file>..." },
    .examples =
    \\termancy release verify --public-key MCowBQ... termancy-linux-x86_64.tar.gz
    ,
    .run = runVerify,
});

fn runVerify(ctx: *cli.Context, flags: VerifyFlags) !void {
    if (flags.public_key.len == 0) return ctx.usageError("--public-key is required", .{});
    var key: [Ed25519.PublicKey.encoded_length]u8 = undefined;
    const trimmed = std.mem.trim(u8, flags.public_key, " \t\r\n");
    const size = base64.Decoder.calcSizeForSlice(trimmed) catch 0;
    if (size != key.len) return ctx.usageError("--public-key: not a base64 Ed25519 key", .{});
    base64.Decoder.decode(&key, trimmed) catch {
        return ctx.usageError("--public-key: not a base64 Ed25519 key", .{});
    };
    var failed = false;
    for (ctx.args) |path| {
        const data = try readFile(ctx, path, .unlimited);
        const sig_path = try std.fmt.allocPrint(ctx.arena, "{s}.sig", .{path});
        const cwd = std.Io.Dir.cwd();
        const signature = cwd.readFileAlloc(ctx.io, sig_path, ctx.arena, .limited(1024)) catch null;
        if (update.verifySignature(key, signature, data)) {
            try ctx.out.print("{s}: OK\n", .{path});
        } else |err| {
            failed = true;
            try ctx.out.print("{s}: {s}\n", .{ path, switch (err) {
                error.SignatureMissing => "no signature",
                error.SignatureInvalid => "BAD SIGNATURE",
                error.InvalidPublicKey => "invalid public key",
            } });
        }
    }
    if (failed) return ctx.fail("verification failed", .{});
}

const Format = enum { homebrew, scoop, winget, pkgbuild };

const ManifestFlags = struct {
    format: Format = .homebrew,
    sums: []const u8 = "SHA256SUMS",
    url: []const u8 = "",
    version: []const u8 = "",
    name: []const u8 = "termancy",
    description: []const u8 = "Build command-line tools in Zig",
    homepage: []const u8 = "https://github.com/93ams/termancy",
    license: []const u8 = "Apache-2.0",
    publisher: []const u8 = "93ams",
};
const manifest_flags = cli.flags(ManifestFlags, field.Set(.{field.Spec(ManifestFlags){ .fields = .{
    .format = .{ .help = "The package manager" },
    .sums = .{ .help = "The checksum file listing the assets" },
    .url = .{ .help = "Where the assets are downloaded from, without the file name" },
    .version = .{ .help = "The version released, without v" },
    .name = .{ .help = "The package and command name" },
    .description = .{ .help = "One line for listings" },
    .homepage = .{ .help = "The project's home page" },
    .license = .{ .help = "SPDX license identifier" },
    .publisher = .{ .help = "winget's publisher, the first part of the package identifier" },
} }}), .{ .fields = .{
    .format = .{ .short = 'f' },
    .sums = .{ .value_name = "file" },
} });

const manifest = cli.command(.{
    .name = "manifest",
    .summary = "Write a package manifest from a checksum file",
    .description =
    \\Print a Homebrew formula, Scoop or winget manifest, or Arch PKGBUILD for the assets
    \\listed in --sums. An asset's OS and CPU come from its name (termancy-linux-x86_64.tar.gz,
    \\termancy-windows-aarch64.zip); its download is --url joined with the name. An archive is
    \\taken to hold the executable at its top level, named --name (with .exe on Windows).
    ,
    .flags = manifest_flags,
    .examples =
    \\termancy release manifest -f homebrew --version 0.3.0 \
    \\    --url https://github.com/93ams/termancy/releases/download/v0.3.0 > termancy.rb
    ,
    .run = runManifest,
});

fn runManifest(ctx: *cli.Context, flags: ManifestFlags) !void {
    if (flags.url.len == 0 or flags.version.len == 0) {
        return ctx.usageError("--url and --version are required", .{});
    }
    // The defaults are termancy's own.
    if (!std.mem.eql(u8, flags.name, "termancy")) for ([_][]const u8{
        "description", "homepage", "license", "publisher",
    }) |flag| {
        if (!ctx.isSet(flag)) return ctx.usageError("--{s} is required for {s}", .{
            flag, flags.name,
        });
    };
    const sums = try readFile(ctx, flags.sums, .limited(1 << 20));
    const assets = try assetsFrom(ctx.arena, sums, flags.url, flags.name);
    const package: manifests.Package = .{
        .name = flags.name,
        .version = std.mem.trimStart(u8, flags.version, "v"),
        .description = flags.description,
        .homepage = flags.homepage,
        .license = flags.license,
        .publisher = flags.publisher,
        .assets = assets,
    };
    const result = switch (flags.format) {
        .homebrew => manifests.writeHomebrew(ctx.out, package),
        .scoop => manifests.writeScoop(ctx.out, package),
        .winget => manifests.writeWinget(ctx.out, package),
        .pkgbuild => manifests.writePkgbuild(ctx.out, package),
    };
    result catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.NoAssets => {
            return ctx.fail("{s} lists no asset for {t}", .{ flags.sums, flags.format });
        },
        else => return ctx.fail("cannot write the manifest: {t}", .{err}),
    };
}

const PackageFormat = enum { deb, rpm };

const PackageFlags = struct {
    format: PackageFormat = .deb,
    output: []const u8 = "",
    name: []const u8 = "",
    version: []const u8,
    revision: u32 = 1,
    description: []const u8,
    homepage: []const u8,
    license: []const u8,
    maintainer: []const u8,
    depends: []const []const u8 = &.{},
    man: []const u8 = "",
    bash: []const u8 = "",
    zsh: []const u8 = "",
    fish: []const u8 = "",
    license_file: []const []const u8 = &.{},
    unit: []const []const u8 = &.{},
    update_command: []const u8 = "",
};
const package_flags = cli.flags(PackageFlags, field.Set(.{field.Spec(PackageFlags){ .fields = .{
    .format = .{ .help = "The package format" },
    .output = .{ .help = "Where to write it (default: <name>_<version>-<revision>_<cpu>.deb, " ++
        "<name>-<version>-<revision>.<cpu>.rpm)" },
    .name = .{ .help = "The package and command name (default: the executable's)" },
    .version = .{ .help = "The version packaged, without v" },
    .revision = .{ .help = "The packaging's own number, raised when only that changes" },
    .description = .{ .help = "One line for listings" },
    .homepage = .{ .help = "The project's home page" },
    .license = .{ .help = "SPDX license identifier" },
    .maintainer = .{ .help = "Who answers for the package, \"Name <email>\"" },
    .depends = .{ .help = "A package it needs, \"name\" or \"name >= 1.2\" (repeatable)" },
    .man = .{ .help = "A directory of man pages, as docs --format man --dir writes them" },
    .bash = .{ .help = "The bash completion script" },
    .zsh = .{ .help = "The zsh completion script" },
    .fish = .{ .help = "The fish completion script" },
    .license_file = .{ .help = "A license or notice to include (repeatable)" },
    .unit = .{ .help = "A systemd system unit to install, not enabled (repeatable)" },
    .update_command = .{ .help = "What updates the package, for a program that updates itself " ++
        "to name (default: the package manager's own, which needs a repository)" },
} }}), .{ .fields = .{
    .format = .{ .short = 'f' },
    .output = .{ .short = 'o', .value_name = "file" },
    .man = .{ .value_name = "dir" },
    .bash = .{ .value_name = "file" },
    .zsh = .{ .value_name = "file" },
    .fish = .{ .value_name = "file" },
    .license_file = .{ .value_name = "file" },
    .unit = .{ .value_name = "file" },
    .update_command = .{ .value_name = "command" },
} });

const package_command = cli.command(.{
    .name = "package",
    .summary = "Make a .deb or .rpm package from an executable",
    .description =
    \\Pack a Linux <executable>, already built, into a .deb or .rpm, without dpkg or rpm. Its
    \\CPU comes from its ELF header; it is never run, so its man pages and completions are
    \\given as files. A pre-release (1.0.0-rc.1) sorts below its release (1.0.0~rc.1).
    \\
    \\The same files give the same bytes: every entry belongs to root and is dated
    \\$SOURCE_DATE_EPOCH (seconds since 1970; default: 1980).
    \\
    \\Dependencies are never guessed: name what a dynamically linked executable needs with
    \\--depends, in the words of the distribution. A unit is installed but not enabled;
    \\removing the package stops it.
    \\
    \\A program that updates itself (sys.update, termancy update) leaves a package's executable
    \\alone, and names the command that updates the package. Say with --update-command what that
    \\is when no repository serves it.
    ,
    .flags = package_flags,
    .args = .{ .min = 1, .max = 1, .usage = "<executable>" },
    .examples =
    \\termancy release package zig-out/bin/app -f deb --version 1.2.0 --license MIT \
    \\    --description "Does things" --homepage https://example.com \
    \\    --maintainer "Ann Example <ann@example.com>" \
    \\    --man man --bash app.bash --license-file LICENSE
    ,
    .run = runPackage,
});

fn runPackage(ctx: *cli.Context, flags: PackageFlags) !void {
    const executable = try readFile(ctx, ctx.args[0], .unlimited);
    const arch = packages.archOf(executable) orelse return ctx.fail(
        "{s}: not an ELF executable for x86_64 or aarch64",
        .{ctx.args[0]},
    );
    var build: packages.Build = .{
        .arch = arch,
        .files = &.{},
        .depends = flags.depends,
        .update_command = flags.update_command,
    };
    if (ctx.environ.get("SOURCE_DATE_EPOCH")) |text| {
        build.mtime = std.fmt.parseInt(u32, text, 10) catch
            return ctx.usageError("$SOURCE_DATE_EPOCH: not a number of seconds: {s}", .{text});
    }
    var files: std.ArrayList(packages.File) = .empty;
    try files.append(ctx.arena, .{ .kind = .executable, .data = executable });
    if (flags.man.len > 0) try addManPages(ctx, &files, flags.man);
    for ([_]struct { packages.File.Kind, []const u8 }{
        .{ .bash, flags.bash }, .{ .zsh, flags.zsh }, .{ .fish, flags.fish },
    }) |entry| if (entry[1].len > 0) {
        const data = try readFile(ctx, entry[1], .unlimited);
        try files.append(ctx.arena, .{ .kind = entry[0], .data = data });
    };
    for ([_]struct { packages.File.Kind, []const []const u8 }{
        .{ .license, flags.license_file }, .{ .unit, flags.unit },
    }) |entry| for (entry[1]) |path| try files.append(ctx.arena, .{
        .kind = entry[0],
        .name = std.fs.path.basename(path),
        .data = try readFile(ctx, path, .unlimited),
    });
    build.files = files.items;

    const described: manifests.Package = .{
        .name = if (flags.name.len > 0) flags.name else std.fs.path.basename(ctx.args[0]),
        .version = std.mem.trimStart(u8, flags.version, "v"),
        .release = flags.revision,
        .description = flags.description,
        .homepage = flags.homepage,
        .license = flags.license,
        .maintainer = flags.maintainer,
    };
    const made = switch (flags.format) {
        .deb => packages.deb(ctx.arena, described, build),
        .rpm => packages.rpm(ctx.arena, described, build),
    };
    const bytes = made catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidName => ctx.fail("{s}: not a package name: lower-case letters, digits, " ++
            "and + . - only", .{described.name}),
        error.InvalidDependency => ctx.fail("--depends takes \"name\" or \"name >= 1.2\", with " ++
            "< <= = >= or >", .{}),
        error.InvalidCommand => ctx.fail("--update-command takes one line", .{}),
        else => ctx.fail("cannot make the package: {t}", .{err}),
    };
    // The version as given: GitHub renames an uploaded file whose name has a `~`.
    const path = if (flags.output.len > 0) flags.output else switch (flags.format) {
        .deb => try std.fmt.allocPrint(ctx.arena, "{s}_{s}-{d}_{s}.deb", .{
            described.name, described.version, described.release, manifests.debianArchName(arch),
        }),
        .rpm => try std.fmt.allocPrint(ctx.arena, "{s}-{s}-{d}.{t}.rpm", .{
            described.name, described.version, described.release, arch,
        }),
    };
    const written = sys.files.writeAtomic(ctx.io, std.Io.Dir.cwd(), path, bytes, .{});
    written catch |err| return ctx.fail("{s}: cannot write: {t}", .{ path, err });
    try ctx.out.print("{s}\n", .{path});
}

/// Every man page (`name.1`) directly in `path`.
fn addManPages(ctx: *cli.Context, files: *std.ArrayList(packages.File), path: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch |err|
        return ctx.fail("{s}: cannot open: {t}", .{ path, err });
    defer dir.close(ctx.io);
    const before = files.items.len;
    var entries = dir.iterate();
    while (entries.next(ctx.io) catch |err|
        return ctx.fail("{s}: cannot list: {t}", .{ path, err })) |entry|
    {
        const extension = std.fs.path.extension(entry.name);
        if (extension.len != 2 or !std.ascii.isDigit(extension[1])) continue;
        const name = try ctx.arena.dupe(u8, entry.name);
        const page = try std.fs.path.join(ctx.arena, &.{ path, name });
        const data = try readFile(ctx, page, .unlimited);
        try files.append(ctx.arena, .{ .kind = .man, .name = name, .data = data });
    }
    if (files.items.len == before) return ctx.fail("{s}: holds no man pages (name.1)", .{path});
}

const SbomFlags = struct {
    zon: []const u8 = "build.zig.zon",
    sums: []const u8 = "SHA256SUMS",
    license: []const u8 = "",
    homepage: []const u8 = "",
};
const sbom_flags = cli.flags(SbomFlags, field.Set(.{field.Spec(SbomFlags){ .fields = .{
    .zon = .{ .help = "The project's build.zig.zon" },
    .sums = .{ .help = "The checksum file listing the assets" },
    .license = .{ .help = "The project's license, an SPDX expression" },
    .homepage = .{ .help = "The project's home page" },
} }}), .{ .fields = .{
    .zon = .{ .value_name = "file" },
    .sums = .{ .value_name = "file" },
} });

const sbom = cli.command(.{
    .name = "sbom",
    .summary = "Write a software bill of materials",
    .description =
    \\Print a CycloneDX 1.6 JSON document for the release: the project's name and version,
    \\the dependencies build.zig.zon names, with their URLs and hashes, and the assets
    \\listed in --sums with their SHA-256. Dependencies of dependencies are not looked up,
    \\and the document says that they are unknown. Nothing is fetched.
    ,
    .flags = sbom_flags,
    .examples =
    \\termancy release sbom --sums dist/SHA256SUMS --license MIT > dist/app.cdx.json
    ,
    .run = runSbom,
});

fn runSbom(ctx: *cli.Context, flags: SbomFlags) !void {
    const source = try readFile(ctx, flags.zon, .limited(1 << 20));
    var diagnostic: cfg.Diagnostic = .{};
    const zon = cfg.zon.parse(ctx.arena, source, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return ctx.fail("{s}:{f}", .{ flags.zon, diagnostic }),
    };
    const sums = try readFile(ctx, flags.sums, .limited(1 << 20));
    var files: std.ArrayList(sys.sbom.File) = .empty;
    var lines: SumLines = .init(sums);
    while (lines.next()) |line| {
        // What an archive holds is no file of the release.
        if (std.mem.endsWith(u8, line.file, ".unpacked")) continue;
        try files.append(ctx.arena, .{ .name = line.file, .sha256 = line.hex });
    }
    sys.sbom.write(ctx.out, .{
        .name = textAt(zon, "name"),
        .version = textAt(zon, "version"),
        .license = flags.license,
        .homepage = flags.homepage,
        .dependencies = try dependenciesOf(ctx.arena, zon),
        .files = files.items,
    }) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.MissingName => return ctx.fail("{s} has no .name and .version", .{flags.zon}),
        error.InvalidChecksum => {
            return ctx.fail("{s}: not a list of SHA-256 checksums", .{flags.sums});
        },
        error.InvalidText => {
            return ctx.fail("{s}, {s}: a name is not UTF-8", .{ flags.zon, flags.sums });
        },
    };
}

/// The string at `key` of a table, or nothing.
fn textAt(value: cfg.Value, key: []const u8) []const u8 {
    if (value != .table) return "";
    const found = value.table.get(key) orelse return "";
    return if (found == .string) found.string else "";
}

fn dependenciesOf(arena: std.mem.Allocator, zon: cfg.Value) ![]const sys.sbom.Dependency {
    var list: std.ArrayList(sys.sbom.Dependency) = .empty;
    if (zon != .table) return &.{};
    const found = zon.table.get("dependencies") orelse return &.{};
    if (found != .table) return &.{};
    for (found.table.keys(), found.table.values()) |name, value| try list.append(arena, .{
        .name = name,
        .url = textAt(value, "url"),
        .hash = textAt(value, "hash"),
        .path = textAt(value, "path"),
    });
    return list.items;
}

/// The lines of a checksum file, as `sha256sum` writes it.
const SumLines = struct {
    lines: std.mem.TokenIterator(u8, .any),

    const Line = struct { hex: []const u8, file: []const u8 };

    fn init(sums: []const u8) SumLines {
        return .{ .lines = std.mem.tokenizeAny(u8, sums, "\r\n") };
    }

    fn next(it: *SumLines) ?Line {
        while (it.lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const hex = fields.next() orelse continue;
            const file = std.mem.trimStart(u8, fields.rest(), "*");
            if (file.len > 0) return .{ .hex = hex, .file = file };
        }
        return null;
    }
};

/// The assets of a checksum file whose names say which OS and CPU they are for.
fn assetsFrom(
    arena: std.mem.Allocator,
    sums: []const u8,
    url: []const u8,
    name: []const u8,
) ![]const manifests.Asset {
    var assets: std.ArrayList(manifests.Asset) = .empty;
    const base = std.mem.trimEnd(u8, url, "/");
    var lines: SumLines = .init(sums);
    while (lines.next()) |line| {
        const file = line.file;
        // Patches, the `.unpacked` lines for them, and .deb and .rpm packages are not what
        // these package managers install.
        if (update.isSidecar(file)) continue;
        const os, const arch = targetOf(file) orelse continue;
        const archive = update.packagingOf(file) != .bare;
        const path = if (!archive)
            file
        else if (os == .windows)
            try std.fmt.allocPrint(arena, "{s}.exe", .{name})
        else
            name;
        try assets.append(arena, .{
            .os = os,
            .arch = arch,
            .url = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, file }),
            .sha256 = line.hex,
            .path = path,
        });
    }
    return assets.items;
}

/// The OS and CPU an asset name spells, with the words `update.selectAsset` knows.
fn targetOf(file: []const u8) ?struct { manifests.Os, manifests.Arch } {
    var os: ?manifests.Os = null;
    var arch: ?manifests.Arch = null;
    var words = std.mem.tokenizeAny(u8, file, "-.");
    while (words.next()) |word| {
        for (update.Naming.default_os_names) |entry| for (entry.names) |spelling| {
            if (!std.ascii.eqlIgnoreCase(word, spelling)) continue;
            os = switch (entry.os) {
                .linux => .linux,
                .macos => .macos,
                .windows => .windows,
                else => os,
            };
        };
        for (update.Naming.default_arch_names) |entry| for (entry.names) |spelling| {
            if (!std.ascii.eqlIgnoreCase(word, spelling)) continue;
            arch = switch (entry.arch) {
                .x86_64 => .x86_64,
                .aarch64 => .aarch64,
                else => arch,
            };
        };
    }
    return .{ os orelse return null, arch orelse return null };
}

fn readFile(ctx: *cli.Context, path: []const u8, limit: std.Io.Limit) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, limit) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => ctx.fail("{s}: cannot read: {t}", .{ path, err }),
    };
}

fn writeBase64Line(w: *std.Io.Writer, bytes: []const u8) !void {
    try base64.Encoder.encodeWriter(w, bytes);
    try w.writeByte('\n');
}

const testing = std.testing;

fn termancy(args: []const []const u8, env: []const [2][]const u8) !cli.testing.Run {
    const app: cli.App = .{ .root = &@import("../main.zig").root, .completion_command = false };
    return cli.testing.run(app, args, .{ .env = env });
}

test "keygen, sign, verify: what sys.update accepts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const key = try std.fs.path.join(gpa, &.{ dir, "release.key" });
    defer gpa.free(key);
    const asset = try std.fs.path.join(gpa, &.{ dir, "app-linux-x86_64.tar.gz" });
    defer gpa.free(asset);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app-linux-x86_64.tar.gz", .data = "NEW" });

    const made = try termancy(&.{ "release", "keygen", key }, &.{});
    defer made.deinit();
    try testing.expectEqual(0, made.status);
    const public = std.mem.trimEnd(u8, made.out, "\n");
    const first_key = try tmp.dir.readFileAlloc(testing.io, "release.key", gpa, .unlimited);
    defer gpa.free(first_key);
    const again = try termancy(&.{ "release", "keygen", key }, &.{});
    defer again.deinit();
    try testing.expectEqual(1, again.status);
    // The key there is kept, and no temporary file is left beside it.
    const kept_key = try tmp.dir.readFileAlloc(testing.io, "release.key", gpa, .unlimited);
    defer gpa.free(kept_key);
    try testing.expectEqualStrings(first_key, kept_key);
    var listed = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer listed.close(testing.io);
    var entries = listed.iterate();
    var count: usize = 0;
    while (try entries.next(testing.io)) |_| count += 1;
    try testing.expectEqual(2, count); // The asset and the key.

    if (@hasDecl(std.Io.File.Permissions, "fromMode")) {
        try tmp.dir.setFilePermissions(testing.io, "release.key", .fromMode(0o644), .{});
        const open = try termancy(&.{ "release", "sign", "--key", key, asset }, &.{});
        defer open.deinit();
        try testing.expectEqual(1, open.status);
        try testing.expect(std.mem.find(u8, open.err, "others can read") != null);
        try tmp.dir.setFilePermissions(testing.io, "release.key", .fromMode(0o600), .{});
    }

    const signed = try termancy(&.{ "release", "sign", "--key", key, asset }, &.{});
    defer signed.deinit();
    try testing.expectEqual(0, signed.status);

    // The library's check accepts the signature.
    const sig_name = "app-linux-x86_64.tar.gz.sig";
    const signature = try tmp.dir.readFileAlloc(testing.io, sig_name, gpa, .unlimited);
    defer gpa.free(signature);
    var raw_key: [32]u8 = undefined;
    try base64.Decoder.decode(&raw_key, public);
    try update.verifySignature(raw_key, signature, "NEW");

    const verify_args = [_][]const u8{
        "release", "verify", "--public-key", public, asset,
    };
    const good = try termancy(&verify_args, &.{});
    defer good.deinit();
    try testing.expectEqual(0, good.status);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "app-linux-x86_64.tar.gz", .data = "EVIL" });
    const bad = try termancy(&verify_args, &.{});
    defer bad.deinit();
    try testing.expectEqual(1, bad.status);
    try testing.expect(std.mem.endsWith(u8, bad.out, ": BAD SIGNATURE\n"));

    // The key can come from the environment instead of a file.
    const secret = try tmp.dir.readFileAlloc(testing.io, "release.key", gpa, .unlimited);
    defer gpa.free(secret);
    const sign_args = [_][]const u8{ "release", "sign", asset };
    const from_env = try termancy(&sign_args, &.{.{ key_variable, secret }});
    defer from_env.deinit();
    try testing.expectEqual(0, from_env.status);
    const missing = try termancy(&sign_args, &.{});
    defer missing.deinit();
    try testing.expectEqual(2, missing.status);
}

test "assetsFrom reads OS, CPU, and the executable's path from names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sums =
        \\aaaa  termancy-linux-x86_64.tar.gz
        \\bbbb *termancy-windows-arm64.zip
        \\cccc  termancy-darwin-aarch64
        \\dddd  termancy-freebsd-x86_64.tar.gz
        \\eeee  SHA256SUMS.sig
        \\ffff  termancy-linux-x86_64.tar.gz.unpacked
        \\abcd  termancy-linux-x86_64.tar.gz.from-0.1.0.patch
        \\abce  termancy-amd64.deb
        \\abcf  termancy-linux-aarch64.rpm
        \\abd0  termancy.cdx.json
        \\
    ;
    const assets = try assetsFrom(arena.allocator(), sums, "https://dl/v1/", "termancy");
    try testing.expectEqual(3, assets.len);
    try testing.expectEqual(manifests.Os.linux, assets[0].os);
    try testing.expectEqualStrings("https://dl/v1/termancy-linux-x86_64.tar.gz", assets[0].url);
    try testing.expectEqualStrings("termancy", assets[0].path);
    try testing.expectEqual(manifests.Arch.aarch64, assets[1].arch);
    try testing.expectEqualStrings("termancy.exe", assets[1].path);
    try testing.expectEqualStrings("bbbb", assets[1].sha256);
    try testing.expectEqual(manifests.Os.macos, assets[2].os);
    try testing.expectEqualStrings("termancy-darwin-aarch64", assets[2].path);
}

test "what a release holds: an update takes the archive, whichever files lie beside it" {
    const names = [_][]const u8{
        "termancy-linux-x86_64.tar.gz",                  "termancy-linux-aarch64.tar.gz",
        "termancy-macos-x86_64.tar.gz",                  "termancy-macos-aarch64.tar.gz",
        "termancy-windows-x86_64.zip",                   "termancy-windows-aarch64.zip",
        "termancy-amd64.deb",                            "termancy-arm64.deb",
        "termancy-x86_64.rpm",                           "termancy-aarch64.rpm",
        "termancy-amd64.deb.sig",                        "termancy-x86_64.rpm.sig",
        "termancy.cdx.json",                             "termancy.cdx.json.sig",
        "termancy-linux-x86_64.tar.gz.sig",              "termancy.rb",
        "termancy.json",                                 "termancy.yaml",
        "termancy-linux-x86_64.tar.gz.from-0.1.0.patch", "SHA256SUMS",
    };
    var assets: [names.len]update.Asset = undefined;
    for (names, &assets) |name, *asset| asset.* = .{ .name = name, .url = name };
    const release: update.Release = .{
        .tag = "v0.2.0",
        .version = try sys.Version.parse("0.2.0"),
        .assets = &assets,
    };
    var at: usize = 0;
    for ([_]std.Target.Os.Tag{ .linux, .macos, .windows }) |os| {
        for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
            const found = try update.selectAsset(release, .{ .os = os, .arch = arch }, .{});
            try testing.expectEqualStrings(names[at], found.name);
            at += 1;
        }
    }
}

test "diff writes a patch that rebuilds the new file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const old_data = "the old executable, version one, and the rest of it that stays";
    const new_data = "the old executable, version two, and the rest of it that stays";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old", .data = old_data });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new", .data = new_data });
    const old = try std.fs.path.join(gpa, &.{ dir, "old" });
    defer gpa.free(old);
    const new = try std.fs.path.join(gpa, &.{ dir, "new" });
    defer gpa.free(new);
    const out = try std.fs.path.join(gpa, &.{ dir, "p.patch" });
    defer gpa.free(out);
    const made = try termancy(&.{ "release", "diff", old, new, "-o", out }, &.{});
    defer made.deinit();
    try testing.expectEqual(0, made.status);
    const patch = try tmp.dir.readFileAlloc(testing.io, "p.patch", gpa, .unlimited);
    defer gpa.free(patch);
    const rebuilt = try sys.delta.apply(gpa, old_data, patch, 1 << 20);
    defer gpa.free(rebuilt);
    try testing.expectEqualStrings(new_data, rebuilt);
}

test "package: a .deb and an .rpm from files, the CPU from the executable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var elf: [64]u8 = @splat(0);
    elf[0..6].* = "\x7fELF\x02\x01".*;
    elf[18] = 183;
    try tmp.dir.createDir(testing.io, "man", .default_dir);
    for ([_][2][]const u8{
        .{ "app", &elf },              .{ "app.bash", "complete app\n" },
        .{ "man/app.1", ".TH APP 1" }, .{ "man/README", "not a page" },
        .{ "LICENSE", "MIT" },         .{ "text", "no ELF" },
    }) |file| try tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    const path = struct {
        fn path(a: std.mem.Allocator, root: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(a, &.{ root, name });
        }
    }.path;
    const bash = try path(arena, dir, "app.bash");
    const common = [_][]const u8{
        "release",        "package",                       "--version", "v1.0.0-rc.1",
        "--description",  "An app",                        "--license", "MIT",
        "--homepage",     "https://x.test",                "--bash",    bash,
        "--maintainer",   "Ann <ann@example.com>",         "--man",     try path(arena, dir, "man"),
        "--license-file", try path(arena, dir, "LICENSE"),
    };
    const app = try path(arena, dir, "app");
    for ([_][]const u8{ "deb", "rpm" }) |format| {
        const out = try path(arena, dir, format);
        const made = try termancy(&common ++ .{ "-f", format, "-o", out, app }, &.{
            .{ "SOURCE_DATE_EPOCH", "1000000000" },
        });
        defer made.deinit();
        try testing.expectEqualStrings("", made.err);
        try testing.expectEqual(0, made.status);
    }
    const deb = try tmp.dir.readFileAlloc(testing.io, "deb", arena, .unlimited);
    try testing.expect(std.mem.startsWith(u8, deb, "!<arch>\ndebian-binary   1000000000"));
    const rpm = try tmp.dir.readFileAlloc(testing.io, "rpm", arena, .unlimited);
    try testing.expect(std.mem.indexOf(u8, rpm, "app(aarch-64)\x00") != null);

    const text = try termancy(&common ++ .{try path(arena, dir, "text")}, &.{});
    defer text.deinit();
    try testing.expectEqual(1, text.status);
}

test "manifest: another app says who and what it is; termancy's own words are not used" {
    const app: cli.App = .{ .root = &command };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "sums",
        .data = "abababababababababababababababababababababababababababababababab  brew-linux-x86_64.tar.gz\n",
    });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sums = buffer[0..try tmp.dir.realPathFile(testing.io, "sums", &buffer)];
    const args = [_][]const u8{
        "manifest",      "--name",     "brew",          "--version",     "1.0.0", "--url",
        "https://x.dev", "--sums",     sums,            "--description", "Brews", "--license",
        "MIT",           "--homepage", "https://x.dev", "--publisher",   "acme",
    };
    const whole = try cli.testing.run(app, &args, .{});
    defer whole.deinit();
    try testing.expectEqual(0, whole.status);
    try testing.expect(std.mem.indexOf(u8, whole.out, "93ams") == null);
    const lacking = try cli.testing.run(app, args[0 .. args.len - 2], .{});
    defer lacking.deinit();
    try testing.expectEqual(2, lacking.status);
    try testing.expect(std.mem.indexOf(u8, lacking.err, "--publisher is required for brew") != null);
}

test "sbom: what build.zig.zon and SHA256SUMS say" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig.zon", .data =
        \\.{
        \\    .name = .app,
        \\    .version = "1.2.0",
        \\    .fingerprint = 0xf524bbc7e6f3abf0,
        \\    .dependencies = .{
        \\        .zap = .{ .url = "git+https://x.test/zap#main", .hash = "1220ab", .lazy = true },
        \\        .local = .{ .path = "../local" },
        \\    },
        \\    .paths = .{"src"},
        \\}
    });
    const hex: []const u8 = &@as([64]u8, @splat('a'));
    const sums = try std.mem.concat(arena, u8, &.{
        hex, "  app.zip\n", hex, "  app.zip.unpacked\n",
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "SHA256SUMS", .data = sums });
    const made = try termancy(&.{
        "release", "sbom",
        "--zon",   try std.fs.path.join(arena, &.{ dir, "build.zig.zon" }),
        "--sums",  try std.fs.path.join(arena, &.{ dir, "SHA256SUMS" }),
    }, &.{});
    defer made.deinit();
    try testing.expectEqualStrings("", made.err);
    for ([_][]const u8{
        "\"name\": \"app\"", "\"1.2.0\"", "git+https://x.test/zap#main", "1220ab",
        "\"../local\"",      hex,         "\"name\": \"app.zip\"",
    }) |text| try testing.expect(std.mem.indexOf(u8, made.out, text) != null);
    try testing.expect(std.mem.indexOf(u8, made.out, "unpacked") == null);
}
