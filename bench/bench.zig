// SPDX-License-Identifier: BSD-2-Clause

//! What a choice in Settings costs, timed: `settings.ini` read, written out
//! whole, and one key changed in it as the shell changes one; and the
//! installed apps matched as a name is typed, and sorted as the list shows
//! them.
//!
//!   zig build bench                              timings, printed
//!   zig build bench -- --out settings.json       and written as fluxion-bench-v1
//!   zig build bench -- --only apps               the cases whose name has this in it
//!   zig build bench -- --rounds 15               more rounds (9 by default)
//!
//! The file and the apps are made by this program from a fixed seed, so
//! every run reads the same. Each round repeats the operation until it has
//! taken at least 30 ms; the median and the 95th percentile of the rounds
//! are kept, per operation.

const std = @import("std");
const builtin = @import("builtin");
const Store = @import("settings_store");
const apps = @import("settings_apps");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const lib_name = "settings";

const app_count = 300;

/// What a person types into the search box, a letter at a time.
const typed = [_][]const u8{ "t", "te", "tex", "text", "text ", "text e", "text ed", "text edi" };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_path: ?[]const u8 = null;
    var rounds: usize = 9;
    var only: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, a, "--out")) {
            out_path = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--only")) {
            only = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--rounds")) {
            rounds = try std.fmt.parseInt(usize, value, 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--quick")) {
            rounds = 5;
        } else {
            std.debug.print("unknown argument: {s}\n", .{a});
            return error.BadArgument;
        }
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    var prng = std.Random.DefaultPrng.init(0x5eed_5e77);
    const random = prng.random();

    // The file as Settings writes it, with the keys the shell adds after.
    var store: Store = .{ .mode = .light, .accent = 0xFFC42B1C, .night_light = true, .night_light_kelvin = 3800, .screen_off_minutes = 15 };
    store.setWallpaper("/usr/share/backgrounds/fluxion/default/aurora-over-the-lake-3840x2160.jpg");
    var format_buffer: [8192]u8 = undefined;
    var text: []const u8 = try arena.dupe(u8, try store.format(&format_buffer));
    const extra_keys = [_][3][]const u8{
        .{ "keyboard", "layouts", "hu,us,de" },
        .{ "shortcuts", "screenshot", "Super+Shift+S" },
        .{ "shortcuts", "terminal", "Super+Return" },
        .{ "shortcuts", "lock", "Super+L" },
        .{ "mouse", "speed", "0.35" },
        .{ "touchpad", "tap_to_click", "true" },
        .{ "storage", "sense", "true" },
        .{ "clipboard", "history", "true" },
    };
    for (extra_keys) |k| {
        var rewrite_buffer: [8192]u8 = undefined;
        text = try arena.dupe(u8, try Store.rewrite(&rewrite_buffer, text, k[0], k[1], k[2]));
    }

    const app_list = try makeApps(arena, random);
    var typed_bytes: u64 = 0;
    for (typed) |q| typed_bytes += q.len;

    var h: Harness = .{ .gpa = gpa, .io = io, .arena = arena, .out = out, .rounds = rounds, .only = only };
    try h.header();

    try h.run("store-parse-settings-ini", text.len, 1, parse, .{text});
    try h.run("store-format-settings-ini", text.len, 1, format, .{&store});
    try h.run("store-rewrite-one-key", text.len, 1, rewrite, .{text});
    try h.run(std.fmt.comptimePrint("apps-fuzzy-{d}-typed-{d}-letters", .{ app_count, typed.len }), 0, app_count * typed.len, search, .{app_list});
    try h.run(std.fmt.comptimePrint("apps-sort-{d}-by-name", .{app_count}), 0, app_count, sortApps, .{ app_list, try arena.alloc(apps.App, app_list.len) });

    try out.print("\nsettings.ini: {d} bytes; {d} apps\n", .{ text.len, app_list.len });

    if (out_path) |path| try h.writeJson(path);
}

// -------------------------------------------------------------------------
// The operations
// -------------------------------------------------------------------------

fn parse(text: []const u8) !void {
    var store: Store = .{};
    store.parse(text);
    std.mem.doNotOptimizeAway(&store);
}

fn format(store: *const Store) !void {
    var buffer: [8192]u8 = undefined;
    const text = try store.format(&buffer);
    std.mem.doNotOptimizeAway(text.len);
}

fn rewrite(text: []const u8) !void {
    var buffer: [8192]u8 = undefined;
    const changed = try Store.rewrite(&buffer, text, "display", "night_light", "false");
    std.mem.doNotOptimizeAway(changed.len);
}

/// Every app's name matched against what has been typed so far, letter by
/// letter, as the list narrows while a name is typed: `fuzzy`, the match
/// `score` falls back to when no word of the name starts with the query.
/// (`score` itself calls `std.ascii.indexOfIgnoreCase`, which Zig 0.17 no
/// longer has.)
fn search(list: []const apps.App) !void {
    var shown: usize = 0;
    for (typed) |query| {
        for (list) |*app| shown += @intFromBool(apps.fuzzy(app.name, query) != null);
    }
    std.mem.doNotOptimizeAway(shown);
}

fn sortApps(list: []const apps.App, scratch: []apps.App) !void {
    @memcpy(scratch, list);
    std.mem.sort(apps.App, scratch, {}, struct {
        fn less(_: void, a: apps.App, b: apps.App) bool {
            return apps.nameLessThan(a.name, b.name);
        }
    }.less);
    std.mem.doNotOptimizeAway(scratch[0].name.ptr);
}

// -------------------------------------------------------------------------
// The apps
// -------------------------------------------------------------------------

/// Names, generic names and keywords shaped like a desktop's: vendors'
/// reverse-domain ids, some with accents.
fn makeApps(arena: Allocator, random: std.Random) ![]const apps.App {
    const first = [_][]const u8{ "Text", "Image", "Sound", "Video", "Disk", "System", "Font", "Weather", "Calendar", "Órák", "Écran", "Terminal", "Files", "Web", "Mail", "Photo", "Music", "Network", "Power", "Map" };
    const second = [_][]const u8{ "Editor", "Viewer", "Recorder", "Player", "Usage", "Monitor", "Manager", "Settings", "Browser", "Tool", "Studio", "Center" };
    const keywords = [_][]const u8{ "edit;text;notes;", "picture;photo;camera;", "audio;record;", "movie;film;", "storage;partition;", "process;cpu;memory;", "typeface;", "forecast;", "event;agenda;", "clock;alarm;timer;" };
    const list = try arena.alloc(apps.App, app_count);
    for (list, 0..) |*app, k| {
        const a = first[random.uintLessThan(usize, first.len)];
        const b = second[random.uintLessThan(usize, second.len)];
        app.* = .{
            .id = try std.fmt.allocPrint(arena, "org.vendor{d}.{s}{s}.desktop", .{ k % 17, a, b }),
            .name = try std.fmt.allocPrint(arena, "{s} {s}{s}", .{ a, b, if (k % 7 == 0) " (Preview)" else "" }),
            .generic_name = try std.fmt.allocPrint(arena, "{s} {s}", .{ b, a }),
            .keywords = keywords[random.uintLessThan(usize, keywords.len)],
            .exec = try std.fmt.allocPrint(arena, "app{d} %U", .{k}),
        };
    }
    return list;
}

// -------------------------------------------------------------------------
// Timing, and fluxion-bench-v1
// -------------------------------------------------------------------------

fn millis(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// A duration in the unit that suits it, twelve columns wide.
const Duration = struct {
    ns: u64,

    pub fn format(d: Duration, w: *Io.Writer) Io.Writer.Error!void {
        const ns: f64 = @floatFromInt(d.ns);
        if (d.ns < 10_000) {
            try w.print("{d:>9} ns", .{d.ns});
        } else if (d.ns < 10 * std.time.ns_per_ms) {
            try w.print("{d:>9.2} us", .{ns / std.time.ns_per_us});
        } else {
            try w.print("{d:>9.2} ms", .{ns / std.time.ns_per_ms});
        }
    }
};

fn ratio(a: u64, b: u64) f64 {
    return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(@max(b, 1)));
}

const Extra = struct { key: []const u8, value: f64 };

const Result = struct {
    name: []const u8,
    ns_median: u64,
    ns_p95: u64,
    iters: u64,
    /// Bytes read or written per operation, for MB/s; 0 where that means nothing.
    bytes: u64,
    /// Things handled per operation (records, keys, files), for a rate of those.
    items: u64,
    extras: [4]Extra = undefined,
    extra_count: usize = 0,

    fn addExtra(r: *Result, key: []const u8, value: f64) void {
        r.extras[r.extra_count] = .{ .key = key, .value = value };
        r.extra_count += 1;
    }

    fn spreadPercent(r: Result) f64 {
        return 100 * @as(f64, @floatFromInt(r.ns_p95 - r.ns_median)) / @as(f64, @floatFromInt(@max(r.ns_median, 1)));
    }

    fn mbPerSecond(r: Result) f64 {
        return @as(f64, @floatFromInt(r.bytes)) / (1024 * 1024) / (@as(f64, @floatFromInt(@max(r.ns_median, 1))) / std.time.ns_per_s);
    }

    fn perSecond(r: Result, count: u64) f64 {
        return @as(f64, @floatFromInt(count)) / (@as(f64, @floatFromInt(@max(r.ns_median, 1))) / std.time.ns_per_s);
    }
};

const Harness = struct {
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    out: *Io.Writer,
    rounds: usize,
    only: ?[]const u8,
    results: std.ArrayList(Result) = .empty,

    const min_round_ns = 30 * std.time.ns_per_ms;
    const max_rounds = 64;

    fn header(h: *Harness) !void {
        try h.out.print("{s:<40}{s:>12}{s:>12}{s:>10}{s:>8}\n", .{ "case", "median", "p95", "MB/s", "spread" });
        try h.out.flush();
    }

    fn find(h: *Harness, name: []const u8) ?Result {
        for (h.results.items) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    /// Times `f(args...)`, which is one operation. Each round repeats it
    /// until the round has taken at least 30 ms.
    fn run(h: *Harness, name: []const u8, bytes: u64, items: u64, comptime f: anytype, args: anytype) !void {
        if (h.only) |o| if (std.mem.indexOf(u8, name, o) == null) return;
        const rounds = @min(h.rounds, max_rounds);

        // Warm up, then find how many operations fill a round.
        try @call(.auto, f, args);
        var reps: u64 = 1;
        while (true) {
            const t = Io.Timestamp.now(h.io, .awake);
            for (0..reps) |_| try @call(.auto, f, args);
            const took = nanosSince(h.io, t);
            if (took >= min_round_ns) break;
            reps = if (took == 0) reps * 16 else @max(reps + 1, reps * min_round_ns / took + reps / 8);
        }

        var samples: [max_rounds]u64 = undefined;
        for (samples[0..rounds]) |*s| {
            const t = Io.Timestamp.now(h.io, .awake);
            for (0..reps) |_| try @call(.auto, f, args);
            s.* = nanosSince(h.io, t) / reps;
        }
        const sorted = samples[0..rounds];
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        const p95_index = @min(sorted.len - 1, (sorted.len * 95 + 99) / 100 - 1);
        const r: Result = .{
            .name = name,
            .ns_median = sorted[sorted.len / 2],
            .ns_p95 = sorted[p95_index],
            .iters = reps * rounds,
            .bytes = bytes,
            .items = items,
        };
        try h.results.append(h.arena, r);
        try h.out.print("{s:<40}{f}{f}{d:>10.1}{d:>7.1}%\n", .{ name, Duration{ .ns = r.ns_median }, Duration{ .ns = r.ns_p95 }, r.mbPerSecond(), r.spreadPercent() });
        try h.out.flush();
    }

    fn writeJson(h: *Harness, path: []const u8) !void {
        var j: Io.Writer.Allocating = .init(h.gpa);
        defer j.deinit();
        const w = &j.writer;
        try w.print("{{\"schema\": \"fluxion-bench-v1\", \"lib\": \"{s}\", \"machine\": {{\"cpu\": \"{s}\", \"arch\": \"{s}\", \"os\": \"{s}\"}}, \"optimize\": \"{s}\", \"rounds\": {d},\n \"results\": [\n", .{
            lib_name, builtin.cpu.model.name, @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode), @min(h.rounds, max_rounds),
        });
        for (h.results.items, 0..) |r, k| {
            try w.print("  {{\"lib\": \"{s}\", \"case\": \"{s}\", \"better\": \"lower\", \"ns_median\": {d}, \"ns_p95\": {d}, \"bytes\": {d}, \"iters\": {d}, \"extra\": {{\"spread_pct\": {d:.2}, \"ops_s\": {d:.2}", .{
                lib_name, r.name, r.ns_median, r.ns_p95, r.bytes, r.iters, r.spreadPercent(), r.perSecond(1),
            });
            if (r.bytes > 0) try w.print(", \"mb_s\": {d:.2}", .{r.mbPerSecond()});
            if (r.items > 0) try w.print(", \"items\": {d}, \"items_s\": {d:.2}", .{ r.items, r.perSecond(r.items) });
            for (r.extras[0..r.extra_count]) |e| try w.print(", \"{s}\": {d:.3}", .{ e.key, e.value });
            try w.print("}}}}{s}\n", .{if (k + 1 < h.results.items.len) "," else ""});
        }
        try w.writeAll(" ]}\n");
        try Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = j.written() });
        try h.out.print("wrote {s}\n", .{path});
    }
};

fn nanosSince(io: Io, start: Io.Timestamp) u64 {
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake));
    return @intCast(elapsed.nanoseconds);
}
