const std = @import("std");
const global = @import("../global.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const freetype = @import("freetype");
const Library = @import("library.zig").Library;
const Collection = @import("main.zig").Collection;
const DeferredFace = @import("main.zig").DeferredFace;
const CodepointRange = @import("DeferredFace_windows.zig").CodepointRange;
const coverageContains = @import("DeferredFace_windows.zig").coverageContains;
pub const Descriptor = @import("descriptor.zig").Descriptor;
const Variation = @import("variation.zig").Variation;
const dwrite = @import("discovery_windows_dwrite.zig");
const Cache = @import("discovery_windows_cache.zig");

const log = std.log.scoped(.discovery);

pub const Discover = Windows;

/// Font discovery for Windows. Fonts are enumerated from four sources:
///
///   1. The system font directory (%WINDIR%\Fonts)
///   2. The per-user font directory (%LOCALAPPDATA%\Microsoft\Windows\Fonts),
///      which is where Windows 10 1809+ installs fonts by default
///   3. The per-user font registry key
///      (HKCU\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts), which
///      catches fonts registered at arbitrary paths (e.g. by font managers)
///   4. The corresponding machine-wide font registry key (HKLM), including
///      fonts registered outside the system font directory
///
/// FreeType inspects each new or changed file for its family/style names.
/// A disposable disk cache remembers those results between processes.
/// A face's codepoint coverage is read the first time a query has to know
/// it, never during the scan itself, and kept for as long as the record set
/// is: each face is opened for coverage at most once per scan, so a
/// codepoint that no font has costs binary searches after the first one.
///
/// The record set can be refreshed at runtime (see `refresh`) so fonts
/// installed while the app is running are picked up on config reload
/// without a restart.
pub const Windows = struct {
    alloc: Allocator,
    system_dir: ?[:0]const u8,
    user_dir: ?[:0]const u8,
    records: []Record,

    /// Guards `records` (including the lazily read coverage inside them),
    /// `generation` and `coverage_reads`. Discovery can be called
    /// concurrently from multiple renderer threads via codepoint-fallback
    /// resolution while a refresh swaps the record set.
    mutex: std.Io.Mutex,

    /// Serializes `refresh`, so a caller that needs the record set waits
    /// for a scan already in flight instead of starting a second one.
    /// Taken before `mutex`, never while holding it.
    scan_mutex: std.Io.Mutex = .init,

    /// Set by `stopScan` when the owner is going away. Read without a lock
    /// by a scan in progress before each file.
    scan_stop: std.atomic.Value(bool) = .init(false),

    /// Tests only: runs just before a scan opens each file, so a test can
    /// hold a scan inside a file or stop it there.
    test_scan_hook: if (builtin.is_test) ?TestScanHook else void = if (builtin.is_test) null else {},

    /// Tests can replace registry reads without writing installed font keys.
    test_registry: if (builtin.is_test) ?TestRegistry else void = if (builtin.is_test) null else {},

    /// A test only reads or writes a cache if it supplies its own directory.
    test_cache_dir: if (builtin.is_test) ?std.Io.Dir else void = if (builtin.is_test) null else {},

    /// Snapshot of the font sources at the time of the last successful
    /// scan; used by `refresh` to skip rescanning when nothing changed.
    /// Null means we have never scanned.
    state: ?ScanState,

    /// Counts record-set swaps, so an iterator can tell whether the
    /// indices it holds still name the records it copied.
    generation: u64 = 0,

    /// Faces opened to read their coverage. Each face is opened at most
    /// once per record set; tests read this to prove it.
    coverage_reads: usize = 0,

    /// DirectWrite's system font fallback, asked which installed font
    /// Windows would use for a codepoint the loaded fonts lack. Created on
    /// first use and guarded by `mutex`.
    system_fallback: dwrite.SystemFallback = .{},

    pub const TestScanHook = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, disco: *Windows, path: [:0]const u8) void,
        fail_face: ?i32 = null,
    };

    const TestRegistry = struct {
        ctx: *anyopaque,
        collect: *const fn (*anyopaque, Allocator, winreg.HKEY, *std.ArrayListUnmanaged([:0]const u8), *std.StringHashMapUnmanaged(void)) error{OutOfMemory}!void,
        last_write: *const fn (*anyopaque, winreg.HKEY) ?u64,
    };

    pub const Record = struct {
        path: [:0]const u8,
        face_index: i32,
        family_name: [:0]const u8,
        style_name: [:0]const u8,
        full_name: [:0]const u8,
        /// Typographic family (OpenType name ID 16), when present and
        /// distinct information from the legacy family. This is the name
        /// the Windows Fonts UI shows for weight-split families, so users
        /// copy it into their config.
        typographic_family: ?[:0]const u8,
        /// Typographic subfamily (OpenType name ID 17), when present. For
        /// weight-split families the legacy subfamily flattens to
        /// "Regular" and this carries the real style ("Light", "SemiBold").
        typographic_style: ?[:0]const u8,
        /// The family names (IDs 1 and 16) the font has in languages other
        /// than English, which are the ones Windows shows on a system in
        /// that language.
        localized_families: []const [:0]const u8 = &.{},
        /// OS/2 usWeightClass (100-1000), or 0 when the face has no usable
        /// OS/2 table. Nerd Fonts and other weight-split families rely on
        /// this to distinguish faces that share a style name.
        weight: u16,
        /// OpenType wght axis bounds, in design units. Null for static
        /// faces and variable faces with no weight axis.
        weight_axis: ?WeightRange = null,
        monospace: bool,
        bold: bool,
        italic: bool,
        color: bool,
        variable: bool,
        /// Codepoint coverage of the face's Unicode cmap. Read on first
        /// use under the discovery mutex; null means not read yet, and
        /// always null on the iterator's copies.
        coverage: ?[]const CodepointRange,

        fn deinit(self: *Record, alloc: Allocator) void {
            if (self.coverage) |coverage| alloc.free(coverage);
            if (self.typographic_family) |name| alloc.free(name);
            if (self.typographic_style) |name| alloc.free(name);
            freeNames(alloc, self.localized_families);
            alloc.free(self.path);
            alloc.free(self.family_name);
            alloc.free(self.style_name);
            alloc.free(self.full_name);
            self.* = undefined;
        }
    };

    const WeightRange = struct { minimum: f64, maximum: f64 };
    const weight_axis_id = Variation.Id.init("wght");

    /// `lib` is unused. Upstream's callers pass the font library
    /// (`5aef2541b`, before the stepping stone 74d0c72fd) for its own Windows
    /// scanner; this backend opens font files through its own FreeType
    /// library per scan (`sharedLibrary`), so it takes the argument only to
    /// keep those call sites as upstream wrote them.
    pub fn init(lib: Library) Windows {
        _ = lib;
        // Not page_allocator: that maps a 4 KiB page per allocation, and
        // the records are thousands of short strings, so a scan of 568
        // faces committed about 11 MB for about 0.6 MB of data.
        const alloc = if (builtin.link_libc) std.heap.c_allocator else std.heap.page_allocator;
        return .{
            .alloc = alloc,
            .system_dir = systemFontsDir(alloc) catch |err| dir: {
                log.warn("windows system fonts dir unavailable err={}", .{err});
                break :dir null;
            },
            .user_dir = userFontsDir(alloc) catch null,
            .records = alloc.alloc(Record, 0) catch unreachable,
            .mutex = .init,
            .state = null,
        };
    }

    pub fn deinit(self: *Windows) void {
        const alloc = self.alloc;
        for (self.records) |*record| record.deinit(alloc);
        alloc.free(self.records);
        if (self.system_dir) |dir| alloc.free(dir);
        if (self.user_dir) |dir| alloc.free(dir);
        self.system_fallback.deinit();
        self.* = undefined;
    }

    /// Rescan the font sources if they changed since the last scan (or if
    /// we never scanned). Cheap when nothing changed: two directory stats
    /// and two registry queries. A call made while another thread scans
    /// waits for that scan and then finds nothing changed. Concurrent
    /// `discover` calls are safe because the record swap happens under
    /// `mutex` and iterators hold deep copies.
    pub fn refresh(self: *Windows) void {
        self.scan_mutex.lockUncancelable(global.io());
        defer self.scan_mutex.unlock(global.io());
        self.refreshScanLocked();
    }

    /// `refresh` for a caller that only wants an existing record set kept
    /// current and must never wait for a scan. It does nothing before the
    /// first scan, which the startup prefetch runs, or `discover` when a
    /// query needs the records, and nothing while another thread scans,
    /// since that scan publishes a current record set anyway.
    pub fn refreshExisting(self: *Windows) void {
        if (!self.hasScanned()) return;
        if (!self.scan_mutex.tryLock()) return;
        defer self.scan_mutex.unlock(global.io());
        self.refreshScanLocked();
    }

    /// For an owner that is about to join a thread running `refresh` and
    /// then free this discovery: a scan in progress stops before its next
    /// file and publishes nothing, and so does any later scan, before its
    /// first file. Nothing else may call it, since every lookup after it
    /// would find no fonts.
    pub fn stopScan(self: *Windows) void {
        self.scan_stop.store(true, .release);
    }

    pub fn scanStopped(self: *const Windows) bool {
        return self.scan_stop.load(.acquire);
    }

    fn refreshScanLocked(self: *Windows) void {
        const state = self.scanState();
        {
            self.mutex.lockUncancelable(global.io());
            defer self.mutex.unlock(global.io());
            if (self.state) |prev| if (prev.eql(state)) return;
        }

        const records = self.scanAll() catch |err| switch (err) {
            error.ScanStopped => {
                log.debug("windows font discovery scan stopped", .{});
                return;
            },
            else => {
                log.warn("windows font discovery scan failed err={}", .{err});
                return;
            },
        };
        if (records.len == 0) {
            log.warn("windows font discovery found no fonts", .{});
        } else {
            log.info("windows font discovery found {d} font faces", .{records.len});
        }

        self.mutex.lockUncancelable(global.io());
        const old = self.records;
        self.records = records;
        self.state = state;
        self.generation +%= 1;
        self.mutex.unlock(global.io());

        for (old) |*record| record.deinit(self.alloc);
        self.alloc.free(old);
    }

    pub fn discover(
        self: *Windows,
        alloc: Allocator,
        desc: Descriptor,
    ) !DiscoverIterator {
        return try self.discoverRanked(alloc, desc, null);
    }

    /// `discover`, with `preferred` ranked ahead of every other record that
    /// matches `desc`. Null keeps the plain score order.
    fn discoverRanked(
        self: *Windows,
        alloc: Allocator,
        desc: Descriptor,
        preferred: ?Preferred,
    ) !DiscoverIterator {
        // Some consumers (e.g. the +list-fonts CLI action) use
        // init()+discover() directly and never call refresh(); make the
        // first scan self-healing so they still see fonts. A scan already
        // in flight (the startup prefetch) is waited for, not repeated.
        if (!self.hasScanned()) self.refresh();

        self.mutex.lockUncancelable(global.io());
        defer self.mutex.unlock(global.io());

        const sources = try self.candidatesLocked(alloc, desc);
        errdefer alloc.free(sources);

        // Stable so that faces the scan saw in a fixed order keep that
        // order when they score identically. The preferred face is found
        // once, by path, and then identified by its (owned, unique) path
        // buffer, so the comparator never compares strings. Ranking never
        // reads coverage, so ranking every candidate and letting `next`
        // drop the ones that lack the codepoint gives the order that
        // dropping them first would.
        const Order = struct { records: []const Record, desc: Descriptor, preferred: ?[*]const u8 };
        const order: Order = .{
            .records = self.records,
            .desc = desc,
            .preferred = preferredPath(self.records, sources, preferred),
        };
        std.mem.sort(u32, sources, order, struct {
            fn lessThan(o: Order, lhs: u32, rhs: u32) bool {
                return fallbackRank(o.desc, o.records[lhs], o.preferred) >
                    fallbackRank(o.desc, o.records[rhs], o.preferred);
            }
        }.lessThan);

        const records = try alloc.alloc(Record, sources.len);
        var copied: usize = 0;
        errdefer {
            for (records[0..copied]) |*record| record.deinit(alloc);
            alloc.free(records);
        }
        for (sources) |index| {
            records[copied] = try copyRecord(alloc, self.records[index]);
            copied += 1;
        }

        return .{
            .alloc = alloc,
            .disco = self,
            .generation = self.generation,
            .records = records,
            .sources = sources,
            .codepoint = desc.codepoint,
            .variations = desc.variations,
            .bold = desc.bold,
            .i = 0,
        };
    }

    fn hasScanned(self: *Windows) bool {
        self.mutex.lockUncancelable(global.io());
        defer self.mutex.unlock(global.io());
        return self.state != null;
    }

    /// Every installed face that covers a missing codepoint ties on style
    /// and weight, and the tie used to fall to scan order, i.e. file name.
    /// Ask DirectWrite which font Windows itself would use for it, in the
    /// user's locale, and rank that face first. Without an answer (no
    /// DirectWrite fallback, a font that is not a local file, or one the
    /// scan did not index) the order is exactly `discover`'s.
    pub fn discoverFallback(
        self: *Windows,
        alloc: Allocator,
        collection: *Collection,
        desc: Descriptor,
    ) !DiscoverIterator {
        _ = collection;
        var mapped = try self.systemFallbackFor(alloc, desc);
        defer if (mapped) |*value| value.deinit(alloc);
        const preferred: ?Preferred = if (mapped) |value|
            .{ .path = value.path, .face_index = value.face_index }
        else
            null;
        return try self.discoverRanked(alloc, desc, preferred);
    }

    /// DirectWrite's answer for a pure codepoint query, or null when it has
    /// none. DirectWrite failures mean "no answer"; only running out of
    /// memory is an error.
    fn systemFallbackFor(self: *Windows, alloc: Allocator, desc: Descriptor) Allocator.Error!?dwrite.Mapped {
        // Only a pure codepoint query: a named family keeps its own matching.
        if (desc.family != null or desc.codepoint == 0) return null;
        const codepoint = std.math.cast(u21, desc.codepoint) orelse return null;
        self.mutex.lockUncancelable(global.io());
        defer self.mutex.unlock(global.io());
        return try self.system_fallback.map(alloc, codepoint, desc.bold, desc.italic);
    }

    /// The face DirectWrite named for a fallback query.
    const Preferred = struct {
        path: []const u8,
        face_index: i32,

        fn matches(self: Preferred, record: Record) bool {
            return record.face_index == self.face_index and dwrite.samePath(record.path, self.path);
        }
    };

    /// The path buffer of the candidate `preferred` names, which identifies
    /// that record for the rest of the sort, or null when none matches.
    /// `candidates` are indices into `records`.
    fn preferredPath(records: []const Record, candidates: []const u32, preferred: ?Preferred) ?[*]const u8 {
        const value = preferred orelse return null;
        for (candidates) |index| {
            if (value.matches(records[index])) return records[index].path.ptr;
        }
        return null;
    }

    /// `score`, plus a bit above all of its own for the face Windows would
    /// pick. Every other record keeps its relative order.
    fn fallbackRank(desc: Descriptor, record: Record, preferred: ?[*]const u8) u32 {
        var result = score(desc, record);
        if (preferred) |path| {
            if (record.path.ptr == path) result |= 1 << 21;
        }
        return result;
    }

    pub const DiscoverIterator = struct {
        alloc: Allocator,
        /// The discovery the records came from. `next` reads coverage
        /// through it, so a face is opened at most once per record set.
        disco: *Windows,
        /// `disco.generation` when the records were copied. While it is
        /// current, `sources[i]` is the index of the record `records[i]`
        /// copies.
        generation: u64,
        /// Deep copies of the candidate records, best first (owned by
        /// `alloc`), so the iterator stays valid even if a concurrent
        /// refresh replaces the discovery's record set. They carry no
        /// coverage: `next` reads it and skips the ones that lack
        /// `codepoint`.
        records: []Record,
        sources: []u32,
        /// The codepoint every returned face must have, or 0 for none.
        codepoint: u32,
        variations: []const Variation,
        bold: bool,
        /// FreeType library for the faces `next` opens, made on first use.
        lib: ?freetype.Library = null,
        i: usize,

        pub fn deinit(self: *DiscoverIterator) void {
            // Records before `i` were consumed by next(), which transferred
            // their allocations into the returned faces or freed them.
            for (self.records[self.i..]) |*record| record.deinit(self.alloc);
            self.alloc.free(self.records);
            self.alloc.free(self.sources);
            if (self.lib) |*lib| lib.deinit();
            self.* = undefined;
        }

        pub fn next(self: *DiscoverIterator) !?DeferredFace {
            return self.nextFace(true);
        }

        /// +list-fonts only prints names. Leave coverage empty on these
        /// faces instead of opening every matching file to read its cmap.
        pub fn nextForListing(self: *DiscoverIterator) !?DeferredFace {
            std.debug.assert(self.codepoint == 0);
            return self.nextFace(false);
        }

        fn nextFace(self: *DiscoverIterator, comptime read_coverage: bool) !?DeferredFace {
            while (self.i < self.records.len) {
                const record = &self.records[self.i];

                // The fallible steps happen before any ownership moves, so
                // a failure here leaks nothing and leaves the record
                // available for a retry.
                const coverage: []const CodepointRange = if (!read_coverage) &.{} else try self.disco.candidateCoverage(
                    self.alloc,
                    &self.lib,
                    self.generation,
                    self.sources[self.i],
                    record.*,
                    self.codepoint,
                ) orelse {
                    record.deinit(self.alloc);
                    self.i += 1;
                    continue;
                };
                errdefer self.alloc.free(coverage);
                const variations = try faceVariations(self.alloc, record.*, self.bold, self.variations);

                // Transfer the record's allocations into the face (same
                // allocator, no second copy). The typographic subfamily and
                // the localized families have no destination field, so they
                // are released here.
                if (record.typographic_style) |name| self.alloc.free(name);
                freeNames(self.alloc, record.localized_families);
                const face: DeferredFace = .{
                    .win = .{
                        .alloc = self.alloc,
                        .path = record.path,
                        .face_index = record.face_index,
                        .family_name = record.family_name,
                        .style_name = record.style_name,
                        .full_name = record.full_name,
                        .typographic_family = record.typographic_family,
                        .variations = variations,
                        .color = record.color,
                        .coverage = coverage,
                    },
                };
                record.* = undefined;
                self.i += 1;
                return face;
            }
            return null;
        }
    };

    /// Each deferred face owns its variations. An explicit wght always
    /// wins; other axes are retained when supplying the bold default.
    fn faceVariations(alloc: Allocator, record: Record, bold: bool, requested: []const Variation) Allocator.Error![]Variation {
        const add_weight = bold and record.weight_axis != null and isBold(record) and missing: {
            for (requested) |axis| if (@as(u32, @bitCast(axis.id)) == @as(u32, @bitCast(weight_axis_id))) break :missing false;
            break :missing true;
        };
        const result = try alloc.alloc(Variation, requested.len + @intFromBool(add_weight));
        @memcpy(result[0..requested.len], requested);
        if (add_weight) result[requested.len] = .{ .id = weight_axis_id, .value = 700 };
        return result;
    }

    //-------------------------------------------------------------------
    // Font source enumeration

    fn systemFontsDir(alloc: Allocator) ![:0]const u8 {
        const base = envBase: {
            const windir = envDir(alloc, "WINDIR") catch |err| switch (err) {
                error.EnvironmentVariableNotFound => envDir(alloc, "SystemRoot") catch |inner| switch (inner) {
                    error.EnvironmentVariableNotFound => break :envBase try alloc.dupe(u8, "C:\\Windows"),
                    else => return inner,
                },
                else => return err,
            };
            break :envBase windir;
        };
        defer alloc.free(base);
        const path = try std.fmt.allocPrint(alloc, "{s}\\Fonts", .{base});
        defer alloc.free(path);
        return try alloc.dupeSentinel(u8, path, 0);
    }

    fn userFontsDir(alloc: Allocator) ![:0]const u8 {
        const base = try envDir(alloc, "LOCALAPPDATA");
        defer alloc.free(base);
        const path = try std.fmt.allocPrint(alloc, "{s}\\Microsoft\\Windows\\Fonts", .{base});
        defer alloc.free(path);
        return try alloc.dupeSentinel(u8, path, 0);
    }

    fn envDir(alloc: Allocator, key: []const u8) ![]u8 {
        // A live read, as 0.15's `getEnvVarOwned`, keeping its error name
        // for a missing variable, which `systemFontsDir` switches on.
        return global.environ().getAlloc(alloc, key) catch |err| switch (err) {
            error.EnvironmentVariableMissing => error.EnvironmentVariableNotFound,
            else => |e| e,
        };
    }

    /// Scan all font sources and return the records. Individual files and
    /// faces that fail to load are skipped; only allocation failure and
    /// `stopScan` abort the scan.
    fn scanAll(self: *Windows) (freetype.Error || error{ScanStopped})![]Record {
        const alloc = self.alloc;

        var paths: std.ArrayListUnmanaged([:0]const u8) = .empty;
        defer {
            for (paths.items) |path| alloc.free(path);
            paths.deinit(alloc);
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |key| alloc.free(key.*);
            seen.deinit(alloc);
        }

        if (self.system_dir) |dir| try collectDirFontPaths(alloc, dir, &paths, &seen);
        if (self.user_dir) |dir| try collectDirFontPaths(alloc, dir, &paths, &seen);
        for (font_registry_roots) |root| {
            if (comptime builtin.is_test) if (self.test_registry) |registry| {
                try registry.collect(registry.ctx, alloc, root, &paths, &seen);
                continue;
            };
            try collectRegistryFontPaths(alloc, root, self.system_dir, &paths, &seen);
        }

        var lib = try freetype.Library.init();
        defer lib.deinit();

        var records: std.ArrayListUnmanaged(Record) = .empty;
        errdefer {
            for (records.items) |*record| record.deinit(alloc);
            records.deinit(alloc);
        }

        if (self.scanStopped()) return error.ScanStopped;
        const dir = if (builtin.is_test) self.test_cache_dir else Cache.openDir(alloc) catch null;
        defer if (!builtin.is_test) if (dir) |d| d.close(global.io());
        var cache = Cache.init(alloc, dir);
        defer cache.deinit();

        for (paths.items) |path| {
            if (self.scanStopped()) return error.ScanStopped;
            // Always use today's paths in today's scan order. In particular
            // the cache cannot introduce a path or position a face ahead
            // of an equally ranked face from a different source.
            const probe = if (dir != null) Cache.probe(path) else null;
            defer if (probe) |p| p.file.close(global.io());
            const first = records.items.len;
            if (probe) |p| if (cache.entries.get(p.key)) |faces| {
                try records.ensureUnusedCapacity(alloc, faces.len);
                for (faces) |face| {
                    var record = face;
                    record.path = path;
                    records.appendAssumeCapacity(try copyRecord(alloc, record));
                }
                cache.note(p.key, first, faces);
                continue;
            };

            if (comptime builtin.is_test) if (self.test_scan_hook) |hook| hook.call(hook.ctx, self, path);
            const complete = try self.scanPath(lib, path, &records);
            if (probe) |p| if (complete) cache.note(p.key, first, records.items[first..]);
        }

        if (self.scanStopped()) return error.ScanStopped;
        const result = try records.toOwnedSlice(alloc);
        if (dir) |d| cache.save(d, result) catch {};
        return result;
    }

    /// Collect supported font file paths from a directory. Filesystem
    /// errors are logged and skipped; only allocation failure propagates.
    fn collectDirFontPaths(
        alloc: Allocator,
        dir_path: [:0]const u8,
        paths: *std.ArrayListUnmanaged([:0]const u8),
        seen: *std.StringHashMapUnmanaged(void),
    ) error{OutOfMemory}!void {
        const io = global.io();
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch |err| {
            log.warn("windows font discovery cannot open directory err={}", .{err});
            return;
        };
        defer dir.close(io);

        var iter = dir.iterate();
        while (true) {
            const entry = iter.next(io) catch |err| {
                log.warn("windows font discovery dir iteration failed err={}", .{err});
                break;
            } orelse break;
            if (entry.kind != .file) continue;
            if (!supportedFontFile(entry.name)) continue;

            const joined = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ dir_path, entry.name });
            defer alloc.free(joined);
            try addUniquePath(alloc, paths, seen, joined);
        }
    }

    /// Collect font file paths registered under a font registry key.
    /// This catches fonts registered outside the standard directories
    /// (e.g. activated by font managers). Registry errors are non-fatal.
    fn collectRegistryFontPaths(
        alloc: Allocator,
        root: winreg.HKEY,
        system_dir: ?[:0]const u8,
        paths: *std.ArrayListUnmanaged([:0]const u8),
        seen: *std.StringHashMapUnmanaged(void),
    ) error{OutOfMemory}!void {
        var hkey: winreg.HKEY = 0;
        if (winreg.RegOpenKeyExW(
            root,
            fonts_subkey,
            0,
            winreg.KEY_READ,
            &hkey,
        ) != winreg.ERROR_SUCCESS) return;
        defer _ = winreg.RegCloseKey(hkey);

        var index: u32 = 0;
        while (true) : (index += 1) {
            var name_buf: [260]u16 = undefined;
            var name_len: u32 = name_buf.len;
            var value_type: u32 = 0;
            var data_buf: [1040]u16 = undefined;
            var data_len: u32 = @sizeOf(@TypeOf(data_buf));

            const rc = winreg.RegEnumValueW(
                hkey,
                index,
                &name_buf,
                &name_len,
                null,
                &value_type,
                @ptrCast(&data_buf),
                &data_len,
            );
            if (rc == winreg.ERROR_NO_MORE_ITEMS) break;
            // Oversized name/data: not a font path we care about, skip it.
            if (rc == winreg.ERROR_MORE_DATA) continue;
            if (rc != winreg.ERROR_SUCCESS) break;
            if (value_type != winreg.REG_SZ and value_type != winreg.REG_EXPAND_SZ) continue;

            const raw: []const u16 = data_buf[0 .. data_len / 2];
            const value_utf16 = std.mem.sliceTo(raw, 0);
            if (value_utf16.len == 0) continue;

            var expanded_buf: [1040]u16 = undefined;
            const final_utf16: []const u16 = if (value_type == winreg.REG_EXPAND_SZ) expand: {
                var src_buf: [1041]u16 = undefined;
                if (value_utf16.len >= src_buf.len) continue;
                @memcpy(src_buf[0..value_utf16.len], value_utf16);
                src_buf[value_utf16.len] = 0;
                const n = winreg.ExpandEnvironmentStringsW(
                    @ptrCast(&src_buf),
                    &expanded_buf,
                    expanded_buf.len,
                );
                // n includes the terminating NUL on success.
                if (n == 0 or n > expanded_buf.len) continue;
                break :expand expanded_buf[0 .. n - 1];
            } else value_utf16;

            const value_utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, final_utf16) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer alloc.free(value_utf8);

            const resolved = (try resolveRegistryFontPath(alloc, value_utf8, system_dir)) orelse continue;
            defer alloc.free(resolved);
            try addUniquePath(alloc, paths, seen, resolved);
        }
    }

    /// Resolve a font registry value to an absolute path, or null if it
    /// isn't a usable font file. Registry font values are either absolute
    /// paths (per-user installs, font managers) or bare file names that
    /// are relative to the system fonts directory.
    fn resolveRegistryFontPath(
        alloc: Allocator,
        value: []const u8,
        system_dir: ?[]const u8,
    ) error{OutOfMemory}!?[]u8 {
        const trimmed = std.mem.trim(u8, value, " \t");
        if (trimmed.len == 0) return null;
        if (!supportedFontFile(trimmed)) return null;
        if (std.fs.path.isAbsoluteWindows(trimmed)) return try alloc.dupe(u8, trimmed);
        const dir = system_dir orelse return null;
        return try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ dir, trimmed });
    }

    /// Append the path if it hasn't been seen yet (case-insensitive).
    fn addUniquePath(
        alloc: Allocator,
        paths: *std.ArrayListUnmanaged([:0]const u8),
        seen: *std.StringHashMapUnmanaged(void),
        path: []const u8,
    ) error{OutOfMemory}!void {
        const key = try std.ascii.allocLowerString(alloc, path);
        const gop = try seen.getOrPut(alloc, key);
        if (gop.found_existing) {
            alloc.free(key);
            return;
        }
        // The key is now owned by the map; the caller's defer frees it.
        const owned = try alloc.dupeSentinel(u8, path, 0);
        errdefer alloc.free(owned);
        try paths.append(alloc, owned);
    }

    fn openScanFace(
        self: *Windows,
        lib: freetype.Library,
        path: [:0]const u8,
        index: i32,
    ) error{OutOfMemory}!?freetype.Face {
        const opened: freetype.Error!freetype.Face = if (builtin.is_test and
            self.test_scan_hook != null and self.test_scan_hook.?.fail_face == index)
            error.OutOfMemory
        else
            lib.initFace(path, index);
        return opened catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.debug("windows font discovery face skipped index={} err={}", .{ index, err });
            return null;
        };
    }

    /// Inspect every face of a font file. Per-file and per-face failures
    /// are logged and skipped. A partial collection is usable for this
    /// scan, but must be retried next time, never cached as complete.
    fn scanPath(
        self: *Windows,
        lib: freetype.Library,
        path: [:0]const u8,
        records: *std.ArrayListUnmanaged(Record),
    ) error{OutOfMemory}!bool {
        const alloc = self.alloc;
        var face0 = try self.openScanFace(lib, path, 0) orelse return false;
        defer face0.deinit();

        const num_faces: usize = @intCast(@max(face0.handle.*.num_faces, 1));
        const first = records.items.len;
        for (0..num_faces) |i| {
            const face_index: i32 = @intCast(i);
            const face = if (i == 0) face0 else try self.openScanFace(lib, path, face_index) orelse continue;
            defer if (i != 0) face.deinit();

            var record = try inspectFace(alloc, lib, path, face, face_index);
            errdefer record.deinit(alloc);
            try records.append(alloc, record);
        }
        return records.items.len - first == num_faces;
    }

    fn inspectFace(
        alloc: Allocator,
        lib: freetype.Library,
        path: [:0]const u8,
        face: freetype.Face,
        face_index: i32,
    ) error{OutOfMemory}!Record {
        const family_name = try faceName(
            alloc,
            face,
            face.handle.*.family_name,
            "Unknown",
            .{ name_id_typographic_family, name_id_family },
        );
        errdefer alloc.free(family_name);

        const style_name = try faceName(
            alloc,
            face,
            face.handle.*.style_name,
            "Regular",
            .{ name_id_typographic_subfamily, name_id_subfamily },
        );
        errdefer alloc.free(style_name);

        const full_name = try buildFullName(alloc, family_name, style_name);
        errdefer alloc.free(full_name);

        const typographic_family = try sfntName(
            alloc,
            face,
            name_id_typographic_family,
        );
        errdefer if (typographic_family) |name| alloc.free(name);

        const typographic_style = try sfntName(
            alloc,
            face,
            name_id_typographic_subfamily,
        );
        errdefer if (typographic_style) |name| alloc.free(name);

        const localized_families = try localizedFamilies(alloc, face, family_name, typographic_family);
        errdefer freeNames(alloc, localized_families);

        const style_flags = face.handle.*.style_flags;
        const face_flags = face.handle.*.face_flags;
        const weight_axis = try weightAxis(lib, face);

        return .{
            .path = try alloc.dupeSentinel(u8, path, 0),
            .face_index = face_index,
            .family_name = family_name,
            .style_name = style_name,
            .full_name = full_name,
            .typographic_family = typographic_family,
            .typographic_style = typographic_style,
            .localized_families = localized_families,
            .weight = weightClass(face),
            .weight_axis = weight_axis,
            .monospace = face_flags & freetype.c.FT_FACE_FLAG_FIXED_WIDTH != 0,
            .bold = style_flags & freetype.c.FT_STYLE_FLAG_BOLD != 0,
            .italic = style_flags & freetype.c.FT_STYLE_FLAG_ITALIC != 0 or
                containsIgnoreCase(style_name, "oblique"),
            .color = face.hasColor() or face.hasSBIX(),
            .variable = face.hasMultipleMasters(),
            .coverage = null,
        };
    }

    threadlocal var test_fail_weight_axis: bool = false;

    fn weightAxis(lib: freetype.Library, face: freetype.Face) error{OutOfMemory}!?WeightRange {
        if (!face.hasMultipleMasters()) return null;
        const result: @TypeOf(face.getMMVar()) = if (builtin.is_test and test_fail_weight_axis)
            error.OutOfMemory
        else
            face.getMMVar();
        const mm = result catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer lib.doneMMVar(mm);
        for (0..mm.num_axis) |i| {
            const axis = mm.axis[i];
            if (axis.tag != @as(u32, @bitCast(weight_axis_id))) continue;
            return .{
                .minimum = @as(f64, @floatFromInt(axis.minimum)) / 65536,
                .maximum = @as(f64, @floatFromInt(axis.maximum)) / 65536,
            };
        }
        return null;
    }

    //-------------------------------------------------------------------
    // Family names and styles from the name table, and weight

    /// A name-table entry, decoupled from FreeType so the selection logic
    /// is testable with injected data.
    const SfntNameEntry = struct {
        platform_id: u16,
        encoding_id: u16,
        language_id: u16,
        string: []const u8,
    };

    // OpenType name-table constants.
    const name_id_family = 1;
    const name_id_subfamily = 2;
    const name_id_typographic_family = 16;
    const name_id_typographic_subfamily = 17;
    const platform_unicode = 0;
    const platform_macintosh = 1;
    const platform_microsoft = 3;
    const ms_encoding_unicode_bmp = 1;
    const ms_encoding_unicode_full = 10;
    const mac_encoding_roman = 0;
    const ms_lang_en_us = 0x0409;

    /// The face name FreeType gives in `ptr`, or `fallback` if it gives none.
    /// FreeType writes a question mark for every character outside ASCII, so
    /// a name with one is read from the name table, from the first of `ids`
    /// that is there.
    fn faceName(
        alloc: Allocator,
        face: freetype.Face,
        ptr: anytype,
        fallback: []const u8,
        ids: [2]u16,
    ) error{OutOfMemory}![:0]const u8 {
        const name = try dupFaceString(alloc, ptr, fallback);
        errdefer alloc.free(name);
        if (std.mem.indexOfScalar(u8, name, '?') == null) return name;
        for (ids) |id| {
            const decoded = try sfntName(alloc, face, id) orelse continue;
            alloc.free(name);
            return decoded;
        }
        return name;
    }

    /// Read a name from the face's name table, if it has one we can use.
    fn sfntName(
        alloc: Allocator,
        face: freetype.Face,
        name_id: u16,
    ) error{OutOfMemory}!?[:0]const u8 {
        var entries: std.ArrayListUnmanaged(SfntNameEntry) = .empty;
        defer entries.deinit(alloc);
        for (0..face.getSfntNameCount()) |i| {
            const name = face.getSfntName(i) catch continue;
            if (name.name_id != name_id) continue;
            if (name.string == null) continue;
            try entries.append(alloc, .{
                .platform_id = @intCast(name.platform_id),
                .encoding_id = @intCast(name.encoding_id),
                .language_id = @intCast(name.language_id),
                .string = name.string[0..name.string_len],
            });
        }

        return pickSfntName(alloc, entries.items);
    }

    /// Whether a name from the name table can go into a record. The cache
    /// leaves a whole file out for one name it refuses.
    fn usableName(name: []const u8) bool {
        return name.len > 0 and Cache.validName(name);
    }

    /// The face's `Record.localized_families`, each once and without the
    /// two names the record already has.
    fn localizedFamilies(
        alloc: Allocator,
        face: freetype.Face,
        family_name: []const u8,
        typographic_family: ?[]const u8,
    ) error{OutOfMemory}![]const [:0]const u8 {
        var names: std.ArrayListUnmanaged([:0]const u8) = .empty;
        errdefer {
            for (names.items) |name| alloc.free(name);
            names.deinit(alloc);
        }
        for (0..face.getSfntNameCount()) |i| {
            const entry = face.getSfntName(i) catch continue;
            if (entry.name_id != name_id_family and entry.name_id != name_id_typographic_family) continue;
            if (entry.platform_id != platform_microsoft or entry.string == null) continue;
            if (entry.encoding_id != ms_encoding_unicode_bmp and
                entry.encoding_id != ms_encoding_unicode_full) continue;
            if (entry.language_id & 0x3FF == 0x09) continue;

            const name = utf16BeToUtf8Alloc(alloc, entry.string[0..entry.string_len]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidUtf16 => continue,
            };
            const wanted = usableName(name) and
                !std.ascii.eqlIgnoreCase(name, family_name) and
                !std.ascii.eqlIgnoreCase(name, typographic_family orelse "") and
                !containsName(names.items, name);
            if (!wanted) {
                alloc.free(name);
                continue;
            }
            errdefer alloc.free(name);
            try names.append(alloc, name);
        }
        return try names.toOwnedSlice(alloc);
    }

    fn containsName(names: []const [:0]const u8, name: []const u8) bool {
        for (names) |candidate| {
            if (std.ascii.eqlIgnoreCase(candidate, name)) return true;
        }
        return false;
    }

    fn freeNames(alloc: Allocator, names: []const [:0]const u8) void {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }

    /// Pick and decode the best name-table candidate. Preference:
    /// Microsoft/Unicode en-US, then any-English, then any language, then
    /// Unicode platform, then Mac Roman (ASCII only).
    fn pickSfntName(
        alloc: Allocator,
        entries: []const SfntNameEntry,
    ) error{OutOfMemory}!?[:0]const u8 {
        var best: ?[:0]const u8 = null;
        errdefer if (best) |name| alloc.free(name);
        var best_rank: u8 = 0;
        for (entries) |entry| {
            const rank = sfntNameRank(entry) orelse continue;
            if (rank <= best_rank) continue;

            // Only a usable record can displace a fallback or win a tie.
            const name = if (entry.platform_id == platform_macintosh)
                try alloc.dupeSentinel(u8, entry.string, 0)
            else
                utf16BeToUtf8Alloc(alloc, entry.string) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidUtf16 => continue,
                };
            if (!usableName(name)) {
                alloc.free(name);
                continue;
            }
            if (best) |previous| alloc.free(previous);
            best = name;
            best_rank = rank;
        }
        return best;
    }

    /// OS/2 usWeightClass for the face, or 0 when there is no usable OS/2
    /// table (FreeType reports version 0xFFFF for a synthesized one).
    fn weightClass(face: freetype.Face) u16 {
        const os2 = face.getSfntTable(.os2) orelse return 0;
        if (os2.version == 0xFFFF) return 0;
        const raw: u16 = os2.usWeightClass;
        // Pre-OpenType fonts use the 1-9 scale from the original TrueType
        // spec; normalize it to the 100-1000 scale.
        if (raw >= 1 and raw <= 9) return raw * 100;
        if (raw < 100 or raw > 1000) return 0;
        return raw;
    }

    /// Rank a name-table entry for family-name selection; null means the
    /// entry is not usable.
    fn sfntNameRank(entry: SfntNameEntry) ?u8 {
        switch (entry.platform_id) {
            platform_microsoft => {
                if (entry.encoding_id != ms_encoding_unicode_bmp and
                    entry.encoding_id != ms_encoding_unicode_full) return null;
                if (entry.language_id == ms_lang_en_us) return 5;
                // Primary language ID 0x09 is English (any region).
                if (entry.language_id & 0x3FF == 0x09) return 4;
                return 3;
            },
            platform_unicode => return 2,
            platform_macintosh => {
                if (entry.encoding_id != mac_encoding_roman) return null;
                for (entry.string) |byte| if (byte >= 0x80) return null;
                return 1;
            },
            else => return null,
        }
    }

    /// Decode a UTF-16 big-endian byte string (the encoding of Microsoft
    /// and Unicode platform name-table entries) to UTF-8.
    fn utf16BeToUtf8Alloc(
        alloc: Allocator,
        bytes: []const u8,
    ) error{ OutOfMemory, InvalidUtf16 }![:0]const u8 {
        if (bytes.len % 2 != 0) return error.InvalidUtf16;
        const n = bytes.len / 2;
        const units = try alloc.alloc(u16, n);
        defer alloc.free(units);
        for (0..n) |i| {
            units[i] = (@as(u16, bytes[2 * i]) << 8) | bytes[2 * i + 1];
        }
        const utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, units) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidUtf16,
        };
        defer alloc.free(utf8);
        return try alloc.dupeSentinel(u8, utf8, 0);
    }

    //-------------------------------------------------------------------
    // Matching

    /// Indices of the records that match `desc`, in scan order. Must be
    /// called with the mutex held. A record whose coverage is already known
    /// to lack `desc.codepoint` is left out here; one whose coverage has
    /// not been read stays a candidate for `next` to check, so a query
    /// reads coverage only as far down the ranking as it has to.
    fn candidatesLocked(
        self: *Windows,
        alloc: Allocator,
        desc: Descriptor,
    ) Allocator.Error![]u32 {
        var result: std.ArrayListUnmanaged(u32) = .empty;
        errdefer result.deinit(alloc);
        for (self.records, 0..) |record, index| {
            if (!matchesDescriptor(record, desc)) continue;
            if (desc.codepoint > 0) {
                if (record.coverage) |coverage| {
                    if (!coverageContains(coverage, desc.codepoint)) continue;
                }
            }
            try result.append(alloc, @intCast(index));
        }
        return try result.toOwnedSlice(alloc);
    }

    /// The coverage `next` gives the face it builds from `copy`, as a copy
    /// owned by `alloc`, or null when the face lacks `codepoint` (0 asks for
    /// no codepoint). While `generation` is current, the master record at
    /// `index` answers, and its coverage is read and kept on first use.
    /// After a refresh replaced the records, the face is read directly.
    fn candidateCoverage(
        self: *Windows,
        alloc: Allocator,
        lib: *?freetype.Library,
        generation: u64,
        index: u32,
        copy: Record,
        codepoint: u32,
    ) Allocator.Error!?[]const CodepointRange {
        self.mutex.lockUncancelable(global.io());
        defer self.mutex.unlock(global.io());

        if (generation == self.generation) {
            const kept = try self.ensureCoverageLocked(lib, &self.records[index]);
            if (codepoint > 0 and !coverageContains(kept, codepoint)) return null;
            return try alloc.dupe(CodepointRange, kept);
        }

        const coverage = try self.readCoverageLocked(alloc, lib, copy.path, copy.face_index);
        if (codepoint > 0 and !coverageContains(coverage, codepoint)) {
            alloc.free(coverage);
            return null;
        }
        return coverage;
    }

    /// Return the record's coverage, reading and keeping it on first use.
    /// Must be called with the mutex held. Out-of-memory keeps nothing, so
    /// a later query can retry.
    fn ensureCoverageLocked(
        self: *Windows,
        lib: *?freetype.Library,
        record: *Record,
    ) Allocator.Error![]const CodepointRange {
        if (record.coverage) |coverage| return coverage;
        const coverage = try self.readCoverageLocked(self.alloc, lib, record.path, record.face_index);
        record.coverage = coverage;
        return coverage;
    }

    /// Open the face and read its coverage. A face FreeType cannot read
    /// covers nothing, so a broken font isn't re-parsed on every query.
    /// Must be called with the mutex held, which guards the read count.
    fn readCoverageLocked(
        self: *Windows,
        alloc: Allocator,
        lib: *?freetype.Library,
        path: [:0]const u8,
        face_index: i32,
    ) Allocator.Error![]const CodepointRange {
        // FT_Init_FreeType fails only when it cannot allocate.
        const l = sharedLibrary(lib) orelse return error.OutOfMemory;
        self.coverage_reads += 1;
        const face = l.initFace(path, face_index) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.debug("windows font discovery cannot read face index={} err={}", .{
                    face_index, err,
                });
                return try alloc.alloc(CodepointRange, 0);
            },
        };
        defer face.deinit();
        return try extractCoverage(alloc, face);
    }

    /// Return the caller's FreeType library, creating it on first use.
    fn sharedLibrary(lib: *?freetype.Library) ?freetype.Library {
        if (lib.*) |l| return l;
        const created = freetype.Library.init() catch |err| {
            log.warn("windows font discovery freetype init failed err={}", .{err});
            return null;
        };
        lib.* = created;
        return created;
    }

    /// The codepoints the face's Unicode cmap maps to a glyph, as sorted
    /// runs. Enumerating the cmap once per face is what lets every later
    /// query, for any codepoint, skip opening the face at all.
    fn extractCoverage(alloc: Allocator, face: freetype.Face) Allocator.Error![]const CodepointRange {
        // Select unicode charmap for enumeration; if unavailable, treat as empty
        if (freetype.c.FT_Select_Charmap(face.handle, freetype.c.FT_ENCODING_UNICODE) != 0) {
            return try alloc.alloc(CodepointRange, 0);
        }

        var ranges: std.ArrayListUnmanaged(CodepointRange) = .empty;
        errdefer ranges.deinit(alloc);

        // FT_Get_Next_Char returns codepoints in ascending order.
        var glyph_index: u32 = undefined;
        var charcode = freetype.c.FT_Get_First_Char(face.handle, &glyph_index);
        while (glyph_index != 0) : (charcode = freetype.c.FT_Get_Next_Char(face.handle, charcode, &glyph_index)) {
            const cp: u32 = @intCast(charcode);
            if (ranges.items.len > 0) {
                const last = &ranges.items[ranges.items.len - 1];
                if (cp == last.last + 1) {
                    last.last = cp;
                    continue;
                }
            }
            try ranges.append(alloc, .{ .first = cp, .last = cp });
        }

        return try ranges.toOwnedSlice(alloc);
    }

    /// Deep copy of a record's names for the iterator. The coverage is not
    /// copied: `next` reads it from the master record, for the one face it
    /// returns.
    fn copyRecord(alloc: Allocator, record: Record) error{OutOfMemory}!Record {
        const path = try alloc.dupeSentinel(u8, record.path, 0);
        errdefer alloc.free(path);
        const family_name = try alloc.dupeSentinel(u8, record.family_name, 0);
        errdefer alloc.free(family_name);
        const style_name = try alloc.dupeSentinel(u8, record.style_name, 0);
        errdefer alloc.free(style_name);
        const full_name = try alloc.dupeSentinel(u8, record.full_name, 0);
        errdefer alloc.free(full_name);
        const typographic_family: ?[:0]const u8 = if (record.typographic_family) |name|
            try alloc.dupeSentinel(u8, name, 0)
        else
            null;
        errdefer if (typographic_family) |name| alloc.free(name);
        const typographic_style: ?[:0]const u8 = if (record.typographic_style) |name|
            try alloc.dupeSentinel(u8, name, 0)
        else
            null;
        errdefer if (typographic_style) |name| alloc.free(name);
        const localized_families = try alloc.alloc([:0]const u8, record.localized_families.len);
        var copied: usize = 0;
        errdefer {
            for (localized_families[0..copied]) |name| alloc.free(name);
            alloc.free(localized_families);
        }
        for (localized_families, record.localized_families) |*name, original| {
            name.* = try alloc.dupeSentinel(u8, original, 0);
            copied += 1;
        }

        var copy = record;
        copy.path = path;
        copy.family_name = family_name;
        copy.style_name = style_name;
        copy.full_name = full_name;
        copy.typographic_family = typographic_family;
        copy.typographic_style = typographic_style;
        copy.localized_families = localized_families;
        copy.coverage = null;
        return copy;
    }

    fn matchesDescriptor(record: Record, desc: Descriptor) bool {
        if (desc.family) |family| {
            if (std.ascii.eqlIgnoreCase(family, "monospace")) {
                if (!record.monospace) return false;
            } else if (!containsIgnoreCase(record.family_name, family) and
                !containsIgnoreCase(record.full_name, family) and
                !(record.typographic_family != null and
                    containsIgnoreCase(record.typographic_family.?, family)) and
                !containsName(record.localized_families, family))
            {
                return false;
            }
        }

        if (desc.style) |style| {
            if (!containsIgnoreCase(record.style_name, style) and
                !containsIgnoreCase(record.full_name, style) and
                !(record.typographic_style != null and
                    containsIgnoreCase(record.typographic_style.?, style)))
            {
                return false;
            }
        }

        if (desc.bold and !isBold(record)) return false;
        if (desc.italic and !record.italic) return false;
        if (desc.monospace and !record.monospace) return false;

        return true;
    }

    /// Whether the face is a bold face. Weight-split families (Nerd Fonts
    /// among them) ship the heavy weights as separate families whose
    /// subfamily is "Regular", so the style flag alone misses them; the
    /// OS/2 weight class is the reliable signal. 600 is SemiBold, the
    /// lightest weight worth substituting for a bold request.
    fn isBold(record: Record) bool {
        return record.bold or record.weight >= 600 or
            (if (record.weight_axis) |axis| axis.maximum >= 600 else false);
    }

    /// Distance from the weight the descriptor asks for, as a small
    /// "higher is better" score. Faces with no OS/2 table fall back to
    /// their style flag.
    fn weightRank(desc: Descriptor, record: Record) u32 {
        const want: f64 = if (desc.bold) 700 else 400;
        var have: f64 = if (record.weight != 0)
            @floatFromInt(record.weight)
        else if (record.bold) 700 else 400;
        if (desc.bold) if (record.weight_axis) |axis| {
            have = std.math.clamp(want, axis.minimum, axis.maximum);
        };
        const diff = @abs(have - want);
        if (diff >= weight_rank_max * 50) return 0;
        return weight_rank_max - @as(u32, @intFromFloat(diff / 50));
    }

    /// Maximum value of `weightRank`, i.e. an exact weight match. Four
    /// bits wide so the rank fits the score field reserved for it.
    const weight_rank_max: u32 = 15;

    fn score(desc: Descriptor, record: Record) u32 {
        var result: u32 = 0;

        if (desc.family) |family| {
            if (std.ascii.eqlIgnoreCase(record.family_name, family)) result |= 1 << 19;
            if (containsName(record.localized_families, family)) result |= 1 << 19;
            if (record.typographic_family) |typographic| {
                if (std.ascii.eqlIgnoreCase(typographic, family)) result |= 1 << 19;
                if (containsIgnoreCase(typographic, family)) result |= 1 << 17;
            }
            // A Regular-named VF is a new bold candidate only because of
            // its axis. Its default name must not outrank a real Bold.
            if (std.ascii.eqlIgnoreCase(record.full_name, family) and
                !(desc.bold and !(record.bold or record.weight >= 600) and isBold(record)))
                result |= 1 << 18;
            if (containsIgnoreCase(record.family_name, family)) result |= 1 << 17;
        }

        if (desc.style) |style| {
            if (std.ascii.eqlIgnoreCase(record.style_name, style)) result |= 1 << 16;
            if (containsIgnoreCase(record.style_name, style)) result |= 1 << 15;
            if (record.typographic_style) |typographic| {
                if (std.ascii.eqlIgnoreCase(typographic, style)) result |= 1 << 16;
                if (containsIgnoreCase(typographic, style)) result |= 1 << 15;
            }
        }

        if (desc.monospace and record.monospace) result |= 1 << 14;

        // Style agreement, not just style reward: a request with no bold
        // or italic asked for the Regular face, so a bold face has to
        // score *below* it. Otherwise every face of a family that shares
        // one family name (Nerd Fonts v3, where the typographic family is
        // the only name the user is told to configure) ties on the family
        // bits above and the winner is whichever the scan saw first.
        // Bold capability must not make a regular-default VF lose the
        // regular style bucket. A bold request uses its available range.
        const bold_matches = if (desc.bold) isBold(record) else !(record.bold or record.weight >= 600);
        if (bold_matches) result |= 1 << 13;
        if (desc.italic == record.italic) result |= 1 << 12;

        // Weight proximity breaks ties inside the winning style bucket,
        // e.g. Regular (400) over Medium (500) for an unstyled request.
        result |= weightRank(desc, record) << 8;

        if (desc.variations.len > 0 and record.variable) result |= 1 << 7;
        // New bold candidates must not displace an otherwise equal static
        // style. Preserve regular/fallback scan order and explicit axes.
        if (desc.bold and desc.variations.len == 0 and !record.variable) result |= 1 << 5;
        if (record.color) result |= 1 << 6;

        return result;
    }

    fn supportedFontFile(name: []const u8) bool {
        const ext = std.fs.path.extension(name);
        return std.ascii.eqlIgnoreCase(ext, ".ttf") or
            std.ascii.eqlIgnoreCase(ext, ".otf") or
            std.ascii.eqlIgnoreCase(ext, ".ttc") or
            std.ascii.eqlIgnoreCase(ext, ".otc");
    }

    fn dupFaceString(
        alloc: Allocator,
        ptr: anytype,
        fallback: []const u8,
    ) ![:0]const u8 {
        const bytes: []const u8 = if (ptr) |value|
            std.mem.span(value)
        else
            fallback;
        return try alloc.dupeSentinel(u8, bytes, 0);
    }

    fn buildFullName(
        alloc: Allocator,
        family_name: []const u8,
        style_name: []const u8,
    ) ![:0]const u8 {
        if (style_name.len == 0 or std.ascii.eqlIgnoreCase(style_name, "Regular")) {
            return try alloc.dupeSentinel(u8, family_name, 0);
        }

        const full_name = try std.fmt.allocPrint(alloc, "{s} {s}", .{ family_name, style_name });
        defer alloc.free(full_name);
        return try alloc.dupeSentinel(u8, full_name, 0);
    }

    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;

        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(
                haystack[i .. i + needle.len],
                needle,
            )) return true;
        }

        return false;
    }

    //-------------------------------------------------------------------
    // Staleness tracking for refresh()

    /// Change signal for the font sources. Installing or removing a font
    /// updates the containing directory's mtime (NTFS bumps it when
    /// direct children are added/removed) and/or either font registry key's
    /// last-write time, so those events are detected. Overwriting an
    /// existing font file in place changes neither and is deliberately
    /// not detected — the next install/uninstall or app restart picks it
    /// up, and tracking per-file mtimes would make every staleness check
    /// a full directory walk.
    const ScanState = struct {
        system_mtime: ?i128,
        user_mtime: ?i128,
        registry_write: ?u64,
        machine_registry_write: ?u64 = null,

        fn eql(a: ScanState, b: ScanState) bool {
            return std.meta.eql(a, b);
        }
    };

    fn scanState(self: *const Windows) ScanState {
        return .{
            .system_mtime = if (self.system_dir) |dir| dirMtime(dir) else null,
            .user_mtime = if (self.user_dir) |dir| dirMtime(dir) else null,
            .registry_write = self.registryWrite(winreg.HKEY_CURRENT_USER),
            .machine_registry_write = self.registryWrite(winreg.HKEY_LOCAL_MACHINE),
        };
    }

    fn registryWrite(self: *const Windows, root: winreg.HKEY) ?u64 {
        if (comptime builtin.is_test) if (self.test_registry) |registry|
            return registry.last_write(registry.ctx, root);
        return registryLastWrite(root);
    }

    fn dirMtime(path: [:0]const u8) ?i128 {
        const io = global.io();
        var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return null;
        defer dir.close(io);
        const stat = dir.stat(io) catch return null;
        return stat.mtime.nanoseconds;
    }

    fn registryLastWrite(root: winreg.HKEY) ?u64 {
        var hkey: winreg.HKEY = 0;
        if (winreg.RegOpenKeyExW(
            root,
            fonts_subkey,
            0,
            winreg.KEY_READ,
            &hkey,
        ) != winreg.ERROR_SUCCESS) return null;
        defer _ = winreg.RegCloseKey(hkey);

        var ft: winreg.FILETIME = .{ .low = 0, .high = 0 };
        if (winreg.RegQueryInfoKeyW(
            hkey,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            &ft,
        ) != winreg.ERROR_SUCCESS) return null;
        return (@as(u64, ft.high) << 32) | ft.low;
    }

    //-------------------------------------------------------------------
    // Registry bindings (mirrors the pattern in src/apprt/win32.zig)

    const fonts_subkey = std.unicode.utf8ToUtf16LeStringLiteral(
        "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts",
    );
    const font_registry_roots = [_]winreg.HKEY{ winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE };

    const winreg = struct {
        const HKEY = usize;
        const HKEY_CURRENT_USER: HKEY = 0x80000001;
        const HKEY_LOCAL_MACHINE: HKEY = 0x80000002;
        const KEY_READ: u32 = 0x20019;
        const ERROR_SUCCESS: i32 = 0;
        const ERROR_MORE_DATA: i32 = 234;
        const ERROR_NO_MORE_ITEMS: i32 = 259;
        const REG_SZ: u32 = 1;
        const REG_EXPAND_SZ: u32 = 2;
        const FILETIME = extern struct { low: u32, high: u32 };

        extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: u32, samDesired: u32, phkResult: *HKEY) callconv(.winapi) i32;
        extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi) i32;
        extern "advapi32" fn RegQueryInfoKeyW(hKey: HKEY, lpClass: ?[*]u16, lpcchClass: ?*u32, lpReserved: ?*u32, lpcSubKeys: ?*u32, lpcbMaxSubKeyLen: ?*u32, lpcbMaxClassLen: ?*u32, lpcValues: ?*u32, lpcbMaxValueNameLen: ?*u32, lpcbMaxValueLen: ?*u32, lpcbSecurityDescriptor: ?*u32, lpftLastWriteTime: ?*FILETIME) callconv(.winapi) i32;
        extern "advapi32" fn RegEnumValueW(hKey: HKEY, dwIndex: u32, lpValueName: [*]u16, lpcchValueName: *u32, lpReserved: ?*u32, lpType: ?*u32, lpData: ?[*]u8, lpcbData: ?*u32) callconv(.winapi) i32;
        extern "kernel32" fn ExpandEnvironmentStringsW(lpSrc: [*:0]const u16, lpDst: ?[*]u16, nSize: u32) callconv(.winapi) u32;
    };
};

//-----------------------------------------------------------------------
// Tests. The helpers below are pure and run on every host; tests that
// touch the real filesystem, registry, or FreeType faces skip themselves
// off-Windows.

const testing = std.testing;

test "windowsSupportedFontFileHelper" {
    try testing.expect(Windows.supportedFontFile("foo.ttf"));
    try testing.expect(Windows.supportedFontFile("foo.OTF"));
    try testing.expect(Windows.supportedFontFile("foo.ttc"));
    try testing.expect(!Windows.supportedFontFile("foo.txt"));
    try testing.expect(!Windows.supportedFontFile("foo.fon"));
    try testing.expect(!Windows.supportedFontFile("foo"));
}

fn testRecord() Windows.Record {
    return .{
        .path = undefined,
        .face_index = 0,
        .family_name = "Cascadia Mono",
        .style_name = "Bold Italic",
        .full_name = "Cascadia Mono Bold Italic",
        .typographic_family = null,
        .typographic_style = null,
        .weight = 700,
        .monospace = true,
        .bold = true,
        .italic = true,
        .color = false,
        .variable = true,
        .coverage = null,
    };
}

test "windowsDescriptorMatchingHelper" {
    const record = testRecord();

    try testing.expect(Windows.matchesDescriptor(record, .{
        .family = "cascadia mono",
        .bold = true,
        .italic = true,
        .monospace = true,
    }));
    try testing.expect(!Windows.matchesDescriptor(record, .{
        .family = "Segoe UI",
    }));
}

test "windowsTypographicFamilyMatching" {
    // A weight-split family: the legacy family (name ID 1) that FreeType
    // reports differs from the typographic family (name ID 16) shown by
    // the Windows Fonts UI.
    var record = testRecord();
    record.family_name = "Cascadia Mono SemiLight";
    record.full_name = "Cascadia Mono SemiLight Bold Italic";
    record.typographic_family = "Cascadia Mono";

    try testing.expect(Windows.matchesDescriptor(record, .{
        .family = "Cascadia Mono",
    }));

    // Exact typographic match scores at the same tier as exact legacy
    // family match.
    const typographic_score = Windows.score(.{ .family = "cascadia mono" }, record);
    record.typographic_family = null;
    record.family_name = "Cascadia Mono";
    record.full_name = "Cascadia Mono Bold Italic";
    const legacy_score = Windows.score(.{ .family = "cascadia mono" }, record);
    try testing.expect(typographic_score & (1 << 19) != 0);
    try testing.expect(legacy_score & (1 << 19) != 0);
}

/// The four faces of a Nerd Fonts v3 family as the Windows scan sees
/// them: one legacy family name (name ID 1) shared by every face, one
/// typographic family (name ID 16) shared by every face, and the style
/// carried only by the subfamily name, the style flags and OS/2 weight.
fn nerdFontRecords() [4]Windows.Record {
    const base: Windows.Record = .{
        .path = undefined,
        .face_index = 0,
        .family_name = "JetBrainsMono NFM",
        .style_name = "Regular",
        .full_name = "JetBrainsMono NFM",
        .typographic_family = "JetBrainsMono Nerd Font Mono",
        .typographic_style = null,
        .weight = 400,
        .monospace = true,
        .bold = false,
        .italic = false,
        .color = false,
        .variable = false,
        .coverage = null,
    };

    var bold = base;
    bold.style_name = "Bold";
    bold.full_name = "JetBrainsMono NFM Bold";
    bold.weight = 700;
    bold.bold = true;

    var italic = base;
    italic.style_name = "Italic";
    italic.full_name = "JetBrainsMono NFM Italic";
    italic.italic = true;

    var bold_italic = base;
    bold_italic.style_name = "Bold Italic";
    bold_italic.full_name = "JetBrainsMono NFM Bold Italic";
    bold_italic.weight = 700;
    bold_italic.bold = true;
    bold_italic.italic = true;

    // Scan order is directory order, which puts Bold ahead of Regular.
    return .{ bold, bold_italic, italic, base };
}

test "windowsSystemFallbackPreferenceBreaksTies" {
    // Three faces that all cover the codepoint and score the same, the way
    // every regular-weight font containing a missing CJK or Thai codepoint
    // does. Without a preference the first one wins (scan order, i.e. file
    // name); with one, the face Windows named wins and nothing else moves.
    var first = testRecord();
    first.path = "C:\\Windows\\Fonts\\aaa-display.ttf";
    var second = testRecord();
    second.path = "C:\\Windows\\Fonts\\bbb-serif.ttc";
    second.face_index = 1;
    var third = testRecord();
    third.path = "C:\\Windows\\Fonts\\ccc-ui.ttf";
    const desc: Descriptor = .{ .codepoint = 0x4E2D, .size = 12, .bold = true, .italic = true };

    // Path matching uses CompareStringOrdinal, so Windows only.
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    try testing.expectEqual(Windows.fallbackRank(desc, first, null), Windows.fallbackRank(desc, third, null));

    // DirectWrite reports its own casing and separators.
    const records = [_]Windows.Record{ first, second, third };
    const all = [_]u32{ 0, 1, 2 };
    const preferred = Windows.preferredPath(&records, &all, .{ .path = "c:/windows/fonts/CCC-UI.TTF", .face_index = 0 });
    try testing.expectEqual(@as(?[*]const u8, third.path.ptr), preferred);
    try testing.expect(Windows.fallbackRank(desc, third, preferred) > Windows.fallbackRank(desc, first, preferred));
    try testing.expectEqual(Windows.fallbackRank(desc, first, null), Windows.fallbackRank(desc, first, preferred));
    try testing.expectEqual(Windows.fallbackRank(desc, second, null), Windows.fallbackRank(desc, second, preferred));

    // Same file, other face of a collection: not the one Windows named.
    try testing.expectEqual(@as(?[*]const u8, null), Windows.preferredPath(&records, &all, .{ .path = second.path, .face_index = 0 }));

    // A face that is not a candidate changes nothing.
    try testing.expectEqual(@as(?[*]const u8, null), Windows.preferredPath(&records, &.{ 0, 1 }, .{ .path = third.path, .face_index = 0 }));

    // A face the scan never indexed changes nothing.
    try testing.expectEqual(@as(?[*]const u8, null), Windows.preferredPath(&records, &all, .{ .path = "C:\\elsewhere\\x.ttf", .face_index = 0 }));

    // The preference outranks everything `score` can express, including a
    // face that matches the requested style better.
    var plain = third;
    plain.bold = false;
    plain.italic = false;
    plain.weight = 400;
    try testing.expect(Windows.fallbackRank(desc, first, null) > Windows.fallbackRank(desc, plain, null));
    try testing.expect(Windows.fallbackRank(desc, plain, plain.path.ptr) > Windows.fallbackRank(desc, first, plain.path.ptr));
}

test "windows system fallback puts DirectWrite's face first end to end" {
    // Real scan, real DirectWrite, for a CJK ideograph. The faces come
    // back in the plain `discover` order, except that the face Windows
    // names, if the scan indexed it and it has the codepoint, comes first.
    // Which font Windows names depends on the machine and locale, so it is
    // not asserted.
    if (comptime builtin.os.tag == .windows) {
        const alloc = testing.allocator;
        var font_lib = try Library.init(alloc);
        defer font_lib.deinit();
        var disco = Windows.init(font_lib);
        defer disco.deinit();
        disco.refresh();

        const desc: Descriptor = .{ .codepoint = 0x4E2D, .size = 12 };
        var mapped = (try disco.systemFallbackFor(alloc, desc)) orelse return error.TestUnexpectedResult;
        defer mapped.deinit(alloc);
        const preferred: Windows.Preferred = .{ .path = mapped.path, .face_index = mapped.face_index };

        const Face = struct { path: [:0]const u8, face_index: i32 };
        const collect = struct {
            fn all(it: *Windows.DiscoverIterator) ![]Face {
                var faces: std.ArrayListUnmanaged(Face) = .empty;
                errdefer {
                    for (faces.items) |face| testing.allocator.free(face.path);
                    faces.deinit(testing.allocator);
                }
                while (try it.next()) |found| {
                    var face = found;
                    defer face.deinit();
                    const path = try testing.allocator.dupeSentinel(u8, face.win.path, 0);
                    errdefer testing.allocator.free(path);
                    try faces.append(testing.allocator, .{ .path = path, .face_index = face.win.face_index });
                }
                return try faces.toOwnedSlice(testing.allocator);
            }

            fn free(faces: []Face) void {
                for (faces) |face| testing.allocator.free(face.path);
                testing.allocator.free(faces);
            }
        };

        var plain_it = try disco.discover(alloc, desc);
        defer plain_it.deinit();
        const plain = try collect.all(&plain_it);
        defer collect.free(plain);
        var ranked_it = try disco.discoverRanked(alloc, desc, preferred);
        defer ranked_it.deinit();
        const ranked = try collect.all(&ranked_it);
        defer collect.free(ranked);

        // The expected order: the plain one, with the face Windows named
        // moved to the front when the plain order has it.
        try testing.expectEqual(plain.len, ranked.len);
        const named: ?usize = for (plain, 0..) |face, i| {
            if (face.face_index == preferred.face_index and dwrite.samePath(face.path, preferred.path)) break i;
        } else null;
        var expected: std.ArrayListUnmanaged(Face) = .empty;
        defer expected.deinit(alloc);
        if (named) |i| try expected.append(alloc, plain[i]);
        for (plain, 0..) |face, i| {
            if (named != null and i == named.?) continue;
            try expected.append(alloc, face);
        }
        for (expected.items, ranked) |want, got| {
            try testing.expectEqualStrings(want.path, got.path);
            try testing.expectEqual(want.face_index, got.face_index);
        }
    } else return error.SkipZigTest;
}

test {
    _ = dwrite;
}

/// Mirror of discover(): filter, then take the highest score, the first
/// of equal scores winning as it does under the stable sort.
fn bestRecord(records: []const Windows.Record, desc: Descriptor) ?Windows.Record {
    var best: ?Windows.Record = null;
    var best_score: u32 = 0;
    for (records) |record| {
        if (!Windows.matchesDescriptor(record, desc)) continue;
        const current = Windows.score(desc, record);
        if (best == null or current > best_score) {
            best = record;
            best_score = current;
        }
    }
    return best;
}

fn bestStyleName(records: []const Windows.Record, desc: Descriptor) ?[]const u8 {
    const record = bestRecord(records, desc) orelse return null;
    return record.style_name;
}

fn bestFamilyName(records: []const Windows.Record, desc: Descriptor) ?[]const u8 {
    const record = bestRecord(records, desc) orelse return null;
    return record.family_name;
}

test "windowsStyleSelectionByTypographicFamily" {
    const records = nerdFontRecords();
    const typographic = "JetBrainsMono Nerd Font Mono";
    const legacy = "JetBrainsMono NFM";

    // The regression: every face shares the typographic family, so the
    // family bits tie and the unstyled request used to take whichever
    // face the scan saw first, which is Bold.
    try testing.expectEqualStrings("Regular", bestStyleName(&records, .{
        .family = typographic,
    }).?);
    try testing.expectEqualStrings("Bold", bestStyleName(&records, .{
        .family = typographic,
        .bold = true,
    }).?);
    try testing.expectEqualStrings("Italic", bestStyleName(&records, .{
        .family = typographic,
        .italic = true,
    }).?);
    try testing.expectEqualStrings("Bold Italic", bestStyleName(&records, .{
        .family = typographic,
        .bold = true,
        .italic = true,
    }).?);

    // The legacy-name path resolved correctly before this change, because
    // the Regular face's full name equals the family name and broke the
    // tie. It must keep doing so.
    try testing.expectEqualStrings("Regular", bestStyleName(&records, .{
        .family = legacy,
    }).?);
    try testing.expectEqualStrings("Bold", bestStyleName(&records, .{
        .family = legacy,
        .bold = true,
    }).?);
    try testing.expectEqualStrings("Bold Italic", bestStyleName(&records, .{
        .family = legacy,
        .bold = true,
        .italic = true,
    }).?);

    // An explicit style string still outranks the style flags, so
    // font-style can name a face the flags would rank lower.
    try testing.expectEqualStrings("Bold", bestStyleName(&records, .{
        .family = typographic,
        .style = "Bold",
    }).?);
}

test "windowsStyleSelectionWeightSplitFamily" {
    // Weight-split faces: the legacy family carries the weight and the
    // subfamily is "Regular", so only the OS/2 weight tells them apart.
    var light = nerdFontRecords()[3];
    light.family_name = "JetBrainsMono NFM Light";
    light.full_name = "JetBrainsMono NFM Light";
    light.typographic_style = "Light";
    light.weight = 300;

    var medium = light;
    medium.family_name = "JetBrainsMono NFM Medium";
    medium.full_name = "JetBrainsMono NFM Medium";
    medium.typographic_style = "Medium";
    medium.weight = 500;

    var extra_bold = light;
    extra_bold.family_name = "JetBrainsMono NFM ExtraBold";
    extra_bold.full_name = "JetBrainsMono NFM ExtraBold";
    extra_bold.typographic_style = "ExtraBold";
    extra_bold.weight = 800;

    const regular = nerdFontRecords()[3];
    const records = [_]Windows.Record{ light, medium, extra_bold, regular };
    const family = "JetBrainsMono Nerd Font Mono";

    // Every candidate here has style name "Regular", so the weight class
    // is the only discriminator for an unstyled request.
    try testing.expectEqualStrings("JetBrainsMono NFM", bestFamilyName(&records, .{
        .family = family,
    }).?);

    // A bold request has no bold-flagged face to take, so it falls to the
    // heaviest weight instead of being filtered down to nothing.
    try testing.expectEqualStrings("JetBrainsMono NFM ExtraBold", bestFamilyName(&records, .{
        .family = family,
        .bold = true,
    }).?);

    // The typographic subfamily is matchable as a style string even
    // though the legacy subfamily says "Regular".
    try testing.expectEqualStrings("JetBrainsMono NFM Medium", bestFamilyName(&records, .{
        .family = family,
        .style = "Medium",
    }).?);
}

test "windowsInspectFaceNerdFontFixture" {
    // End to end over the real Nerd Fonts v3 faces the repo vendors: the
    // names, style flags and weights come out of FreeType rather than out
    // of a fixture struct, and the unstyled request must land on Regular.
    const alloc = testing.allocator;
    const embedded = @import("embedded.zig");

    var lib = try freetype.Library.init();
    defer lib.deinit();

    const files = [_]struct { path: [:0]const u8, data: []const u8 }{
        .{ .path = "\\fixture\\JetBrainsMonoNerdFont-Bold.ttf", .data = embedded.test_nerd_font_bold },
        .{ .path = "\\fixture\\JetBrainsMonoNerdFont-BoldItalic.ttf", .data = embedded.test_nerd_font_bold_italic },
        .{ .path = "\\fixture\\JetBrainsMonoNerdFont-Italic.ttf", .data = embedded.test_nerd_font_italic },
        .{ .path = "\\fixture\\JetBrainsMonoNerdFont-Regular.ttf", .data = embedded.test_nerd_font },
    };

    var records: [files.len]Windows.Record = undefined;
    var built: usize = 0;
    defer for (records[0..built]) |*record| record.deinit(alloc);
    for (files, 0..) |file, i| {
        const face = try lib.initMemoryFace(file.data, 0);
        defer face.deinit();
        records[i] = try Windows.inspectFace(alloc, lib, file.path, face, 0);
        built += 1;
    }

    // What the scan reads off the files.
    try testing.expectEqualStrings("JetBrainsMono NF", records[3].family_name);
    try testing.expectEqualStrings("JetBrainsMono Nerd Font", records[3].typographic_family.?);
    try testing.expectEqual(@as(u16, 400), records[3].weight);
    try testing.expectEqual(@as(u16, 700), records[0].weight);
    try testing.expect(records[0].bold);
    try testing.expect(!records[3].bold);

    const family = "JetBrainsMono Nerd Font";
    try testing.expectEqualStrings("Regular", bestStyleName(&records, .{ .family = family }).?);
    try testing.expectEqualStrings("Bold", bestStyleName(&records, .{
        .family = family,
        .bold = true,
    }).?);
    try testing.expectEqualStrings("Italic", bestStyleName(&records, .{
        .family = family,
        .italic = true,
    }).?);
    try testing.expectEqualStrings("Bold Italic", bestStyleName(&records, .{
        .family = family,
        .bold = true,
        .italic = true,
    }).?);
}

test "windowsLocalizedFamilyNames" {
    // A vendored font with its family records, and in the second run its
    // style records, rewritten as Japanese ones. Each then reads the stored
    // UTF-16 text one byte late, which makes "JetB" four CJK characters.
    const alloc = testing.allocator;
    const name = "䨀攀琀䈀";
    var lib = try freetype.Library.init();
    defer lib.deinit();

    // With its English names, and with no other names at all.
    for ([_]bool{ true, false }) |keep_english| {
        const data = try alloc.dupe(u8, @import("embedded.zig").test_nerd_font);
        defer alloc.free(data);
        const directory = std.mem.indexOf(u8, data, "name").?;
        const table = std.mem.readInt(u32, data[directory + 8 ..][0..4], .big);
        const count = std.mem.readInt(u16, data[table + 2 ..][0..2], .big);
        for (0..count) |i| {
            const entry = data[table + 6 + 12 * i ..][0..12];
            const name_id = std.mem.readInt(u16, entry[6..8], .big);
            if (name_id != 1 and name_id != 16 and (keep_english or name_id != 2)) continue;
            // The font also has an English (UK) typographic family.
            if (keep_english and std.mem.readInt(u16, entry[4..6], .big) != 0x0809) continue;
            if (std.mem.readInt(u16, entry[0..2], .big) != 3) {
                // Hide the Macintosh names under an ID nothing reads.
                std.mem.writeInt(u16, entry[6..8], 255, .big);
                continue;
            }
            std.mem.writeInt(u16, entry[4..6], 0x0411, .big);
            std.mem.writeInt(u16, entry[8..10], 8, .big);
            std.mem.writeInt(u16, entry[10..12], std.mem.readInt(u16, entry[10..12], .big) + 1, .big);
        }

        const face = try lib.initMemoryFace(data, 0);
        defer face.deinit();
        var record = try Windows.inspectFace(alloc, lib, "\\fixture\\localized.ttf", face, 0);
        defer record.deinit(alloc);
        if (!keep_english) {
            try testing.expectEqualStrings(name, record.family_name);
            try testing.expectEqualStrings("刀攀最甀", record.style_name);
        }
        try testing.expect(Windows.matchesDescriptor(record, .{ .family = name }));
        try testing.expect(Windows.score(.{ .family = name }, record) & (1 << 19) != 0);
        try testing.expect(Windows.matchesDescriptor(record, .{ .family = "JetBrainsMono" }) == keep_english);
    }
}

test "windowsRegistryFontPathResolve" {
    const alloc = testing.allocator;
    const system_dir: []const u8 = "C:\\Windows\\Fonts";

    // Absolute paths pass through untouched.
    {
        const got = (try Windows.resolveRegistryFontPath(
            alloc,
            "C:\\Users\\me\\AppData\\Local\\Microsoft\\Windows\\Fonts\\Custom.ttf",
            system_dir,
        )).?;
        defer alloc.free(got);
        try testing.expectEqualStrings(
            "C:\\Users\\me\\AppData\\Local\\Microsoft\\Windows\\Fonts\\Custom.ttf",
            got,
        );
    }

    // UNC paths are absolute too.
    {
        const got = (try Windows.resolveRegistryFontPath(
            alloc,
            "\\\\server\\share\\font.otf",
            system_dir,
        )).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("\\\\server\\share\\font.otf", got);
    }

    // Bare file names resolve against the system fonts directory.
    {
        const got = (try Windows.resolveRegistryFontPath(alloc, "arial.ttf", system_dir)).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("C:\\Windows\\Fonts\\arial.ttf", got);
    }

    // Unsupported extensions and empty values resolve to nothing.
    try testing.expect(try Windows.resolveRegistryFontPath(alloc, "vgaoem.fon", system_dir) == null);
    try testing.expect(try Windows.resolveRegistryFontPath(alloc, "", system_dir) == null);
    try testing.expect(try Windows.resolveRegistryFontPath(alloc, "  ", system_dir) == null);

    // A bare name with no system dir available resolves to nothing.
    try testing.expect(try Windows.resolveRegistryFontPath(alloc, "arial.ttf", null) == null);
}

test "windowsFontPathDedupe" {
    const alloc = testing.allocator;

    var paths: std.ArrayListUnmanaged([:0]const u8) = .empty;
    defer {
        for (paths.items) |path| alloc.free(path);
        paths.deinit(alloc);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |key| alloc.free(key.*);
        seen.deinit(alloc);
    }

    try Windows.addUniquePath(alloc, &paths, &seen, "C:\\Windows\\Fonts\\Arial.TTF");
    try Windows.addUniquePath(alloc, &paths, &seen, "c:\\windows\\fonts\\arial.ttf");
    try Windows.addUniquePath(alloc, &paths, &seen, "C:\\Windows\\Fonts\\Consola.ttf");

    try testing.expectEqual(@as(usize, 2), paths.items.len);
    try testing.expectEqualStrings("C:\\Windows\\Fonts\\Arial.TTF", paths.items[0]);
    try testing.expectEqualStrings("C:\\Windows\\Fonts\\Consola.ttf", paths.items[1]);
}

test "windowsUtf16BeDecode" {
    const alloc = testing.allocator;

    // ASCII.
    {
        const got = try Windows.utf16BeToUtf8Alloc(alloc, "\x00A\x00r\x00i\x00a\x00l");
        defer alloc.free(got);
        try testing.expectEqualStrings("Arial", got);
    }

    // Non-ASCII BMP character (é = U+00E9).
    {
        const got = try Windows.utf16BeToUtf8Alloc(alloc, "\x00\xe9");
        defer alloc.free(got);
        try testing.expectEqualStrings("é", got);
    }

    // Surrogate pair (𝄞 = U+1D11E = D834 DD1E).
    {
        const got = try Windows.utf16BeToUtf8Alloc(alloc, "\xd8\x34\xdd\x1e");
        defer alloc.free(got);
        try testing.expectEqualStrings("𝄞", got);
    }

    // Odd byte counts are invalid.
    try testing.expectError(error.InvalidUtf16, Windows.utf16BeToUtf8Alloc(alloc, "\x00"));
}

test "windowsSfntNamePick" {
    const alloc = testing.allocator;
    const be = struct {
        // "Best" in UTF-16BE.
        const best = "\x00B\x00e\x00s\x00t";
        // "Other" in UTF-16BE.
        const other = "\x00O\x00t\x00h\x00e\x00r";
    };

    // Microsoft en-US beats Mac Roman.
    {
        const got = (try Windows.pickSfntName(alloc, &.{
            .{ .platform_id = 1, .encoding_id = 0, .language_id = 0, .string = "MacName" },
            .{ .platform_id = 3, .encoding_id = 1, .language_id = 0x0409, .string = be.best },
        })).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("Best", got);
    }

    // Any-English beats non-English.
    {
        const got = (try Windows.pickSfntName(alloc, &.{
            .{ .platform_id = 3, .encoding_id = 1, .language_id = 0x0407, .string = be.other },
            .{ .platform_id = 3, .encoding_id = 1, .language_id = 0x0809, .string = be.best },
        })).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("Best", got);
    }

    // A damaged preferred record can precede or follow the fallback.
    for ([_][]const u8{ "", "\x00", "\xd8\x00", "\x00\n", "\x00\x00" }) |invalid| {
        const got = try Windows.pickSfntName(alloc, &.{
            .{ .platform_id = 3, .encoding_id = 1, .language_id = 0x0409, .string = invalid },
            .{ .platform_id = 3, .encoding_id = 1, .language_id = 0x0809, .string = be.best },
            .{ .platform_id = 3, .encoding_id = 1, .language_id = 0x0409, .string = invalid },
        }) orelse return error.MissingFallback;
        defer alloc.free(got);
        try testing.expectEqualStrings("Best", got);
    }

    // An unusable record does not block another record of the same rank.
    {
        const got = try Windows.pickSfntName(alloc, &.{
            .{ .platform_id = 1, .encoding_id = 0, .language_id = 0, .string = "\t" },
            .{ .platform_id = 1, .encoding_id = 0, .language_id = 0, .string = "MacName" },
        }) orelse return error.MissingFallback;
        defer alloc.free(got);
        try testing.expectEqualStrings("MacName", got);
    }

    // Mac Roman ASCII works as a last resort.
    {
        const got = (try Windows.pickSfntName(alloc, &.{
            .{ .platform_id = 1, .encoding_id = 0, .language_id = 0, .string = "MacName" },
        })).?;
        defer alloc.free(got);
        try testing.expectEqualStrings("MacName", got);
    }

    // Mac Roman with high bytes is not decodable; nothing usable → null.
    try testing.expect((try Windows.pickSfntName(alloc, &.{
        .{ .platform_id = 1, .encoding_id = 0, .language_id = 0, .string = "Caf\xe9" },
    })) == null);
    try testing.expect((try Windows.pickSfntName(alloc, &.{})) == null);
}

test "windows coverage runs answer exactly what the cmap does" {
    // The runs built from FT_Get_Next_Char must agree with a direct
    // char-index lookup for every codepoint, gaps and supplementary planes
    // included (the Nerd Font maps plane 15 private use).
    const embedded = @import("embedded.zig");
    const alloc = testing.allocator;
    var lib = try freetype.Library.init();
    defer lib.deinit();
    const face = try lib.initMemoryFace(embedded.test_nerd_font, 0);
    defer face.deinit();

    const coverage = try Windows.extractCoverage(alloc, face);
    defer alloc.free(coverage);
    try testing.expect(coverage.len > 1);
    for (coverage[1..], coverage[0 .. coverage.len - 1]) |range, previous| {
        try testing.expect(range.first <= range.last);
        try testing.expect(range.first > previous.last + 1);
    }

    try face.selectCharmap(.unicode);
    var cp: u32 = 0;
    while (cp <= 0x10FFFF) : (cp += 1) {
        const expected = face.getCharIndex(cp) != null;
        if (coverageContains(coverage, cp) != expected) {
            std.debug.print("coverage disagrees with the cmap at U+{X}\n", .{cp});
            return error.TestUnexpectedResult;
        }
    }
}

test "windowsScanStateEql" {
    const a: Windows.ScanState = .{ .system_mtime = 1, .user_mtime = null, .registry_write = 42 };
    try testing.expect(a.eql(.{ .system_mtime = 1, .user_mtime = null, .registry_write = 42 }));
    try testing.expect(!a.eql(.{ .system_mtime = 2, .user_mtime = null, .registry_write = 42 }));
    try testing.expect(!a.eql(.{ .system_mtime = 1, .user_mtime = 0, .registry_write = 42 }));
    try testing.expect(!a.eql(.{ .system_mtime = 1, .user_mtime = null, .registry_write = null }));
    try testing.expect(!a.eql(.{ .system_mtime = 1, .user_mtime = null, .registry_write = 42, .machine_registry_write = 7 }));
    const machine: Windows.ScanState = .{ .system_mtime = null, .user_mtime = null, .registry_write = null, .machine_registry_write = 7 };
    try testing.expect(!machine.eql(.{ .system_mtime = null, .user_mtime = null, .registry_write = null }));
}

test "windows discovery end to end" {
    // The comptime branch keeps the Windows-only body (init/refresh and
    // the advapi32/kernel32 externs behind them) out of semantic analysis
    // on other hosts entirely.
    if (comptime builtin.os.tag == .windows) {
        const alloc = testing.allocator;

        var font_lib = try Library.init(alloc);
        defer font_lib.deinit();
        var disco = Windows.init(font_lib);
        defer disco.deinit();

        // First refresh scans; an immediate second refresh must be a cheap
        // no-op (unchanged state) and must not invalidate anything.
        disco.refresh();
        disco.refresh();

        // Arial ships with every Windows install.
        {
            var it = try disco.discover(alloc, .{ .family = "Arial", .size = 12 });
            defer it.deinit();
            var face = (try it.next()) orelse return error.TestUnexpectedResult;
            defer face.deinit();
            try testing.expect(face.hasCodepoint('A', null));
        }

        // Codepoint fallback across all fonts.
        {
            var it = try disco.discover(alloc, .{ .codepoint = 'A', .size = 12 });
            defer it.deinit();
            var face = (try it.next()) orelse return error.TestUnexpectedResult;
            defer face.deinit();
            try testing.expect(face.hasCodepoint('A', null));
        }
    } else return error.SkipZigTest;
}

const Fixture = struct { name: []const u8, data: []const u8 };

/// A discovery whose record set is exactly `fixtures`, written to `dir` and
/// scanned in this order, as if a scan of the font sources had found them.
fn fixtureDiscovery(dir: std.Io.Dir, fixtures: []const Fixture) !Windows {
    var font_lib = try Library.init(testing.allocator);
    defer font_lib.deinit();
    var disco = Windows.init(font_lib);
    errdefer disco.deinit();
    var lib = try freetype.Library.init();
    defer lib.deinit();

    var records: std.ArrayListUnmanaged(Windows.Record) = .empty;
    errdefer {
        for (records.items) |*record| record.deinit(disco.alloc);
        records.deinit(disco.alloc);
    }
    for (fixtures) |fixture| {
        try dir.writeFile(testing.io, .{ .sub_path = fixture.name, .data = fixture.data });
        const path = try dir.realPathFileAlloc(testing.io, fixture.name, testing.allocator);
        defer testing.allocator.free(path);
        const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
        defer testing.allocator.free(path_z);
        _ = try disco.scanPath(lib, path_z, &records);
    }

    disco.alloc.free(disco.records);
    disco.records = try records.toOwnedSlice(disco.alloc);
    disco.state = .{ .system_mtime = null, .user_mtime = null, .registry_write = null };
    return disco;
}

fn fixtureFonts() [3]Fixture {
    const embedded = @import("embedded.zig");
    return .{
        .{ .name = "a-inconsolata.ttf", .data = embedded.inconsolata },
        .{ .name = "b-geist-mono.ttf", .data = embedded.geist_mono },
        // The only fixture with Arabic.
        .{ .name = "c-kawkab-mono.ttf", .data = embedded.arabic },
    };
}

test "FONTVF HKLM paths and last-write changes reach the scan" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "machine-only.ttf", .data = @import("embedded.zig").regular });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "machine-only.ttf", testing.allocator);
    defer testing.allocator.free(path);
    const FixtureRegistry = struct {
        path: []const u8,
        machine_write: u64 = 7,
        user_reads: usize = 0,
        machine_reads: usize = 0,
        scanned: usize = 0,

        fn collect(ctx: *anyopaque, alloc: Allocator, root: Windows.winreg.HKEY, paths: *std.ArrayListUnmanaged([:0]const u8), seen: *std.StringHashMapUnmanaged(void)) error{OutOfMemory}!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (root) {
                Windows.winreg.HKEY_CURRENT_USER => self.user_reads += 1,
                Windows.winreg.HKEY_LOCAL_MACHINE => {
                    self.machine_reads += 1;
                    try Windows.addUniquePath(alloc, paths, seen, self.path);
                },
                else => unreachable,
            }
        }

        fn lastWrite(ctx: *anyopaque, root: Windows.winreg.HKEY) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return switch (root) {
                Windows.winreg.HKEY_CURRENT_USER => 3,
                Windows.winreg.HKEY_LOCAL_MACHINE => self.machine_write,
                else => unreachable,
            };
        }

        fn scan(ctx: *anyopaque, _: *Windows, scanned_path: [:0]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, self.path, scanned_path)) self.scanned += 1;
        }
    };
    var registry: FixtureRegistry = .{ .path = path };
    var disco: Windows = .{
        .alloc = testing.allocator,
        .system_dir = null,
        .user_dir = null,
        .records = try testing.allocator.alloc(Windows.Record, 0),
        .mutex = .init,
        .state = null,
        .test_registry = .{ .ctx = &registry, .collect = FixtureRegistry.collect, .last_write = FixtureRegistry.lastWrite },
        .test_scan_hook = .{ .ctx = &registry, .call = FixtureRegistry.scan },
    };
    defer disco.deinit();
    disco.refresh();
    try testing.expectEqual(@as(usize, 1), registry.user_reads);
    try testing.expectEqual(@as(usize, 1), registry.machine_reads);
    try testing.expectEqual(@as(usize, 1), registry.scanned);
    try testing.expectEqual(@as(usize, 1), disco.records.len);
    try testing.expectEqualStrings(path, disco.records[0].path);
    const state = disco.state orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?u64, 3), state.registry_write);
    try testing.expectEqual(@as(?u64, 7), state.machine_registry_write);
    disco.refresh();
    try testing.expectEqual(@as(u64, 1), disco.generation);
    // Only the machine timestamp changes: refresh must rescan, then settle.
    registry.machine_write = 8;
    disco.refresh();
    try testing.expectEqual(@as(u64, 2), disco.generation);
    try testing.expectEqual(@as(usize, 2), registry.scanned);
    disco.refresh();
    try testing.expectEqual(@as(u64, 2), disco.generation);
}

const CacheFixture = struct {
    dir: std.Io.Dir,
    user: ?[]const u8 = null,
    machine: ?[]const u8 = null,
    stamp: u64 = 1,
    inspections: usize = 0,

    fn collect(ctx: *anyopaque, alloc: Allocator, root: Windows.winreg.HKEY, paths: *std.ArrayListUnmanaged([:0]const u8), seen: *std.StringHashMapUnmanaged(void)) error{OutOfMemory}!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const path = if (root == Windows.winreg.HKEY_CURRENT_USER) self.user else self.machine;
        if (path) |p| try Windows.addUniquePath(alloc, paths, seen, p);
    }

    fn lastWrite(ctx: *anyopaque, _: Windows.winreg.HKEY) ?u64 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.stamp;
    }

    fn inspected(ctx: *anyopaque, _: *Windows, _: [:0]const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.inspections += 1;
    }

    fn fresh(self: *CacheFixture, system_dir: ?[]const u8) !Windows {
        self.inspections = 0;
        const alloc = testing.allocator;
        return .{
            .alloc = alloc,
            .system_dir = if (system_dir) |dir| try alloc.dupeSentinel(u8, dir, 0) else null,
            .user_dir = null,
            .records = &.{},
            .mutex = .init,
            .state = null,
            .test_registry = .{ .ctx = self, .collect = collect, .last_write = lastWrite },
            .test_scan_hook = .{ .ctx = self, .call = inspected },
            .test_cache_dir = self.dir,
        };
    }
};

test "windows font cache reuses inspections across launches and listing reads no cmaps" {
    const alloc = testing.allocator;
    const embedded = @import("embedded.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(dir);
    for ([_]Fixture{
        .{ .name = "variable.ttf", .data = embedded.variable },
        .{ .name = "regular.ttf", .data = embedded.test_nerd_font },
        // Not ASCII, which FreeType's own open would read in the ANSI code
        // page.
        .{ .name = "b\u{f6}ld.ttf", .data = embedded.test_nerd_font_bold },
    }) |fixture| try tmp.dir.writeFile(testing.io, .{ .sub_path = fixture.name, .data = fixture.data });

    var fixture: CacheFixture = .{ .dir = tmp.dir };
    var cold = try fixture.fresh(dir);
    defer cold.deinit();
    cold.refresh();
    try testing.expectEqual(3, fixture.inspections);
    try testing.expectEqual(3, cold.records.len);

    // Even a +list-fonts style query on a new discovery should need no
    // font contents. Compare all fields, including typographic names and
    // variable weight bounds, against the uncached FreeType result.
    var warm = try fixture.fresh(dir);
    defer warm.deinit();
    var listing = try warm.discover(alloc, .{});
    defer listing.deinit();
    try testing.expectEqual(0, fixture.inspections);
    try testing.expectEqualDeep(cold.records, warm.records);
    var count: usize = 0;
    while (try listing.nextForListing()) |face| {
        var item = face;
        defer item.deinit();
        count += 1;
    }
    try testing.expectEqual(3, count);
    try testing.expectEqual(0, warm.coverage_reads);

    // A normal discovery must still load coverage for the winning face.
    var it = try warm.discover(alloc, .{ .family = "JetBrainsMono Nerd Font", .bold = true });
    defer it.deinit();
    var bold = (try it.next()) orelse return error.TestUnexpectedResult;
    defer bold.deinit();
    try testing.expectEqualStrings("Bold", bold.win.style_name);
    try testing.expect(bold.hasCodepoint('A', null));
    try testing.expectEqual(1, warm.coverage_reads);

    // Overwriting a file need not change the directory or registry stamps.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b\u{f6}ld.ttf", .data = embedded.geist_mono });
    var replaced = try fixture.fresh(dir);
    defer replaced.deinit();
    replaced.refresh();
    try testing.expectEqual(1, fixture.inspections);
    try testing.expectEqual(3, replaced.records.len);
    try testing.expect(bestRecord(replaced.records, .{ .family = "Geist Mono" }) != null);
    try testing.expect(bestRecord(replaced.records, .{ .family = "JetBrainsMono Nerd Font", .bold = true }) == null);
}

test "windows font refresh retries a failed face allocation without publishing partial records" {
    try testScanAllocationFailure(.face);
}

test "windows font refresh retries a failed file mapping without publishing partial records" {
    for ([_]std.os.windows.Win32Error{ .NOT_ENOUGH_MEMORY, .OUTOFMEMORY, .COMMITMENT_LIMIT }) |err| {
        try testScanAllocationFailure(.{ .view = err });
    }
}

test "windows font refresh retries a failed variable axis lookup without publishing partial records" {
    try testScanAllocationFailure(.axis);
}

fn testScanAllocationFailure(failure: union(enum) { face, view: std.os.windows.Win32Error, axis }) !void {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one.ttf", .data = @import("embedded.zig").regular });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "twö.ttf", .data = @import("embedded.zig").variable });
    const one = try tmp.dir.realPathFileAlloc(testing.io, "one.ttf", alloc);
    defer alloc.free(one);
    const two = try tmp.dir.realPathFileAlloc(testing.io, "twö.ttf", alloc);
    defer alloc.free(two);
    var fixture: CacheFixture = .{ .dir = tmp.dir, .user = one };
    var disco = try fixture.fresh(null);
    defer disco.deinit();
    disco.refresh();
    try testing.expectEqual(1, disco.records.len);
    const generation = disco.generation;
    const state = disco.state.?;

    fixture.machine = two;
    fixture.stamp += 1;
    {
        switch (failure) {
            .face => disco.test_scan_hook.?.fail_face = 0,
            .view => |err| freetype.testing.map_view_error = err,
            .axis => Windows.test_fail_weight_axis = true,
        }
        defer disco.test_scan_hook.?.fail_face = null;
        defer freetype.testing.map_view_error = null;
        defer Windows.test_fail_weight_axis = false;
        disco.refresh();
        try testing.expectEqual(generation, disco.generation);
        try testing.expect(state.eql(disco.state.?));
        try testing.expectEqual(1, disco.records.len);
        try testing.expectEqualStrings(one, disco.records[0].path);
    }

    // No further source change. A successful retry publishes both faces.
    disco.refresh();
    try testing.expectEqual(generation + 1, disco.generation);
    try testing.expectEqual(2, disco.records.len);
    try testing.expectEqualStrings(two, disco.records[1].path);
    try testing.expect(disco.records[1].weight_axis != null);
}

test "windows font cache follows live registry paths and order, repairs corrupt data" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "one.ttf", "two.ttf" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = @import("embedded.zig").regular });
    const one = try tmp.dir.realPathFileAlloc(io, "one.ttf", alloc);
    defer alloc.free(one);
    const two = try tmp.dir.realPathFileAlloc(io, "two.ttf", alloc);
    defer alloc.free(two);
    var fixture: CacheFixture = .{ .dir = tmp.dir, .user = one, .machine = two };
    var disco = try fixture.fresh(null);
    defer disco.deinit();
    disco.refresh();
    try testing.expectEqual(2, fixture.inspections);
    try testing.expectEqual(2, disco.records.len);
    try testing.expectEqualStrings(one, disco.records[0].path);

    // Both paths remain valid. Ties follow the current order, and removing
    // a registration must drop its file even while that file still exists.
    fixture.inspections = 0;
    std.mem.swap(?[]const u8, &fixture.user, &fixture.machine);
    fixture.stamp += 1;
    disco.refresh();
    try testing.expectEqual(0, fixture.inspections);
    try testing.expectEqual(2, disco.records.len);
    try testing.expectEqualStrings(two, disco.records[0].path);
    fixture.machine = null;
    fixture.stamp += 1;
    disco.refresh();
    try testing.expectEqual(0, fixture.inspections);
    try testing.expectEqual(1, disco.records.len);
    try testing.expectEqualStrings(two, disco.records[0].path);

    const data = try tmp.dir.readFileAlloc(io, Cache.filename, alloc, .limited(1024 * 1024));
    defer alloc.free(data);
    try testing.expect(std.mem.indexOf(u8, data, two) == null);
    try testing.expect(data.len > 32);
    data[data.len - 1] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = Cache.filename, .data = data });
    for ([_]usize{ 1, 0 }) |expected| {
        var fresh = try fixture.fresh(null);
        defer fresh.deinit();
        fresh.refresh();
        try testing.expectEqual(expected, fixture.inspections);
        try testing.expectEqualDeep(disco.records, fresh.records);
    }

    // The filename is still registered but now inaccessible.
    try tmp.dir.deleteFile(io, "two.ttf");
    var gone = try fixture.fresh(null);
    defer gone.deinit();
    gone.refresh();
    try testing.expectEqual(0, gone.records.len);
}

test "FONTVF Lilex bold discovery applies weight without overriding explicit axes" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var disco = try fixtureDiscovery(tmp.dir, &.{.{
        .name = "Lilex-VF.ttf",
        .data = @embedFile("res/Lilex-VF.ttf"),
    }});
    defer disco.deinit();

    // A real variable font whose default face is regular, not bold.
    try testing.expect(disco.records[0].variable);
    try testing.expect(!disco.records[0].bold);
    try testing.expect(disco.records[0].weight < 600);
    const axis = disco.records[0].weight_axis orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(f64, 100), axis.minimum);
    try testing.expectEqual(@as(f64, 700), axis.maximum);
    var it = try disco.discover(alloc, .{ .family = "Lilex", .bold = true });
    defer it.deinit();
    var bold = (try it.next()) orelse return error.TestUnexpectedResult;
    defer bold.deinit();
    try testing.expectEqual(@as(usize, 1), bold.win.variations.len);
    try testing.expectEqual(Variation.Id.init("wght"), bold.win.variations[0].id);
    try testing.expectEqual(@as(f64, 700), bold.win.variations[0].value);
    var lib = try @import("main.zig").Library.init(alloc);
    defer lib.deinit();
    const opts: @import("face.zig").Options = .{ .size = .{ .points = 12 } };
    var loaded = try bold.load(lib, opts);
    defer loaded.deinit();
    var coords: [1]freetype.c.FT_Fixed = undefined;
    try loaded.face.getVarDesignCoordinates(&coords);
    try testing.expectEqual(@as(freetype.c.FT_Fixed, 700 * 65536), coords[0]);

    const axes = [_]Variation{.{ .id = .init("wght"), .value = 550 }};
    var explicit = try disco.discover(alloc, .{ .family = "Lilex", .bold = true, .variations = &axes });
    defer explicit.deinit();
    var custom = (try explicit.next()) orelse return error.TestUnexpectedResult;
    defer custom.deinit();
    try testing.expectEqualSlices(Variation, &axes, custom.win.variations);
    var loaded_custom = try custom.load(lib, opts);
    defer loaded_custom.deinit();
    try loaded_custom.face.getVarDesignCoordinates(&coords);
    try testing.expectEqual(@as(freetype.c.FT_Fixed, 550 * 65536), coords[0]);

    var regular = try disco.discover(alloc, .{ .family = "Lilex" });
    defer regular.deinit();
    var plain = (try regular.next()) orelse return error.TestUnexpectedResult;
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 0), plain.win.variations.len);
}

test "FONTVF mixed static and variable family preserves real Bold" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const embedded = @import("embedded.zig");
    const regular: Fixture = .{ .name = "JetBrainsMono-Regular.ttf", .data = embedded.regular };
    const bold: Fixture = .{ .name = "JetBrainsMono-Bold.ttf", .data = embedded.bold };
    const variable: Fixture = .{ .name = "JetBrainsMono[wght].ttf", .data = embedded.variable };
    // Both scan orders: a tie that merely happens to favor the first
    // static face would conceal a missing static preference.
    for ([_][3]Fixture{ .{ regular, bold, variable }, .{ variable, bold, regular } }) |fixtures| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var disco = try fixtureDiscovery(tmp.dir, &fixtures);
        defer disco.deinit();
        var it = try disco.discover(testing.allocator, .{ .family = "JetBrains Mono", .bold = true });
        defer it.deinit();
        var face = (try it.next()) orelse return error.TestUnexpectedResult;
        defer face.deinit();
        try testing.expect(std.mem.endsWith(u8, face.win.path, bold.name));
        try testing.expectEqual(@as(usize, 0), face.win.variations.len);
    }
}

test "FONTVF weight range eligibility ranking and other axes" {
    var vf = nerdFontRecords()[3];
    vf.variable = true;
    vf.weight_axis = .{ .minimum = 100, .maximum = 900 };
    const bold: Descriptor = .{ .bold = true };
    try testing.expect(Windows.matchesDescriptor(vf, bold));
    try testing.expectEqual(Windows.weight_rank_max, Windows.weightRank(bold, vf));
    // A normal request still prefers a regular-default VF to a bold face.
    var static_bold = vf;
    static_bold.variable = false;
    static_bold.weight_axis = null;
    static_bold.weight = 700;
    static_bold.bold = true;
    try testing.expect(Windows.score(.{}, vf) > Windows.score(.{}, static_bold));
    try testing.expect(Windows.score(bold, static_bold) > Windows.score(bold, vf));
    // A regular-default VF must keep the regular bucket even though its
    // axis can also serve bold. A static Medium exposes a lost bucket.
    var medium = static_bold;
    medium.weight = 500;
    medium.bold = false;
    try testing.expect(Windows.score(.{ .family = vf.family_name }, vf) >
        Windows.score(.{ .family = vf.family_name }, medium));
    // Non-bold queries retain their original ties and stable scan order.
    var static_regular = vf;
    static_regular.variable = false;
    static_regular.weight_axis = null;
    for ([_]Descriptor{ .{}, .{ .family = vf.family_name }, .{ .codepoint = 'A' }, .{ .italic = true } }) |desc| {
        try testing.expectEqual(Windows.score(desc, vf), Windows.score(desc, static_regular));
    }
    // Static preference breaks an otherwise equal score; it must not
    // override the pre-existing preference for a color-capable face.
    var color_vf = vf;
    color_vf.color = true;
    try testing.expect(Windows.score(bold, color_vf) > Windows.score(bold, static_bold));

    const other = [_]Variation{.{ .id = .init("wdth"), .value = 90 }};
    const combined = try Windows.faceVariations(testing.allocator, vf, true, &other);
    defer testing.allocator.free(combined);
    try testing.expectEqual(@as(usize, 2), combined.len);
    try testing.expectEqualDeep(other[0], combined[0]);
    try testing.expectEqualDeep(Variation{ .id = .init("wght"), .value = 700 }, combined[1]);
    try testing.expect(Windows.score(.{ .bold = true, .variations = &other }, vf) >
        Windows.score(.{ .bold = true, .variations = &other }, static_bold));

    vf.weight_axis.?.maximum = 599.5;
    try testing.expect(!Windows.matchesDescriptor(vf, bold));
    vf.weight_axis.?.maximum = 600;
    try testing.expect(Windows.matchesDescriptor(vf, bold));
    const limited = try Windows.faceVariations(testing.allocator, vf, true, &.{});
    defer testing.allocator.free(limited);
    // FreeType clamps the requested 700 to the face's supported range.
    try testing.expectEqual(@as(f64, 700), limited[0].value);
    try testing.expect(Windows.weightRank(bold, vf) < Windows.weight_rank_max);
    vf.weight_axis = null;
    try testing.expect(!Windows.matchesDescriptor(vf, bold));
    vf.weight_axis = .{ .minimum = 100, .maximum = 700 };
    vf.italic = true;
    try testing.expect(Windows.matchesDescriptor(vf, .{ .italic = true }));
    const italic_only = try Windows.faceVariations(testing.allocator, vf, false, &.{});
    defer testing.allocator.free(italic_only);
    try testing.expectEqual(@as(usize, 0), italic_only.len);
}

fn expectNoFace(disco: *Windows, codepoint: u32) !void {
    var it = try disco.discover(testing.allocator, .{ .codepoint = codepoint, .size = 12 });
    defer it.deinit();
    if (try it.next()) |face| {
        var found = face;
        found.deinit();
        return error.TestUnexpectedResult;
    }
}

test "windows discovery opens each face once for codepoints no font has" {
    // F121: every face that had never contained a queried codepoint was
    // reopened for each new one, so each codepoint no font has cost a
    // FreeType open of every installed face (about 570 here).
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var disco = try fixtureDiscovery(tmp.dir, &fixtureFonts());
    defer disco.deinit();
    const faces = disco.records.len;
    try testing.expectEqual(@as(usize, 3), faces);

    // The first codepoint no font has reads every face once...
    try expectNoFace(&disco, 0x10FE00);
    try testing.expectEqual(faces, disco.coverage_reads);

    // ...and after that no query opens a face: not the same codepoint again
    // (which is what its bold, italic and emoji lookups ask), nor another
    // codepoint no font has.
    try expectNoFace(&disco, 0x10FE00);
    try expectNoFace(&disco, 0x10FE01);
    try testing.expectEqual(faces, disco.coverage_reads);

    // A codepoint one face has is still found, from the coverage kept.
    var it = try disco.discover(testing.allocator, .{ .codepoint = 0x0627, .size = 12 });
    defer it.deinit();
    var face = (try it.next()) orelse return error.TestUnexpectedResult;
    defer face.deinit();
    try testing.expect(std.mem.endsWith(u8, face.win.path, "c-kawkab-mono.ttf"));
    try testing.expect(face.hasCodepoint(0x0627, null));
    try testing.expect(!face.hasCodepoint(0x10FE00, null));
    try testing.expectEqual(faces, disco.coverage_reads);
}

test "windows discovery reads faces only until one has the codepoint" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var disco = try fixtureDiscovery(tmp.dir, &fixtureFonts());
    defer disco.deinit();

    // Every fixture has 'A': the best-ranked face answers and no other
    // face is opened.
    var it = try disco.discover(testing.allocator, .{ .codepoint = 'A', .size = 12 });
    defer it.deinit();
    var first = (try it.next()) orelse return error.TestUnexpectedResult;
    defer first.deinit();
    try testing.expect(first.hasCodepoint('A', null));
    try testing.expectEqual(@as(usize, 1), disco.coverage_reads);

    // The others stay available, in rank order, for a caller that rejects
    // the first one (the resolver does, on presentation).
    var second = (try it.next()) orelse return error.TestUnexpectedResult;
    defer second.deinit();
    try testing.expect(!std.mem.eql(u8, first.win.path, second.win.path));
    try testing.expectEqual(@as(usize, 2), disco.coverage_reads);

    // A family query hands out coverage as well, for the faces it returns.
    var family = try disco.discover(testing.allocator, .{ .family = "Kawkab Mono", .size = 12 });
    defer family.deinit();
    var kawkab = (try family.next()) orelse return error.TestUnexpectedResult;
    defer kawkab.deinit();
    try testing.expect(kawkab.hasCodepoint(0x0627, null));
}

test "windows discovery iterator outlives a refresh that replaces the records" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var disco = try fixtureDiscovery(tmp.dir, &fixtureFonts());
    defer disco.deinit();

    var it = try disco.discover(testing.allocator, .{ .codepoint = 0x0627, .size = 12 });
    defer it.deinit();

    // What a refresh does to an iterator's view: the record set changes
    // under it (here the same records, reordered, so a stale index names
    // the wrong face) and the generation moves on.
    {
        disco.mutex.lockUncancelable(global.io());
        defer disco.mutex.unlock(global.io());
        std.mem.reverse(Windows.Record, disco.records);
        disco.generation +%= 1;
    }

    // The iterator reads its own copies' faces and keeps nothing on the
    // new records, which it cannot vouch for.
    var face = (try it.next()) orelse return error.TestUnexpectedResult;
    defer face.deinit();
    try testing.expect(std.mem.endsWith(u8, face.win.path, "c-kawkab-mono.ttf"));
    try testing.expect(face.hasCodepoint(0x0627, null));
    for (disco.records) |record| try testing.expect(record.coverage == null);
}

test "windows refreshExisting never starts or waits for a scan" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    // Before the first scan it does nothing; whoever needs the records
    // runs that scan.
    {
        var font_lib = try Library.init(testing.allocator);
        defer font_lib.deinit();
        var disco = Windows.init(font_lib);
        defer disco.deinit();
        disco.refreshExisting();
        try testing.expect(disco.state == null);
    }

    // While another thread scans it returns at once instead of waiting.
    // (Unblocked, it would find the fixture's state stale and rescan the
    // real font sources.)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var disco = try fixtureDiscovery(tmp.dir, &fixtureFonts());
    defer disco.deinit();
    disco.scan_mutex.lockUncancelable(global.io());
    disco.refreshExisting();
    disco.scan_mutex.unlock(global.io());
    try testing.expectEqual(@as(usize, 3), disco.records.len);
    try testing.expectEqual(@as(u64, 0), disco.generation);
}

test "windows discovery scan stopped between files publishes nothing" {
    // FLAKY-CLIFWD-CLOSE-01: a scan the owner stops ends before its next
    // file, and what it read so far is dropped rather than published as
    // if it were every installed font: the record set, state and
    // generation it would have replaced stay as they were.
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A published record set (the fixtures), and a rescan of their folder
    // alone, which finds it changed since.
    var disco = try fixtureDiscovery(tmp.dir, &fixtureFonts());
    defer disco.deinit();
    const published = disco.state.?;
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    if (disco.system_dir) |old| disco.alloc.free(old);
    disco.system_dir = try disco.alloc.dupeSentinel(u8, dir, 0);
    if (disco.user_dir) |old| disco.alloc.free(old);
    disco.user_dir = null;

    const Stop = struct {
        calls: usize = 0,
        fn call(ctx: *anyopaque, d: *Windows, _: [:0]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            d.stopScan();
        }
    };
    var stop: Stop = .{};
    disco.test_scan_hook = .{ .ctx = &stop, .call = Stop.call };

    // The rescan reads the first fixture, then stops.
    disco.refresh();
    try testing.expectEqual(@as(usize, 1), stop.calls);
    try testing.expectEqual(@as(usize, 3), disco.records.len);
    try testing.expect(disco.state.?.eql(published));
    try testing.expectEqual(@as(u64, 0), disco.generation);

    // A later scan stops before its first file.
    disco.refresh();
    try testing.expectEqual(@as(usize, 1), stop.calls);
    try testing.expectEqual(@as(usize, 3), disco.records.len);
    try testing.expectEqual(@as(u64, 0), disco.generation);
}
