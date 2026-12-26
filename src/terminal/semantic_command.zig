//! Tracks the most recent command delimited by OSC 133 shell integration.
const SemanticCommand = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const PageList = @import("PageList.zig");
const pagepkg = @import("page.zig");
const point = @import("point.zig");
const Pin = PageList.Pin;

/// Prompt whose input has started with OSC 133;B/I but whose output has not.
pending: ?*Pin = null,

/// Prompt whose command has emitted OSC 133;C but not OSC 133;D.
active: ?*Pin = null,

/// Most recent command with a complete OSC 133;B..C..D lifecycle.
completed: ?Completed = null,

/// Whether a prompt is still being drawn. Every OSC 133;A opens it; only a
/// submitted line (`consumeInput`) or a started command (`startOutput`)
/// closes it. B and D marks leave it alone, because a prompt theme or a
/// hand-written prompt can emit D, A and B of its own inside a prompt that a
/// shell integration already marked. `Terminal.semanticPrompt` uses this to
/// tell a second A mark in the same prompt from a new shell's first one. It
/// is a plain flag rather than a pin so erasing rows cannot invalidate it.
prompt_open: bool = false,

/// Lines submitted that no open prompt has read yet: typed ahead while a
/// command was still running, or the lines after the first in a multi-line
/// paste. Each prompt that opens takes one without noctty writing a
/// submission of its own. A C mark leaves the count alone, so `exit` and
/// `nu` pasted at a nested PowerShell's prompt leave `nu` counted for the
/// cmd prompt that follows PowerShell's C.
///
/// A D mark outside a prompt, on a screen that has seen a C, drops them all.
/// Some went to the command the D ends (PowerShell's `Read-Host`) or to the
/// shell's own line editor (a `>>` continuation line cancelled with Ctrl+C),
/// which ends them with a D but no C; some were typed ahead for the next
/// prompt, and the D cannot tell. Dropping them keeps PowerShell's own prompt
/// from opening as presubmitted with nothing queued, which a repaint that
/// writes B before a theme's bare A would misread as a new shell. Without
/// PSReadLine, noctty's PowerShell integration writes D marks but no C, so
/// its D must not drop the lines its prompts read; `output_mark_seen` tells
/// the two apart. A D inside a prompt is part of it, like the one the Windows
/// Terminal docs' cmd PROMPT writes.
typeahead_lines: u32 = 0,

/// The open prompt began with typed-ahead input waiting for it, so its line is
/// submitted without `consumeInput` ever closing it. See `markPromptStart`.
prompt_presubmitted: bool = false,

/// A C mark has been seen on this screen, so a shell that marks its command
/// starts has run here. See `typeahead_lines` for what that changes.
output_mark_seen: bool = false,

const Completed = struct {
    prompt: *Pin,
    /// Inclusive last output cell at OSC 133;D, or null for empty output.
    output_end: ?*Pin,
};

pub const Region = struct {
    start: Pin,
    end: Pin,
};

pub const OutputRegion = union(enum) {
    unavailable,
    empty,
    region: Region,
};

pub fn deinit(self: *SemanticCommand, pages: *PageList) void {
    self.reset(pages);
}

/// Drop every retained pin. The tracker is reusable afterwards.
pub fn reset(self: *SemanticCommand, pages: *PageList) void {
    self.clearPending(pages);
    self.clearActive(pages);
    self.clearCompleted(pages);
}

/// Record OSC 133;B/I, which begins recoverable command input.
pub fn startInput(
    self: *SemanticCommand,
    pages: *PageList,
    semantic_prompt_seen: bool,
    cursor: Pin,
) Allocator.Error!void {
    self.clearPending(pages);
    self.clearActive(pages);

    if (!semantic_prompt_seen) return;
    var it = cursor.promptIterator(.left_up, null);
    const prompt = it.next() orelse return;

    // A shell that redraws in place can start new input on the very row the
    // last completed command was recorded against. Retaining that record
    // would let extraction read the line the user is typing right now.
    if (self.completed) |command| {
        if (command.prompt.*.eql(prompt)) self.clearCompleted(pages);
    }

    self.pending = try pages.trackPin(prompt);
}

/// Record OSC 133;C. Prefer the prompt tracked by OSC 133;B/I, but preserve
/// C..D output recovery even when the shell omitted the input mark.
pub fn startOutput(
    self: *SemanticCommand,
    pages: *PageList,
    semantic_prompt_seen: bool,
    cursor: Pin,
) Allocator.Error!void {
    self.prompt_open = false;
    self.prompt_presubmitted = false;
    self.output_mark_seen = true;
    self.clearActive(pages);
    if (self.pending) |prompt| {
        self.active = prompt;
        self.pending = null;
        return;
    }

    if (!semantic_prompt_seen) return;
    var it = cursor.promptIterator(.left_up, null);
    const prompt = it.next() orelse return;
    self.active = try pages.trackPin(prompt);
}

/// Record OSC 133;D and freeze the completed command's output endpoint.
pub fn endCommand(
    self: *SemanticCommand,
    pages: *PageList,
    cursor: Pin,
) Allocator.Error!void {
    if (!self.prompt_open and self.output_mark_seen) self.typeahead_lines = 0;
    const prompt = self.active orelse return;
    if (!pinIsValid(prompt)) {
        self.clearActive(pages);
        return;
    }

    // highlightSemanticContent scans to the next prompt (or the bottom of
    // the screen), so on its own it can run past the D cursor and pick up
    // stale rows. Clamp to the last text cell at or before the D cursor.
    const output_end = if (pages.highlightSemanticContent(prompt.*, .output)) |hl| end: {
        if (!cursor.before(hl.end)) break :end try pages.trackPin(hl.end);

        // The D cursor can land *above* the first cell the output highlight
        // found — a command that printed nothing, with an older output-marked
        // row still sitting below the cursor. There is no output region at
        // all in that case. Falling through would both keep `hl.start` (a
        // cell after D, so `copy_last_command_output` would hand back stale
        // text) and build a `.left_up` iterator whose limit is after its
        // start, which asserts under slow runtime safety.
        if (cursor.before(hl.start)) break :end null;

        var clamped = hl.start;
        var cell_it = cursor.cellIterator(.left_up, hl.start);
        while (cell_it.next()) |p| {
            clamped = p;
            if (p.rowAndCell().cell.hasText()) break;
        }
        break :end try pages.trackPin(clamped);
    } else null;
    errdefer if (output_end) |pin| pages.untrackPin(pin);

    self.clearCompleted(pages);
    self.completed = .{
        .prompt = prompt,
        .output_end = output_end,
    };
    self.active = null;
}

pub fn commandRunning(self: *const SemanticCommand) bool {
    return self.active != null;
}

/// Whether an OSC 133;B input mark is outstanding, i.e. something has told us
/// it is reading a line of input right now.
///
/// Callers that only *read* history do not need this: absence of an input mark
/// is harmless for copying. Callers that write bytes back do, because it is the
/// only evidence we have that the bytes will land in a line editor at a prompt
/// rather than in whatever else happens to own the pty. A child that emits
/// OSC 133;A without a following B clears `active`, so a "no command is
/// running" check alone would happily type into that child.
pub fn inputPending(self: *const SemanticCommand) bool {
    const pending = self.pending orelse return false;
    return pinIsValid(pending);
}

/// Consume the outstanding input mark because noctty itself just wrote a
/// submission (a carriage return, a newline, or an Enter key) to the pty.
///
/// The B mark is the shell's claim that it is reading a line. Once we have
/// sent the line terminator, that claim is stale until the shell says
/// otherwise: a shell with C/D marks will emit C next, but the A/B-only
/// `cmd.exe` PROMPT integration emits nothing until the child command exits
/// and the next prompt is drawn, so without this the mark would stay
/// "pending" for the whole run of the child and `insert_last_command` could
/// be satisfied while that child owns the pty. A new B re-arms it.
///
/// `active` and `completed` are untouched: a following C still has to find
/// the prompt, and `startOutput` falls back to the prompt iterator when no
/// pending pin exists, so C/D shells lose nothing.
///
/// `lines` is how many lines the write submitted. The first submits the open
/// prompt, if there is one; any others, or all of them when nothing is reading
/// a line, wait for the prompts that follow.
pub fn consumeInput(self: *SemanticCommand, pages: *PageList, lines: u32) void {
    var queued = lines;
    if (self.prompt_open and queued > 0) {
        self.prompt_open = false;
        self.prompt_presubmitted = false;
        queued -= 1;
    }
    self.typeahead_lines +|= queued;
    self.clearPending(pages);
}

/// Record a mark that starts a prompt: OSC 133;A, or 133;P for an initial
/// prompt. Returns whether it starts a new prompt rather than adding to the
/// one being drawn. Call before `abortCommand`, which clears the input mark
/// this reads.
///
/// A mark starts a new prompt when no prompt is open. It also does in one
/// case where a prompt is open: that prompt began with typed-ahead input
/// waiting for it, and has already reached its B. cmd then reads the queued
/// line without anything being submitted, so the prompt stays open while the
/// command in it runs, and a mark after its B can only come from that
/// command, a shell started from it. A mark before the B is part of the
/// prompt, which is where the Windows Terminal docs' cmd PROMPT and prompt
/// themes put theirs.
///
/// `cannot_redraw` is the mark's `redraw=0`. Only such a prompt is treated
/// as presubmitted: the inference exists to give a shell started from it its
/// own redraw setting, which a prompt that redraws leaves nothing to change.
/// The shells that mark `redraw=last` (bash) or nothing (zsh, fish, nu) mark
/// C for the lines they run (bash for the ones it records in history), which
/// closes the prompt before anything the line runs can draw one, so
/// presubmitting their prompts could only misread their own redraws as new
/// shells: bash's first prompt after a line that `ssh` or `read` consumed
/// would take readline's reprint of PS1's P marks after a completion listing
/// for a new shell.
pub fn markPromptStart(self: *SemanticCommand, cannot_redraw: bool) bool {
    const new_prompt = !self.prompt_open or
        (self.prompt_presubmitted and self.inputPending());
    if (new_prompt) {
        self.prompt_presubmitted = cannot_redraw and self.typeahead_lines > 0;
        self.typeahead_lines -|= 1;
    }
    self.prompt_open = true;
    return new_prompt;
}

/// Discard B/C state when a new prompt begins without a completing D mark.
pub fn abortCommand(self: *SemanticCommand, pages: *PageList) void {
    self.clearPending(pages);
    self.clearActive(pages);
}

/// Drop retained state whose recovered span overlaps a range about to be
/// erased, before PageList can relocate those pins onto unrelated rows.
/// The range is whole rows: `tl` and `bl` are widened to the first and last
/// column, which is right for an erase or a full-width row move. A move
/// inside left and right margins uses invalidateMarginShift.
pub fn invalidateRange(
    self: *SemanticCommand,
    pages: *PageList,
    tl: point.Point,
    bl: ?point.Point,
) void {
    // Checked before the span below is looked for: see dropUnreadable.
    self.dropUnreadable(pages);

    var top = pages.pin(tl) orelse return;
    top.x = 0;

    var bottom = if (bl) |pt|
        pages.pin(pt) orelse return
    else
        pages.getBottomRight(tl) orelse return;
    bottom.x = pages.cols - 1;

    if (self.pending) |pin| {
        if (pin.*.isBetween(top, bottom)) self.clearPending(pages);
    }
    if (self.active) |pin| {
        if (pin.*.isBetween(top, bottom)) self.clearActive(pages);
    }
    if (self.completed) |command| {
        const command_end = completedEnd(pages, command);
        if (pinRangesOverlap(command.prompt.*, command_end, top, bottom)) {
            self.clearCompleted(pages);
        }
    }
}

/// A full-width IL/DL shifts whole rows under stationary pins. Follow
/// pending and active prompts when their rows move. For a command with
/// no output, also protect the boundary that keeps the next prompt's
/// unsubmitted continuation out of the completed input.
pub fn invalidateLineShift(
    self: *SemanticCommand,
    pages: *PageList,
    top: usize,
    bottom: usize,
    shift: isize,
) void {
    if (shift == 0 or (self.completed == null and self.pending == null and self.active == null)) return;
    self.dropUnreadable(pages);
    const first = pages.pin(.{ .active = .{ .y = @intCast(top) } }) orelse return;
    var last = first.down(bottom - top) orelse return;
    last.x = pages.cols - 1;
    const kept = bottom - top + 1 - @abs(shift);
    if (self.pending) |pin| {
        if (!movePrompt(pin, first, last, shift)) {
            // DL can leave the rest of the same multi-line prompt at
            // the top. A different prompt must never inherit its B mark.
            const next = if (shift > 0 and kept > 0) first.down(@abs(shift)) else null;
            if (next != null and pinIsValid(pin) and
                next.?.rowAndCell().row.semantic_prompt == .prompt_continuation and
                !pages.promptZoneEnd(pin.*).before(next.?))
            {
                pin.* = first;
            } else self.clearPending(pages);
        }
    }
    if (self.active) |pin| {
        if (!movePrompt(pin, first, last, shift)) self.clearActive(pages);
    }
    const command = self.completed orelse return;
    if (pinRangesOverlap(command.prompt.*, completedEnd(pages, command), first, last)) {
        self.clearCompleted(pages);
        return;
    }
    if (command.output_end != null) return;

    // DL discards the top rows, IL the bottom rows. A boundary that
    // merely moves over blank rows still separates the two commands.
    const boundary = pages.promptZoneEnd(command.prompt.*).down(1) orelse return;
    const removed_first = if (shift > 0) first else first.down(kept).?;
    const removed_last = if (shift > 0) last.up(kept).? else last;
    if (boundary.isBetween(removed_first, removed_last)) {
        self.clearCompleted(pages);
        return;
    }
    // DL can remove just the separator. A standalone continuation
    // then joins the marked row above the move.
    if (shift > 0 and kept > 0 and sameRow(boundary, first.down(@abs(shift)).?) and
        boundary.rowAndCell().row.semantic_prompt == .prompt_continuation)
    {
        const prev = first.up(1) orelse return;
        if (prev.rowAndCell().row.semantic_prompt != .none) self.clearCompleted(pages);
    }
}

fn movePrompt(pin: *Pin, first: Pin, last: Pin, shift: isize) bool {
    if (!pinIsValid(pin)) return false;
    if (!pin.isBetween(first, last)) return true;
    const dest = (if (shift > 0) pin.up(@abs(shift)) else pin.down(@abs(shift))) orelse return false;
    if (!dest.isBetween(first, last)) return false;
    pin.* = dest;
    return true;
}

/// Active-area cells a move inside left and right margins rewrites,
/// inclusive.
pub const MarginRegion = struct {
    top: usize,
    bottom: usize,
    left: usize,
    right: usize,
};

/// Drop the completed command when a move inside left and right margins
/// changes one of its cells or ends its text early. Such a move
/// (Terminal.insertLines or deleteLines in a region narrower than the screen)
/// first normalises every row of `region` the way Terminal.rowWillBeShifted
/// does: a wide character the left margin splits loses its head (one column
/// outside the region) and its tail, one the right margin splits loses its
/// head and its spill (one column outside), and a spacer head that ends the
/// row becomes a plain cell when the region reaches the last column or the
/// first two. It then rewrites each cell of `region` with the normalised cell
/// `shift` rows below it (above it when `shift` is negative), or a blank past
/// the region's edge, and keeps every tracked pin. So the pending and active
/// prompts keep their rows, and a completed command keeps reading what it
/// read unless one of those cells, as the move leaves it, falls in its
/// recovered span, or a row of its text takes a prompt mark. Each row takes
/// the mark of the row its cells come from when that one is the stronger
/// (Page.moveCells), blank cells or not. A continuation immediately below
/// another prompt row still belongs to that prompt.
///
/// Not for a move that copies a row across a page boundary: that copy takes
/// the source row's metadata, prompt mark included (Page.clonePartialRowFrom),
/// which this does not model, so Terminal.deleteLines and insertLines drop
/// the record before such a move instead (dropCompleted).
pub fn invalidateMarginShift(
    self: *SemanticCommand,
    pages: *PageList,
    region: MarginRegion,
    shift: isize,
) void {
    self.dropUnreadable(pages);
    const command = self.completed orelse return;
    const span_start = command.prompt.*;
    // Without output, input that lands anywhere before the next prompt would
    // read as more of the command.
    const span_end = if (command.output_end) |pin| pin.* else pages.promptZoneEnd(span_start);

    // A command above the region, often far up the scrollback, is found so
    // once and not again for every row.
    const region_top = pages.pin(.{ .active = .{ .y = @intCast(region.top) } }) orelse return;
    if (span_end.before(region_top)) return;

    var previous_marked = if (region_top.up(1)) |prev|
        prev.rowAndCell().row.semantic_prompt != .none
    else
        false;
    var y = region.top;
    while (y <= region.bottom) : (y += 1) {
        const row = pages.pin(.{ .active = .{ .y = @intCast(y) } }) orelse continue;
        const cells = row.cells(.all);
        if (region.right >= cells.len or region.left > region.right) continue;
        var row_start = row;
        row_start.x = 0;
        var row_end = row;
        row_end.x = @intCast(cells.len - 1);
        if (row_end.before(span_start) or span_end.before(row_start)) continue;

        // The part of this row the recovered span covers.
        const first: usize = if (sameRow(row, span_start)) span_start.x else 0;
        const last: usize = if (sameRow(row, span_end)) span_end.x else cells.len - 1;
        const inSpan = struct {
            fn f(x: usize, lo: usize, hi: usize) bool {
                return x >= lo and x <= hi;
            }
        }.f;

        // The normalisation's own changes to this row.
        if (region.left > 0 and cells[region.left].wide == .spacer_tail and
            (inSpan(region.left - 1, first, last) or inSpan(region.left, first, last)))
        {
            self.clearCompleted(pages);
            return;
        }
        if (cells[region.right].wide == .wide and region.right + 1 < cells.len and
            (inSpan(region.right, first, last) or inSpan(region.right + 1, first, last)))
        {
            self.clearCompleted(pages);
            return;
        }
        if ((region.right == cells.len - 1 or region.left < 2) and
            cells[cells.len - 1].wide == .spacer_head and
            inSpan(cells.len - 1, first, last))
        {
            self.clearCompleted(pages);
            return;
        }

        // The row the move takes this row's cells from, if it has one.
        const src: ?Pin = src: {
            const from = @as(isize, @intCast(y)) + shift;
            if (from < @as(isize, @intCast(region.top)) or
                from > @as(isize, @intCast(region.bottom))) break :src null;
            break :src pages.pin(.{ .active = .{ .y = @intCast(from) } });
        };

        // PromptIterator joins consecutive continuations. Compare against
        // the preceding row as it will be after this same move.
        const mark = row.rowAndCell().row.semantic_prompt;
        const combined = if (src) |p| mark.combine(p.rowAndCell().row.semantic_prompt) else mark;
        const boundary = combined == .prompt or
            (combined == .prompt_continuation and !previous_marked);
        // Even a move of blank cells can mark the final separator and
        // absorb a previously independent continuation into this prompt.
        if (command.output_end == null and sameRow(row, span_end) and
            mark == .none and combined == .prompt_continuation and previous_marked)
        {
            if (row.down(1)) |next| {
                if (next.rowAndCell().row.semantic_prompt == .prompt_continuation) {
                    self.clearCompleted(pages);
                    return;
                }
            }
        }
        previous_marked = combined != .none;
        if (span_start.before(row_start) and combined != mark and boundary) {
            if (pages.highlightSemanticContent(span_start, .input)) |input| {
                if (!input.end.before(row_start)) {
                    self.clearCompleted(pages);
                    return;
                }
            }
        }

        // The move: each cell between the margins is overwritten by the
        // normalised cell `shift` rows away.
        const lo = @max(region.left, first);
        const hi = @min(region.right, last);
        if (lo > hi) continue;
        const incoming: []const pagepkg.Cell = if (src) |p| p.cells(.all) else &.{};
        for (lo..hi + 1) |x| {
            if (cellIsRead(cells[x]) or
                (x < incoming.len and incomingIsRead(incoming, x, region)))
            {
                self.clearCompleted(pages);
                return;
            }
        }
    }
}

/// Whether the cell a margin move brings into column `x` is read by a
/// recovered span, as the move's normalisation leaves it: the head of a wide
/// character the right margin splits arrives with its text cleared.
fn incomingIsRead(
    src: []const pagepkg.Cell,
    x: usize,
    region: MarginRegion,
) bool {
    const cell = src[x];
    if (x == region.right and cell.wide == .wide and x + 1 < src.len) {
        return cell.semantic_content != .output;
    }
    return cellIsRead(cell);
}

/// Drop the completed command. Terminal calls this before a left/right
/// margin line move that copies a row across a page boundary, which takes
/// the source row's metadata, prompt mark included
/// (Page.clonePartialRowFrom): the record's checks do not model that copy,
/// so it fails closed.
pub fn dropCompleted(self: *SemanticCommand, pages: *PageList) void {
    self.clearCompleted(pages);
}

/// Drop a completed command that can no longer be read: its prompt row lost
/// its prompt mark (or its pin is garbage), so lastCompleted refuses it, and
/// its span cannot be found either, since highlightSemanticContent asserts
/// that it starts on a prompt row. Never assume a tracked pin still has
/// the same row metadata after a move.
fn dropUnreadable(self: *SemanticCommand, pages: *PageList) void {
    const command = self.completed orelse return;
    if (!pinIsValid(command.prompt)) self.clearCompleted(pages);
}

/// The last cell of a completed command's recovered span: its frozen output
/// end, else the end of its input, else its prompt.
fn completedEnd(pages: *const PageList, command: Completed) Pin {
    return if (command.output_end) |pin|
        pin.*
    else if (pages.highlightSemanticContent(command.prompt.*, .input)) |hl|
        hl.end
    else
        command.prompt.*;
}

/// Whether a cell can change what a recovered span reads: text, or a
/// semantic mark other than the `.output` an unwritten or erased cell has.
fn cellIsRead(cell: pagepkg.Cell) bool {
    return cell.hasText() or cell.semantic_content != .output;
}

fn pinRangesOverlap(a_top: Pin, a_bottom: Pin, b_top: Pin, b_bottom: Pin) bool {
    return !a_bottom.before(b_top) and !b_bottom.before(a_top);
}

/// In-place IND moves surviving rows with their pins. A command across
/// the bottom edge would gain a blank row in the middle of its span.
pub fn invalidateScrollRegion(self: *SemanticCommand, pages: *PageList, y: usize, bottom: usize) void {
    if (self.pending == null and self.active == null and self.completed == null) return;
    if (bottom + 1 < pages.rows) {
        self.dropUnreadable(pages);
        if (self.completed) |command| {
            const below = pages.pin(.{ .active = .{ .y = @intCast(bottom + 1) } }).?;
            if (command.prompt.*.before(below) and !completedEnd(pages, command).before(below))
                self.clearCompleted(pages);
        }
    }
    if (y == 0) return self.invalidateActiveTopRow(pages);
    const point_at_top: point.Point = .{ .active = .{ .y = @intCast(y) } };
    self.invalidateRange(pages, point_at_top, point_at_top);
    const command = self.completed orelse return;
    if (command.output_end != null) return;
    const top = pages.pin(point_at_top) orelse return;
    if (!command.prompt.*.before(top)) return;
    const boundary = pages.promptZoneEnd(command.prompt.*).down(1) orelse return;
    if (sameRow(top, boundary) or
        (boundary.rowAndCell().row.semantic_prompt == .prompt_continuation and
            sameRow(top.down(1) orelse return, boundary) and
            top.up(1).?.rowAndCell().row.semantic_prompt != .none))
        self.clearCompleted(pages);
}

/// With scrollback disabled, PageList shifts active rows in place rather than
/// pruning a page, so tracked pins are not marked garbage.
pub fn invalidateActiveTopRow(
    self: *SemanticCommand,
    pages: *PageList,
) void {
    const top = pages.getTopLeft(.active);

    if (self.pending) |pin| {
        if (pin.*.eql(top)) self.clearPending(pages);
    }
    if (self.active) |pin| {
        if (pin.*.eql(top)) self.clearActive(pages);
    }
    if (self.completed) |command| {
        if (command.prompt.*.eql(top)) self.clearCompleted(pages);
    }
}

pub fn inputLines(
    self: *const SemanticCommand,
    pages: *const PageList,
) ?PageList.InputLineIterator {
    const command = self.lastCompleted() orelse return null;
    return .init(command.prompt.*, pages.promptZoneEnd(command.prompt.*));
}

pub fn outputRegion(
    self: *const SemanticCommand,
    pages: *const PageList,
) OutputRegion {
    const command = self.lastCompleted() orelse return .unavailable;
    const output_end = command.output_end orelse return .empty;
    if (output_end.garbage) return .unavailable;

    const hl = pages.highlightSemanticContent(
        command.prompt.*,
        .output,
    ) orelse return .unavailable;
    if (!output_end.*.isBetween(hl.start, hl.end)) return .unavailable;

    return .{ .region = .{
        .start = hl.start,
        .end = output_end.*,
    } };
}

fn clearPending(self: *SemanticCommand, pages: *PageList) void {
    if (self.pending) |pin| pages.untrackPin(pin);
    self.pending = null;
}

fn clearActive(self: *SemanticCommand, pages: *PageList) void {
    if (self.active) |pin| pages.untrackPin(pin);
    self.active = null;
}

fn clearCompleted(self: *SemanticCommand, pages: *PageList) void {
    if (self.completed) |command| {
        pages.untrackPin(command.prompt);
        if (command.output_end) |pin| pages.untrackPin(pin);
    }
    self.completed = null;
}

fn lastCompleted(self: *const SemanticCommand) ?Completed {
    const command = self.completed orelse return null;
    if (!pinIsValid(command.prompt)) return null;
    if (!self.precedesActiveInput(command)) return null;
    return command;
}

/// A completed command has to sit strictly above the prompt the user is
/// typing into right now.
///
/// The invalidation hooks above cover the paths that erase rows, but they are
/// not the only ways a row moves. `PageList.eraseRowBounded` (the scrolling
/// fast path) and line moves can change which row a tracked pin names
/// without marking it garbage. A retained record can end up on the row holding
/// unsubmitted input, and `pinIsValid` still passes because that row is a
/// real prompt row. Rather than hooking every one of those hot paths (and
/// paying for it on every scroll, and silently regressing the next time one
/// is added), re-check the relationship at read time.
///
/// `pending` is the prompt whose OSC 133;B input mark has been seen but whose
/// output has not — precisely "the line the user is typing". When no input
/// mark is outstanding there is nothing unsubmitted to protect and the record
/// stands.
fn precedesActiveInput(self: *const SemanticCommand, command: Completed) bool {
    const pending = self.pending orelse return true;
    if (sameRow(command.prompt.*, pending.*)) return false;
    return command.prompt.*.before(pending.*);
}

fn sameRow(a: Pin, b: Pin) bool {
    return a.node == b.node and a.y == b.y;
}

fn pinIsValid(pin: *const Pin) bool {
    if (pin.garbage) return false;

    // PageList callers require a real semantic prompt row before invoking
    // promptIterator/highlightSemanticContent.
    return switch (pin.rowAndCell().row.semantic_prompt) {
        .prompt, .prompt_continuation => true,
        .none => false,
    };
}
