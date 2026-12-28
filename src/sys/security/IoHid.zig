//! A FIDO key through macOS's HID manager (IOKit): what `ctap.Hidraw` is on Linux.
//!
//! ```zig
//! var hid: ctap.IoHid = undefined;
//! try hid.open(io);
//! defer hid.close();
//! var channel: ctap.Channel = try .open(io, hid.device());
//! ```
//!
//! IOKit and CoreFoundation are loaded when a key is opened, so a program that never opens
//! one links nothing more, and needs no SDK to build. IOKit hands reports to a callback on
//! a run loop: `read` runs the calling thread's in a mode of its own, where nothing else the
//! program has put on that run loop is heard, and queues what comes. No thread is started.
//!
//! **This has never run against a key:** it was written on Linux from Apple's headers and
//! sources, in the order of calls Yubico's libfido2 makes. Its tests replace the frameworks
//! with fakes; one, on a Mac, looks up every symbol and lists the devices, opening none.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ctap = @import("ctap.zig");
const Report = ctap.Report;
const report_len = ctap.report_len;

const IoHid = @This();

io: Io,
api: Api,
found: Found,
key: Ref,
/// The name of the run loop mode `read` runs in.
mode: Ref,
/// Where IOKit puts each report before it calls `onReport`.
buffer: Report,
/// The reports that came and were not read yet, a ring.
queue: [queue_len]Report,
first: usize,
count: usize,
/// The key was unplugged, or sent more than `queue` holds.
failed: bool,

/// Above the 129 reports of CTAPHID's longest message, all of which one pass of the run
/// loop may deliver.
const queue_len = 256;
/// Of more keys than this, some are not seen.
const max_keys = 16;

pub const OpenError = error{
    /// Not macOS, or IOKit cannot be loaded.
    Unavailable,
    /// No FIDO key is plugged in.
    NoDevice,
    /// The system does not let this program open the key.
    AccessDenied,
    /// Another program has the key for itself.
    DeviceBusy,
    /// IOKit refused for another reason.
    OpenFailed,
};

/// Opens the first FIDO key plugged in. `hid` must stay where it is until `close`: IOKit
/// keeps pointers into it.
pub fn open(hid: *IoHid, io: Io) OpenError!void {
    return hid.openWith(io, Api.load() orelse return error.Unavailable);
}

fn openWith(hid: *IoHid, io: Io, api: Api) OpenError!void {
    const found: Found = try .init(&api);
    errdefer found.deinit(&api);
    var buffer: [max_keys]Ref = undefined;
    const keys = found.keys(&api, &buffer);
    if (keys.len == 0) return error.NoDevice;
    return hid.openOne(io, api, found, keys[0]);
}

/// Opens every FIDO key plugged in that will open, in `arena`, where they must stay until each
/// is closed. Fails as `open` does when none will.
pub fn openAll(arena: Allocator, io: Io) (OpenError || Allocator.Error)![]IoHid {
    return openAllWith(arena, io, Api.load() orelse return error.Unavailable);
}

fn openAllWith(arena: Allocator, io: Io, api: Api) (OpenError || Allocator.Error)![]IoHid {
    const found: Found = try .init(&api);
    defer found.deinit(&api);
    var buffer: [max_keys]Ref = undefined;
    const keys = found.keys(&api, &buffer);
    const all = try arena.alloc(IoHid, keys.len);
    var n: usize = 0;
    var failure: OpenError = error.NoDevice;
    for (keys) |key| {
        const own = found.retain(&api);
        if (all[n].openOne(io, api, own, key)) {
            n += 1;
        } else |err| {
            own.deinit(&api);
            failure = err;
        }
    }
    return if (n > 0) all[0..n] else failure;
}

/// Opens `key`, one of `found`, which is then for `close` to let go.
fn openOne(hid: *IoHid, io: Io, api: Api, found: Found, key: Ref) OpenError!void {
    const mode = api.CFStringCreateWithCString(null, "termancy.ctap", utf8) orelse
        return error.OpenFailed;
    errdefer api.CFRelease(mode);
    switch (@as(u32, @bitCast(api.IOHIDDeviceOpen(key, seize)))) {
        0 => {},
        // kIOReturnNotPrivileged, kIOReturnNotPermitted; kIOReturnExclusiveAccess.
        0xe00002c1, 0xe00002e2 => return error.AccessDenied,
        0xe00002c5 => return error.DeviceBusy,
        else => return error.OpenFailed,
    }
    hid.* = .{
        .io = io,
        .api = api,
        .found = found,
        .key = key,
        .mode = mode,
        .buffer = @splat(0),
        .queue = undefined,
        .first = 0,
        .count = 0,
        .failed = false,
    };
    // From here reports wait in IOKit's queue while no run loop runs.
    api.IOHIDDeviceRegisterInputReportCallback(key, &hid.buffer, report_len, onReport, hid);
    api.IOHIDDeviceRegisterRemovalCallback(key, onRemoval, hid);
}

pub fn close(hid: *IoHid) void {
    const api = &hid.api;
    api.IOHIDDeviceRegisterInputReportCallback(hid.key, &hid.buffer, report_len, null, hid);
    api.IOHIDDeviceRegisterRemovalCallback(hid.key, null, hid);
    _ = api.IOHIDDeviceClose(hid.key, seize);
    api.CFRelease(hid.mode);
    hid.found.deinit(api);
    hid.* = undefined;
}

pub fn device(hid: *IoHid) ctap.Device {
    return .{ .context = hid, .vtable = &.{ .write = write, .read = read } };
}

fn write(context: *anyopaque, report: *const Report) ctap.Device.Error!void {
    const hid: *IoHid = @ptrCast(@alignCast(context));
    if (hid.failed) return error.DeviceFailed;
    // The report ID is an argument, 0 for none, and not in the bytes as on Linux.
    if (hid.api.IOHIDDeviceSetReport(hid.key, report_type_output, 0, report, report_len) != 0) {
        return error.DeviceFailed;
    }
}

fn read(context: *anyopaque, report: *Report, timeout_ms: u32) ctap.Device.Error!void {
    const hid: *IoHid = @ptrCast(@alignCast(context));
    const start: Io.Timestamp = .now(hid.io, .awake);
    while (true) {
        if (hid.count > 0) {
            report.* = hid.queue[hid.first];
            hid.first = (hid.first + 1) % queue_len;
            hid.count -= 1;
            return;
        }
        if (hid.failed) return error.DeviceFailed;
        const waited = start.untilNow(hid.io, .awake).toMilliseconds();
        if (waited >= timeout_ms) return error.Timeout;
        try hid.io.checkCancel();
        const left: u32 = @intCast(timeout_ms - waited);
        hid.runLoop(@min(left, ctap.cancel_poll_ms));
    }
}

/// Lets IOKit call back for up to `ms`, on this thread, returning after the first event.
/// The key is on the run loop only meanwhile, as the next read may be on another thread.
fn runLoop(hid: *IoHid, ms: u32) void {
    const api = &hid.api;
    const loop = api.CFRunLoopGetCurrent();
    api.IOHIDDeviceScheduleWithRunLoop(hid.key, loop, hid.mode);
    defer api.IOHIDDeviceUnscheduleFromRunLoop(hid.key, loop, hid.mode);
    const seconds = @as(f64, @floatFromInt(ms)) / 1000;
    // Nothing on the run loop to wait for: without this, `read` would spin.
    if (api.CFRunLoopRunInMode(hid.mode, seconds, 1) == run_finished) hid.failed = true;
}

fn onReport(
    context: ?*anyopaque,
    result: IOReturn,
    _: ?*anyopaque,
    kind: c_uint,
    _: u32,
    bytes: [*]u8,
    len: CFIndex,
) callconv(.c) void {
    const hid: *IoHid = @ptrCast(@alignCast(context.?));
    if (result != 0 or kind != report_type_input or len != report_len) return;
    if (hid.count == queue_len) {
        hid.failed = true;
        return;
    }
    hid.queue[(hid.first + hid.count) % queue_len] = bytes[0..report_len].*;
    hid.count += 1;
}

fn onRemoval(context: ?*anyopaque, _: IOReturn, _: ?*anyopaque) callconv(.c) void {
    const hid: *IoHid = @ptrCast(@alignCast(context.?));
    hid.failed = true;
}

/// The HID devices of the machine. Kept while a key is open, whose reference is theirs.
const Found = struct {
    manager: Ref,
    devices: Ref,

    /// Lists them, opening none: `IOHIDManagerOpen` would open them all.
    fn init(api: *const Api) OpenError!Found {
        const manager = api.IOHIDManagerCreate(null, 0) orelse return error.Unavailable;
        errdefer api.CFRelease(manager);
        api.IOHIDManagerSetDeviceMatching(manager, null);
        // Null when there are none.
        const devices = api.IOHIDManagerCopyDevices(manager) orelse return error.NoDevice;
        return .{ .manager = manager, .devices = devices };
    }

    fn deinit(found: Found, api: *const Api) void {
        api.CFRelease(found.devices);
        api.CFRelease(found.manager);
    }

    fn retain(found: Found, api: *const Api) Found {
        return .{
            .manager = api.CFRetain(found.manager),
            .devices = api.CFRetain(found.devices),
        };
    }

    /// The FIDO keys among them, in `buffer`.
    fn keys(found: Found, api: *const Api, buffer: *[max_keys]Ref) []Ref {
        const page = api.CFStringCreateWithCString(null, "PrimaryUsagePage", utf8) orelse
            return &.{};
        defer api.CFRelease(page);
        var search: Search = .{ .api = api, .page = page, .keys = .initBuffer(buffer) };
        api.CFSetApplyFunction(found.devices, Search.visit, &search);
        return search.keys.items;
    }

    const Search = struct {
        api: *const Api,
        /// `kIOHIDPrimaryUsagePageKey`
        page: Ref,
        keys: std.ArrayList(Ref),

        fn visit(value: ?*const anyopaque, context: ?*anyopaque) callconv(.c) void {
            const search: *Search = @ptrCast(@alignCast(context.?));
            const candidate: Ref = @constCast(value orelse return);
            // A property, and not `IOHIDDeviceConformsTo`, which connects to each device
            // and so has macOS ask the user to let the program watch the keyboard.
            const api = search.api;
            const value_ref = api.IOHIDDeviceGetProperty(candidate, search.page) orelse return;
            if (api.CFGetTypeID(value_ref) != api.CFNumberGetTypeID()) return;
            var page: i32 = 0;
            if (api.CFNumberGetValue(value_ref, number_sint32, &page) == 0) return;
            // FIDO's, as in `ctap.isFido`.
            if (page == 0xf1d0) search.keys.appendBounded(candidate) catch {};
        }
    };
};

// -- IOKit and CoreFoundation, from Apple's headers ---------------------------------------

/// A `CFTypeRef`, `IOHIDDeviceRef`, and so on.
const Ref = *anyopaque;
/// `signed long`
const CFIndex = isize;
/// `kern_return_t`
const IOReturn = c_int;
/// `IOOptionBits`: `kIOHIDOptionsTypeSeizeDevice`, so no other program's requests mix with
/// ours. Unlike a keyboard, a key needs no privilege for it.
const seize: u32 = 1;
/// `kIOHIDReportTypeInput` and `kIOHIDReportTypeOutput`
const report_type_input: c_uint = 0;
const report_type_output: c_uint = 1;
/// `kCFRunLoopRunFinished`
const run_finished: i32 = 1;
/// `kCFNumberSInt32Type`
const number_sint32: CFIndex = 3;
/// `kCFStringEncodingUTF8`
const utf8: u32 = 0x08000100;

const ReportCallback = *const fn (
    context: ?*anyopaque,
    result: IOReturn,
    sender: ?*anyopaque,
    kind: c_uint,
    report_id: u32,
    report: [*]u8,
    len: CFIndex,
) callconv(.c) void;
const Callback = *const fn (
    context: ?*anyopaque,
    result: IOReturn,
    sender: ?*anyopaque,
) callconv(.c) void;
const SetApplier = *const fn (value: ?*const anyopaque, context: ?*anyopaque) callconv(.c) void;

/// The functions used, each field named as its symbol. `Boolean` is `unsigned char`.
const Api = struct {
    // CFBase.h, CFNumber.h, CFString.h, CFSet.h, CFRunLoop.h; `CFTypeID` is `unsigned long`.
    CFRelease: *const fn (object: Ref) callconv(.c) void,
    CFRetain: *const fn (object: Ref) callconv(.c) Ref,
    CFGetTypeID: *const fn (object: Ref) callconv(.c) usize,
    CFNumberGetTypeID: *const fn () callconv(.c) usize,
    CFNumberGetValue: *const fn (number: Ref, kind: CFIndex, value: *i32) callconv(.c) u8,
    CFStringCreateWithCString: *const fn (
        allocator: ?Ref,
        text: [*:0]const u8,
        encoding: u32,
    ) callconv(.c) ?Ref,
    CFSetApplyFunction: *const fn (
        set: Ref,
        applier: SetApplier,
        context: ?*anyopaque,
    ) callconv(.c) void,
    CFRunLoopGetCurrent: *const fn () callconv(.c) Ref,
    CFRunLoopRunInMode: *const fn (
        mode: Ref,
        seconds: f64,
        return_after_source_handled: u8,
    ) callconv(.c) i32,
    // IOHIDManager.h
    IOHIDManagerCreate: *const fn (allocator: ?Ref, options: u32) callconv(.c) ?Ref,
    IOHIDManagerSetDeviceMatching: *const fn (manager: Ref, matching: ?Ref) callconv(.c) void,
    IOHIDManagerCopyDevices: *const fn (manager: Ref) callconv(.c) ?Ref,
    // IOHIDDevice.h
    IOHIDDeviceGetProperty: *const fn (device: Ref, key: Ref) callconv(.c) ?Ref,
    IOHIDDeviceOpen: *const fn (device: Ref, options: u32) callconv(.c) IOReturn,
    IOHIDDeviceClose: *const fn (device: Ref, options: u32) callconv(.c) IOReturn,
    IOHIDDeviceSetReport: *const fn (
        device: Ref,
        kind: c_uint,
        report_id: CFIndex,
        report: [*]const u8,
        len: CFIndex,
    ) callconv(.c) IOReturn,
    IOHIDDeviceRegisterInputReportCallback: *const fn (
        device: Ref,
        report: [*]u8,
        len: CFIndex,
        callback: ?ReportCallback,
        context: ?*anyopaque,
    ) callconv(.c) void,
    IOHIDDeviceRegisterRemovalCallback: *const fn (
        device: Ref,
        callback: ?Callback,
        context: ?*anyopaque,
    ) callconv(.c) void,
    IOHIDDeviceScheduleWithRunLoop: *const fn (
        device: Ref,
        loop: Ref,
        mode: Ref,
    ) callconv(.c) void,
    IOHIDDeviceUnscheduleFromRunLoop: *const fn (
        device: Ref,
        loop: Ref,
        mode: Ref,
    ) callconv(.c) void,

    /// Null where there is no IOKit. The frameworks stay loaded, as they cannot be unloaded.
    fn load() ?Api {
        if (comptime builtin.os.tag != .macos) return null;
        const frameworks = "/System/Library/Frameworks/";
        var cf = std.DynLib.open(frameworks ++ "CoreFoundation.framework/CoreFoundation") catch
            return null;
        var iokit = std.DynLib.open(frameworks ++ "IOKit.framework/IOKit") catch return null;
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            const library = if (comptime std.mem.startsWith(u8, name, "CF")) &cf else &iokit;
            @field(api, name) = library.lookup(@FieldType(Api, name), name) orelse return null;
        }
        return api;
    }
};

// Tests: fakes in the frameworks' place.

const testing = std.testing;

/// A key, and the frameworks around it. Every reference they hand out points to it.
const Fake = struct {
    /// What each pass of the run loop delivers, from the front.
    pending: []const []const u8 = &.{},
    /// Reports a pass delivers at most.
    burst: usize = 1,
    /// A pass with nothing left to deliver unplugs the key, or finds the run loop empty.
    then: enum { quiet, unplug, finish } = .quiet,
    open_result: u32 = 0,
    devices: bool = true,
    /// The device's primary usage page; null when it does not say.
    page: ?i32 = 0xf1d0,
    /// Answers CTAPHID_INIT.
    answers: bool = false,
    /// Another device beside it.
    next: ?*Fake = null,
    reply: [report_len]u8 = undefined,

    // What the code under test did.
    references: usize = 0,
    opened: bool = false,
    scheduled: bool = false,
    buffer: ?[*]u8 = null,
    on_report: ?ReportCallback = null,
    on_removal: ?Callback = null,
    context: ?*anyopaque = null,
    sent: Report = @splat(0),

    /// The key `IOHIDManagerCreate` and the like, which take no reference, are about.
    var current: *Fake = undefined;

    fn of(ref: Ref) *Fake {
        return @ptrCast(@alignCast(ref));
    }

    fn retained() Ref {
        current.references += 1;
        return current;
    }

    fn release(ref: Ref) callconv(.c) void {
        of(ref).references -= 1;
    }
    fn retain(ref: Ref) callconv(.c) Ref {
        of(ref).references += 1;
        return ref;
    }
    fn string(_: ?Ref, _: [*:0]const u8, _: u32) callconv(.c) ?Ref {
        return retained();
    }
    fn apply(set: Ref, applier: SetApplier, context: ?*anyopaque) callconv(.c) void {
        var each: ?*Fake = of(set);
        while (each) |d| : (each = d.next) applier(d, context);
    }
    fn currentLoop() callconv(.c) Ref {
        return current;
    }
    fn create(_: ?Ref, _: u32) callconv(.c) ?Ref {
        return retained();
    }
    fn setMatching(_: Ref, _: ?Ref) callconv(.c) void {}
    fn copyDevices(_: Ref) callconv(.c) ?Ref {
        return if (current.devices) retained() else null;
    }
    fn property(ref: Ref, _: Ref) callconv(.c) ?Ref {
        return if (of(ref).page == null) null else ref;
    }
    fn typeOf(_: Ref) callconv(.c) usize {
        return 22;
    }
    fn numberType() callconv(.c) usize {
        return 22;
    }
    fn number(ref: Ref, kind: CFIndex, value: *i32) callconv(.c) u8 {
        std.debug.assert(kind == 3);
        value.* = of(ref).page.?;
        return 1;
    }
    fn openKey(ref: Ref, _: u32) callconv(.c) IOReturn {
        of(ref).opened = of(ref).open_result == 0;
        return @bitCast(of(ref).open_result);
    }
    fn closeKey(ref: Ref, _: u32) callconv(.c) IOReturn {
        of(ref).opened = false;
        return 0;
    }
    fn registerReport(
        ref: Ref,
        buffer: [*]u8,
        _: CFIndex,
        callback: ?ReportCallback,
        context: ?*anyopaque,
    ) callconv(.c) void {
        const fake = of(ref);
        fake.buffer = buffer;
        fake.on_report = callback;
        fake.context = context;
    }
    fn registerRemoval(ref: Ref, callback: ?Callback, _: ?*anyopaque) callconv(.c) void {
        of(ref).on_removal = callback;
    }
    fn schedule(ref: Ref, _: Ref, _: Ref) callconv(.c) void {
        of(ref).scheduled = true;
    }
    fn unschedule(ref: Ref, _: Ref, _: Ref) callconv(.c) void {
        of(ref).scheduled = false;
    }

    fn setReport(
        ref: Ref,
        kind: c_uint,
        id: CFIndex,
        report: [*]const u8,
        len: CFIndex,
    ) callconv(.c) IOReturn {
        const fake = of(ref);
        if (!fake.opened or kind != 1 or id != 0 or len != report_len) return -1;
        fake.sent = report[0..report_len].*;
        if (fake.answers) {
            // The broadcast channel, INIT, 17 bytes: the nonce, a channel, the version.
            fake.reply = fake.sent;
            fake.reply[6] = 17;
            fake.reply[15..][0..9].* = .{ 1, 2, 3, 4, 2, 0, 0, 0, 4 };
        }
        return 0;
    }

    fn deliver(fake: *Fake, bytes: []const u8) void {
        @memcpy(fake.buffer.?[0..bytes.len], bytes);
        fake.on_report.?(fake.context, 0, null, 0, 0, fake.buffer.?, @intCast(bytes.len));
    }

    fn run(mode: Ref, seconds: f64, _: u8) callconv(.c) i32 {
        const fake = of(mode);
        std.debug.assert(fake.scheduled and seconds > 0 and seconds <= 0.1);
        if (fake.answers) {
            fake.answers = false;
            fake.deliver(&fake.reply);
            return 4;
        }
        if (fake.pending.len == 0) switch (fake.then) {
            .quiet => return 3,
            .finish => return run_finished,
            .unplug => {
                fake.on_removal.?(fake.context, 0, null);
                return 4;
            },
        };
        const n = @min(fake.burst, fake.pending.len);
        for (fake.pending[0..n]) |bytes| fake.deliver(bytes);
        fake.pending = fake.pending[n..];
        return 4;
    }

    const api: Api = .{
        .CFRelease = release,
        .CFRetain = retain,
        .CFStringCreateWithCString = string,
        .CFSetApplyFunction = apply,
        .CFRunLoopGetCurrent = currentLoop,
        .CFRunLoopRunInMode = run,
        .IOHIDManagerCreate = create,
        .IOHIDManagerSetDeviceMatching = setMatching,
        .IOHIDManagerCopyDevices = copyDevices,
        .IOHIDDeviceGetProperty = property,
        .CFGetTypeID = typeOf,
        .CFNumberGetTypeID = numberType,
        .CFNumberGetValue = number,
        .IOHIDDeviceOpen = openKey,
        .IOHIDDeviceClose = closeKey,
        .IOHIDDeviceSetReport = setReport,
        .IOHIDDeviceRegisterInputReportCallback = registerReport,
        .IOHIDDeviceRegisterRemovalCallback = registerRemoval,
        .IOHIDDeviceScheduleWithRunLoop = schedule,
        .IOHIDDeviceUnscheduleFromRunLoop = unschedule,
    };

    fn open(fake: *Fake, hid: *IoHid) OpenError!void {
        current = fake;
        return hid.openWith(testing.io, api);
    }
};

test "a channel opens over it, and closing lets everything go" {
    var fake: Fake = .{ .answers = true };
    var hid: IoHid = undefined;
    try fake.open(&hid);
    const channel: ctap.Channel = try .open(testing.io, hid.device());
    try testing.expectEqual(0x01020304, channel.cid);
    try testing.expect(!fake.scheduled);
    hid.close();
    try testing.expect(!fake.opened and fake.on_report == null and fake.on_removal == null);
    try testing.expectEqual(0, fake.references);
}

test "a key that does not open leaves nothing behind" {
    const Case = struct { Fake, OpenError };
    for ([_]Case{
        .{ .{ .devices = false }, error.NoDevice },
        .{ .{ .page = 1 }, error.NoDevice }, // a keyboard
        .{ .{ .page = null }, error.NoDevice },
        .{ .{ .open_result = 0xe00002e2 }, error.AccessDenied },
        .{ .{ .open_result = 0xe00002c5 }, error.DeviceBusy },
        .{ .{ .open_result = 0xe00002bc }, error.OpenFailed },
    }) |case| {
        var fake, const expected = case;
        var hid: IoHid = undefined;
        try testing.expectError(expected, fake.open(&hid));
        try testing.expectEqual(0, fake.references);
    }
}

test "every key that opens is opened, and each closes alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var last: Fake = .{};
    var refused: Fake = .{ .open_result = 0xe00002c5, .next = &last };
    var keyboard: Fake = .{ .page = 1, .next = &refused };
    var first: Fake = .{ .next = &keyboard };
    Fake.current = &first;
    const all = try openAllWith(arena.allocator(), testing.io, Fake.api);
    try testing.expectEqual(2, all.len);
    all[0].close();
    try testing.expect(!first.opened and last.opened and first.references > 0);
    all[1].close();
    try testing.expect(!last.opened and !keyboard.opened);
    try testing.expectEqual(0, first.references);

    Fake.current = &refused;
    refused.next = null;
    const none = openAllWith(arena.allocator(), testing.io, Fake.api);
    try testing.expectError(error.DeviceBusy, none);
    refused.page = 1;
    const no_key = openAllWith(arena.allocator(), testing.io, Fake.api);
    try testing.expectError(error.NoDevice, no_key);
    try testing.expectEqual(0, refused.references);
}

test "read: reports in order, whole ones only, then a timeout" {
    const first: Report = @splat(1);
    const second: Report = @splat(2);
    const third: Report = @splat(3);
    var fake: Fake = .{ .pending = &.{ &first, "short", &second, &third }, .burst = 3 };
    var hid: IoHid = undefined;
    try fake.open(&hid);
    defer hid.close();
    const key = hid.device();
    var got: Report = undefined;
    for ([_]*const Report{ &first, &second, &third }) |want| {
        try key.read(&got, 1000);
        try testing.expectEqualSlices(u8, want, &got);
    }
    try testing.expectError(error.Timeout, key.read(&got, 5));
}

test "read: a key that goes away, after what it had sent" {
    for ([_]@FieldType(Fake, "then"){ .unplug, .finish }) |then| {
        var fake: Fake = .{ .pending = &.{&@as(Report, @splat(1))}, .then = then };
        var hid: IoHid = undefined;
        try fake.open(&hid);
        defer hid.close();
        const key = hid.device();
        var got: Report = undefined;
        try key.read(&got, 1000);
        try testing.expectError(error.DeviceFailed, key.read(&got, 1000));
        try testing.expectError(error.DeviceFailed, key.write(&got));
    }
}

test "read: more reports at once than the queue holds are a failure, not a loss" {
    const report: Report = @splat(1);
    const many: [queue_len + 1][]const u8 = @splat(&report);
    var fake: Fake = .{ .pending = &many, .burst = many.len };
    var hid: IoHid = undefined;
    try fake.open(&hid);
    defer hid.close();
    var got: Report = undefined;
    for (0..queue_len) |_| try hid.device().read(&got, 1000);
    try testing.expectError(error.DeviceFailed, hid.device().read(&got, 1000));
}

test "read ends when its task is canceled" {
    var fake: Fake = .{};
    var hid: IoHid = undefined;
    try fake.open(&hid);
    defer hid.close();
    var got: Report = undefined;
    var task = testing.io.concurrent(ctap.Device.read, .{ hid.device(), &got, 60_000 }) catch
        return error.SkipZigTest;
    try testing.expectError(error.Canceled, task.cancel(testing.io));
}

test "macOS has every symbol, and lists its HID devices" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const api = Api.load() orelse return error.TestUnexpectedResult;
    // No device is opened, a key that happens to be plugged in included.
    const found = Found.init(&api) catch return;
    defer found.deinit(&api);
    var buffer: [max_keys]Ref = undefined;
    _ = found.keys(&api, &buffer);
}
