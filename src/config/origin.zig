//! Where a config key's effective value came from: the origin record.
//!
//! It is derived from the config's replay log (`Config._replay_steps`), not
//! kept beside it. The loader appends every argument it applies to that log,
//! in order and with its place: the command line's arguments, each line of the
//! default config files, the files `config-file` names, and the lines of the
//! theme `theme` names (conditional on the light or dark state they were read
//! for). The last step that set a key is where its value came from. Clones and
//! the configs `loadTheme` and `changeConditionalState` rebuild keep the log,
//! so every config the app holds can answer, at the cost of one pass over it.
//!
//! A step counts when it applies now (its conditions match the config's
//! conditional state), when it parsed (the loader left no diagnostic at its
//! place), and when it sets the key: by name, through a compatibility name
//! (`Config.compatibility`), or as one of the keys `-e` implies (an `-e` with
//! a command; `shell-integration` only when `-e` made it `detect`). What the
//! log cannot see: a value written into a config in memory (a Settings draft,
//! or `finalize`'s own choices) leaves no step. Given a default config, `of`
//! tells such a value from the default and calls it `.derived`.
//!
//! Four keys `finalize` sets back to the command line's value over any file
//! read after the command line (an included file): `command`,
//! `initial-command`, `single-instance` and `default-profile`. For those the
//! command line's step is the origin whenever the config holds a command-line
//! value for them, which is what `finalize` applies; every config the app
//! holds has been finalized. Two more choices of `finalize` are followed: it
//! puts every `--elevated-profile-env=` it took over `env` (`elevatedEnv`),
//! and it settles `single-instance` and its alias `gtk-single-instance`
//! together (`SingleInstance`).

const std = @import("std");
const builtin = @import("builtin");
const cli_args = @import("../cli/args.zig");
const Location = @import("../cli/diagnostics.zig").Location;
const Config = @import("Config.zig");
const profile_map = @import("profile_map.zig");
const Key = @import("key.zig").Key;

pub const Origin = union(enum) {
    /// No step set the key, and its value is the default's (or no default
    /// config was given to compare with).
    default,

    /// A line of a file. `path` borrows from the config.
    file: File,

    /// The command line: the argument's index, as diagnostics count it.
    cli: usize,

    /// No step set the key, but its value is not the default's: something
    /// gave it a value after the layers were read.
    derived: Derivation,

    /// A step set the key, but the log has no place for it (an argument
    /// added without a location).
    unplaced,

    pub const File = struct {
        path: []const u8,
        /// 1-based, as diagnostics print it.
        line: usize,
        kind: FileKind,
    };
};

pub const FileKind = enum {
    /// A file the loader reads on its own: the default config files.
    config,
    /// A file named by `config-file`, in a file or on the command line.
    included,
    /// The file `theme` names, read for the current light or dark state.
    theme,
};

/// What gave a value no step set. More kinds belong here as the code that
/// makes such values learns to say so (a launch layer's recovery or default
/// profile, say); until then they are all `.automatic`.
pub const Derivation = enum {
    /// Code that wrote the config after it was read: `Config.finalize`,
    /// for one.
    automatic,
};

/// Where `key`'s effective value in `config` came from. `defaults` is a
/// default config, finalized as `config` was, to tell a value something gave
/// the key from the default; without it such a value reads as `.default`. A
/// returned path borrows from `config`.
///
/// A step loaded through an iterator with no `location` method has no place
/// (`.none`), so a problem the loader noted for it cannot be matched to it:
/// such a step counts as having set the key even when the loader refused
/// it, and the origin is `.unplaced`. Matching the problem by key alone
/// would also drop a later step of that key that was taken. No config the app
/// reads origins from is loaded that way: the command line, the config files
/// and a replay all give places. The one such iterator, for the arguments a
/// running instance is forwarded for a new window
/// (`ipc_server.ForwardedArgIterator`), loads that window's own config, which
/// nothing asks for an origin.
///
/// Each step's acceptance is checked against the loader's problems by a pass
/// over them. A caller that asks about many keys or many lines of one config
/// uses an `Index`, which looks them up instead.
pub fn of(config: *const Config, key: Key, defaults: ?*const Config) Origin {
    return scan(config, .list, key, defaults, false);
}

/// Where the config files' value of `key` came from: as `of`, counting only
/// lines of files (the command line's arguments, and any step the log has no
/// place for, are left out). For a value the files give but the command line
/// overrides in this process, which is the value Settings shows for
/// `default-profile` (`pane_launch.filesDefaultProfile`). `.default` when no
/// file set the key.
pub fn ofFiles(config: *const Config, key: Key) Origin {
    return scan(config, .list, key, null, true);
}

/// A config with its loader's problems indexed by place and key, for a
/// caller that asks about many keys or many lines of one config (Settings,
/// once for each config it holds). Whether a step was refused is then one
/// hash lookup, where the free functions take a pass over every problem, and
/// a config with thousands of refused lines made that quadratic. `of`,
/// `ofFiles` and `keysSet` answer as the free functions would. It borrows
/// `config`, which must not change or go away while the index is used.
pub const Index = struct {
    config: *const Config,
    refused: RefusedSet = .{},

    pub fn init(alloc: std.mem.Allocator, config: *const Config) std.mem.Allocator.Error!Index {
        var self: Index = .{ .config = config };
        errdefer self.refused.deinit(alloc);
        for (config._diagnostics.list.items) |diag| {
            // A step with no place is never matched to a problem (`of`).
            if (diag.location == .none) continue;
            try self.refused.put(alloc, .{ .name = diag.key, .location = diag.location }, {});
        }
        return self;
    }

    pub fn deinit(self: *Index, alloc: std.mem.Allocator) void {
        self.refused.deinit(alloc);
        self.* = undefined;
    }

    /// `config.origin.of`, with the index.
    pub fn of(self: *const Index, key: Key, defaults: ?*const Config) Origin {
        return scan(self.config, .{ .set = &self.refused }, key, defaults, false);
    }

    /// `config.origin.ofFiles`, with the index.
    pub fn ofFiles(self: *const Index, key: Key) Origin {
        return scan(self.config, .{ .set = &self.refused }, key, null, true);
    }

    /// The keys `step` (one of `fileSteps`) set, written to `out`: the key its
    /// name names, or the keys of the compatibility name it uses, each only
    /// when the loader took the step for it (the rule `of` counts by). None for
    /// a step the loader refused.
    pub fn keysSet(self: *const Index, step: FileStep, out: *[max_keys_per_step]Key) []const Key {
        return stepKeys(self.config, .{ .set = &self.refused }, step, out);
    }

    /// Where one field of one user profile got its value: the `profile-*`
    /// key `key`, the profile `id`, and for `profile-env` the variable `name`
    /// (null for any of the profile's variables). Ids and names compare
    /// ASCII case-insensitively, as the loader compares them.
    ///
    /// The origin is the last step that wrote that field, by the rules `of`
    /// counts a step by (it applies now, and the loader took it), in any
    /// layer:
    /// - a line for that id (and variable), its removal included (`<id>:`,
    ///   `<id>: NAME=`);
    /// - `profile-env = <id>:`, which takes back all of the profile's
    ///   variables, once one was set;
    /// - an empty value (`key =`), which takes back every profile's, once the
    ///   field was set.
    ///
    /// `profile-command = <id>:` makes a profile's other fields dormant without
    /// changing them, so it is the origin of the command only. `.default`
    /// when no step wrote the field, or for a key that is not a `profile-*`
    /// key. Settings' profile editor names the line that masks a saved
    /// field with this.
    pub fn ofProfile(self: *const Index, key: Key, id: []const u8, name: ?[]const u8) Origin {
        return profileScan(self.config, .{ .set = &self.refused }, key, id, name);
    }

    /// Whether one field of one user profile (as `ofProfile` names it, with
    /// `name` given for `profile-env`) has a value from the steps that are not
    /// lines of the file `path` (`same` compares paths): the field as it
    /// would be without that file's lines, read in the loader's order, so a
    /// later removal in another file counts. Settings' profile editor asks
    /// this before taking a field out of the file it saves to: when another
    /// file still gives the field a value, deleting the line is not enough,
    /// and it writes the field's removal instead. For `profile-env` with
    /// `name` null (any of the profile's variables), a variable taken back
    /// by name does not count against the others, so the answer leans to
    /// yes: only `<id>:` and `profile-env =` clear them.
    pub fn givesElsewhere(self: *const Index, key: Key, id: []const u8, name: ?[]const u8, path: []const u8, same: SamePath) bool {
        const kind = profileKind(key) orelse return false;
        var live = false;
        for (self.config._replay_steps.items) |step| {
            const text: []const u8, const location: Location = switch (step) {
                .arg => |arg| .{ arg.value, arg.location },
                .conditional_arg => |arg| applies: {
                    for (arg.conditions) |cond| {
                        if (!self.config._conditional_state.match(cond)) break :applies .{ "", .none };
                    }
                    break :applies .{ arg.arg, arg.location };
                },
                .@"-e" => break,
                .expand, .diagnostic => continue,
            };
            if (location == .file and same(location.file.path, path)) continue;
            switch (profileStepEffect(self.config, .{ .set = &self.refused }, kind, key, text, location, id, name)) {
                .none => {},
                .set => live = true,
                // Asked about any of a profile's variables (`name` null),
                // one taken back leaves the others: only a reset clears them.
                .removed => if (kind != .env or name != null) {
                    live = false;
                },
                .reset => live = false,
            }
        }
        return live;
    }
};

fn profileKind(key: Key) ?profile_map.Kind {
    return switch (key) {
        .@"profile-command" => .command,
        .@"profile-name" => .name,
        .@"profile-working-directory" => .text,
        .@"profile-env" => .env,
        else => null,
    };
}

fn profileScan(config: *const Config, refused: Refused, key: Key, id: []const u8, name: ?[]const u8) Origin {
    const kind = profileKind(key) orelse return .default;
    var last: ?Candidate = null;
    for (config._replay_steps.items) |step| switch (step) {
        .arg => |arg| if (profileStepWrites(config, refused, kind, key, arg.value, arg.location, id, name, last != null)) {
            last = .{ .location = arg.location };
        },
        .conditional_arg => |arg| {
            var theme = false;
            const applies = for (arg.conditions) |cond| {
                if (cond.key == .theme) theme = true;
                if (!config._conditional_state.match(cond)) break false;
            } else true;
            if (applies and profileStepWrites(config, refused, kind, key, arg.arg, arg.location, id, name, last != null))
                last = .{ .location = arg.location, .theme = theme };
        },
        // The arguments after `-e` are its command's words.
        .@"-e" => break,
        .expand, .diagnostic => {},
    };
    return if (last) |found| found.origin(config) else .default;
}

/// Whether the argument `text` wrote the field `ofProfile` asks about.
/// `seen`: whether an earlier step wrote it, since a value that takes
/// everything back changes only what was there.
fn profileStepWrites(config: *const Config, refused: Refused, kind: profile_map.Kind, key: Key, text: []const u8, location: Location, id: []const u8, name: ?[]const u8, seen: bool) bool {
    return switch (profileStepEffect(config, refused, kind, key, text, location, id, name)) {
        .none => false,
        .set, .removed => true,
        .reset => seen,
    };
}

/// What the argument `text` did to one field of one profile.
const ProfileEffect = enum {
    none,
    /// Gave it a value.
    set,
    /// Removed it by name: `<id>:` (a profile's removal, for
    /// `profile-command`), or `<id>: NAME=`.
    removed,
    /// Took it back with everything else: `key =`, or `profile-env = <id>:`.
    reset,
};

fn profileStepEffect(config: *const Config, refused: Refused, kind: profile_map.Kind, key: Key, text: []const u8, location: Location, id: []const u8, name: ?[]const u8) ProfileEffect {
    if (!stepSets(config, refused, text, location, key)) return .none;
    const eq = std.mem.indexOfScalar(u8, text, '=') orelse return .none;
    const value = std.mem.trim(u8, text[eq + 1 ..], &std.ascii.whitespace);
    if (value.len == 0) return .reset;
    const parsed = switch (kind) {
        inline else => |k| profile_map.check(k, value),
    } catch return .none;
    if (!std.ascii.eqlIgnoreCase(parsed.id, id)) return .none;
    if (kind != .env) return if (parsed.text.len == 0) .removed else .set;
    if (parsed.text.len == 0) return .reset;
    const sign = std.mem.indexOfScalar(u8, parsed.text, '=') orelse return .none;
    if (name) |wanted| {
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, parsed.text[0..sign], &std.ascii.whitespace), wanted)) return .none;
    }
    return if (std.mem.trim(u8, parsed.text[sign + 1 ..], &std.ascii.whitespace).len == 0) .removed else .set;
}

/// A problem the loader noted: the name it gave and where (`Index`).
const Problem = struct {
    name: []const u8,
    location: Location,
};

const RefusedSet = std.HashMapUnmanaged(Problem, void, struct {
    pub fn hash(_: @This(), problem: Problem) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(problem.name);
        switch (problem.location) {
            .none => hasher.update("n"),
            .cli => |at| {
                hasher.update("c");
                hasher.update(std.mem.asBytes(&at));
            },
            .file => |file| {
                hasher.update("f");
                hasher.update(file.path);
                hasher.update(std.mem.asBytes(&file.line));
            },
        }
        return hasher.final();
    }

    pub fn eql(_: @This(), a: Problem, b: Problem) bool {
        return std.mem.eql(u8, a.name, b.name) and samePlace(a.location, b.location);
    }
}, std.hash_map.default_max_load_percentage);

/// Where `stepSets` looks for the loader's problems: the config's list, read
/// in full for each question, or an `Index`'s set.
const Refused = union(enum) {
    list,
    set: *const RefusedSet,

    fn at(self: Refused, config: *const Config, name: []const u8, location: Location) bool {
        switch (self) {
            .list => for (config._diagnostics.list.items) |diag| {
                if (std.mem.eql(u8, diag.key, name) and samePlace(diag.location, location)) return true;
            },
            .set => |set| return set.contains(.{ .name = name, .location = location }),
        }
        return false;
    }
};

/// How many lines of one file set a key, and the last of them.
pub const Lines = struct {
    count: u32 = 0,
    /// 1-based, as diagnostics print it; 0 when `count` is 0.
    last: usize = 0,
};

/// Compares two paths, for a caller that names a file in other letters than
/// the loader did.
pub const SamePath = *const fn (a: []const u8, b: []const u8) bool;

/// A step at a line of a file that applies now, as the loader recorded it.
pub const FileStep = struct {
    /// 1-based.
    line: usize,
    /// The argument, as `cli.args.LineIterator` gives the line
    /// (`--key=value`). Borrows from the config.
    text: []const u8,
    location: Location,
};

/// The steps at lines of the file `path` that apply now (their conditions
/// match), in line order, from one pass over the log. `same` compares paths.
/// A step the loader refused is among them: `Index.keysSet` says which keys a
/// step set. The texts borrow from `config`; the slice is the caller's, from
/// `alloc`.
pub fn fileSteps(alloc: std.mem.Allocator, config: *const Config, path: []const u8, same: SamePath) std.mem.Allocator.Error![]FileStep {
    var steps: std.ArrayList(FileStep) = .empty;
    errdefer steps.deinit(alloc);
    for (config._replay_steps.items) |step| switch (step) {
        .arg => |arg| try addFileStep(alloc, &steps, arg.value, arg.location, path, same),
        .conditional_arg => |arg| {
            const applies = for (arg.conditions) |cond| {
                if (!config._conditional_state.match(cond)) break false;
            } else true;
            if (applies) try addFileStep(alloc, &steps, arg.arg, arg.location, path, same);
        },
        // The arguments after `-e` are its command's words. The loader puts
        // every file's lines before the marker.
        .@"-e" => break,
        .expand, .diagnostic => {},
    };
    // In line order already, unless the file was read more than once.
    std.sort.block(FileStep, steps.items, {}, struct {
        fn lessThan(_: void, a: FileStep, b: FileStep) bool {
            return a.line < b.line;
        }
    }.lessThan);
    return steps.toOwnedSlice(alloc);
}

fn addFileStep(alloc: std.mem.Allocator, steps: *std.ArrayList(FileStep), text: []const u8, location: Location, path: []const u8, same: SamePath) std.mem.Allocator.Error!void {
    const file = switch (location) {
        .file => |file| file,
        .cli, .none => return,
    };
    if (!same(file.path, path)) return;
    try steps.append(alloc, .{ .line = file.line, .text = text, .location = location });
}

/// The most keys one step sets (`Index.keysSet`).
pub const max_keys_per_step = most: {
    var most: usize = 1;
    for (compatibility) |entry| most = @max(most, entry.keys.len);
    break :most most;
};

/// `Index.keysSet`.
fn stepKeys(config: *const Config, refused: Refused, step: FileStep, out: *[max_keys_per_step]Key) []const Key {
    if (!std.mem.startsWith(u8, step.text, "--")) return out[0..0];
    const body = step.text[2..];
    const eq = std.mem.indexOfScalar(u8, body, '=');
    const name = body[0 .. eq orelse body.len];
    const value: ?[]const u8 = if (eq) |at| body[at + 1 ..] else null;
    // As `setsKey`: a compatibility name whose handler takes the value sets
    // its keys; otherwise the name is the key.
    var own: [1]Key = undefined;
    const candidates: []const Key = for (compatibility) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            if (entry.applies(value)) break entry.keys;
            break &.{};
        }
    } else &.{};
    const keys: []const Key = if (candidates.len != 0) candidates else if (std.meta.stringToEnum(Key, name)) |key| named: {
        own[0] = key;
        break :named &own;
    } else &.{};
    var n: usize = 0;
    for (keys) |key| if (stepSets(config, refused, step.text, step.location, key)) {
        out[n] = key;
        n += 1;
    };
    return out[0..n];
}

/// A step's place, kept as `scan` passes over the log. Only the step that
/// wins is made an `Origin` (`place`): telling an included file from the
/// others looks its path up among every `config-file` name, so doing that
/// for each step a lookup passes would multiply the steps by the names.
const Candidate = struct {
    location: Location,
    theme: bool = false,

    fn origin(self: Candidate, config: *const Config) Origin {
        return place(config, self.location, self.theme);
    }
};

fn scan(config: *const Config, refused: Refused, key: Key, defaults: ?*const Config, comptime files_only: bool) Origin {
    var last: ?Candidate = null;
    // The last command-line step that set the key (`restoredFromCli`).
    var last_cli: ?Candidate = null;
    // `finalize` settles these two keys together (`SingleInstance`).
    const single_instance = key == .@"single-instance" or key == .@"gtk-single-instance";
    var fold: SingleInstance = .{};
    // The last `--elevated-profile-env=` the loader took (`elevatedEnv`).
    var elevated: ?Candidate = null;
    // Whether an `-e` with a command set the key.
    var by_e = false;
    const steps = config._replay_steps.items;
    for (steps, 0..) |step, i| switch (step) {
        .arg => |arg| if (!files_only or arg.location == .file) {
            if (stepSets(config, refused, arg.value, arg.location, key)) {
                last = .{ .location = arg.location };
                if (arg.location == .cli and (key != .@"single-instance" or
                    std.mem.startsWith(u8, arg.value, "--single-instance="))) last_cli = last;
            }
            if (single_instance) fold.see(config, refused, arg.value, arg.location, false);
            if (key == .env and elevatedEnv(arg.value, arg.location)) elevated = .{ .location = arg.location };
        },
        .conditional_arg => |arg| {
            var theme = false;
            const applies = for (arg.conditions) |cond| {
                if (cond.key == .theme) theme = true;
                if (!config._conditional_state.match(cond)) break false;
            } else true;
            if (applies and (!files_only or arg.location == .file)) {
                if (stepSets(config, refused, arg.arg, arg.location, key)) last = .{ .location = arg.location, .theme = theme };
                if (single_instance) fold.see(config, refused, arg.arg, arg.location, theme);
            }
        },
        // The arguments after `-e` are its command's, not settings. An `-e`
        // with no command after it was refused (the loader noted "missing
        // command"), and set none of the keys it implies.
        .@"-e" => |location| {
            const has_command = i + 1 < steps.len and steps[i + 1] == .arg;
            if (!files_only and has_command and setByE(config, key)) {
                last = .{ .location = location };
                by_e = true;
            }
            break;
        },
        .expand, .diagnostic => {},
    };
    if (single_instance and !by_e) if (fold.decided()) |found| return found.origin(config);
    if (!files_only) if (last_cli) |found| if (restoredFromCli(config, key)) return found.origin(config);
    // `finalize` puts these over `env` once every file has been read.
    if (elevated) |found| return found.origin(config);
    if (last) |found| return found.origin(config);
    const reference = defaults orelse return .default;
    return switch (key) {
        inline else => |comptime_key| if (config.changed(reference, comptime_key)) .{ .derived = .automatic } else .default,
    };
}

/// Whether `finalize` sets `key` back to a value the command line gave it, over
/// what a file read after the command line set (`pane_launch.finalizeCliLaunch`,
/// and the `default-profile` the command line names for this process).
fn restoredFromCli(config: *const Config, key: Key) bool {
    return switch (key) {
        .command => config._launch.command_cli != null,
        .@"initial-command" => config._launch.initial_command_cli != null,
        .@"single-instance" => config._launch.single_instance_cli != null,
        .@"default-profile" => config._launch.default_profile_cli != null,
        else => false,
    };
}

/// Whether the argument `text`, applied at `location`, set `key`. `refused`
/// is where the loader's problems are looked up.
fn stepSets(config: *const Config, refused: Refused, text: []const u8, location: Location, key: Key) bool {
    if (!std.mem.startsWith(u8, text, "--")) return false;
    const body = text[2..];
    const eq = std.mem.indexOfScalar(u8, body, '=');
    const name = body[0 .. eq orelse body.len];
    const value: ?[]const u8 = if (eq) |at| body[at + 1 ..] else null;
    if (!setsKey(name, value, key)) return false;
    // A key whose value is any text cannot refuse one, so a problem noted at
    // its line is about what the value names (`finalize` checks
    // `default-profile`, `profile-order` and `profile-hidden`), and the line
    // set it all the same.
    if (value != null and takesAnyText(key)) return true;
    // A line that did not parse set nothing; the loader noted it there.
    if (location != .none and refused.at(config, name, location)) return false;
    return !ofNoProfile(config, key, value orelse "");
}

/// Whether a line that gives the `profile-*` key `key` the value `value`
/// writes a field of a profile no `profile-command` line names, live or
/// removed. `finalize` drops such a field, and notes the problem at the last
/// line that wrote it only (`pane_launch.finalizeProfiles`).
fn ofNoProfile(config: *const Config, key: Key, value: []const u8) bool {
    const parsed = switch (profileKind(key) orelse return false) {
        .command => return false,
        inline else => |kind| profile_map.check(kind, std.mem.trim(u8, value, &std.ascii.whitespace)),
    } catch return false;
    return !config.@"profile-command".contains(parsed.id);
}

/// Whether `key`'s field takes any text it is given: a string, or a list of
/// strings.
fn takesAnyText(key: Key) bool {
    return switch (key) {
        inline else => |k| comptime anyText: {
            const T = @FieldType(Config, @tagName(k));
            const U = switch (@typeInfo(T)) {
                .optional => |optional| optional.child,
                else => T,
            };
            break :anyText U == [:0]const u8 or U == []const u8 or U == Config.RepeatableString;
        },
    };
}

/// Whether an argument named `name` with `value` sets `key`, compatibility
/// names included.
fn setsKey(name: []const u8, value: ?[]const u8, key: Key) bool {
    for (compatibility) |entry| if (std.mem.eql(u8, entry.name, name)) {
        if (entry.applies(value)) return std.mem.indexOfScalar(Key, entry.keys, key) != null;
        break;
    };
    return std.mem.eql(u8, name, @tagName(key));
}

/// The keys a config line written with compatibility name `name` can set
/// (empty for a name that is none), and whether it is a plain rename: one
/// key, set whatever the value, so the line is an assignment of that key
/// and can be written again as one (Settings' patcher,
/// `settingsAssignmentKey`). A name that sets several keys, or a key only
/// for some values, is no rename.
pub const Alias = struct {
    keys: []const Key,
    renamed: ?Key,
};

pub fn alias(name: []const u8) Alias {
    for (compatibility) |entry| if (std.mem.eql(u8, entry.name, name)) return .{
        .keys = entry.keys,
        .renamed = if (entry.when == .always and entry.keys.len == 1) entry.keys[0] else null,
    };
    return .{ .keys = &.{}, .renamed = null };
}

/// The keys `Config.compatibility`'s handlers set, and when. A handler runs
/// only when the field's own parser refuses the argument, so a name that is
/// also a field (`gtk-tabs-location`) sets the field for any other value.
const Compatibility = struct {
    name: []const u8,
    keys: []const Key,
    when: union(enum) { always, value: []const u8, truthy },

    fn applies(self: Compatibility, value: ?[]const u8) bool {
        return switch (self.when) {
            .always => true,
            .value => |wanted| std.mem.eql(u8, value orelse "", wanted),
            // As the handlers read it; a value they refuse leaves a diagnostic.
            .truthy => cli_args.parseBool(value orelse "t") catch false,
        };
    }
};

const compatibility = [_]Compatibility{
    .{ .name = "background-blur-radius", .keys = &.{.@"background-blur"}, .when = .always },
    .{ .name = "adw-toolbar-style", .keys = &.{.@"gtk-toolbar-style"}, .when = .always },
    .{ .name = "gtk-tabs-location", .keys = &.{.@"window-show-tab-bar"}, .when = .{ .value = "hidden" } },
    .{ .name = "gtk-single-instance", .keys = &.{ .@"single-instance", .@"gtk-single-instance" }, .when = .{ .value = "desktop" } },
    .{ .name = "cursor-invert-fg-bg", .keys = &.{ .@"cursor-color", .@"cursor-text" }, .when = .truthy },
    .{ .name = "selection-invert-fg-bg", .keys = &.{ .@"selection-foreground", .@"selection-background" }, .when = .truthy },
    .{ .name = "bold-is-bright", .keys = &.{.@"bold-color"}, .when = .truthy },
    // Ghostty 1.4's names. `scrollback-limit` is no field any more, so its
    // handler takes every value. `copy-on-select` is still a field: its
    // handler takes `true` and `false`, the field every other value, and
    // either way the key it sets is `copy-on-select`.
    .{ .name = "scrollback-limit", .keys = &.{.@"scrollback-limit-bytes"}, .when = .always },
    .{ .name = "copy-on-select", .keys = &.{.@"copy-on-select"}, .when = .always },
};

/// Whether an `-e` with a command set `key` (`Config.applyECommand`): the
/// keys it always sets, and `shell-integration` unless that is `none`, which
/// `-e` leaves as it is. `finalize` applies `-e` again over every file, so
/// the value in `config` is the one `-e` left.
fn setByE(config: *const Config, key: Key) bool {
    if (key == .@"shell-integration") return config.@"shell-integration" != .none;
    return impliedByE(key);
}

/// What `Config.finalize` reads to settle `single-instance` and its GTK alias
/// `gtk-single-instance` together. Each key holds what the last accepted
/// assignment to it left there, a reset to the default (`detect`) included;
/// for `single-instance` the command line's wins over a file read after it.
/// `finalize` then takes `single-instance` unless it holds `detect`, else the
/// alias unless it holds `detect`, works out a `detect` that is left, and
/// gives the alias the result. So both keys have one origin: if the last
/// accepted assignment to `single-instance` leaves it other than `detect`,
/// that assignment's; otherwise, if the last accepted assignment to the alias
/// leaves it other than `detect`, that one's. An earlier
/// `single-instance = false` that a later `single-instance = detect` replaced
/// does not count: the alias decides then. An accepted `-e` sets both after
/// every file (`Config.applyECommand`) and is theirs. When both keys hold
/// `detect`, each key's own last step is its origin, as for any other key: a
/// `gtk-single-instance = desktop` line, which sets both to `detect`, names
/// both.
const SingleInstance = struct {
    single: ?Set = null,
    explicit_cli: ?Set = null,
    alias: ?Set = null,

    const Set = struct { candidate: Candidate, detect: bool };

    fn see(self: *SingleInstance, config: *const Config, refused: Refused, text: []const u8, location: Location, theme: bool) void {
        if (stepSets(config, refused, text, location, .@"single-instance")) {
            self.single = .{ .candidate = .{ .location = location, .theme = theme }, .detect = setsDetect(text) };
            // The desktop compatibility assignment writes both fields but
            // finalizeCliLaunch restores only an explicit canonical option.
            if (location == .cli and config._launch.single_instance_cli != null and
                std.mem.startsWith(u8, text, "--single-instance=")) self.explicit_cli = self.single;
        }
        if (stepSets(config, refused, text, location, .@"gtk-single-instance"))
            self.alias = .{ .candidate = .{ .location = location, .theme = theme }, .detect = setsDetect(text) };
    }

    /// The step whose value both keys hold, or null when `finalize` worked it
    /// out from `detect`.
    fn decided(self: SingleInstance) ?Candidate {
        if (self.explicit_cli orelse self.single) |set| if (!set.detect) return set.candidate;
        if (self.alias) |set| if (!set.detect) return set.candidate;
        return null;
    }
};

/// Whether the argument `text`, which set `single-instance` or
/// `gtk-single-instance`, left it `detect`: an empty value resets it to that
/// default, and `desktop`, the alias's compatibility value, sets both keys to
/// it.
fn setsDetect(text: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, text, '=') orelse return true;
    const value = text[eq + 1 ..];
    const Value = Config.GtkSingleInstance;
    const set: Value = if (value.len == 0) Value.default else std.meta.stringToEnum(Value, value) orelse .detect;
    return set == .detect;
}

/// Whether the argument `text`, applied at `location`, is an
/// `--elevated-profile-env=NAME=VALUE` the loader took
/// (`Config.consumeManuallyHook`): not a file's line, and with a name before
/// the `=`. `finalize` puts every one it took over `env` once every file has
/// been read, so the last is where `env`'s value came from, over a file read
/// after the command line. The words of `-e`'s command are not arguments,
/// and `scan` stops before them.
fn elevatedEnv(text: []const u8, location: Location) bool {
    if (builtin.os.tag != .windows) return false;
    const prefix = "--elevated-profile-env=";
    if (location == .file or !std.mem.startsWith(u8, text, prefix)) return false;
    const eq = std.mem.indexOfScalar(u8, text[prefix.len..], '=') orelse return false;
    return eq > 0;
}

/// The keys `-e` always sets (see `initial-command`'s documentation).
fn impliedByE(key: Key) bool {
    return switch (key) {
        .@"initial-command",
        .@"single-instance",
        .@"gtk-single-instance",
        .@"quit-after-last-window-closed",
        .@"quit-after-last-window-closed-delay",
        => true,
        else => false,
    };
}

fn place(config: *const Config, location: Location, theme: bool) Origin {
    return switch (location) {
        .none => .unplaced,
        .cli => |index| .{ .cli = index },
        .file => |file| .{ .file = .{
            .path = file.path,
            .line = file.line,
            .kind = if (theme) .theme else if (included(config, file.path)) .included else .config,
        } },
    };
}

/// Whether `path` is one of the files `config-file` names. A pass over every
/// name (the list keeps a name given more than once), so it is asked only
/// for the step that wins (`Candidate`).
fn included(config: *const Config, path: []const u8) bool {
    for (config.@"config-file".value.items) |entry| {
        if (builtin.is_test) test_included_comparisons += 1;
        const named = switch (entry) {
            .optional, .required => |named| named,
        };
        if (std.mem.eql(u8, named, path)) return true;
    }
    return false;
}

/// For tests: how many `config-file` names `included` has compared.
var test_included_comparisons: usize = 0;

fn samePlace(a: Location, b: Location) bool {
    return switch (a) {
        .none => b == .none,
        .cli => |index| b == .cli and b.cli == index,
        .file => |file| b == .file and b.file.line == file.line and std.mem.eql(u8, b.file.path, file.path),
    };
}

test "origin: every compatibility name is mapped to the keys its handler sets" {
    for (Config.compatibility.keys()) |name| {
        const known = for (compatibility) |entry| {
            if (std.mem.eql(u8, entry.name, name)) break true;
        } else false;
        errdefer std.debug.print("origin: no mapping for compatibility name {s}\n", .{name});
        try std.testing.expect(known);
    }
}

test "origin: a compatibility name alias reads as a plain rename is one" {
    // Its handler is `compatibilityRenamed` to that key, or the name is the
    // key's own (`copy-on-select`), so a line with it can be written back
    // as an assignment of the key.
    inline for (compatibility) |entry| if (comptime alias(entry.name).renamed) |key| {
        errdefer std.debug.print("origin: {s} is no plain rename of {s}\n", .{ entry.name, @tagName(key) });
        const own = comptime std.mem.eql(u8, entry.name, @tagName(key));
        try std.testing.expect(own or Config.compatibility.get(entry.name).? == cli_args.compatibilityRenamed(Config, @tagName(key)));
    };
}

/// Command-line arguments with the places `Config.loadCliArgs` gives them.
const TestArgs = struct {
    list: []const []const u8,
    index: usize = 0,

    pub fn next(self: *TestArgs) ?[]const u8 {
        if (self.index >= self.list.len) return null;
        defer self.index += 1;
        return self.list[self.index];
    }

    /// The index of the argument `next` returned last.
    pub fn location(self: *const TestArgs, _: std.mem.Allocator) std.mem.Allocator.Error!?Location {
        return .{ .cli = self.index - 1 };
    }
};

fn expectFile(origin: Origin, path: []const u8, line: usize, kind: FileKind) !void {
    errdefer std.debug.print("origin: {any}\n", .{origin});
    try std.testing.expect(origin == .file);
    try std.testing.expectEqualStrings(path, origin.file.path);
    try std.testing.expectEqual(line, origin.file.line);
    try std.testing.expectEqual(kind, origin.file.kind);
}

test "origin: the last line that parsed, an included file, the command line, compatibility names and the default" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "included.conf", .data = "\nfont-size = 15\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "font-size = 12\n" ++
        "font-size = 13\n" ++
        "font-size = abc\n" ++
        "config-file = included.conf\n" ++
        "scrollback-limit = 5\n" ++
        "bold-is-bright = true\n" ++
        "cursor-invert-fg-bg = false\n" ++
        "gtk-tabs-location = hidden\n" ++
        "copy-on-select = true\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "included.conf", alloc);
    defer alloc.free(included_path);

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    var args: TestArgs = .{ .list = &.{"--window-padding-balance=true"} };
    try cfg.loadIter(alloc, &args);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();

    // The included file is read after the file that names it, and wins.
    try std.testing.expectEqual(@as(f32, 15), cfg.@"font-size");
    try expectFile(of(&cfg, .@"font-size", null), included_path, 2, .included);
    // `scrollback-limit` is the compatibility name of `scrollback-limit-bytes`
    // since Ghostty 1.4.
    try std.testing.expectEqual(@as(usize, 5), cfg.@"scrollback-limit-bytes".value);
    try expectFile(of(&cfg, .@"scrollback-limit-bytes", null), path, 5, .config);
    // `copy-on-select = true` is the field's own name with a value only its
    // compatibility handler takes (Ghostty 1.4's values).
    try std.testing.expect(cfg.@"copy-on-select" != .none);
    try expectFile(of(&cfg, .@"copy-on-select", null), path, 9, .config);
    try expectFile(of(&cfg, .@"config-file", null), path, 4, .config);
    // Compatibility names set the keys their handlers set, and only those.
    try expectFile(of(&cfg, .@"bold-color", null), path, 6, .config);
    try std.testing.expect(of(&cfg, .@"cursor-color", null) == .default);
    try expectFile(of(&cfg, .@"window-show-tab-bar", null), path, 8, .config);
    try std.testing.expect(of(&cfg, .@"gtk-tabs-location", null) == .default);
    try std.testing.expect(of(&cfg, .@"window-padding-balance", null) == .cli);
    try std.testing.expect(of(&cfg, .@"font-family", null) == .default);

    // A clone keeps the log, and with it every origin.
    var copy = try cfg.clone(alloc);
    defer copy.deinit();
    try expectFile(of(&copy, .@"font-size", null), included_path, 2, .included);
}

test "origin: a line that did not parse is not where the value came from" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "font-size = 13\nfont-size = abc\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.finalize();
    try std.testing.expectEqual(@as(f32, 13), cfg.@"font-size");
    try expectFile(of(&cfg, .@"font-size", null), path, 1, .config);
}

test "origin: a theme's lines, and the config's own lines over them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mytheme", .data = "background = #101010\nforeground = #202020\n" });
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mytheme", alloc);
    defer alloc.free(theme_path);
    const text = try std.fmt.allocPrint(alloc, "theme = {s}\nforeground = #303030\n", .{theme_path});
    defer alloc.free(text);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.finalize();
    try expectFile(of(&cfg, .background, null), theme_path, 1, .theme);
    try expectFile(of(&cfg, .foreground, null), path, 2, .config);
    try expectFile(of(&cfg, .theme, null), path, 1, .config);
    // The theme's lines were read for the light state; in the other one
    // they do not apply.
    try std.testing.expectEqual(@as(@TypeOf(cfg._conditional_state.theme), .light), cfg._conditional_state.theme);
    cfg._conditional_state.theme = .dark;
    try std.testing.expect(of(&cfg, .background, null) == .default);
    try expectFile(of(&cfg, .foreground, null), path, 2, .config);
}

test "origin: -e sets the keys it implies, and its command's words set nothing" {
    const alloc = std.testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var args: TestArgs = .{ .list = &.{ "--font-size=11", "-e", "cmd.exe", "--font-size=99" } };
    try cfg.loadIter(alloc, &args);
    try cfg.finalize();
    try std.testing.expectEqual(@as(f32, 11), cfg.@"font-size");
    try std.testing.expectEqual(Origin{ .cli = 0 }, of(&cfg, .@"font-size", null));
    try std.testing.expectEqual(Origin{ .cli = 1 }, of(&cfg, .@"initial-command", null));
    try std.testing.expectEqual(Origin{ .cli = 1 }, of(&cfg, .@"quit-after-last-window-closed", null));
    try std.testing.expect(of(&cfg, .@"scrollback-limit-bytes", null) == .default);
}

test "origin: a command-line value finalize restores over an included file is the command line's" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "command = pwsh.exe\ninitial-command = pwsh.exe\ndefault-profile = pwsh\nfont-size = 15\nsingle-instance = true\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "config-file = x.conf\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.conf", alloc);
    defer alloc.free(included_path);

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    var args: TestArgs = .{ .list = &.{ "--command=cmd.exe", "--initial-command=cmd.exe", "--default-profile=cmd", "--font-size=11", "--single-instance=false" } };
    try cfg.loadIter(alloc, &args);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();

    // The included file is read after the command line; `finalize` puts the
    // command line's values back for these four, and not for the others.
    try std.testing.expectEqualStrings("cmd.exe", cfg.command.?.shell);
    try std.testing.expectEqual(Origin{ .cli = 0 }, of(&cfg, .command, null));
    try std.testing.expectEqualStrings("cmd.exe", cfg.@"initial-command".?.shell);
    try std.testing.expectEqual(Origin{ .cli = 1 }, of(&cfg, .@"initial-command", null));
    try std.testing.expectEqualStrings("cmd", cfg.@"default-profile".?);
    try std.testing.expectEqual(Origin{ .cli = 2 }, of(&cfg, .@"default-profile", null));
    try std.testing.expectEqual(Config.GtkSingleInstance.false, cfg.@"single-instance");
    try std.testing.expectEqual(Origin{ .cli = 4 }, of(&cfg, .@"single-instance", null));
    // The files' own value, which Settings shows, came from the included file;
    // a key no file sets has no file origin.
    try expectFile(ofFiles(&cfg, .@"default-profile"), included_path, 3, .included);
    try std.testing.expect(ofFiles(&cfg, .@"font-family") == .default);
    try std.testing.expectEqual(@as(f32, 15), cfg.@"font-size");
    try expectFile(of(&cfg, .@"font-size", null), included_path, 4, .included);
}

test "origin: a line finalize reports a problem at still set the key" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "\ndefault-profile = pwsh\nprofile-order = no profile at all\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "command = cmd.exe\nconfig-file = x.conf\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.conf", alloc);
    defer alloc.free(included_path);

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();

    // A config file's `command` leaves `default-profile` unused, and
    // `profile-order` names nothing: `finalize` says so at their lines.
    var noted: usize = 0;
    for (cfg._diagnostics.list.items) |diag| {
        if (std.mem.eql(u8, diag.key, "default-profile") or std.mem.eql(u8, diag.key, "profile-order")) noted += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), noted);
    try std.testing.expectEqualStrings("pwsh", cfg.@"default-profile".?);
    try expectFile(of(&cfg, .@"default-profile", null), included_path, 2, .included);
    try expectFile(of(&cfg, .@"profile-order", null), included_path, 3, .included);
}

test "origin: rejected -e does not change origins" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "quit-after-last-window-closed = false\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    var args: TestArgs = .{ .list = &.{"-e"} };
    try cfg.loadIter(alloc, &args);
    try cfg.finalize();
    // `-e` with no command is refused: the file's value stays, and so does
    // its origin.
    try std.testing.expect(!cfg._diagnostics.empty());
    try std.testing.expect(!cfg.@"quit-after-last-window-closed");
    try expectFile(of(&cfg, .@"quit-after-last-window-closed", null), path, 1, .config);
    try std.testing.expect(of(&cfg, .@"initial-command", null) == .default);
}

/// Command-line arguments with no places: `cli.Location.fromIter` gives
/// `.none` for an iterator without a `location` method.
const PlainArgs = struct {
    list: []const []const u8,
    index: usize = 0,

    pub fn next(self: *PlainArgs) ?[]const u8 {
        if (self.index >= self.list.len) return null;
        defer self.index += 1;
        return self.list[self.index];
    }
};

test "origin: ofFiles counts only lines of files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "font-size = 13\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);

    // A step with no place after a file's line: the file's line stays the
    // files' origin, though `of` says the value came from somewhere unplaced.
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    var args: PlainArgs = .{ .list = &.{"--font-size=15"} };
    try cfg.loadIter(alloc, &args);
    try cfg.finalize();
    try std.testing.expectEqual(@as(f32, 15), cfg.@"font-size");
    try std.testing.expect(of(&cfg, .@"font-size", null) == .unplaced);
    try expectFile(ofFiles(&cfg, .@"font-size"), path, 1, .config);

    // With no file line, no file is the origin.
    var bare = try Config.default(alloc);
    defer bare.deinit();
    var more: PlainArgs = .{ .list = &.{"--font-size=15"} };
    try bare.loadIter(alloc, &more);
    try bare.finalize();
    try std.testing.expect(ofFiles(&bare, .@"font-size") == .default);
}

/// Load `path` (holding `text`), the command line `args`, and the files
/// `config-file` names, and finalize, as the app does.
fn loadWithArgs(alloc: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, text: []const u8, args: []const []const u8) !Config {
    try dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = text });
    var cfg = try Config.default(alloc);
    errdefer cfg.deinit();
    try cfg.loadFile(alloc, path);
    var it: TestArgs = .{ .list = args };
    try cfg.loadIter(alloc, &it);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();
    return cfg;
}

/// `command` when it is a shell command, or a test failure (not a panic) for
/// none or a direct one.
fn shellCommand(command: ?Config.Command) ![:0]const u8 {
    const value = command orelse return error.TestUnexpectedResult;
    if (value != .shell) return error.TestUnexpectedResult;
    return value.shell;
}

/// That `cfg` holds `-e cmd.exe`'s values, and names the `-e` at `index` as
/// where they came from.
fn expectE(cfg: *const Config, index: usize) !void {
    const initial = cfg.@"initial-command" orelse return error.TestExpectedEqual;
    try std.testing.expect(initial == .direct);
    try std.testing.expectEqualStrings("cmd.exe", initial.direct[0]);
    try std.testing.expect(cfg.@"quit-after-last-window-closed");
    try std.testing.expectEqual(Origin{ .cli = index }, of(cfg, .@"initial-command", null));
    try std.testing.expectEqual(Origin{ .cli = index }, of(cfg, .@"quit-after-last-window-closed", null));
}

test "origin: -e wins over an included file with or without a theme, and is named as the command line's" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "quit-after-last-window-closed = false\ninitial-command = pwsh.exe\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mytheme", .data = "background = #101010\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.conf", alloc);
    defer alloc.free(included_path);
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mytheme", alloc);
    defer alloc.free(theme_path);
    const themed = try std.fmt.allocPrint(alloc, "config-file = x.conf\ntheme = {s}\n", .{theme_path});
    defer alloc.free(themed);
    const config_file_arg = try std.fmt.allocPrint(alloc, "--config-file={s}", .{included_path});
    defer alloc.free(config_file_arg);

    // No theme: nothing replays the log, and before `finalize` applied `-e`
    // again the include's values won here.
    {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, "config-file = x.conf\n", &.{ "-e", "cmd.exe" });
        defer cfg.deinit();
        try expectE(&cfg, 0);
    }
    // A theme replays the log with `-e` last, so `-e` won here before the
    // loader change too: the rule is the same with or without a theme, and
    // an origin that let includes win would fail here.
    {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, themed, &.{ "-e", "cmd.exe" });
        defer cfg.deinit();
        try expectE(&cfg, 0);
    }
    // The include named on the command line, as a reload with
    // `--config-file` reads it.
    {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, "font-size = 12\n", &.{ config_file_arg, "-e", "cmd.exe" });
        defer cfg.deinit();
        try expectE(&cfg, 1);
    }
    // An `-e` refused for want of a command: the include's values and
    // origins stand.
    {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, "config-file = x.conf\n", &.{"-e"});
        defer cfg.deinit();
        try std.testing.expect(!cfg.@"quit-after-last-window-closed");
        try std.testing.expectEqualStrings("pwsh.exe", try shellCommand(cfg.@"initial-command"));
        try expectFile(of(&cfg, .@"quit-after-last-window-closed", null), included_path, 1, .included);
        try expectFile(of(&cfg, .@"initial-command", null), included_path, 2, .included);
    }
}

test "origin: a refused -e leaves an accepted --initial-command= the origin, with or without a theme" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "initial-command = pwsh.exe\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mytheme", .data = "background = #101010\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mytheme", alloc);
    defer alloc.free(theme_path);
    const themed = try std.fmt.allocPrint(alloc, "config-file = x.conf\ntheme = {s}\n", .{theme_path});
    defer alloc.free(themed);

    for ([_][]const u8{ "config-file = x.conf\n", themed }) |text| {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, text, &.{ "--initial-command=cmd.exe", "-e" });
        defer cfg.deinit();
        try std.testing.expectEqualStrings("cmd.exe", try shellCommand(cfg.@"initial-command"));
        try std.testing.expectEqual(Origin{ .cli = 0 }, of(&cfg, .@"initial-command", null));
    }
}

test "origin: -e's shell-integration is -e's unless it is none, with or without a theme" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mytheme", .data = "background = #101010\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mytheme", alloc);
    defer alloc.free(theme_path);
    const themed = try std.fmt.allocPrint(alloc, "config-file = x.conf\ntheme = {s}\n", .{theme_path});
    defer alloc.free(themed);

    const Case = struct { include: []const u8, want: Config.ShellIntegration, by_e: bool };
    for ([_]Case{
        // `-e` turns `fish` into `detect`, and is where the value came from.
        .{ .include = "shell-integration = fish\n", .want = .detect, .by_e = true },
        // `-e` leaves `none`, and the include's line stands.
        .{ .include = "shell-integration = none\n", .want = .none, .by_e = false },
    }) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = case.include });
        const x_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.conf", alloc);
        defer alloc.free(x_path);
        for ([_][]const u8{ "config-file = x.conf\n", themed }) |text| {
            errdefer std.debug.print("origin: -e shell-integration case {s}", .{case.include});
            var cfg = try loadWithArgs(alloc, tmp.dir, path, text, &.{ "-e", "cmd.exe" });
            defer cfg.deinit();
            try std.testing.expectEqual(case.want, cfg.@"shell-integration");
            if (case.by_e)
                try std.testing.expectEqual(Origin{ .cli = 0 }, of(&cfg, .@"shell-integration", null))
            else
                try expectFile(of(&cfg, .@"shell-integration", null), x_path, 1, .included);
        }
    }
}

test "origin: after a light/dark flip, -e's values and their origin still agree" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "quit-after-last-window-closed = false\ninitial-command = pwsh.exe\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);

    var cfg = try loadWithArgs(alloc, tmp.dir, path, "config-file = x.conf\n", &.{ "-e", "cmd.exe" });
    defer cfg.deinit();
    try expectE(&cfg, 0);
    // A new conditional state replays the log into a new config and
    // finalizes it.
    cfg._conditional_set.insert(.theme);
    var flipped = (try cfg.changeConditionalState(.{ .theme = .dark })) orelse return error.TestUnexpectedResult;
    defer flipped.deinit();
    try expectE(&flipped, 0);
}

test "origin: -e and the command-line settings around it" {
    const alloc = std.testing.allocator;
    const Case = struct {
        args: []const []const u8,
        /// `initial-command`'s words, or null for none.
        words: ?[]const []const u8,
        initial: Origin,
        /// `command`, when the case sets it.
        command: ?[]const u8 = null,
    };
    for ([_]Case{
        // An empty word is still a word: `-e` is taken.
        .{ .args = &.{ "-e", "" }, .words = &.{""}, .initial = .{ .cli = 0 } },
        // Nothing after `-e`: it is refused.
        .{ .args = &.{"-e"}, .words = null, .initial = .default },
        // Everything after `-e` is its command's, a flag and a second `-e`
        // included.
        .{ .args = &.{ "-e", "cmd.exe", "--font-size=99" }, .words = &.{ "cmd.exe", "--font-size=99" }, .initial = .{ .cli = 0 } },
        .{ .args = &.{ "-e", "-e", "cmd.exe" }, .words = &.{ "-e", "cmd.exe" }, .initial = .{ .cli = 0 } },
        .{ .args = &.{ "-e", "foo.exe", "--initial-command=x.exe" }, .words = &.{ "foo.exe", "--initial-command=x.exe" }, .initial = .{ .cli = 0 } },
        // `-e` after `--initial-command=` wins over it.
        .{ .args = &.{ "--initial-command=x.exe", "-e", "foo.exe" }, .words = &.{"foo.exe"}, .initial = .{ .cli = 1 } },
        // `--command=` and `-e` set different keys, and both stand.
        .{ .args = &.{ "--command=vim.exe", "-e", "foo.exe" }, .words = &.{"foo.exe"}, .initial = .{ .cli = 1 }, .command = "vim.exe" },
    }) |case| {
        errdefer std.debug.print("origin: -e case {d} argument(s), first {s}\n", .{ case.args.len, case.args[0] });
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var args: TestArgs = .{ .list = case.args };
        try cfg.loadIter(alloc, &args);
        try cfg.finalize();
        if (case.words) |words| {
            const initial = cfg.@"initial-command" orelse return error.TestExpectedEqual;
            try std.testing.expect(initial == .direct);
            try std.testing.expectEqual(words.len, initial.direct.len);
            for (words, initial.direct) |want, have| try std.testing.expectEqualStrings(want, have);
        } else try std.testing.expect(cfg.@"initial-command" == null);
        try std.testing.expectEqual(case.initial, of(&cfg, .@"initial-command", null));
        // A setting among `-e`'s words sets nothing.
        try std.testing.expect(cfg.@"font-size" != 99);
        try std.testing.expect(of(&cfg, .@"font-size", null) == .default);
        if (case.command) |command| {
            try std.testing.expectEqualStrings(command, try shellCommand(cfg.command));
            try std.testing.expectEqual(Origin{ .cli = 0 }, of(&cfg, .command, null));
        }
    }
}

test "origin: a value no step set is derived when it differs from the default" {
    const alloc = std.testing.allocator;
    var defaults = try Config.default(alloc);
    defer defaults.deinit();
    try defaults.finalize();
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.finalize();
    try std.testing.expect(of(&cfg, .@"font-size", &defaults) == .default);
    cfg.@"font-size" = defaults.@"font-size" + 4;
    try std.testing.expectEqual(Origin{ .derived = .automatic }, of(&cfg, .@"font-size", &defaults));
    // Without a default config to compare with, it reads as the default.
    try std.testing.expect(of(&cfg, .@"font-size", null) == .default);
}

test "origin: desktop compatibility does not replace an explicit launch option" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alias.conf", .data = "gtk-single-instance = false\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "alias.conf", alloc);
    defer alloc.free(included_path);
    for ([_]bool{ false, true }) |detect| {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, "config-file = alias.conf\n", &.{
            if (detect) "--single-instance=detect" else "--single-instance=true",
            "--gtk-single-instance=desktop",
        });
        defer cfg.deinit();
        try std.testing.expectEqual(if (detect) Config.GtkSingleInstance.false else Config.GtkSingleInstance.true, cfg.@"single-instance");
        for ([_]Key{ .@"single-instance", .@"gtk-single-instance" }) |key| {
            const origin = of(&cfg, key, null);
            if (detect) try expectFile(origin, included_path, 1, .included) else try std.testing.expectEqual(Origin{ .cli = 0 }, origin);
        }
    }
}

test "origin: single-instance and its alias gtk-single-instance name the step finalize took both values from, with or without a theme" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mytheme", .data = "background = #101010\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mytheme", alloc);
    defer alloc.free(theme_path);
    const theme_line = try std.fmt.allocPrint(alloc, "theme = {s}\n", .{theme_path});
    defer alloc.free(theme_line);
    var defaults = try Config.default(alloc);
    defer defaults.deinit();
    try defaults.finalize();

    const Where = union(enum) { line: usize, cli: usize, default };
    const Case = struct {
        text: []const u8,
        args: []const []const u8 = &.{},
        /// The value both keys hold, or null for one `finalize` worked out
        /// from `detect`.
        value: ?Config.GtkSingleInstance,
        /// Where both keys' value came from.
        where: Where,
    };
    for ([_]Case{
        // Only the alias: `finalize` copies it into `single-instance`.
        .{ .text = "gtk-single-instance = false\n", .value = .false, .where = .{ .line = 1 } },
        // Both: `single-instance` wins, and is copied into the alias.
        .{ .text = "single-instance = true\ngtk-single-instance = false\n", .value = .true, .where = .{ .line = 1 } },
        // `single-instance` left `detect`: the alias decides.
        .{ .text = "single-instance = detect\ngtk-single-instance = false\n", .value = .false, .where = .{ .line = 2 } },
        // The last step that set `single-instance` left `detect`, replacing
        // an earlier `false`: the alias decides, not that `false`.
        .{ .text = "single-instance = false\nsingle-instance = detect\ngtk-single-instance = true\n", .value = .true, .where = .{ .line = 3 } },
        // Neither: worked out, as before.
        .{ .text = "font-size = 12\n", .value = null, .where = .default },
        // An accepted `-e` sets both, over every file.
        .{ .text = "gtk-single-instance = true\n", .args = &.{ "-e", "cmd.exe" }, .value = .false, .where = .{ .cli = 0 } },
        // `desktop` sets both to `detect`, over an earlier `single-instance`,
        // and its line is named for both.
        .{ .text = "single-instance = true\ngtk-single-instance = desktop\n", .value = null, .where = .{ .line = 2 } },
    }, 0..) |case, n| {
        for ([_]bool{ false, true }) |themed| {
            errdefer std.debug.print("origin: single-instance case {d}, theme {}\n", .{ n, themed });
            const text = try std.mem.concat(alloc, u8, &.{ case.text, if (themed) theme_line else "" });
            defer alloc.free(text);
            var cfg = try loadWithArgs(alloc, tmp.dir, path, text, case.args);
            defer cfg.deinit();
            if (case.value) |want| try std.testing.expectEqual(want, cfg.@"single-instance");
            try std.testing.expectEqual(cfg.@"single-instance", cfg.@"gtk-single-instance");
            for ([_]Key{ .@"single-instance", .@"gtk-single-instance" }) |key| {
                errdefer std.debug.print("origin: of {s}\n", .{@tagName(key)});
                const found = of(&cfg, key, &defaults);
                switch (case.where) {
                    .line => |line| try expectFile(found, path, line, .config),
                    .cli => |index| try std.testing.expectEqual(Origin{ .cli = index }, found),
                    .default => try std.testing.expect(found == .default),
                }
            }
        }
    }
}

test "origin: an --elevated-profile-env= the loader took is env's origin over every file, with or without a theme" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The included file is read after the command line; its
    // `elevated-profile-env` line is refused, as any file's.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "env = MODE=include\nelevated-profile-env = MODE=file\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mytheme", .data = "background = #101010\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.conf", alloc);
    defer alloc.free(included_path);
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mytheme", alloc);
    defer alloc.free(theme_path);
    const plain = "env = MODE=config\nconfig-file = x.conf\n";
    const themed = try std.fmt.allocPrint(alloc, plain ++ "theme = {s}\n", .{theme_path});
    defer alloc.free(themed);

    const Case = struct {
        args: []const []const u8,
        mode: []const u8,
        /// The command-line argument env's value came from, or null for the
        /// included file's line.
        cli: ?usize,
    };
    for ([_]Case{
        .{ .args = &.{"--elevated-profile-env=MODE=cli"}, .mode = "cli", .cli = 0 },
        // `finalize` puts it over an `--env=` after it too.
        .{ .args = &.{ "--elevated-profile-env=MODE=cli", "--env=OTHER=1" }, .mode = "cli", .cli = 0 },
        // The last one taken is named.
        .{ .args = &.{ "--font-size=12", "--elevated-profile-env=A=1", "--elevated-profile-env=MODE=cli" }, .mode = "cli", .cli = 2 },
        // Refused for want of a name: the included file's line stands.
        .{ .args = &.{"--elevated-profile-env=nothing"}, .mode = "include", .cli = null },
        .{ .args = &.{"--elevated-profile-env==x"}, .mode = "include", .cli = null },
        // A word of `-e`'s command sets nothing.
        .{ .args = &.{ "-e", "cmd.exe", "--elevated-profile-env=MODE=cli" }, .mode = "include", .cli = null },
    }, 0..) |case, n| {
        for ([_][]const u8{ plain, themed }) |text| {
            errdefer std.debug.print("origin: elevated-profile-env case {d}, theme {}\n", .{ n, text.len != plain.len });
            var cfg = try loadWithArgs(alloc, tmp.dir, path, text, case.args);
            defer cfg.deinit();
            try std.testing.expectEqualStrings(case.mode, cfg.env.map.get("MODE") orelse return error.TestUnexpectedResult);
            const found = of(&cfg, .env, null);
            if (case.cli) |index|
                try std.testing.expectEqual(Origin{ .cli = index }, found)
            else
                try expectFile(found, included_path, 1, .included);
            // The files' origin leaves the command line out.
            try expectFile(ofFiles(&cfg, .env), included_path, 1, .included);
        }
    }
}

test "origin: a refused argument with no place still counts as set" {
    // The limit `of` documents: the loader's problem for a step with no place
    // cannot be matched to it. No config the app asks for an origin is loaded
    // through such an iterator.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "font-size = 13\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    var args: PlainArgs = .{ .list = &.{"--font-size=abc"} };
    try cfg.loadIter(alloc, &args);
    try cfg.finalize();
    try std.testing.expect(!cfg._diagnostics.empty());
    try std.testing.expectEqual(@as(f32, 13), cfg.@"font-size");
    try std.testing.expect(of(&cfg, .@"font-size", null) == .unplaced);
    try expectFile(ofFiles(&cfg, .@"font-size"), path, 1, .config);
}

/// That `Index` gives the free functions' answer for every key of `cfg`.
fn expectIndexMatches(alloc: std.mem.Allocator, cfg: *const Config, defaults: *const Config) !void {
    var problems = try Index.init(alloc, cfg);
    defer problems.deinit(alloc);
    for (std.enums.values(Key)) |key| {
        errdefer std.debug.print("origin: Index differs for {s}\n", .{@tagName(key)});
        try std.testing.expectEqualDeep(of(cfg, key, defaults), problems.of(key, defaults));
        try std.testing.expectEqualDeep(ofFiles(cfg, key), problems.ofFiles(key));
    }
}

test "origin: an Index answers as the free functions do" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "font-size = 15\nscrollback-limit = lots\ndefault-profile = pwsh\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mytheme", .data = "background = #101010\nforeground = nope\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "mytheme", alloc);
    defer alloc.free(theme_path);
    var defaults = try Config.default(alloc);
    defer defaults.deinit();
    try defaults.finalize();
    const text = try std.fmt.allocPrint(alloc, "font-size = 13\nfont-size = abc\nbold-is-bright = true\nsingle-instance = detect\ngtk-single-instance = false\nscrollback-limit = 5\nconfig-file = x.conf\ntheme = {s}\n", .{theme_path});
    defer alloc.free(text);
    const command_line: []const []const u8 = &.{ "--font-size=abc", "--default-profile=cmd", "--elevated-profile-env=MODE=cli" };

    // With an accepted `-e`, which sets both `single-instance` keys.
    {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, text, command_line ++ &[_][]const u8{ "-e", "cmd.exe" });
        defer cfg.deinit();
        try std.testing.expect(!cfg._diagnostics.empty());
        try expectIndexMatches(alloc, &cfg, &defaults);
    }
    // Without `-e`, so the `single-instance` fold decides: the alias's line
    // 5, as `single-instance` holds `detect`. Then rebuilt for the dark
    // state: the replay reads the theme again for it, and the steps it read
    // for the light state no longer apply.
    {
        var cfg = try loadWithArgs(alloc, tmp.dir, path, text, command_line);
        defer cfg.deinit();
        try expectFile(of(&cfg, .@"single-instance", &defaults), path, 5, .config);
        try expectIndexMatches(alloc, &cfg, &defaults);
        cfg._conditional_set.insert(.theme);
        var flipped = (try cfg.changeConditionalState(.{ .theme = .dark })) orelse return error.TestUnexpectedResult;
        defer flipped.deinit();
        try std.testing.expectEqual(@as(@TypeOf(flipped._conditional_state.theme), .dark), flipped._conditional_state.theme);
        try expectFile(of(&flipped, .@"single-instance", &defaults), path, 5, .config);
        try expectIndexMatches(alloc, &flipped, &defaults);
    }
}

test "origin: a lookup compares the config-file names once, not once for each step it passes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // n pairs: a `config-file` name the list keeps each time it is given, and
    // a `font-size` line.
    const n = 1000;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (0..n) |_| try out.writer.writeAll("config-file = ?missing.conf\nfont-size = 13\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = out.written() });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();
    try std.testing.expectEqual(@as(usize, n), cfg.@"config-file".value.items.len);
    try std.testing.expectEqual(@as(f32, 13), cfg.@"font-size");
    var defaults = try Config.default(alloc);
    defer defaults.deinit();
    try defaults.finalize();

    // The last line of each wins, in this file, which no `config-file` line
    // names.
    try expectFile(of(&cfg, .@"font-size", &defaults), path, 2 * n, .config);
    try expectFile(of(&cfg, .@"config-file", &defaults), path, 2 * n - 1, .config);

    // Every key, as the All settings page asks: only those two keys' winning
    // lines are classified, each with one pass over the n names. Classifying
    // every step a lookup passes would take about 2n² comparisons.
    var problems = try Index.init(alloc, &cfg);
    defer problems.deinit(alloc);
    test_included_comparisons = 0;
    for (std.enums.values(Key)) |key| _ = problems.of(key, &defaults);
    errdefer std.debug.print("origin: {d} config-file names compared\n", .{test_included_comparisons});
    // Exactly that: not more (each step classified), and not fewer (no
    // winning line classified at all, which the kind checks below cannot
    // tell from a config-file line, since none of these names this file).
    try std.testing.expectEqual(@as(usize, 2 * n), test_included_comparisons);
    try expectFile(problems.of(.@"font-size", &defaults), path, 2 * n, .config);
}

test "origin: a profile field's origin is the last step that wrote it, by id and variable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The included file is read after the config file: it removes the profile
    // (its fields go dormant, unchanged) and takes back every label.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "profile-command = py:\nprofile-name =\n" });
    const text =
        \\profile-command = py: cmd.exe
        \\profile-name = py: Python
        \\profile-env = py: PATH=a
        \\profile-env = PY: path=b
        \\profile-env = py: HOME=h
        \\profile-env = py: =refused
        \\profile-env = py:
        \\profile-env = py: TEMP=t
        \\profile-working-directory = PY: home
        \\config-file = x.conf
        \\profile-working-directory = ghost: first
        \\profile-working-directory = ghost: second
        \\
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.conf", alloc);
    defer alloc.free(included_path);
    var cfg = try loadWithArgs(alloc, tmp.dir, path, text, &.{"--profile-env=py: CLI=1"});
    defer cfg.deinit();
    var problems = try Index.init(alloc, &cfg);
    defer problems.deinit(alloc);

    // The removal in the included file is the command's origin; ids compare
    // without case.
    try expectFile(problems.ofProfile(.@"profile-command", "PY", null), included_path, 1, .included);
    // The label was taken back by the included file's `profile-name =`.
    try expectFile(problems.ofProfile(.@"profile-name", "py", null), included_path, 2, .included);
    // `py:` took back PATH (folded) and HOME; TEMP came after it.
    try expectFile(problems.ofProfile(.@"profile-env", "py", "Path"), path, 7, .config);
    try expectFile(problems.ofProfile(.@"profile-env", "py", "home"), path, 7, .config);
    try expectFile(problems.ofProfile(.@"profile-env", "py", "TEMP"), path, 8, .config);
    // Any of the profile's variables: the command line's, read after the
    // config file.
    try std.testing.expectEqual(Origin{ .cli = 0 }, problems.ofProfile(.@"profile-env", "py", null));
    // The command line is read before the files a config file includes, but
    // after the config file itself: its variable was taken back by nothing.
    try std.testing.expectEqual(Origin{ .cli = 0 }, problems.ofProfile(.@"profile-env", "py", "cli"));
    // Nothing wrote these: a variable never set (the refused line set none),
    // a profile with no such field, another key.
    try std.testing.expect(problems.ofProfile(.@"profile-env", "py", "NOPE") == .default);
    try std.testing.expect(problems.ofProfile(.@"profile-env", "ghost", null) == .default);
    try std.testing.expect(problems.ofProfile(.@"font-size", "py", null) == .default);
    // The removal leaves the folder as it was: line 9 is still its origin.
    try expectFile(problems.ofProfile(.@"profile-working-directory", "py", null), path, 9, .config);
    // And of the key: neither line for a profile that does not exist set it,
    // though only the last is reported.
    try expectFile(problems.of(.@"profile-working-directory", null), path, 9, .config);
}

test "origin: whether another layer gives a profile field a value, without the lines of one file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The included file is read after the config file, and the command line
    // between the two.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.conf", .data = "profile-command = py: b.exe\nprofile-command = other: o.exe\nprofile-command = other:\nprofile-env = py: L=1\nprofile-env = py: K=\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    const included_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.conf", alloc);
    defer alloc.free(included_path);
    const text = "profile-command = py: a.exe\nprofile-env = py: K=1\nprofile-env = py: J=1\nprofile-command = other: t.exe\nconfig-file = x.conf\n";
    var cfg = try loadWithArgs(alloc, tmp.dir, path, text, &.{"--profile-name=py: From the command line"});
    defer cfg.deinit();
    var problems = try Index.init(alloc, &cfg);
    defer problems.deinit(alloc);
    const same = struct {
        fn eql(a: []const u8, b: []const u8) bool {
            return std.ascii.eqlIgnoreCase(a, b);
        }
    }.eql;

    // Without the config file's lines: the included file defines py, defines
    // and then removes other, and takes K back; the command line names py.
    try std.testing.expect(problems.givesElsewhere(.@"profile-command", "PY", null, path, &same));
    try std.testing.expect(!problems.givesElsewhere(.@"profile-command", "other", null, path, &same));
    try std.testing.expect(!problems.givesElsewhere(.@"profile-env", "py", "k", path, &same));
    try std.testing.expect(!problems.givesElsewhere(.@"profile-env", "py", "J", path, &same));
    // Any of py's variables: L is still set there after K is taken back.
    try std.testing.expect(problems.givesElsewhere(.@"profile-env", "py", null, path, &same));
    try std.testing.expect(problems.givesElsewhere(.@"profile-name", "py", null, path, &same));
    try std.testing.expect(!problems.givesElsewhere(.@"profile-working-directory", "py", null, path, &same));
    // Without the included file's lines: the config file's.
    try std.testing.expect(problems.givesElsewhere(.@"profile-command", "other", null, included_path, &same));
    try std.testing.expect(problems.givesElsewhere(.@"profile-env", "py", "K", included_path, &same));
    try std.testing.expect(!problems.givesElsewhere(.@"font-size", "py", null, path, &same));
}
