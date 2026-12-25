const std = @import("std");
const mem = std.mem;
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const diags = @import("diagnostics.zig");
const Diagnostic = diags.Diagnostic;
const DiagnosticList = diags.DiagnosticList;
const CommaSplitter = @import("CommaSplitter.zig");

const log = std.log.scoped(.cli);

// TODO:
//   - Only `--long=value` format is accepted. Do we want to allow
//     `--long value`? Not currently allowed.

// For trimming
pub const whitespace = " \t";

/// The base errors for arg parsing. Additional errors can be returned due
/// to type-specific parsing but these are always possible.
pub const Error = error{
    ValueRequired,
    InvalidField,
    InvalidValue,
    /// A profile line (`profile-command`, `profile-env`, ...) that cannot
    /// be used (`src/config/profile_map.zig` `check`). Unlike
    /// `InvalidValue`, the message never quotes the value past a valid id or
    /// a drive letter: a line written without an id starts with a command
    /// line, which may hold a secret.
    MissingProfileId,
    InvalidProfileId,
    ProfileIdLooksLikeDrive,
    ReservedProfileId,
    ProfileCommandPrefix,
    ProfileNoProgram,
    ProfileEnvNoName,
    ProfileNotUtf8,
    /// A refused `editor-command` (`src/config/editor_command.zig`
    /// `Error`). The message says why without quoting the value.
    EditorCommandText,
    EditorProgramNotAbsolute,
    EditorProgramNotExe,
    EditorProgramRefused,
    EditorProgramMissing,
    EditorPlaceholders,
};

/// Parse the command line arguments from iter into dst.
///
/// dst must be a struct. The fields and their types will be used to determine
/// the valid CLI flags. See the tests in this file as an example. For field
/// types that are structs, the struct can implement the `parseCLI` function
/// to do custom parsing.
///
/// If the destination type has a field "_arena" of type `?ArenaAllocator`,
/// an arena allocator will be created (or reused if set already) for any
/// allocations. Allocations are necessary for certain types, like `[]const u8`.
///
/// If the destination type has a field "_diagnostics", it must be of type
/// "DiagnosticList" and any diagnostic messages will be added to that list.
/// When diagnostics are present, only allocation errors will be returned.
///
/// If the destination type has a decl "compatibility", it must be of type
/// std.StaticStringMap(CompatibilityHandler(T)), and it will be used to
/// handle backwards compatibility for fields with the given name. The
/// field name doesn't need to exist (so you can setup compatibility for
/// removed fields). The value is a function that will be called when
/// all other parsing fails for that field. If a field changes such that
/// the old values would NOT error, then the caller should handle that
/// downstream after parsing is done, not through this method.
///
/// Note: If the arena is already non-null, then it will be used. In this
/// case, in the case of an error some memory might be leaked into the arena.
pub fn parse(
    comptime T: type,
    alloc: Allocator,
    dst: *T,
    iter: anytype,
) !void {
    const info = @typeInfo(T);
    assert(info == .@"struct");

    // Make an arena for all our allocations if we support it. Otherwise,
    // use an allocator that always fails. If the arena is already set on
    // the config, then we reuse that. See memory note in parse docs.
    const arena_available = @hasField(T, "_arena");
    var arena_owned: bool = false;
    const arena_alloc = if (arena_available) arena: {
        // If the arena is unset, we create it. We mark that we own it
        // only so that we can clean it up on error.
        if (dst._arena == null) {
            dst._arena = .init(alloc);
            arena_owned = true;
        }

        break :arena dst._arena.?.allocator();
    } else fail: {
        // Note: this is... not safe...
        var fail = std.testing.FailingAllocator.init(alloc, .{});
        break :fail fail.allocator();
    };
    errdefer if (arena_available and arena_owned) {
        dst._arena.?.deinit();
        dst._arena = null;
    };

    while (iter.next()) |arg| {
        // A config file line too long to read was skipped. It is not an
        // argument, so no hook sees it and it is not replayed; the problem
        // is, as a replay step of its own when the destination keeps them.
        if (arg.ptr == LineIterator.skipped_line.ptr) {
            if (comptime canTrackDiags(T)) {
                const diag: Diagnostic = .{
                    .message = std.fmt.comptimePrint(
                        "line is longer than {d} bytes and was skipped",
                        .{LineIterator.max_line_len},
                    ),
                    .location = try diags.Location.fromIter(iter, arena_alloc),
                };
                try dst._diagnostics.append(arena_alloc, diag);
                if (@hasField(T, "_replay_steps")) {
                    try dst._replay_steps.append(arena_alloc, .{ .diagnostic = diag });
                }
            }
            continue;
        }

        // Do manual parsing if we have a hook for it.
        if (@hasDecl(T, "parseManuallyHook")) {
            if (!try dst.parseManuallyHook(
                arena_alloc,
                arg,
                iter,
            )) return;
        }

        // An argument the destination takes itself, which is not a field.
        if (@hasDecl(T, "consumeManuallyHook")) {
            if (try dst.consumeManuallyHook(arena_alloc, arg, iter)) continue;
        }

        // If the destination supports help then we check for it, call
        // the help function and return.
        if (@hasDecl(T, "help")) {
            if (mem.eql(u8, arg, "--help") or
                mem.eql(u8, arg, "-h"))
            {
                try dst.help();
                return;
            }
        }

        // If this doesn't start with "--" then it isn't a config
        // flag. We don't support positional arguments or configuration
        // values set with spaces so this is an error.
        if (!mem.startsWith(u8, arg, "--")) {
            if (comptime !canTrackDiags(T)) return Error.InvalidField;

            // Add our diagnostic
            try dst._diagnostics.append(arena_alloc, .{
                .key = try arena_alloc.dupeSentinel(u8, arg, 0),
                .message = "invalid field",
                .location = try diags.Location.fromIter(iter, arena_alloc),
            });

            continue;
        }

        var key: []const u8 = arg[2..];
        const value: ?[]const u8 = value: {
            // If the arg has "=" then the value is after the "=".
            if (mem.indexOf(u8, key, "=")) |idx| {
                defer key = key[0..idx];
                break :value key[idx + 1 ..];
            }

            break :value null;
        };

        var problem: ?Diagnostic = null;
        parseIntoField(T, arena_alloc, dst, key, value) catch |err| err: {
            // If we get an error parsing a field, then we try to fall
            // back to compatibility handlers if able.
            if (@hasDecl(T, "compatibility")) {
                // If we have a compatibility handler for this key, then
                // we call it and see if it handles the error.
                if (T.compatibility.get(key)) |handler| {
                    if (handler(dst, arena_alloc, key, value)) {
                        log.info(
                            "compatibility handler for {s} handled error, you may be using a deprecated field: {}",
                            .{ key, err },
                        );
                        break :err;
                    }
                }
            }

            if (comptime !canTrackDiags(T)) return err;

            // The error set is dependent on comptime T, so we always add
            // an extra error so we can have the "else" below.
            const ErrSet = @TypeOf(err) || error{ Unknown, OutOfMemory } || Error;
            const message: [:0]const u8 = switch (@as(ErrSet, @errorCast(err))) {
                // OOM is not recoverable since we need to allocate to
                // track more error messages.
                error.OutOfMemory => return err,
                error.InvalidField => "unknown field",
                error.ValueRequired => formatValueRequired(T, arena_alloc, key) catch "value required",
                error.InvalidValue => formatInvalidValue(T, arena_alloc, key, value) catch "invalid value",
                error.MissingProfileId,
                error.InvalidProfileId,
                error.ProfileIdLooksLikeDrive,
                error.ReservedProfileId,
                error.ProfileCommandPrefix,
                error.ProfileNoProgram,
                error.ProfileEnvNoName,
                error.ProfileNotUtf8,
                => |e| try formatProfileProblem(arena_alloc, key, value orelse "", e),
                error.EditorCommandText,
                error.EditorProgramNotAbsolute,
                error.EditorProgramNotExe,
                error.EditorProgramRefused,
                error.EditorProgramMissing,
                error.EditorPlaceholders,
                => |e| editorCommandProblem(e),
                else => try arena_alloc.printSentinel(
                    "unknown error {}",
                    .{err},
                    0,
                ),
            };

            // Add our diagnostic
            const diag: Diagnostic = .{
                .key = try arena_alloc.dupeSentinel(u8, key, 0),
                .message = message,
                .location = try diags.Location.fromIter(iter, arena_alloc),
            };
            try dst._diagnostics.append(arena_alloc, diag);
            problem = diag;
        };
        if (@hasDecl(T, "parsedFieldHook")) try dst.parsedFieldHook(arena_alloc, key, problem);
    }
}

/// The function type for a compatibility handler. The compatibility
/// handler is documented in the `parse` function documentation.
///
/// The function type should return bool if the compatibility was
/// handled, and false otherwise. If false is returned then the
/// naturally occurring error will continue to be processed as if
/// this compatibility handler was not present.
///
/// Compatibility handlers aren't allowed to return errors because
/// they're generally only called in error cases, so we already have
/// an error message to show users. If there is an error in handling
/// the compatibility, then the handler should return false.
pub fn CompatibilityHandler(comptime T: type) type {
    return *const fn (
        dst: *T,
        alloc: Allocator,
        key: []const u8,
        value: ?[]const u8,
    ) bool;
}

/// Convenience function to create a compatibility handler that
/// renames a field from `from` to `to`.
pub fn compatibilityRenamed(
    comptime T: type,
    comptime to: []const u8,
) CompatibilityHandler(T) {
    comptime assert(@hasField(T, to));

    return (struct {
        fn compat(
            dst: *T,
            alloc: Allocator,
            key: []const u8,
            value: ?[]const u8,
        ) bool {
            _ = key;

            parseIntoField(T, alloc, dst, to, value) catch |err| {
                log.warn("error parsing renamed field {s}: {}", .{
                    to,
                    err,
                });

                return false;
            };

            return true;
        }
    }).compat;
}

fn formatValueRequired(
    comptime T: type,
    arena_alloc: std.mem.Allocator,
    key: []const u8,
) std.Io.Writer.Error![:0]const u8 {
    var stream: std.Io.Writer.Allocating = .init(arena_alloc);
    const writer = &stream.writer;

    try writer.print("value required", .{});
    try formatValues(T, key, writer);
    try writer.writeByte(0);

    const written = stream.written();
    return written[0 .. written.len - 1 :0];
}

fn formatInvalidValue(
    comptime T: type,
    arena_alloc: std.mem.Allocator,
    key: []const u8,
    value: ?[]const u8,
) std.Io.Writer.Error![:0]const u8 {
    var stream: std.Io.Writer.Allocating = .init(arena_alloc);
    const writer = &stream.writer;

    try writer.print("invalid value \"{?s}\"", .{value});
    try formatValues(T, key, writer);
    try writer.writeByte(0);

    const written = stream.written();
    return written[0 .. written.len - 1 :0];
}

/// The message for a refused profile line. It names the id only when the id
/// is valid (every error after `InvalidProfileId`), and otherwise nothing of
/// the value, which may be a command line holding a token.
fn formatProfileProblem(
    arena_alloc: std.mem.Allocator,
    key: []const u8,
    value: []const u8,
    err: anyerror,
) Allocator.Error![:0]const u8 {
    const colon = mem.indexOfScalar(u8, value, ':') orelse value.len;
    const id = mem.trim(u8, value[0..colon], &std.ascii.whitespace);
    return switch (err) {
        error.MissingProfileId => "needs a profile id and a ':' before the value (the value is not shown)",
        error.InvalidProfileId => "the text before the first ':' is not a profile id; start the line with an id " ++
            "(1 to 64 ASCII letters, digits, '.', '_' or '-') and a ':' (the value is not shown)",
        error.ProfileIdLooksLikeDrive => try std.fmt.allocPrintSentinel(
            arena_alloc,
            "\"{s}:\" looks like a drive letter; start the line with a profile id: {s} = <id>: {s}:\\...",
            .{ id, key, id },
            0,
        ),
        error.ReservedProfileId => if (std.ascii.eqlIgnoreCase(id, "user"))
            "write the id without \"user:\""
        else if (mem.eql(u8, key, "profile-command"))
            try std.fmt.allocPrintSentinel(
                arena_alloc,
                "\"{s}\" names a detected profile or a reference word; choose another id",
                .{id},
                0,
            )
        else
            try std.fmt.allocPrintSentinel(
                arena_alloc,
                "\"{s}\" is not a profile you defined; a detected profile cannot be changed with " ++
                    "profile-* lines (define your own with profile-command and hide the detected one with profile-hidden)",
                .{id},
                0,
            ),
        error.ProfileCommandPrefix => try std.fmt.allocPrintSentinel(
            arena_alloc,
            "\"{s}\": direct: and shell: belong to command; write the Windows command line itself",
            .{id},
            0,
        ),
        error.ProfileNoProgram => try std.fmt.allocPrintSentinel(arena_alloc, "\"{s}\" has no program to run", .{id}, 0),
        error.ProfileEnvNoName => try std.fmt.allocPrintSentinel(
            arena_alloc,
            "\"{s}\": a variable name is needed before the '='",
            .{id},
            0,
        ),
        error.ProfileNotUtf8 => try std.fmt.allocPrintSentinel(
            arena_alloc,
            "\"{s}\": the line is not UTF-8; save the file as UTF-8 (the value is not shown)",
            .{id},
            0,
        ),
        else => unreachable,
    };
}

/// The message for a refused `editor-command`, which quotes nothing of the
/// value.
fn editorCommandProblem(err: anyerror) [:0]const u8 {
    // What a value that lost its outer quotes (`LineIterator.next`) is
    // refused as, a quoted program then split at its first space or joined
    // to its arguments, also says why.
    const lost_quotes = "; a value that starts and ends with a double quote loses that pair when it is read, " ++
        "so it needs one more pair around it";
    return switch (err) {
        error.EditorCommandText => "holds a control or invisible character, or is not UTF-8",
        error.EditorProgramNotAbsolute => "the program must be its full path on a local drive, such as " ++
            "\"C:\\Program Files\\Microsoft VS Code\\Code.exe\"; PATH is not searched",
        error.EditorProgramNotExe => "the program must be a Windows program (.exe), not a .cmd, .bat or .ps1 " ++
            "script (for VS Code, name Code.exe, not code)" ++ lost_quotes,
        error.EditorProgramRefused => "the program would run the file it is given (a shell, a script host, an " ++
            "interpreter or a Scoop shim); name an editor",
        error.EditorProgramMissing => "the program was not found on a local drive as written" ++ lost_quotes,
        error.EditorPlaceholders => "the arguments need {path}; only {path}, {line} and {col} are filled in, " ++
            "and only in the arguments" ++ lost_quotes,
        else => unreachable,
    };
}

fn formatValues(
    comptime T: type,
    key: []const u8,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    @setEvalBranchQuota(2000);
    const typeinfo = @typeInfo(T);
    inline for (typeinfo.@"struct".field_names, typeinfo.@"struct".field_types) |f, f_type| {
        if (std.mem.eql(u8, key, f)) {
            switch (@typeInfo(f_type)) {
                .@"enum" => |e| {
                    try writer.print(", valid values are: ", .{});
                    inline for (e.field_names, 0..) |field, i| {
                        if (i != 0) try writer.print(", ", .{});
                        try writer.print("{s}", .{field});
                    }
                },
                else => {},
            }
            break;
        }
    }
}

/// Returns true if this type can track diagnostics.
fn canTrackDiags(comptime T: type) bool {
    return @hasField(T, "_diagnostics");
}

/// Parse a single key/value pair into the destination type T.
///
/// This may result in allocations. The allocations can only be freed by freeing
/// all the memory associated with alloc. It is expected that alloc points to
/// an arena.
pub fn parseIntoField(
    comptime T: type,
    alloc: Allocator,
    dst: *T,
    key: []const u8,
    value: ?[]const u8,
) !void {
    const info = @typeInfo(T);
    assert(info == .@"struct");

    inline for (info.@"struct".field_names, info.@"struct".field_types, info.@"struct".field_attrs) |field, field_type, field_attrs| {
        if (field[0] != '_' and mem.eql(u8, field, key)) {
            // For optional fields, we just treat it as the child type.
            // This lets optional fields default to null but get set by
            // the CLI.
            const Field = switch (@typeInfo(field_type)) {
                .optional => |opt| opt.child,
                else => field_type,
            };
            const fieldInfo = @typeInfo(Field);
            const canHaveDecls = fieldInfo == .@"struct" or
                fieldInfo == .@"union" or
                fieldInfo == .@"enum";

            // If the value is empty string (set but empty string),
            // then we reset the value to the default.
            if (value) |v| default: {
                if (v.len != 0) break :default;
                // Set default value if possible.
                if (canHaveDecls and @hasDecl(Field, "init")) {
                    try @field(dst, field).init(alloc);
                    return;
                }
                const default = field_attrs.defaultValue(field_type) orelse break :default;
                @field(dst, field) = default;
                return;
            }

            // If we are a type that can have decls and have a parseCLI decl,
            // we call that and use that to set the value.
            if (canHaveDecls) {
                if (@hasDecl(Field, "parseCLI")) {
                    const fnInfo = @typeInfo(@TypeOf(Field.parseCLI)).@"fn";
                    switch (fnInfo.param_types.len) {
                        // 1 arg = (input) => output
                        1 => @field(dst, field) = try Field.parseCLI(value),

                        // 2 arg = (self, input) => void
                        2 => switch (@typeInfo(field_type)) {
                            .@"struct",
                            .@"union",
                            .@"enum",
                            => try @field(dst, field).parseCLI(value),

                            // If the field is optional and set, then we use
                            // the pointer value directly into it. If its not
                            // set we need to create a new instance.
                            .optional => if (@field(dst, field)) |*v| {
                                try v.parseCLI(value);
                            } else {
                                // Note: you cannot do @field(dst, name) = undefined
                                // because this causes the value to be "null"
                                // in ReleaseFast modes.
                                var tmp: Field = undefined;
                                try tmp.parseCLI(value);
                                @field(dst, field) = tmp;
                            },

                            else => @compileError("unexpected field type"),
                        },

                        // 3 arg = (self, alloc, input) => void
                        3 => switch (@typeInfo(field_type)) {
                            .@"struct",
                            .@"union",
                            .@"enum",
                            => try @field(dst, field).parseCLI(alloc, value),

                            .optional => if (@field(dst, field)) |*v| {
                                try v.parseCLI(alloc, value);
                            } else {
                                var tmp: Field = undefined;
                                try tmp.parseCLI(alloc, value);
                                @field(dst, field) = tmp;
                            },

                            else => @compileError("unexpected field type"),
                        },

                        else => @compileError("parseCLI invalid argument count"),
                    }

                    return;
                }
            }

            // No parseCLI, magic the value based on the type
            @field(dst, field) = switch (Field) {
                []const u8 => value: {
                    const slice = value orelse return error.ValueRequired;
                    const buf = try alloc.alloc(u8, slice.len);
                    @memcpy(buf, slice);
                    break :value buf;
                },

                [:0]const u8 => value: {
                    const slice = value orelse return error.ValueRequired;
                    const buf = try alloc.allocSentinel(u8, slice.len, 0);
                    @memcpy(buf, slice);
                    buf[slice.len] = 0;
                    break :value buf;
                },

                bool => try parseBool(value orelse "t"),

                inline u8,
                u16,
                u21,
                u32,
                u64,
                usize,
                i8,
                i16,
                i32,
                i64,
                isize,
                => |Int| std.fmt.parseInt(
                    Int,
                    value orelse return error.ValueRequired,
                    0,
                ) catch return error.InvalidValue,

                f32,
                f64,
                => |Float| float: {
                    const parsed = std.fmt.parseFloat(
                        Float,
                        value orelse return error.ValueRequired,
                    ) catch return error.InvalidValue;
                    if (!std.math.isFinite(parsed)) return error.InvalidValue;
                    break :float parsed;
                },

                else => switch (fieldInfo) {
                    .@"enum" => std.meta.stringToEnum(
                        Field,
                        value orelse return error.ValueRequired,
                    ) orelse return error.InvalidValue,

                    .@"struct" => try parseStruct(
                        Field,
                        alloc,
                        value orelse return error.ValueRequired,
                    ),

                    .@"union" => try parseTaggedUnion(
                        Field,
                        alloc,
                        value orelse return error.ValueRequired,
                    ),

                    else => @compileError("unsupported field type"),
                },
            };

            return;
        }
    }

    return error.InvalidField;
}

pub fn parseTaggedUnion(comptime T: type, alloc: Allocator, v: []const u8) !T {
    const info = @typeInfo(T).@"union";
    assert(@typeInfo(info.tag_type.?) == .@"enum");

    // Get the union tag that is being set. We support values with no colon
    // if the value is void so its not an error to have no colon.
    const colon_idx = mem.indexOf(u8, v, ":") orelse v.len;
    const tag_str = std.mem.trim(u8, v[0..colon_idx], whitespace);
    const value = if (colon_idx < v.len) v[colon_idx + 1 ..] else "";

    // Find the field in the union that matches the tag.
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (mem.eql(u8, field_name, tag_str)) {
            // Special case void types where we don't need a value.
            if (field_type == void) {
                if (value.len > 0) return error.InvalidValue;
                return @unionInit(T, field_name, {});
            }

            // noctty: the tag alone, with no colon, takes the default of a
            // type that declares one, as `Binding.Action.parse` does for a
            // keybind, so a `command-palette-entry` action reads as a
            // keybind's (its documentation says the syntax is the same).
            // Ghostty 1.4 gave `open_config` such a parameter, and without
            // this a 1.3 `action:open_config` entry stops loading.
            if (colon_idx == v.len) switch (@typeInfo(field_type)) {
                .@"struct", .@"union", .@"enum" => if (@hasDecl(field_type, "default")) {
                    return @unionInit(T, field_name, @field(field_type, "default"));
                },
                else => {},
            };

            // We need to create a struct that looks like this union field.
            // This lets us use parseIntoField as if its a dedicated struct.
            const Target = @Struct(
                .auto,
                null,
                &.{field_name},
                &.{field_type},
                &.{.{ .@"align" = @alignOf(field_type) }},
            );

            // Parse the value into the struct
            var t: Target = undefined;
            try parseIntoField(Target, alloc, &t, field_name, value);

            // Build our union
            return @unionInit(T, field_name, @field(t, field_name));
        }
    }

    return error.InvalidValue;
}

fn parseStruct(comptime T: type, alloc: Allocator, v: []const u8) !T {
    return switch (@typeInfo(T).@"struct".layout) {
        .auto => parseAutoStruct(T, alloc, v, null),
        .@"packed" => parsePackedStruct(T, v),
        else => @compileError("unsupported struct layout"),
    };
}

pub fn parseAutoStruct(
    comptime T: type,
    alloc: Allocator,
    v: []const u8,
    default_: ?T,
) !T {
    const info = @typeInfo(T).@"struct";
    comptime assert(info.layout == .auto);

    // We start our result as undefined so we don't get an error for required
    // fields. We track required fields below and we validate that we set them
    // all at the bottom of this function (in addition to setting defaults for
    // optionals).
    var result: T = undefined;

    // Keep track of which fields were set so we can error if a required
    // field was not set.
    const FieldSet = std.bit_set.Static(info.field_names.len);
    var fields_set: FieldSet = .empty;

    // We split each value by "," allowing for quoting and escaping.
    var iter: CommaSplitter = .init(v);
    loop: while (try iter.next()) |entry| {
        // Find the key/value, trimming whitespace. The value may be quoted
        // which we strip the quotes from.
        const idx = mem.indexOf(u8, entry, ":") orelse return error.InvalidValue;
        const key = std.mem.trim(u8, entry[0..idx], whitespace);

        // used if we need to decode a double-quoted string.
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();

        const value = value: {
            const value = std.mem.trim(u8, entry[idx + 1 ..], whitespace);

            // Detect a quoted string.
            if (value.len >= 2 and
                value[0] == '"' and
                value[value.len - 1] == '"')
            {
                // Decode a double-quoted string as a Zig string literal.
                const parsed = try std.zig.string_literal.parseWrite(&buf.writer, value);
                if (parsed == .failure) return error.InvalidValue;
                break :value buf.written();
            }

            break :value value;
        };

        inline for (info.field_names, 0..) |field, i| {
            if (std.mem.eql(u8, field, key)) {
                try parseIntoField(T, alloc, &result, key, value);
                fields_set.set(i);
                continue :loop;
            }
        }

        // No field matched
        return error.InvalidValue;
    }

    // Ensure all required fields are set
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |field, field_type, field_attrs, i| {
        if (!fields_set.isSet(i)) {
            @field(result, field) = default: {
                // If we're given a default value then we inherit those.
                // Otherwise we use the default values as specified by the
                // struct.
                if (default_) |default| {
                    break :default @field(default, field);
                } else {
                    break :default field_attrs.defaultValue(field_type) orelse return error.InvalidValue;
                }
            };
        }
    }

    return result;
}

pub fn parsePackedStruct(comptime T: type, v: []const u8) !T {
    const info = @typeInfo(T).@"struct";
    comptime assert(info.layout == .@"packed");

    var result: T = .{};

    // Allow standalone boolean values like "true" and "false" to
    // turn on or off all of the struct's fields.
    bools: {
        const b = parseBool(v) catch break :bools;
        inline for (info.field_names, info.field_types) |field, field_type| {
            assert(field_type == bool);
            @field(result, field) = b;
        }
        return result;
    }

    // We split each value by ","
    var iter = std.mem.splitSequence(u8, v, ",");
    loop: while (iter.next()) |part_raw| {
        // Determine the field we're looking for and the value. If the
        // field is prefixed with "no-" then we set the value to false.
        const part, const value = part: {
            const negation_prefix = "no-";
            const trimmed = std.mem.trim(u8, part_raw, whitespace);
            if (std.mem.startsWith(u8, trimmed, negation_prefix)) {
                break :part .{ trimmed[negation_prefix.len..], false };
            } else {
                break :part .{ trimmed, true };
            }
        };

        inline for (info.field_names, info.field_types) |field, field_type| {
            assert(field_type == bool);
            if (std.mem.eql(u8, field, part)) {
                @field(result, field) = value;
                continue :loop;
            }
        }

        // No field matched
        return error.InvalidValue;
    }

    return result;
}

pub fn parseBool(v: []const u8) !bool {
    const t = &[_][]const u8{ "1", "t", "T", "true" };
    const f = &[_][]const u8{ "0", "f", "F", "false" };

    inline for (t) |str| {
        if (mem.eql(u8, v, str)) return true;
    }
    inline for (f) |str| {
        if (mem.eql(u8, v, str)) return false;
    }

    return error.InvalidValue;
}

test "parse: simple" {
    const testing = std.testing;

    var data: struct {
        a: []const u8 = "",
        b: bool = false,
        @"b-f": bool = true,

        _arena: ?ArenaAllocator = null,
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--a=42 --b --b-f=false",
    );
    defer iter.deinit();
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expect(data._arena != null);
    try testing.expectEqualStrings("42", data.a);
    try testing.expect(data.b);
    try testing.expect(!data.@"b-f");

    // Reparsing works
    var iter2 = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--a=84",
    );
    defer iter2.deinit();
    try parse(@TypeOf(data), testing.allocator, &data, &iter2);
    try testing.expect(data._arena != null);
    try testing.expectEqualStrings("84", data.a);
    try testing.expect(data.b);
    try testing.expect(!data.@"b-f");
}

test "parse: quoted value" {
    const testing = std.testing;

    var data: struct {
        a: u8 = 0,
        b: []const u8 = "",
        _arena: ?ArenaAllocator = null,
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--a=\"42\" --b=\"hello!\"",
    );
    defer iter.deinit();
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expectEqual(@as(u8, 42), data.a);
    try testing.expectEqualStrings("hello!", data.b);
}

test "parse: empty value resets to default" {
    const testing = std.testing;

    var data: struct {
        a: u8 = 42,
        b: bool = false,
        _arena: ?ArenaAllocator = null,
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--a= --b=",
    );
    defer iter.deinit();
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expectEqual(@as(u8, 42), data.a);
    try testing.expect(!data.b);
}

test "parse: positional arguments are invalid" {
    const testing = std.testing;

    var data: struct {
        a: u8 = 42,
        _arena: ?ArenaAllocator = null,
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--a=84 what",
    );
    defer iter.deinit();
    try testing.expectError(
        error.InvalidField,
        parse(@TypeOf(data), testing.allocator, &data, &iter),
    );
    try testing.expectEqual(@as(u8, 84), data.a);
}

test "parse: diagnostic tracking" {
    const testing = std.testing;

    var data: struct {
        a: []const u8 = "",
        b: enum { one } = .one,

        _arena: ?ArenaAllocator = null,
        _diagnostics: DiagnosticList = .{},
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--what --a=42",
    );
    defer iter.deinit();
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expect(data._arena != null);
    try testing.expectEqualStrings("42", data.a);
    try testing.expect(data._diagnostics.items().len == 1);
    {
        const diag = data._diagnostics.items()[0];
        try testing.expectEqual(diags.Location.none, diag.location);
        try testing.expectEqualStrings("what", diag.key);
        try testing.expectEqualStrings("unknown field", diag.message);
    }
}

test "parse: diagnostic location" {
    const testing = std.testing;

    var data: struct {
        a: []const u8 = "",
        b: enum { one, two } = .one,

        _arena: ?ArenaAllocator = null,
        _diagnostics: DiagnosticList = .{},
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var r: std.Io.Reader = .fixed(
        \\a=42
        \\what
        \\b=two
    );

    var iter: LineIterator = .{ .r = &r, .filepath = "test" };
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expect(data._arena != null);
    try testing.expectEqualStrings("42", data.a);
    try testing.expect(data.b == .two);
    try testing.expect(data._diagnostics.items().len == 1);
    {
        const diag = data._diagnostics.items()[0];
        try testing.expectEqualStrings("what", diag.key);
        try testing.expectEqualStrings("unknown field", diag.message);
        try testing.expectEqualStrings("test", diag.location.file.path);
        try testing.expectEqual(2, diag.location.file.line);
    }
}

test "parse: compatibility handler" {
    const testing = std.testing;

    var data: struct {
        a: bool = false,
        _arena: ?ArenaAllocator = null,

        pub const compatibility: std.StaticStringMap(
            CompatibilityHandler(@This()),
        ) = .initComptime(&.{
            .{ "a", compat },
        });

        fn compat(
            self: *@This(),
            alloc: Allocator,
            key: []const u8,
            value: ?[]const u8,
        ) bool {
            _ = alloc;
            if (std.mem.eql(u8, key, "a")) {
                if (value) |v| {
                    if (mem.eql(u8, v, "yuh")) {
                        self.a = true;
                        return true;
                    }
                }
            }

            return false;
        }
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--a=yuh",
    );
    defer iter.deinit();
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expect(data._arena != null);
    try testing.expect(data.a);
}

test "parse: compatibility renamed" {
    const testing = std.testing;

    var data: struct {
        a: bool = false,
        b: bool = false,
        _arena: ?ArenaAllocator = null,

        pub const compatibility: std.StaticStringMap(
            CompatibilityHandler(@This()),
        ) = .initComptime(&.{
            .{ "old", compatibilityRenamed(@This(), "a") },
        });
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    var iter = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--old=true --b=true",
    );
    defer iter.deinit();
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expect(data._arena != null);
    try testing.expect(data.a);
    try testing.expect(data.b);
}

test "parseIntoField: ignore underscore-prefixed fields" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        _a: []const u8 = "12",
    } = .{};

    try testing.expectError(
        error.InvalidField,
        parseIntoField(@TypeOf(data), alloc, &data, "_a", "42"),
    );
    try testing.expectEqualStrings("12", data._a);
}

test "parseIntoField: struct with init func" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        a: struct {
            const Self = @This();

            v: []const u8,

            pub fn init(self: *Self, _alloc: Allocator) !void {
                _ = _alloc;
                self.* = .{ .v = "HELLO!" };
            }
        },
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "a", "");
    try testing.expectEqual(@as([]const u8, "HELLO!"), data.a.v);
}

test "parseIntoField: string" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        a: []const u8,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "a", "42");
    try testing.expectEqualStrings("42", data.a);
}

test "parseIntoField: sentinel string" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        a: [:0]const u8,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "a", "42");
    try testing.expectEqualStrings("42", data.a);
    try testing.expectEqual(@as(u8, 0), data.a[data.a.len]);
}

test "parseIntoField: bool" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        a: bool,
    } = undefined;

    // True
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "1");
    try testing.expectEqual(true, data.a);
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "t");
    try testing.expectEqual(true, data.a);
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "T");
    try testing.expectEqual(true, data.a);
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "true");
    try testing.expectEqual(true, data.a);

    // False
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "0");
    try testing.expectEqual(false, data.a);
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "f");
    try testing.expectEqual(false, data.a);
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "F");
    try testing.expectEqual(false, data.a);
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "false");
    try testing.expectEqual(false, data.a);
}

test "parseIntoField: unsigned numbers" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        u8: u8,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "u8", "1");
    try testing.expectEqual(@as(u8, 1), data.u8);
}

test "parseIntoField: floats" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        f64: f64,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "f64", "1");
    try testing.expectEqual(@as(f64, 1.0), data.f64);
}

test "parseIntoField: enums" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Enum = enum { one, two, three };
    var data: struct {
        v: Enum,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "v", "two");
    try testing.expectEqual(Enum.two, data.v);
}

test "parseIntoField: packed struct" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Field = packed struct {
        a: bool = false,
        b: bool = true,
    };
    var data: struct {
        v: Field,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "v", "b");
    try testing.expect(!data.v.a);
    try testing.expect(data.v.b);
}

test "parseIntoField: packed struct negation" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Field = packed struct {
        a: bool = false,
        b: bool = true,
    };
    var data: struct {
        v: Field,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "v", "a,no-b");
    try testing.expect(data.v.a);
    try testing.expect(!data.v.b);
}

test "parseIntoField: packed struct true/false" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Field = packed struct {
        a: bool = false,
        b: bool = true,
    };
    var data: struct {
        v: Field,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "v", "true");
    try testing.expect(data.v.a);
    try testing.expect(data.v.b);

    try parseIntoField(@TypeOf(data), alloc, &data, "v", "false");
    try testing.expect(!data.v.a);
    try testing.expect(!data.v.b);

    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "v", "true,a"),
    );
}

test "parseIntoField: packed struct whitespace" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Field = packed struct {
        a: bool = false,
        b: bool = true,
    };
    var data: struct {
        v: Field,
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "v", " a, no-b ");
    try testing.expect(data.v.a);
    try testing.expect(!data.v.b);
}

test "parseIntoField: optional field" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        a: ?bool = null,
    } = .{};

    // True
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "1");
    try testing.expectEqual(true, data.a.?);

    // Unset
    try parseIntoField(@TypeOf(data), alloc, &data, "a", "");
    try testing.expect(data.a == null);
}

test "parseIntoField: struct with parse func" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        a: struct {
            const Self = @This();

            v: []const u8,

            pub fn parseCLI(value: ?[]const u8) !Self {
                _ = value;
                return Self{ .v = "HELLO!" };
            }
        },
    } = undefined;

    try parseIntoField(@TypeOf(data), alloc, &data, "a", "42");
    try testing.expectEqual(@as([]const u8, "HELLO!"), data.a.v);
}

test "parseIntoField: optional struct with parse func" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        a: ?struct {
            const Self = @This();

            v: []const u8,

            pub fn parseCLI(self: *Self, _: Allocator, value: ?[]const u8) !void {
                _ = value;
                self.* = .{ .v = "HELLO!" };
            }
        } = null,
    } = .{};

    try parseIntoField(@TypeOf(data), alloc, &data, "a", "42");
    try testing.expectEqual(@as([]const u8, "HELLO!"), data.a.?.v);
}

test "parseIntoField: struct with basic fields" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        value: struct {
            a: []const u8,
            b: u32,
            c: u8 = 12,
        } = undefined,
    } = .{};

    // Set required fields
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "a:hello,b:42");
    try testing.expectEqualStrings("hello", data.value.a);
    try testing.expectEqual(42, data.value.b);
    try testing.expectEqual(12, data.value.c);

    // Set all fields
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "a:world,b:84,c:24");
    try testing.expectEqualStrings("world", data.value.a);
    try testing.expectEqual(84, data.value.b);
    try testing.expectEqual(24, data.value.c);

    // Missing require dfield
    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "value", "a:hello"),
    );
}

test "parseIntoField: tagged union" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        value: union(enum) {
            a: u8,
            b: u8,
            c: void,
            d: []const u8,
            e: [:0]const u8,
        } = undefined,
    } = .{};

    // Set one field
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "a:1");
    try testing.expectEqual(1, data.value.a);

    // Set another
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "b:2");
    try testing.expectEqual(2, data.value.b);

    // Set void field
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "c");
    try testing.expectEqual({}, data.value.c);

    // Set string field
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "d:hello");
    try testing.expectEqualStrings("hello", data.value.d);

    // Set sentinel string field
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "e:hello");
    try testing.expectEqualStrings("hello", data.value.e);
}

test "parseIntoField: tagged union unknown filed" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        value: union(enum) {
            a: u8,
            b: u8,
        } = undefined,
    } = .{};

    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "value", "c:1"),
    );
}

test "parseIntoField: tagged union invalid field value" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        value: union(enum) {
            a: u8,
            b: u8,
        } = undefined,
    } = .{};

    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "value", "a:hello"),
    );
}

test "parseIntoField: tagged union missing tag" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var data: struct {
        value: union(enum) {
            a: u8,
            b: u8,
        } = undefined,
    } = .{};

    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "value", "a"),
    );
    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "value", ":a"),
    );
}

test "parseIntoField: tagged union tag alone takes its type's default" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const Mode = enum {
        one,
        two,
        pub const default: @This() = .two;
    };
    var data: struct {
        value: union(enum) {
            a: Mode,
            b: enum { x, y },
        } = undefined,
    } = .{};

    // The tag alone takes the declared default, as a keybind action does.
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "a");
    try testing.expectEqual(Mode.two, data.value.a);
    try parseIntoField(@TypeOf(data), alloc, &data, "value", "a:one");
    try testing.expectEqual(Mode.one, data.value.a);
    // A colon with nothing after it names no value, as for a keybind.
    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "value", "a:"),
    );
    // A type with no default still needs its value.
    try testing.expectError(
        error.InvalidValue,
        parseIntoField(@TypeOf(data), alloc, &data, "value", "b"),
    );
}

/// An iterator that considers its location to be CLI args. It
/// iterates through an underlying iterator and increments a counter
/// to track the current CLI arg index.
///
/// This also ignores any argument that starts with `+`. It assumes that
/// actions were parsed out before this iterator was created.
pub fn ArgsIterator(comptime Iterator: type) type {
    return struct {
        const Self = @This();

        /// The underlying args iterator.
        iterator: Iterator,

        /// Our current index into the iterator. This is 1-indexed.
        /// The 0 value is used to indicate that we haven't read any
        /// values yet.
        index: usize = 0,

        /// Once the conventional literal delimiter or `-e` is observed,
        /// arguments belong to the selected action or to the command to run
        /// and must no longer be filtered as top-level +actions.
        literal: bool = false,

        pub fn deinit(self: *Self) void {
            if (@hasDecl(Iterator, "deinit")) {
                self.iterator.deinit();
            }
        }

        pub fn next(self: *Self) ?[]const u8 {
            const value = self.iterator.next() orelse return null;
            self.index += 1;

            if (std.mem.eql(u8, value, "--") or std.mem.eql(u8, value, "-e")) {
                self.literal = true;
                return value;
            }

            // We ignore any argument that starts with "+". This is used
            // to indicate actions and are expected to be parsed out before
            // this iterator is created.
            if (!self.literal and value.len > 0 and value[0] == '+') return self.next();

            return value;
        }

        /// Returns a location for a diagnostic message.
        pub fn location(self: *const Self, _: Allocator) error{}!?diags.Location {
            return .{ .cli = self.index };
        }
    };
}

/// Create an args iterator for the process args. This will skip argv0.
pub fn argsIterator(
    alloc_gpa: Allocator,
    args: std.process.Args,
) std.process.Args.Iterator.InitError!ArgsIterator(std.process.Args.Iterator) {
    var iter: std.process.Args.Iterator = try .initAllocator(args, alloc_gpa);
    errdefer iter.deinit();
    _ = iter.next(); // skip argv0
    return .{ .iterator = iter };
}

test "ArgsIterator" {
    const testing = std.testing;

    const child = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "--what +list-things --a=42",
    );
    const Iter = ArgsIterator(@TypeOf(child));
    var iter: Iter = .{ .iterator = child };
    defer iter.deinit();

    try testing.expectEqualStrings("--what", iter.next().?);
    try testing.expectEqualStrings("--a=42", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "ArgsIterator preserves plus-prefixed values after literal delimiter" {
    const testing = std.testing;

    const child = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "+send-text --surface-id=42 -- +focus",
    );
    const Iter = ArgsIterator(@TypeOf(child));
    var iter: Iter = .{ .iterator = child };
    defer iter.deinit();

    try testing.expectEqualStrings("--surface-id=42", iter.next().?);
    try testing.expectEqualStrings("--", iter.next().?);
    try testing.expectEqualStrings("+focus", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "ArgsIterator preserves plus-prefixed values after -e" {
    const testing = std.testing;

    const child = try std.process.Args.IteratorGeneral(.{}).init(
        testing.allocator,
        "-e nvim +42 notes.txt",
    );
    const Iter = ArgsIterator(@TypeOf(child));
    var iter: Iter = .{ .iterator = child };
    defer iter.deinit();

    try testing.expectEqualStrings("-e", iter.next().?);
    try testing.expectEqualStrings("nvim", iter.next().?);
    try testing.expectEqualStrings("+42", iter.next().?);
    try testing.expectEqualStrings("notes.txt", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

/// Returns an iterator (implements "next") that reads CLI args by line.
/// Each CLI arg is expected to be a single line. This is used to implement
/// configuration files.
pub const LineIterator = struct {
    const Self = @This();

    /// The maximum size a single line can be. We don't expect any
    /// CLI arg to exceed this size. Can't wait to git blame this in
    /// like 4 years and be wrong about this.
    pub const MAX_LINE_SIZE = 4096;

    /// The longest line `next` reads, line ending excluded: the entry buffer
    /// less the `--` it is returned with. (The buffer has one byte more, for
    /// the CR of a CRLF line, which the trim below removes.)
    pub const max_line_len = MAX_LINE_SIZE - 2;

    /// What `next` returns for a line longer than `max_line_len`, which it
    /// skips whole: no part of it is applied, and the next line is read as
    /// usual. Compare by pointer (a mutable global has an address no string
    /// literal shares); `location` names the skipped line. `parse` turns it
    /// into a config problem.
    pub const skipped_line: []const u8 = &skipped_line_storage;
    var skipped_line_storage = [_]u8{ '-', '-' };

    /// Whether `next` reads `line`, the bytes of a line before its `\n` (a
    /// CRLF line's CR, and any other CR, included), rather than skip it as
    /// too long (`skipped_line`): at most `max_line_len` bytes, or one more
    /// when the last is a CR. Anything that has to read a config file's
    /// lines as the loader does asks this.
    pub fn takes(line: []const u8) bool {
        return line.len <= max_line_len or (line.len == max_line_len + 1 and line[line.len - 1] == '\r');
    }

    /// Our stateful reader.
    r: *std.Io.Reader,

    /// Filepath that is used for diagnostics. This is only used for
    /// diagnostic messages so it can be formatted however you want.
    /// It is prefixed to the messages followed by the line number.
    filepath: []const u8 = "",

    /// The current line that we're on. This is 1-indexed because
    /// lines are generally 1-indexed in the real world. The value
    /// can be zero if we haven't read any lines yet.
    line: usize = 0,

    /// This is the buffer where we store the current entry that
    /// is formatted to be compatible with the parse function.
    entry: [MAX_LINE_SIZE + 1]u8 = entry: {
        var buf: [MAX_LINE_SIZE + 1]u8 = @splat(0);
        @memcpy(buf[0..2], "--");
        break :entry buf;
    },

    /// Whether reading the input failed (`error.ReadFailed`) before its end.
    /// `next` stops there as at the end, as it always has, so what came after
    /// was never read: a caller that has to know asks this
    /// (`Config.loadReader` records it as a problem).
    read_failed: bool = false,

    pub fn init(reader: *std.Io.Reader) Self {
        return .{ .r = reader };
    }

    pub fn next(self: *Self) ?[]const u8 {
        // First prime the reader.
        // File readers at least are initialized with a size of 0,
        // and this will actually prompt the reader to get the actual
        // size of the file, which will be used in the EOF check below.
        //
        // This will also optimize reads down the line as we're
        // more likely to beworking with buffered data.
        //
        // fillMore asserts that the buffer has available capacity,
        // so skip this if it's full.
        if (self.r.bufferedLen() < self.r.buffer.len) {
            self.r.fillMore() catch |err| self.noteRead(err);
        }

        var writer: std.Io.Writer = .fixed(self.entry[2..]);

        var entry = while (self.r.seek != self.r.end) {
            // Reset write head
            writer.end = 0;

            _ = self.r.streamDelimiterEnding(&writer, '\n') catch |e| switch (e) {
                error.WriteFailed => {
                    // Longer than the entry buffer. Skip to the end of the
                    // line, so the rest of the file is still read.
                    _ = self.r.discardDelimiterInclusive('\n') catch |err| discard: {
                        self.noteRead(err);
                        break :discard 0;
                    };
                    self.line += 1;
                    return skipped_line;
                },
                else => {
                    log.warn("cannot read from \"{s}\": {}", .{ self.filepath, e });
                    self.noteRead(e);
                    return null;
                },
            };
            _ = self.r.discardDelimiterInclusive('\n') catch |err| discard: {
                self.noteRead(err);
                break :discard 0;
            };

            var entry = writer.buffered();
            self.line += 1;
            // The byte past `max_line_len` is there only for a CRLF line's
            // CR, so a CRLF file has the same limit as an LF one.
            if (!takes(entry)) return skipped_line;

            // Trim any whitespace (including CR) around it
            const trim = std.mem.trim(u8, entry, whitespace ++ "\r");
            if (trim.len != entry.len) {
                std.mem.copyForwards(u8, entry, trim);
                entry = entry[0..trim.len];
            }

            // Ignore blank lines and comments. If this line consumed the
            // remaining buffer, refill before the loop condition checks for
            // more data.
            if (entry.len == 0 or entry[0] == '#') {
                if (self.r.seek == self.r.end) {
                    self.r.fillMore() catch |err| self.noteRead(err);
                }
                continue;
            }
            break entry;
        } else return null;

        if (mem.indexOf(u8, entry, "=")) |idx| {
            const key = std.mem.trim(u8, entry[0..idx], whitespace);
            const value = value: {
                var value = std.mem.trim(u8, entry[idx + 1 ..], whitespace);

                // Detect a quoted string.
                if (value.len >= 2 and
                    value[0] == '"' and
                    value[value.len - 1] == '"')
                {
                    // Trim quotes since our CLI args processor expects
                    // quotes to already be gone.
                    value = value[1 .. value.len - 1];
                }

                break :value value;
            };

            const len = key.len + value.len + 1;
            if (entry.len != len) {
                std.mem.copyForwards(u8, entry, key);
                entry[key.len] = '=';
                std.mem.copyForwards(u8, entry[key.len + 1 ..], value);
                entry = entry[0..len];
            }
        }

        // We need to reslice so that we include our '--' at the beginning
        // of our buffer so that we can trick the CLI parser to treat it
        // as CLI args.
        return self.entry[0 .. entry.len + 2];
    }

    /// A read that ended in `err`: the end of the input is no failure, a
    /// failed read is (`read_failed`).
    fn noteRead(self: *Self, err: anyerror) void {
        if (err == error.ReadFailed) self.read_failed = true;
    }

    /// Returns a location for a diagnostic message.
    pub fn location(
        self: *const Self,
        alloc: Allocator,
    ) Allocator.Error!?diags.Location {
        // If we have no filepath then we have no location.
        if (self.filepath.len == 0) return null;

        return .{ .file = .{
            .path = try alloc.dupe(u8, self.filepath),
            .line = self.line,
        } };
    }
};

/// An iterator valid for arg parsing from a slice.
pub const SliceIterator = struct {
    const Self = @This();

    slice: []const []const u8,
    idx: usize = 0,

    pub fn next(self: *Self) ?[]const u8 {
        if (self.idx >= self.slice.len) return null;
        defer self.idx += 1;
        return self.slice[self.idx];
    }
};

/// Construct a SliceIterator from a slice.
pub fn sliceIterator(slice: []const []const u8) SliceIterator {
    return .{ .slice = slice };
}

test "LineIterator" {
    const testing = std.testing;
    var reader: std.Io.Reader = .fixed(
        \\A
        \\B=42
        \\C
        \\
        \\# A comment
        \\D
        \\
        \\  # An indented comment
        \\  E
        \\
        \\# A quoted string with whitespace
        \\F=  "value "
    );

    var iter: LineIterator = .init(&reader);
    try testing.expectEqualStrings("--A", iter.next().?);
    try testing.expectEqualStrings("--B=42", iter.next().?);
    try testing.expectEqualStrings("--C", iter.next().?);
    try testing.expectEqualStrings("--D", iter.next().?);
    try testing.expectEqualStrings("--E", iter.next().?);
    try testing.expectEqualStrings("--F=value ", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator end in newline" {
    const testing = std.testing;
    var reader: std.Io.Reader = .fixed("A\n\n");

    var iter: LineIterator = .init(&reader);
    try testing.expectEqualStrings("--A", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator spaces around '='" {
    const testing = std.testing;
    var reader: std.Io.Reader = .fixed("A = B\n\n");

    var iter: LineIterator = .init(&reader);
    try testing.expectEqualStrings("--A=B", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator no value" {
    const testing = std.testing;
    var reader: std.Io.Reader = .fixed("A = \n\n");

    var iter: LineIterator = .init(&reader);
    try testing.expectEqualStrings("--A=", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator with CRLF line endings" {
    const testing = std.testing;
    var reader: std.Io.Reader = .fixed("A\r\nB = C\r\n");

    var iter: LineIterator = .init(&reader);
    try testing.expectEqualStrings("--A", iter.next().?);
    try testing.expectEqualStrings("--B=C", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator with buffered reader" {
    const testing = std.testing;
    var f: std.Io.Reader = .fixed("A\nB = C\n");
    var buf: [2]u8 = undefined;
    var r = f.limited(.unlimited, &buf);
    const reader = &r.interface;

    var iter: LineIterator = .init(reader);
    try testing.expectEqualStrings("--A", iter.next().?);
    try testing.expectEqualStrings("--B=C", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator with buffered and primed reader" {
    const testing = std.testing;
    var f: std.Io.Reader = .fixed("A\nB = C\n");
    var buf: [2]u8 = undefined;
    var r = f.limited(.unlimited, &buf);
    const reader = &r.interface;

    try reader.fill(buf.len);

    var iter: LineIterator = .init(reader);
    try testing.expectEqualStrings("--A", iter.next().?);
    try testing.expectEqualStrings("--B=C", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator refills after ignored line at buffer boundary" {
    const testing = std.testing;

    {
        var f: std.Io.Reader = .fixed("#\nA\n");
        var buf: [2]u8 = undefined;
        var r = f.limited(.unlimited, &buf);
        var iter: LineIterator = .init(&r.interface);

        try testing.expectEqualStrings("--A", iter.next().?);
        try testing.expectEqual(@as(?[]const u8, null), iter.next());
    }

    {
        var f: std.Io.Reader = .fixed("\nA\n");
        var buf: [1]u8 = undefined;
        var r = f.limited(.unlimited, &buf);
        var iter: LineIterator = .init(&r.interface);

        try testing.expectEqualStrings("--A", iter.next().?);
        try testing.expectEqual(@as(?[]const u8, null), iter.next());
    }
}

test "LineIterator skips a line longer than its buffer and reads on" {
    const testing = std.testing;
    const max = LineIterator.max_line_len;
    // 4094 bytes fits, also with a CRLF line ending; 4095 does not, with
    // either ending; neither does a line whose last character, a three-byte
    // one, crosses the limit.
    const fits = "a=" ++ &@as([max - 2]u8, @splat('x'));
    const over = "b=" ++ &@as([max - 1]u8, @splat('y'));
    const utf8 = "c=" ++ &@as([max - 3]u8, @splat('z')) ++ "\xe2\x82\xac";
    const text = fits ++ "\n" ++ over ++ "\n" ++ "d=1\n" ++ utf8 ++ "\n" ++ "e=2\n" ++
        fits ++ "\r\n" ++ over ++ "\r\n" ++ "f=3\r\n" ++ over;
    // Through a small read buffer, as a config file is read.
    var f: std.Io.Reader = .fixed(text);
    var buf: [2048]u8 = undefined;
    var r = f.limited(.unlimited, &buf);
    var iter: LineIterator = .{ .r = &r.interface, .filepath = "t" };

    try testing.expectEqualStrings("--" ++ fits, iter.next().?);
    try testing.expectEqual(LineIterator.skipped_line.ptr, iter.next().?.ptr);
    try testing.expectEqual(@as(usize, 2), iter.line);
    try testing.expectEqualStrings("--d=1", iter.next().?);
    try testing.expectEqual(LineIterator.skipped_line.ptr, iter.next().?.ptr);
    try testing.expectEqual(@as(usize, 4), iter.line);
    try testing.expectEqualStrings("--e=2", iter.next().?);
    // CRLF: the CR does not count.
    try testing.expectEqualStrings("--" ++ fits, iter.next().?);
    try testing.expectEqual(LineIterator.skipped_line.ptr, iter.next().?.ptr);
    try testing.expectEqual(@as(usize, 7), iter.line);
    try testing.expectEqualStrings("--f=3", iter.next().?);
    // A long last line without a line ending.
    try testing.expectEqual(LineIterator.skipped_line.ptr, iter.next().?.ptr);
    try testing.expectEqual(@as(usize, 9), iter.line);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
}

test "LineIterator reads a line at 4095 bytes only when it ends in a CR, skips one at 4096, and takes says so" {
    const testing = std.testing;
    const max = LineIterator.max_line_len;
    const Case = struct { line: []const u8, read: bool };
    // Each line as the reader holds it: its bytes before the LF, every CR
    // included.
    const cases = [_]Case{
        .{ .line = "a=" ++ &@as([max - 2]u8, @splat('x')), .read = true },
        .{ .line = "a=" ++ &@as([max - 1]u8, @splat('x')), .read = false },
        .{ .line = "a=" ++ &@as([max - 2]u8, @splat('x')) ++ "\r", .read = true },
        .{ .line = "a=" ++ &@as([max - 3]u8, @splat('x')) ++ "\r\r", .read = true },
        .{ .line = "a=" ++ &@as([max - 2]u8, @splat('x')) ++ "\r\r", .read = false },
        .{ .line = "a=" ++ &@as([max - 1]u8, @splat('x')) ++ "\r", .read = false },
        .{ .line = "a=" ++ &@as([max]u8, @splat('x')) ++ "\r\r", .read = false },
    };
    for (cases) |case| {
        try testing.expectEqual(case.read, LineIterator.takes(case.line));
        // With an LF after it and a line after that, and as the last line.
        for ([_]bool{ true, false }) |newline| {
            var text_buf: [max + 16]u8 = undefined;
            const text = if (newline)
                try std.fmt.bufPrint(&text_buf, "{s}\nb=1\n", .{case.line})
            else
                try std.fmt.bufPrint(&text_buf, "{s}", .{case.line});
            var f: std.Io.Reader = .fixed(text);
            var buf: [2048]u8 = undefined;
            var r = f.limited(.unlimited, &buf);
            var iter: LineIterator = .{ .r = &r.interface, .filepath = "t" };
            const arg = iter.next().?;
            if (case.read) {
                try testing.expect(arg.ptr != LineIterator.skipped_line.ptr);
                try testing.expectEqualStrings(std.mem.trimEnd(u8, case.line, "\r"), arg[2..]);
            } else try testing.expectEqual(LineIterator.skipped_line.ptr, arg.ptr);
            if (newline) try testing.expectEqualStrings("--b=1", iter.next().?);
            try testing.expectEqual(@as(?[]const u8, null), iter.next());
        }
    }
}

/// For tests: a reader that hands over `chunk` and then fails, as a file
/// that opens and then cannot be read past some point does.
pub const TestFailingReader = struct {
    interface: std.Io.Reader,
    chunk: []const u8,
    given: usize = 0,

    pub fn init(chunk: []const u8, buffer: []u8) TestFailingReader {
        return .{ .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 }, .chunk = chunk };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *TestFailingReader = @fieldParentPtr("interface", r);
        if (self.given == self.chunk.len) return error.ReadFailed;
        const n = try w.write(limit.sliceConst(self.chunk[self.given..]));
        self.given += n;
        return n;
    }
};

test "LineIterator stops at a failed read as at the end, and says the read failed" {
    const testing = std.testing;
    var buf: [16]u8 = undefined;
    var failing = TestFailingReader.init("a=1\nb=2\nc=", &buf);
    var iter: LineIterator = .{ .r = &failing.interface, .filepath = "t" };
    try testing.expectEqualStrings("--a=1", iter.next().?);
    try testing.expectEqualStrings("--b=2", iter.next().?);
    try testing.expectEqual(@as(?[]const u8, null), iter.next());
    try testing.expect(iter.read_failed);
    // The end of the input is no failure.
    var f: std.Io.Reader = .fixed("a=1\nb=2");
    var whole: LineIterator = .{ .r = &f, .filepath = "t" };
    try testing.expectEqualStrings("--a=1", whole.next().?);
    try testing.expectEqualStrings("--b=2", whole.next().?);
    try testing.expectEqual(@as(?[]const u8, null), whole.next());
    try testing.expect(!whole.read_failed);
}

test "parse reports a skipped line with its place and keeps the rest" {
    const testing = std.testing;
    const Step = union(enum) { diagnostic: diags.Diagnostic };
    var data: struct {
        a: []const u8 = "",
        b: []const u8 = "",
        _arena: ?ArenaAllocator = null,
        _diagnostics: diags.DiagnosticList = .{},
        _replay_steps: std.ArrayListUnmanaged(Step) = .empty,
    } = .{};
    defer if (data._arena) |arena| arena.deinit();

    const text = "a=1\nb=" ++ &@as([LineIterator.max_line_len]u8, @splat('x')) ++ "\nb=2\n";
    var f: std.Io.Reader = .fixed(text);
    var iter: LineIterator = .{ .r = &f, .filepath = "C:\\cfg" };
    try parse(@TypeOf(data), testing.allocator, &data, &iter);
    try testing.expectEqualStrings("1", data.a);
    try testing.expectEqualStrings("2", data.b);
    try testing.expectEqual(@as(usize, 1), data._diagnostics.items().len);
    const diag = data._diagnostics.items()[0];
    try testing.expectEqualStrings("line is longer than 4094 bytes and was skipped", diag.message);
    try testing.expectEqual(@as(usize, 2), diag.location.file.line);
    // Kept for a replay, which does not read the file again.
    try testing.expectEqual(@as(usize, 1), data._replay_steps.items.len);
}
