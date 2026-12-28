# `sys`: System

The files, processes, and services of a command-line program: where its files go, running other
programs and stopping them whole, and changing files without losing them.

```zig
const result = try sys.process.capture(gpa, io, &.{ "git", "rev-parse", "HEAD" }, .{});
defer result.deinit(gpa);
if (!result.success()) return ctx.fail("not a git repository", .{});
```

- **`dirs`**: XDG, macOS, and Windows known folders
- **`exe`**: where the program itself is
- **`listen`**: a TCP port that no other program has, on every OS: std shares a taken one in
  silence on Windows. `listenEverywhere`: on every address, IPv4 and IPv6, or IPv4 alone where
  there is no other
- **`env`**: CI detection, `DO_NOT_TRACK`, elevation
- **`process`**: capture, stream, `which`, `$EDITOR`, open a URL; a canceled or timed-out child
  gets `SIGTERM`, then `SIGKILL` after two seconds, and with `Options.reach = .tree`, or as a
  `Tree` of your own (`spawn`, `wait`, `stop`, `stopWithin` a time of your own, `endWithin` if it
  does not end by itself, `hangUp`, `endWithParent` for Windows, where a job outlives its maker
  unless asked), so does what it started: a process group on POSIX, a job object on Windows (ended
  at once). A group of its own cuts a child off from the terminal (Ctrl-C, password prompts at
  `/dev/tty`), so `.tree` is not the default
- **`signal`**: Ctrl-C as a flag, exit 130
- **`files`**:
  - atomic writes, `create` (never over a file that exists), lock files, a 0600 state store
  - `readPrivate`, which refuses a secret of yours that others can read
  - `replace` for a file of the user's (through a link, its permissions kept) and `hold` against
    another program changing it meanwhile
  - `Replacing`, the same for contents written bit by bit
  - `TempDir`, a directory only you can enter, removed with all that is in it
- **`Cache`**:
  - values kept between runs under keys, one file each in the directory given: `get` with how old
    they may be, `put`, `remove`, `clear`. Written atomically and shared by processes without locks
  - a damaged entry is not found
  - the oldest go once all are over `max_bytes`
  - a stale one can still be had while one caller, told by `Entry.refresh`, replaces it
    ([cookbook](../cookbook.md#fast-completion-of-slow-values))
- **`daemon`**: a background process of your own, with a PID file
- **`service`**: a per-user background service: systemd user unit, launchd agent, or Windows logon
  task (a `.cmd` script for its variables and log, started without a console window); written, started, stopped, queried,
  removed without administrator rights. With `Service.schedule`, a program run at times instead
  ([below](#schedules))
- **`proctitle`**: hide secret arguments from `ps`, Task Manager included
- **`dynlib`**: hot reload
- **`retry`**: `Backoff`: a loop of your own asks it, after each failure, whether to try again, and
  it waits: exponential with full jitter (an injectable random source), a longest wait, an overall
  deadline, a predicate for the errors worth retrying, a server's own delay honored up to a cap;
  `error.Canceled` is never retried. `retryAfter` reads a `Retry-After` header, seconds or a date.
  `Backoff.next` is the decision alone, without a clock or a sleep
- **`walk`**:
  - `Walker.next`: what is under a directory as git sees it, without `.git` and what is ignored:
    nested `.gitignore` files, those above the start up to the repository's root, `info/exclude`
    (of worktrees and submodules too), on request the user's global file and more ignore files such
    as `.ignore`
  - patterns of your own in `exclude`, before those of any file: `.{ .exclude =
    &.{"node_modules/"} }`
  - hidden files, kinds, depth, `skip`, and following symbolic links without going round are
    options
  - a directory that cannot be read is an entry with a `problem`. No threads. The index is not
    read, so a tracked file that is ignored is left out. With `gitignore` its own module
    (`src/walk`), which `.watch` of `cli` uses too
- **`gitignore`**: the patterns alone: `Rules.parse`, `Rules.ignores(path, kind, .{})`,
  `wildmatch`; checked against git itself, no exponential backtracking
- **`watch`**: wait until one of a set of files changes, or a timeout passes: inotify, kqueue, or
  Windows change notifications on each file's directory (so a rename over the file is seen;
  `"src/."` is what is made and removed in `src`), polling on WASI, network file systems, or when
  the kernel refuses; cancelable through `Io`. Its own module (`src/watch`), which `cfg.Watch`,
  `.watch` of `cli`, and `tui.sources.follow` use too. `watch.Tree` watches whole directories,
  subdirectories made later included, without what git ignores, what starts with a dot, and what
  you name:

  ```zig
  var tree: sys.watch.Tree = try .init(io, gpa, &.{ "src", "build.zig" }, .{
      .ignore = .{ .exclude = &.{ "node_modules/", "/dist/" }, .hidden = false },
  });
  defer tree.deinit(io);
  while (true) {
      if (try tree.wait(io, .fromSeconds(60))) try rebuild(); // `.zero` looks without waiting
  }
  ```

  It says that something changed, not what, and only when contents did: saving a file as it was
  is no change. A burst of writes is one change

## Schedules

```zig
const backup: sys.service.Service = .{
    .name = "backup",
    .description = "Nightly backup",
    .program = "/usr/bin/restic",
    .args = &.{ "backup", "/home/ann/work" },
    .schedule = .of("mon-fri 03:00"), // a mistake does not compile
};
try manager.install(backup);
const runs = try manager.runs("backup"); // next, last, exit
try manager.start("backup"); // now, once
```

A `Schedule` is `every 15m` (a divisor of 60), `every 6h` (a divisor of 24), or a time on
some days: `03:00`, `mon 09:30`, `mon-fri,sun 18:00`. That is what systemd timers
(`OnCalendar`), launchd (`StartCalendarInterval`), and Task Scheduler (triggers in the task's
XML) can all keep exactly, on the wall clock: `every 15m` is :00, :15, :30, :45, whenever it was
installed. Text a user typed goes through `Schedule.parse`, where `every 7m` is
`error.UnsupportedSchedule`. `termancy service schedule` does this for any command.

The systems differ in what happens around a run:

| | systemd | launchd | Task Scheduler |
|---|---|---|---|
| Runs while | you are logged in, or always after `loginctl enable-linger` | you are logged in | you are logged in |
| Missed: off, or logged out | run once at the next login | skipped (not documented) | run once when it can be, about ten minutes later |
| Missed: asleep | run once on waking | run once on waking | run once after waking, as above |
| Due while still running | skipped | skipped | skipped |
| Time zone | the system's | the system's | the system's |
| An hour that daylight saving skips | skipped: a daily 02:30 does not run that day | not documented | not documented |
| An hour that comes twice | run the first time only, so `every 15m` pauses for an hour | not documented | not documented |
| `runs` knows | next, last, exit status | the last exit status | next, last, exit status |

So: do not schedule what must run every day between 01:00 and 03:00 (where most clocks change), and have the program
itself notice a run that was missed or came twice when that matters. Nothing is restarted when
it fails; the next run is the next try. A job does not get the shell's environment, only
`Service.environment`.
