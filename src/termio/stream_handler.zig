const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const xev = global.xev;
const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const configpkg = @import("../config.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const thread_role = @import("../sync/thread_role.zig");
const termio = @import("../termio.zig");
const terminal = @import("../terminal/main.zig");
const terminfo = @import("../terminfo/main.zig");
const SemanticOutputCapture = @import("semantic_output_capture.zig").SemanticOutputCapture;
const posix = std.posix;

const log = std.log.scoped(.io_handler);

/// The stop flag of a handler that no reader owns.
const never_stopped: std.atomic.Value(bool) = .init(false);

/// This is used as the handler for the terminal.Stream type. This is
/// stateful and is expected to live for the entire lifetime of the terminal.
/// It is NOT VALID to stop a stream handler, create a new one, and use that
/// unless all of the member fields are copied.
pub const StreamHandler = struct {
    alloc: Allocator,
    size: *renderer.Size,
    terminal: *terminal.Terminal,

    /// Mailbox for data to the termio thread.
    termio_mailbox: *termio.Mailbox,

    /// `Termio.stopping`. Once it is set, messages for the termio and
    /// surface mailboxes are dropped, including one waiting for room.
    stopping: *const std.atomic.Value(bool) = &never_stopped,

    /// Mailbox for the surface.
    surface_mailbox: apprt.surface.Mailbox,

    /// The shared render state
    renderer_state: *renderer.State,

    /// The mailbox for notifying the renderer of things.
    renderer_mailbox: *renderer.Thread.Mailbox,

    /// A handle to wake up the renderer. This hints to the renderer that
    /// a repaint should happen.
    renderer_wakeup: *xev.Async,

    /// The response to use for ENQ requests. The memory is owned by
    /// whoever owns StreamHandler.
    enquiry_response: []const u8,

    /// The color reporting format for OSC requests.
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,

    /// The clipboard write access configuration.
    clipboard_write: configpkg.ClipboardAccess,

    /// Maximum total decoded bytes per Kitty clipboard protocol
    /// (OSC 5522) write transaction; exceeding it aborts with EFBIG.
    clipboard_write_limit: usize,

    /// Whether DECRQCRA may report the checksum of an area of the screen,
    /// and XTCHECKSUM may change how it's calculated.
    xt_checksum_report: bool,

    //---------------------------------------------------------------
    // Internal state

    /// The APC command handler maintains the APC state. APC is like
    /// CSI or OSC, but it is a private escape sequence that is used
    /// to send commands to the terminal emulator. This is used by
    /// the kitty graphics protocol.
    apc: terminal.apc.Handler = .{},

    /// The DCS handler maintains DCS state. DCS is like CSI or OSC,
    /// but requires more stateful parsing. This is used by functionality
    /// such as XTGETTCAP.
    dcs: terminal.dcs.Handler = .{},

    /// The tmux control mode viewer state.
    tmux_viewer: if (tmux_enabled) ?*terminal.tmux.Viewer else void = if (tmux_enabled) null else {},

    /// Session password grants for the Kitty clipboard protocol.
    /// Requests carrying a granted password skip the permission prompt.
    kitty_clipboard_grants: terminal.kitty.clipboard.Grants = .{},

    /// The in-flight Kitty clipboard protocol (OSC 5522) write
    /// transaction, if any.
    kitty_clipboard_write: ?*terminal.kitty.clipboard.WriteState = null,

    /// This is set to true when a message was written to the termio
    /// mailbox. This can be used by callers to determine if they need
    /// to wake up the termio thread.
    termio_messaged: bool = false,

    /// This is set to true when we've seen a title escape sequence. We use
    /// this to determine if we need to default the window title.
    seen_title: bool = false,

    /// This is set for the duration of a parse batch when we see 2026h.
    saw_synchronized_output_start: bool = false,

    /// Set by the first program status report (OSC 7501) after a full
    /// reset. While set, OSC 9;4 progress is no longer forwarded: the
    /// specification asks terminals to stop mapping it once a program
    /// reports status, because a mapped 9;4 would erase the real report.
    program_status_reported: bool = false,

    /// Semantic output committed during the current PTY read batch.
    semantic_output: SemanticOutputCapture = .{},

    pub const Stream = terminal.Stream(StreamHandler);

    /// True if we have tmux control mode built in.
    pub const tmux_enabled = terminal.options.tmux_control_mode;

    /// Whether DEC mode 2033 (`report_visibility`) and its query
    /// `CSI ? 998 n` are available. They are not in Phase 1B (PLAN.md §3.6
    /// and §9.7): a set or reset of 2033 is ignored, DECRQM 2033 is answered
    /// as not recognized, `CSI ? 998 n` gets no reply, and no visibility
    /// report is written (`Termio.visibilityReportBytes`). A shell gets a
    /// report as typed text, and with no prompt-time reset a mode one program
    /// set would send the next shell one on every tab switch or minimize.
    /// G3-5's Phase 3 PR flips it, with those resets (PLAN.md §9.1, §9.7).
    pub const report_visibility_available = false;

    pub fn deinit(self: *StreamHandler) void {
        self.apc.deinit();
        self.dcs.deinit();
        self.kittyClipboardWriteAbort();
        self.kitty_clipboard_grants.deinit(self.alloc);
        if (comptime tmux_enabled) tmux: {
            const viewer = self.tmux_viewer orelse break :tmux;
            viewer.deinit();
            self.alloc.destroy(viewer);
            self.tmux_viewer = null;
        }
    }

    /// This queues a render operation with the renderer thread. The render
    /// isn't guaranteed to happen immediately but it will happen as soon as
    /// practical.
    pub inline fn queueRender(self: *StreamHandler) !void {
        self.renderer_state.noteRenderWakeupNotify();
        self.renderer_state.noteWakeSource(.io_output);
        try self.renderer_wakeup.notify();
    }

    /// Change the configuration for this handler.
    pub fn changeConfig(self: *StreamHandler, config: *termio.DerivedConfig) void {
        self.osc_color_report_format = config.osc_color_report_format;
        self.clipboard_write = config.clipboard_write;
        self.clipboard_write_limit = config.clipboard_write_limit;
        self.enquiry_response = config.enquiry_response;
        self.xt_checksum_report = config.xt_checksum_report;
        self.terminal.setDefaultCursorStyle(config.cursor_style);
        self.terminal.setDefaultCursorBlink(config.cursor_blink);
        self.terminal.setDefaultXtChecksum(config.xt_checksum_extension);

        // The config could have changed any of our colors, but the mode
        // 2031 report is sent by Termio.changeConfig. This runs on the io
        // thread, which is the only reader of the termio mailbox, so
        // sending to it here would deadlock if the mailbox were full.
    }

    /// Inline, as upstream's is, except in Debug, where a real function
    /// keeps the renderer-state relock below recorded as its own: Zig 0.15.2
    /// named the caller for a site inlined into it (PLAN.md §2.7 RQ11,
    /// §19.1), and 0.17.1 names the inline frame itself. The Debug function is
    /// kept, by the 1B.9 ruling, as Exec.zig's Debug processOutput call is.
    /// Release code is the inline fn's, as Exec.zig's reader keeps its
    /// always_inline processOutput call outside Debug.
    const surface_message_writer_cc: std.builtin.CallingConvention =
        if (builtin.mode == .debug) .auto else .@"inline";

    fn surfaceMessageWriter(
        self: *StreamHandler,
        msg: apprt.surface.Message,
    ) callconv(surface_message_writer_cc) void {
        // A stopping reader sends nothing more: a closing surface has already
        // left the app, which drops its messages, and the app thread, which
        // drains this queue, may be joining this reader's IO thread.
        if (!self.stopping.load(.acquire)) {
            // See messageWriter which has similar logic and explains why
            // we may have to do this.
            if (self.surface_mailbox.push(msg, .{ .instant = {} }) > 0) return;
            self.renderer_state.mutex.unlock();
            defer self.renderer_state.mutex.lockUncancelable();
            if (self.surface_mailbox.push(msg, .{ .forever_unless = self.stopping }) > 0) return;
        }
        var dropped = msg;
        dropped.deinit();
    }

    inline fn messageWriter(self: *StreamHandler, msg: termio.Message) void {
        // A stopping IO thread handles no more, and may be joining this reader.
        if (self.stopping.load(.acquire)) return msg.deinit();
        self.termio_mailbox.send(msg, self.renderer_state.mutex, self.stopping);
        self.termio_messaged = true;
    }

    /// Send a renderer message and unlock the renderer state mutex
    /// if necessary to ensure we don't deadlock.
    ///
    /// This assumes the renderer state mutex is locked.
    inline fn rendererMessageWriter(
        self: *StreamHandler,
        msg: renderer.Message,
    ) void {
        // See termio.Mailbox.send for more details on how this works.

        // Try instant first. If it works then we can return.
        if (self.renderer_mailbox.push(msg, .{ .instant = {} }) > 0) {
            return;
        }

        // Instant would have blocked. Release the renderer mutex,
        // wake up the renderer to allow it to process the message,
        // and then try again.
        self.renderer_state.mutex.unlock();
        defer self.renderer_state.mutex.lockUncancelable();
        self.renderer_state.noteRenderWakeupNotify();
        self.renderer_state.noteWakeSource(.mailbox);
        renderer.Thread.sendMessage(
            self.renderer_wakeup,
            self.renderer_mailbox,
            msg,
        );
    }

    pub fn vt(
        self: *StreamHandler,
        comptime action: Stream.Action.Tag,
        value: Stream.Action.Value(action),
    ) void {
        self.vtFallible(action, value) catch |err| {
            log.warn("error handling VT action action={} err={}", .{ action, err });
        };
    }

    inline fn vtFallible(
        self: *StreamHandler,
        comptime action: Stream.Action.Tag,
        value: Stream.Action.Value(action),
    ) !void {
        // The branch hints here are based on real world data
        // which indicates that the most common actions are:
        //
        // 1. print
        // 2. set_attribute
        // 3. carriage_return
        // 4. line_feed
        // 5. cursor_pos
        //
        // Together, these 5 actions make up nearly 98% of
        // all actions encountered in real world scenarios.
        //
        // ref: https://github.com/qwerasd205/asciinema-stats
        switch (action) {
            .print => {
                @branchHint(.likely);
                const captured = self.capturesSemanticOutput();
                self.terminal.print(value.cp) catch |err| {
                    if (captured) self.semantic_output.omitRemainder();
                    return err;
                };
                if (captured) {
                    if (self.terminal.committedPrintCodepoint()) |cp| {
                        self.semantic_output.recordPrint(cp);
                    }
                }
            },
            .print_slice => {
                @branchHint(.likely);
                try self.printSlice(value.cps);
            },
            .print_repeat => try self.printRepeat(value),
            .bell => self.bell(),
            .backspace => self.terminal.backspace(),
            .horizontal_tab => {
                const captured = self.capturesSemanticOutput();
                const committed = self.horizontalTab(value);
                if (captured) {
                    for (0..committed) |_| self.semantic_output.recordTab();
                }
            },
            .horizontal_tab_back => self.horizontalTabBack(value),
            .linefeed => {
                @branchHint(.likely);
                const captured = self.capturesSemanticOutput();
                self.linefeed() catch |err| {
                    if (captured) self.semantic_output.omitRemainder();
                    return err;
                };
                if (captured) self.semantic_output.recordLinefeed();
            },
            .carriage_return => {
                @branchHint(.likely);
                const captured = self.capturesSemanticOutput();
                self.terminal.carriageReturn();
                if (captured) self.semantic_output.recordCarriageReturn();
            },
            .enquiry => try self.enquiry(),
            .invoke_charset => self.terminal.invokeCharset(value.bank, value.charset, value.locking),
            .cursor_up => self.terminal.cursorUp(value.value),
            .cursor_down => self.terminal.cursorDown(value.value),
            .cursor_left => self.terminal.cursorLeft(value.value),
            .cursor_right => self.terminal.cursorRight(value.value),
            .cursor_pos => {
                @branchHint(.likely);
                self.terminal.setCursorPos(value.row, value.col);
            },
            .cursor_col => self.terminal.setCursorCol(value.value),
            .cursor_row => self.terminal.setCursorRow(value.value),
            .cursor_col_relative => self.terminal.cursorColRelative(value.value),
            .cursor_row_relative => self.terminal.cursorRowRelative(value.value),
            .cursor_style => self.terminal.setCursorStyle(value),
            .erase_display_below => self.terminal.eraseDisplay(.below, value),
            .erase_display_above => self.terminal.eraseDisplay(.above, value),
            .erase_display_complete => {
                self.terminal.scrollViewport(.{ .bottom = {} });
                self.terminal.eraseDisplay(.complete, value);
            },
            .erase_display_scrollback => self.terminal.eraseDisplay(.scrollback, value),
            .erase_display_scroll_complete => self.terminal.eraseDisplay(.scroll_complete, value),
            .erase_line_right => self.terminal.eraseLine(.right, value),
            .erase_line_left => self.terminal.eraseLine(.left, value),
            .erase_line_complete => self.terminal.eraseLine(.complete, value),
            .erase_line_right_unless_pending_wrap => self.terminal.eraseLine(.right_unless_pending_wrap, value),
            .delete_chars => self.terminal.deleteChars(value),
            .erase_chars => self.terminal.eraseChars(value),
            .insert_lines => self.terminal.insertLines(value),
            .insert_blanks => self.terminal.insertBlanks(value),
            .delete_lines => self.terminal.deleteLines(value),
            .scroll_up => try self.terminal.scrollUp(value),
            .scroll_down => self.terminal.scrollDown(value),
            .tab_clear_current => self.terminal.tabClear(.current),
            .tab_clear_all => self.terminal.tabClear(.all),
            .tab_set => self.terminal.tabSet(),
            .tab_reset => self.terminal.tabReset(),
            .index => try self.index(),
            .next_line => try self.nextLine(),
            .reverse_index => try self.reverseIndex(),
            .full_reset => {
                self.fullReset() catch |err| {
                    self.semantic_output.omitRemainder();
                    return err;
                };
                self.semantic_output.resetForFullReset();
            },
            .soft_reset => {
                self.terminal.softReset();
                self.terminal.setCursorStyle(.default);
            },
            .set_mode => try self.setMode(value.mode, true),
            .reset_mode => try self.setMode(value.mode, false),
            .save_mode => self.terminal.modes.save(value.mode),
            .restore_mode => {
                // For restore mode we have to restore but if we set it, we
                // always have to call setMode because setting some modes have
                // side effects and we want to make sure we process those.
                const v = self.terminal.modes.restore(value.mode);
                try self.setMode(value.mode, v);
            },
            .request_mode => try self.requestMode(value.mode),
            .request_mode_unknown => try self.requestModeUnknown(value.mode, value.ansi),
            .top_and_bottom_margin => self.terminal.setTopAndBottomMargin(value.top_left, value.bottom_right),
            .left_and_right_margin => self.terminal.setLeftAndRightMargin(value.top_left, value.bottom_right),
            .left_and_right_margin_ambiguous => {
                if (self.terminal.modes.get(.enable_left_and_right_margin)) {
                    self.terminal.setLeftAndRightMargin(0, 0);
                } else {
                    self.terminal.saveCursor();
                }
            },
            .save_cursor => try self.saveCursor(),
            .restore_cursor => try self.restoreCursor(),
            .modify_key_format => try self.setModifyKeyFormat(value),
            .protected_mode_off => self.terminal.setProtectedMode(.off),
            .protected_mode_iso => self.terminal.setProtectedMode(.iso),
            .protected_mode_dec => self.terminal.setProtectedMode(.dec),
            .mouse_shift_capture => self.terminal.flags.mouse_shift_capture = if (value) .true else .false,
            .xt_checksum_extension => if (self.xt_checksum_report) {
                self.terminal.flags.xt_checksum = value.flags;
            },
            .request_xt_checksum => self.reportXtChecksum(value),
            .size_report => self.sendSizeReport(value),
            .resize_window => self.surfaceMessageWriter(.{ .resize_window = value }),
            .xtversion => try self.reportXtversion(),
            .device_attributes => try self.deviceAttributes(value),
            .device_status => try self.deviceStatusReport(value.request),
            .kitty_keyboard_query => try self.queryKittyKeyboard(),
            .kitty_keyboard_push => {
                log.debug("pushing kitty keyboard mode: {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.push(value.flags);
            },
            .kitty_keyboard_pop => {
                log.debug("popping kitty keyboard mode n={}", .{value});
                self.terminal.screens.active.kitty_keyboard.pop(@intCast(value));
            },
            .kitty_keyboard_set => {
                log.debug("setting kitty keyboard mode: set {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.set(.set, value.flags);
            },
            .kitty_keyboard_set_or => {
                log.debug("setting kitty keyboard mode: or {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.set(.@"or", value.flags);
            },
            .kitty_keyboard_set_not => {
                log.debug("setting kitty keyboard mode: not {}", .{value.flags});
                self.terminal.screens.active.kitty_keyboard.set(.not, value.flags);
            },
            .kitty_color_report => try self.kittyColorReport(value),
            .color_operation => try self.colorOperation(value.op, &value.requests, value.terminator),
            .end_hyperlink => try self.endHyperlink(),
            .active_status_display => self.terminal.status_display = value,
            .decaln => try self.decaln(),
            .window_title => try self.windowTitle(value.title),
            .window_visibility => self.surfaceMessageWriter(.{ .window_visibility = value }),
            .report_pwd => try self.reportPwd(value.url, value.conemu),
            .show_desktop_notification => try self.showDesktopNotification(value.title, value.body),
            .progress_report => self.progressReport(value),
            .program_status => self.programStatus(value),
            .start_hyperlink => try self.startHyperlink(value.uri, value.id),
            .clipboard_contents => try self.clipboardContents(value.kind, value.data),
            .semantic_prompt => try self.semanticPrompt(value),
            .mouse_shape => try self.setMouseShape(value),
            // The shape a mouse tracking toggle would set.
            .mouse_shape_reset => try self.setMouseShape(
                if (self.terminal.flags.mouse_event != .none) .default else .text,
            ),
            .configure_charset => self.configureCharset(value.slot, value.charset),
            .set_attribute => {
                @branchHint(.likely);
                switch (value) {
                    .unknown => |unk| {
                        // We optimize for the happy path scenario here, since
                        // unknown/invalid SGRs aren't that common in the wild.
                        @branchHint(.unlikely);
                        log.warn("unimplemented or unknown SGR attribute: {any}", .{unk});
                    },
                    else => {
                        @branchHint(.likely);
                        self.terminal.setAttribute(value) catch |err| {
                            @branchHint(.cold);
                            log.warn("error setting attribute {}: {}", .{ value, err });
                        };
                    },
                }
            },
            .dcs_hook => try self.dcsHook(value),
            .dcs_put => try self.dcsPut(value),
            .dcs_unhook => try self.dcsUnhook(),
            .apc_start => self.apc.start(),
            .apc_end => try self.apcEnd(value.terminated),
            .apc_put => self.apc.feed(self.alloc, value),
            .apc_put_slice => self.apc.feedSlice(self.alloc, value.bytes),
            .kitty_clipboard => try self.kittyClipboard(value),

            // Unimplemented
            .title_push,
            .title_pop,
            .kitty_dnd,
            .osc_unknown,
            => {},
        }
    }

    pub inline fn dcsHook(self: *StreamHandler, dcs: terminal.DCS) !void {
        var cmd = self.dcs.hook(self.alloc, dcs) orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    pub inline fn dcsPut(self: *StreamHandler, byte: u8) !void {
        var cmd = self.dcs.put(byte) orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    pub inline fn dcsUnhook(self: *StreamHandler) !void {
        var cmd = self.dcs.unhook() orelse return;
        defer cmd.deinit();
        try self.dcsCommand(&cmd);
    }

    fn dcsCommand(self: *StreamHandler, cmd: *terminal.dcs.Command) !void {
        // log.warn("DCS command: {}", .{cmd});
        switch (cmd.*) {
            .tmux => |tmux| tmux: {
                // If tmux control mode is disabled at the build level,
                // then this whole block shouldn't be analyzed.
                if (comptime !tmux_enabled) break :tmux;
                log.info("tmux control mode event cmd={f}", .{tmux});

                switch (tmux) {
                    .enter => {
                        // Setup our viewer state
                        assert(self.tmux_viewer == null);
                        const viewer = try self.alloc.create(terminal.tmux.Viewer);
                        errdefer self.alloc.destroy(viewer);
                        viewer.* = try .init(global.io(), self.alloc);
                        errdefer viewer.deinit();
                        self.tmux_viewer = viewer;
                        break :tmux;
                    },

                    .exit => {
                        // Free our viewer state if we have one
                        if (self.tmux_viewer) |viewer| {
                            viewer.deinit();
                            self.alloc.destroy(viewer);
                            self.tmux_viewer = null;
                        }

                        // And always break since we assert below
                        // that we're not handling an exit command.
                        break :tmux;
                    },

                    else => {},
                }

                assert(tmux != .enter);
                assert(tmux != .exit);

                const viewer = self.tmux_viewer orelse {
                    // This can only really happen if we failed to
                    // initialize the viewer on enter.
                    log.info(
                        "received tmux control mode command without viewer: {f}",
                        .{tmux},
                    );

                    break :tmux;
                };

                for (viewer.next(.{ .tmux = tmux })) |action| {
                    log.info("tmux viewer action={f}", .{action});
                    switch (action) {
                        .exit => {
                            // The tmux control session ends when the DCS stream
                            // ends, so there is nothing else to do here.
                        },

                        .command => |command| {
                            assert(command.len > 0);
                            assert(command[command.len - 1] == '\n');
                            self.messageWriter(try termio.Message.writeReq(
                                self.alloc,
                                command,
                            ));
                        },

                        .windows => {
                            // Window-list updates are informational in the
                            // terminal path.
                        },
                    }
                }
            },

            .xtgettcap => |*gettcap| {
                const map = comptime terminfo.ghostty.xtgettcapMap();
                while (gettcap.next()) |key| {
                    const response = map.get(key) orelse continue;
                    self.messageWriter(.{ .write_stable = response });
                }
            },

            .decrqss => |decrqss| {
                var response: [terminal.dcs.Command.DECRQSS.max_response_bytes]u8 = undefined;
                const encoded = try decrqss.encode(self.terminal, &response);
                const msg = try termio.Message.writeReq(
                    self.alloc,
                    encoded,
                );
                self.messageWriter(msg);
            },
        }
    }

    /// Finish the current APC and run its command. `terminated` is false
    /// when the APC was cancelled or aborted, and then nothing runs.
    pub fn apcEnd(self: *StreamHandler, terminated: bool) !void {
        var cmd = self.apc.end() orelse return;
        defer cmd.deinit(self.alloc);

        // ECMA-48 says a cancelled or aborted string is thrown away, so
        // its command must not run. end() above still resets the APC
        // handler and frees what it collected.
        if (!terminated) return;

        // log.warn("APC command: {}", .{cmd});
        switch (cmd) {
            .unknown => return,
            .kitty => |*kitty_cmd| {
                if (self.terminal.kittyGraphics(global.io(), self.alloc, kitty_cmd)) |resp| {
                    var buf: [1024]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buf);
                    try resp.encode(&writer);
                    const final = writer.buffered();
                    if (final.len > 2) {
                        log.debug("kitty graphics response: {x}", .{final});
                        self.messageWriter(try termio.Message.writeReq(self.alloc, final));
                    }
                }
            },

            // Noctty does not implement the glyph protocol. Discard the
            // command without executing it or sending a reply.
            .glyph => {},
        }
    }

    inline fn bell(self: *StreamHandler) void {
        self.surfaceMessageWriter(.ring_bell);
    }

    inline fn horizontalTab(self: *StreamHandler, count: u16) usize {
        var committed: usize = 0;
        for (0..count) |_| {
            const x = self.terminal.screens.active.cursor.x;
            self.terminal.horizontalTab();
            if (x == self.terminal.screens.active.cursor.x) break;
            committed += 1;
        }
        return committed;
    }

    inline fn horizontalTabBack(self: *StreamHandler, count: u16) void {
        for (0..count) |_| {
            const x = self.terminal.screens.active.cursor.x;
            self.terminal.horizontalTabBack();
            if (x == self.terminal.screens.active.cursor.x) break;
        }
    }

    inline fn linefeed(self: *StreamHandler) !void {
        // Small optimization: call index instead of linefeed because they're
        // identical and this avoids one layer of function call overhead.
        try self.terminal.index();
    }

    /// Whether printed text goes to the spoken-output capture: the main display
    /// of the primary screen only. A full-screen program on the alternate
    /// screen repaints by cursor addressing, which the print stream cannot
    /// carry, so its changed cells would be read out in write order without
    /// their positions. The text pattern's change and caret events do not
    /// come from this capture and keep firing for that screen.
    inline fn capturesSemanticOutput(self: *const StreamHandler) bool {
        return self.terminal.status_display == .main and
            self.terminal.screens.active_key == .primary;
    }

    /// A run of printable codepoints. Only an active capture needs staging.
    inline fn printSlice(self: *StreamHandler, cps: []const u32) !void {
        if (!self.capturesSemanticOutput() or !self.semantic_output.active) {
            try self.terminal.printSlice(cps);
            return;
        }

        // Terminal.printSlice checks the width of a run before discovering
        // that a complex cell needs a scalar print. Overwriting a row of
        // graphemes can repeat that scan at every cell. Bound the suffix
        // it can rescan, including after the capture has filled up.
        const batch_size = 64;
        var batches = std.mem.window(u32, cps, batch_size, batch_size);
        while (batches.next()) |batch| try self.printSliceCaptured(batch);
    }

    /// Print a run that an active capture records. One accessibility message
    /// from any program arms the capture of a focused pane, so this has to be
    /// fast without a screen reader too. Most text is committed as it came and
    /// prints in one batch; for the rest, the terminal says what it committed.
    fn printSliceCaptured(self: *StreamHandler, cps: []const u32) !void {
        if (!self.semantic_output.recording()) return self.terminal.printSlice(cps);
        const unchanged = self.committedUnchanged();
        var rest = cps;
        while (rest.len != 0) {
            const staged = self.semantic_output.stage(rest, unchanged);
            if (staged.codepoints != 0) {
                self.terminal.printSlice(rest[0..staged.codepoints]) catch |err| {
                    self.semantic_output.omitRemainder();
                    return err;
                };
                self.semantic_output.keep(staged);
                rest = rest[staged.codepoints..];
                continue;
            }

            self.terminal.print(@intCast(rest[0])) catch |err| {
                self.semantic_output.omitRemainder();
                return err;
            };
            if (self.terminal.committedPrintCodepoint()) |committed| {
                self.semantic_output.recordPrint(committed);
            }
            rest = rest[1..];
            if (!self.semantic_output.recording()) return self.terminal.printSlice(rest);
        }
    }

    /// Which codepoints of a run print commits as they came, whatever is on
    /// the screen: only a charset maps them, and only a wide character that
    /// may not wrap is dropped.
    fn committedUnchanged(self: *const StreamHandler) SemanticOutputCapture.Unchanged {
        const charset = &self.terminal.screens.active.charset;
        if (charset.single_shift != null) return .none;
        switch (charset.charsets.get(charset.gl)) {
            .utf8, .ascii => {},
            else => return .none,
        }
        const region = &self.terminal.scrolling_region;
        if (!self.terminal.modes.get(.wraparound) or region.left == region.right) return .ascii;
        return .unicode;
    }

    inline fn printRepeat(self: *StreamHandler, count_req: usize) !void {
        if (!self.capturesSemanticOutput()) {
            try self.terminal.printRepeat(count_req);
            return;
        }

        const cp = self.terminal.previous_char orelse return;
        const count = @max(count_req, 1);
        for (0..count) |_| {
            self.terminal.print(cp) catch |err| {
                self.semantic_output.omitRemainder();
                return err;
            };
            if (self.terminal.committedPrintCodepoint()) |committed| {
                self.semantic_output.recordPrint(committed);
            }
        }
    }

    pub inline fn reverseIndex(self: *StreamHandler) !void {
        self.terminal.reverseIndex();
    }

    pub inline fn index(self: *StreamHandler) !void {
        try self.terminal.index();
    }

    pub inline fn nextLine(self: *StreamHandler) !void {
        try self.terminal.index();
        self.terminal.carriageReturn();
    }

    pub fn setModifyKeyFormat(self: *StreamHandler, format: terminal.ModifyKeyFormat) !void {
        self.terminal.flags.modify_other_keys_2 = false;
        switch (format) {
            .other_keys_numeric => self.terminal.flags.modify_other_keys_2 = true,
            else => {},
        }
    }

    fn requestMode(self: *StreamHandler, mode: terminal.Mode) !void {
        // An unavailable mode is answered as one this terminal does not know.
        if (mode == .report_visibility and !report_visibility_available) {
            return self.sendModeReport(.{ .tag = .fromMode(mode), .state = .not_recognized });
        }
        self.sendModeReport(self.terminal.modes.getReport(.fromMode(mode)));
    }

    fn requestModeUnknown(self: *StreamHandler, mode_raw: u16, ansi: bool) !void {
        self.sendModeReport(self.terminal.modes.getReport(.{ .value = mode_raw, .ansi = ansi }));
    }

    fn reportXtChecksum(self: *StreamHandler, req: terminal.xt_checksum.Request) void {
        if (!self.xt_checksum_report) return;
        var data: termio.Message.WriteReq.Small.Array = undefined;
        var writer: std.Io.Writer = .fixed(&data);
        terminal.xt_checksum.encode(
            &writer,
            req.id,
            self.terminal.rectXtChecksum(req),
        ) catch |err| {
            log.err("error encoding checksum report err={}", .{err});
            return;
        };
        self.messageWriter(.{ .write_small = .{
            .data = data,
            .len = @intCast(writer.buffered().len),
        } });
    }

    fn sendModeReport(self: *StreamHandler, report: terminal.modes.Report) void {
        var data: termio.Message.WriteReq.Small.Array = undefined;
        var writer: std.Io.Writer = .fixed(&data);
        report.encode(&writer) catch |err| {
            log.err("error encoding mode report err={}", .{err});
            return;
        };
        self.messageWriter(.{ .write_small = .{
            .data = data,
            .len = @intCast(writer.buffered().len),
        } });
    }

    /// Switch screens for DEC modes 47, 1047 and 1049. A switch that changes
    /// the active screen tells the spoken-output capture, which makes its
    /// consumer forget typed input still waiting to be seen echoed.
    fn switchScreenMode(
        self: *StreamHandler,
        mode: terminal.Terminal.SwitchScreenMode,
        enabled: bool,
    ) !void {
        const before = self.terminal.screens.active_key;
        try self.terminal.switchScreenMode(mode, enabled);
        if (self.terminal.screens.active_key != before) self.semantic_output.noteScreenSwitch();
    }

    pub fn setMode(self: *StreamHandler, mode: terminal.Mode, enabled: bool) !void {
        // Note: this function doesn't need to grab the render state or
        // terminal locks because it is only called from process() which
        // grabs the lock.

        // If we are setting cursor blinking, we ignore it if we have
        // a default cursor blink setting set. This is a really weird
        // behavior so this comment will go deep into trying to explain it.
        //
        // There are two ways to set cursor blinks: DECSCUSR (CSI _ q)
        // and DEC mode 12. DECSCUSR is the modern approach and has a
        // way to revert to the "default" (as defined by the terminal)
        // cursor style and blink by doing "CSI 0 q". DEC mode 12 controls
        // blinking and is either on or off and has no way to set a
        // default. DEC mode 12 is also the more antiquated approach.
        //
        // The problem is that if the user specifies a desired default
        // cursor blink with `cursor-style-blink`, the moment a running
        // program uses DEC mode 12, the cursor blink can never be reset
        // to the default without an explicit DECSCUSR. But if a program
        // is using mode 12, it is by definition not using DECSCUSR.
        // This makes for somewhat annoying interactions where a poorly
        // (or legacy) behaved program will stop blinking, and it simply
        // never restarts.
        //
        // To get around this, we have a special case where if the user
        // specifies some explicit default cursor blink desire, we ignore
        // DEC mode 12. We allow DECSCUSR to still set the cursor blink
        // because programs using DECSCUSR usually are well behaved and
        // reset the cursor blink to the default when they exit.
        //
        // To be extra safe, users can also add a manual `CSI 0 q` to
        // their shell config when they render prompts to ensure the
        // cursor is exactly as they request.
        if (mode == .cursor_blinking and
            self.terminal.cursor.default_blink != null)
        {
            return;
        }

        // While mode 2033 is unavailable its set and reset are ignored, so it
        // stays off and a set sends no report.
        if (mode == .report_visibility and !report_visibility_available) return;

        // We first always set the raw mode on our mode state.
        self.terminal.modes.set(mode, enabled);

        // And then some modes require additional processing.
        switch (mode) {
            // Just noting here that autorepeat has no effect on
            // the terminal. xterm ignores this mode and so do we.
            // We know about just so that we don't log that it is
            // an unknown mode.
            .autorepeat => {},

            // Schedule a render since we changed colors
            .reverse_colors => self.terminal.flags.dirty.reverse_colors = true,

            // Origin resets cursor pos. This is called whether or not
            // we're enabling or disabling origin mode and whether or
            // not the value changed.
            .origin => self.terminal.setCursorPos(1, 1),

            .enable_left_and_right_margin => if (!enabled) {
                // When we disable left/right margin mode we need to
                // reset the left/right margins.
                self.terminal.scrolling_region.left = 0;
                self.terminal.scrolling_region.right = self.terminal.cols - 1;
            },

            .alt_screen_legacy => {
                try self.switchScreenMode(.@"47", enabled);
            },

            .alt_screen => {
                try self.switchScreenMode(.@"1047", enabled);
            },

            .alt_screen_save_cursor_clear_enter => {
                try self.switchScreenMode(.@"1049", enabled);
            },

            // Mode 1048 is xterm's conditional save cursor depending
            // on if alt screen is enabled or not (at the terminal emulator
            // level). Alt screen is always enabled for us so this just
            // does a save/restore cursor.
            .save_cursor => {
                if (enabled) {
                    self.terminal.saveCursor();
                } else {
                    self.terminal.restoreCursor();
                }
            },

            // Force resize back to the window size
            .enable_mode_3 => {
                const grid_size = self.size.grid();
                self.terminal.resize(
                    self.alloc,
                    .{
                        .cols = grid_size.columns,
                        .rows = grid_size.rows,
                    },
                ) catch |err| {
                    log.err("error updating terminal size: {}", .{err});
                };
            },

            .@"132_column" => try self.terminal.deccolm(
                self.alloc,
                if (enabled) .@"132_cols" else .@"80_cols",
            ),

            // We need to start a timer to prevent the emulator being hung
            // forever.
            .synchronized_output => {
                if (enabled) {
                    self.saw_synchronized_output_start = true;
                    self.messageWriter(.{ .start_synchronized_output = {} });
                }
            },

            .linefeed => {
                self.messageWriter(.{ .linefeed_mode = enabled });
            },

            .in_band_size_reports => if (enabled) self.messageWriter(.{
                .size_report = .mode_2048,
            }),

            .report_visibility => if (enabled) self.messageWriter(.{
                .visibility_report = .{
                    .visible = self.terminal.flags.visible,
                    .force = true,
                },
            }),

            .focus_event => if (enabled) self.messageWriter(.{
                .focused = self.terminal.flags.focused,
            }),

            .mouse_event_x10 => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .x10;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },
            .mouse_event_normal => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .normal;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },
            .mouse_event_button => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .button;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },
            .mouse_event_any => {
                if (enabled) {
                    self.terminal.flags.mouse_event = .any;
                    try self.setMouseShape(.default);
                } else {
                    self.terminal.flags.mouse_event = .none;
                    try self.setMouseShape(.text);
                }
            },

            .mouse_format_utf8 => self.terminal.flags.mouse_format = if (enabled) .utf8 else .x10,
            .mouse_format_sgr => self.terminal.flags.mouse_format = if (enabled) .sgr else .x10,
            .mouse_format_urxvt => self.terminal.flags.mouse_format = if (enabled) .urxvt else .x10,
            .mouse_format_sgr_pixels => self.terminal.flags.mouse_format = if (enabled) .sgr_pixels else .x10,

            else => {},
        }
    }

    inline fn startHyperlink(self: *StreamHandler, uri: []const u8, id: ?[]const u8) !void {
        try self.terminal.screens.active.startHyperlink(uri, id);
    }

    pub inline fn endHyperlink(self: *StreamHandler) !void {
        self.terminal.screens.active.endHyperlink();
    }

    pub fn deviceAttributes(
        self: *StreamHandler,
        req: terminal.DeviceAttributeReq,
    ) !void {
        // For the below, we quack as a VT220. We don't quack as
        // a 420 because we don't support DCS sequences.
        switch (req) {
            .primary => self.messageWriter(.{
                // 62 = Level 2 conformance
                // 22 = Color text
                // 52 = Clipboard access
                .write_stable = if (self.clipboard_write != .deny)
                    "\x1B[?62;22;52c"
                else
                    "\x1B[?62;22c",
            }),

            .secondary => self.messageWriter(.{
                .write_stable = "\x1B[>1;10;0c",
            }),

            else => log.warn("unimplemented device attributes req: {}", .{req}),
        }
    }

    /// The cursor position for a CPR/DECXCPR report, honoring origin mode
    /// (relative to the scrolling region when DECOM is set).
    fn cursorReportPos(self: *StreamHandler) struct { x: usize, y: usize } {
        return if (self.terminal.modes.get(.origin)) .{
            .x = self.terminal.screens.active.cursor.x -| self.terminal.scrolling_region.left,
            .y = self.terminal.screens.active.cursor.y -| self.terminal.scrolling_region.top,
        } else .{
            .x = self.terminal.screens.active.cursor.x,
            .y = self.terminal.screens.active.cursor.y,
        };
    }

    pub fn deviceStatusReport(
        self: *StreamHandler,
        req: terminal.device_status.Request,
    ) !void {
        switch (req) {
            .operating_status => self.messageWriter(.{ .write_stable = "\x1B[0n" }),

            .cursor_position => {
                const pos = self.cursorReportPos();

                // Response always is at least 4 chars, so this leaves the
                // remainder for the row/column as base-10 numbers. This
                // will support a very large terminal.
                var msg: termio.Message = .{ .write_small = .{} };
                const resp = try std.mem.print(&msg.write_small.data, "\x1B[{};{}R", .{
                    pos.y + 1,
                    pos.x + 1,
                });
                msg.write_small.len = @intCast(resp.len);

                self.messageWriter(msg);
            },

            // DECXCPR: extended cursor position adds a page number. Ghostty has
            // no page memory, so the page is always 1.
            .cursor_position_extended => {
                const pos = self.cursorReportPos();

                var msg: termio.Message = .{ .write_small = .{} };
                const resp = try std.fmt.bufPrint(&msg.write_small.data, "\x1B[?{};{};1R", .{
                    pos.y + 1,
                    pos.x + 1,
                });
                msg.write_small.len = @intCast(resp.len);

                self.messageWriter(msg);
            },

            .color_scheme => self.messageWriter(.{ .color_scheme_report = .{ .force = true } }),

            // Dropped, with no reply, while mode 2033 is unavailable.
            .visibility => if (report_visibility_available) self.messageWriter(.{ .visibility_report = .{
                .visible = self.terminal.flags.visible,
                .force = true,
            } }),
        }
    }

    pub inline fn decaln(self: *StreamHandler) !void {
        try self.terminal.decaln();
    }

    pub inline fn saveCursor(self: *StreamHandler) !void {
        self.terminal.saveCursor();
    }

    pub inline fn restoreCursor(self: *StreamHandler) !void {
        self.terminal.restoreCursor();
    }

    pub fn enquiry(self: *StreamHandler) !void {
        log.debug("sending enquiry response={s}", .{self.enquiry_response});
        self.messageWriter(try termio.Message.writeReq(self.alloc, self.enquiry_response));
    }

    fn configureCharset(
        self: *StreamHandler,
        slot: terminal.CharsetSlot,
        set: terminal.Charset,
    ) void {
        self.terminal.configureCharset(slot, set);
    }

    pub fn fullReset(
        self: *StreamHandler,
    ) !void {
        self.terminal.fullReset();
        try self.setMouseShape(.text);

        // Full reset clears Kitty clipboard session grants.
        self.kitty_clipboard_grants.deinit(self.alloc);
        self.kitty_clipboard_grants = .{};

        // Reset resets our palette so we report it for mode 2031.
        self.messageWriter(.{ .color_scheme_report = .{ .force = false } });

        // A full reset removes every program status record and lets OSC 9;4
        // drive the progress bar again, so this comes before the clear below.
        if (self.program_status_reported) {
            self.program_status_reported = false;
            self.surfaceMessageWriter(.{ .program_status = .reset });
        }

        // Clear the progress bar
        self.progressReport(.{ .state = .remove });
    }

    /// The reset the `reset` binding starts (`Surface.performBindingAction`),
    /// which the pty does not see. It runs on the UI thread with the renderer
    /// state mutex held, which the reader also holds while it runs this
    /// handler.
    pub fn resetFromBinding(self: *StreamHandler) void {
        // ConPTY asks for Win32 input mode once per session and again only
        // after a RIS it parsed itself (adaptDispatch.cpp `HardReset`,
        // `InjectionType::RIS`), so the mode it asked for survives a reset
        // the user started.
        const win32_input = self.terminal.modes.get(.win32_input);
        self.terminal.fullReset();
        self.terminal.modes.set(.win32_input, win32_input);
    }

    /// Record a Kitty clipboard protocol session grant so future
    /// requests with this password skip the permission prompt.
    pub fn kittyClipboardGrant(
        self: *StreamHandler,
        pw: []const u8,
        dir: terminal.kitty.clipboard.Grants.Direction,
    ) error{OutOfMemory}!void {
        try self.kitty_clipboard_grants.grant(self.alloc, pw, dir, false);
    }

    pub fn queryKittyKeyboard(self: *StreamHandler) !void {
        log.debug("querying kitty keyboard mode", .{});
        var data: termio.Message.WriteReq.Small.Array = undefined;
        const resp = try std.mem.print(&data, "\x1b[?{}u", .{
            self.terminal.screens.active.kitty_keyboard.current().int(),
        });

        self.messageWriter(.{
            .write_small = .{
                .data = data,
                .len = @intCast(resp.len),
            },
        });
    }

    pub fn reportXtversion(
        self: *StreamHandler,
    ) !void {
        log.debug("reporting XTVERSION: ghostty {s}", .{build_config.version_string});
        var buf: [288]u8 = undefined;
        const resp = try std.mem.print(
            &buf,
            "\x1BP>|{s} {s}\x1B\\",
            .{
                "ghostty",
                build_config.version_string,
            },
        );
        const msg = try termio.Message.writeReq(self.alloc, resp);
        self.messageWriter(msg);
    }

    //-------------------------------------------------------------------------
    // OSC

    fn windowTitle(self: *StreamHandler, title: []const u8) !void {
        var buf: [256]u8 = undefined;
        if (title.len >= buf.len) {
            log.warn("change title requested larger than our buffer size, ignoring", .{});
            return;
        }

        // Set the title on the terminal state. We ignore any errors since
        // we can continue to operate just fine without it.
        self.terminal.setTitle(title) catch |err| {
            log.warn("error setting title in terminal state: {}", .{err});
        };

        @memcpy(buf[0..title.len], title);
        buf[title.len] = 0;

        // Special handling for the empty title. We treat the empty title
        // as resetting to as if we never saw a title. Other terminals
        // behave this way too (e.g. iTerm2).
        if (title.len == 0) {
            // If we have a pwd then we set the title as the pwd else
            // we just set it to blank.
            if (self.terminal.getPwd()) |pwd| pwd: {
                if (pwd.len >= buf.len) break :pwd;
                @memcpy(buf[0..pwd.len], pwd);
                buf[pwd.len] = 0;
            }

            self.surfaceMessageWriter(.{ .set_title = buf });
            self.seen_title = false;
            return;
        }

        self.seen_title = true;
        self.surfaceMessageWriter(.{ .set_title = buf });
    }

    inline fn setMouseShape(
        self: *StreamHandler,
        shape: terminal.MouseShape,
    ) !void {
        // Avoid changing the shape if it is already set to avoid excess
        // cross-thread messaging.
        if (self.terminal.mouse_shape == shape) return;

        self.terminal.mouse_shape = shape;
        self.surfaceMessageWriter(.{ .set_mouse_shape = shape });
    }

    fn clipboardContents(self: *StreamHandler, kind: u8, data: []const u8) !void {
        // Note: we ignore the "kind" field and always use the standard clipboard.
        // iTerm also appears to do this but other terminals seem to only allow
        // certain. Let's investigate more.

        const clipboard_type: apprt.Clipboard = switch (kind) {
            'c' => .standard,
            's' => .selection,
            'p' => .primary,
            else => .standard,
        };

        // Get clipboard contents
        if (data.len == 1 and data[0] == '?') {
            self.surfaceMessageWriter(.{ .clipboard_read = clipboard_type });
            return;
        }

        // Write clipboard contents
        self.surfaceMessageWriter(.{
            .clipboard_write = .{
                .req = try apprt.surface.Message.WriteReq.init(
                    self.alloc,
                    data,
                ),
                .clipboard_type = clipboard_type,
            },
        });
    }

    /// Handle one Kitty clipboard protocol (OSC 5522) packet.
    fn kittyClipboard(
        self: *StreamHandler,
        v: terminal.osc.Command.KittyClipboardProtocol,
    ) error{ OutOfMemory, WriteFailed }!void {
        const kitty_clipboard = terminal.kitty.clipboard;

        // Decode and validate the metadata. Malformed structure drops
        // the packet without a response. Invalid decoded text on a write
        // data or alias packet aborts an in-flight transaction.
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        defer arena.deinit();
        const meta = (kitty_clipboard.Metadata.parse(
            arena.allocator(),
            v.metadata,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidValue => {
                const state = self.kitty_clipboard_write orelse return;
                switch (kitty_clipboard.Metadata.operation(v.metadata) orelse return) {
                    .wdata, .walias => try self.kittyClipboardWriteFinish(
                        state,
                        .EINVAL,
                        v.terminator,
                    ),
                    .read, .write => {},
                }
                return;
            },
        }) orelse return;

        switch (meta.op) {
            .read => try self.kittyClipboardRead(
                &meta,
                v.payload orelse "",
                v.terminator,
            ),

            .write => try self.kittyClipboardWriteBegin(
                &meta,
                v.terminator,
            ),

            .wdata => try self.kittyClipboardWriteData(
                &meta,
                v.payload orelse "",
                v.terminator,
            ),

            .walias => try self.kittyClipboardWriteAlias(
                &meta,
                v.payload orelse "",
                v.terminator,
            ),
        }
    }

    fn kittyClipboardRead(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        payload: []const u8,
        terminator: terminal.osc.Terminator,
    ) !void {
        const kitty_clipboard = terminal.kitty.clipboard;

        // Everything about the request, including the request struct
        // itself, lives in a single arena that crosses to the surface
        // thread, which owns it from the moment the message is sent.
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        // The payload is the requested MIME list. A read request with
        // an undecodable payload is dropped without any response,
        // matching kitty.
        const decoded = kitty_clipboard.Payload.init(
            alloc,
            payload,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                arena.deinit();
                return;
            },
        };
        if (!decoded.isValidUtf8()) {
            arena.deinit();
            return;
        }

        // The targets type ('.') asks for the listing of available
        // types rather than data. Requested types beyond the cap are
        // dropped and simply never served, which is how the protocol
        // reports an unavailable type anyway.
        var mimes_buf: [kitty_clipboard.max_read_mimes][]const u8 = undefined;
        var mimes_len: usize = 0;
        var list = false;
        var it = decoded.mimeIterator();
        while (it.next()) |mime| {
            if (std.mem.eql(u8, mime, kitty_clipboard.targets_mime)) {
                list = true;
                continue;
            }
            if (mimes_len == mimes_buf.len) continue;
            mimes_buf[mimes_len] = mime;
            mimes_len += 1;
        }

        // Per the spec a password without a name is no password. A
        // stored session grant for it lets the surface skip its
        // permission prompt.
        const pw: []const u8 = if (meta.name.len > 0) meta.pw else "";
        const granted = self.kittyClipboardReadGranted(pw, mimes_len);

        const req = try alloc.create(apprt.ClipboardRequest.KittyRead);
        const mimes = try alloc.alloc([:0]const u8, mimes_len);
        for (mimes_buf[0..mimes_len], mimes) |src, *dst| {
            dst.* = try alloc.dupeSentinel(u8, src, 0);
        }
        const id = try alloc.dupe(u8, meta.id);
        const pw_owned = try alloc.dupe(u8, pw);
        const name_owned = try alloc.dupeSentinel(u8, meta.name, 0);
        req.* = .{
            // The arena must be copied in last so it tracks every
            // allocation above.
            .arena = arena,
            .location = switch (meta.loc) {
                .primary => .primary,
                else => .standard,
            },
            .mimes = mimes,
            .list = list,
            .id = id,
            .pw = pw_owned,
            .name = name_owned,
            .granted = granted,
            .terminator = terminator,
        };

        self.surfaceMessageWriter(.{ .kitty_clipboard_read = req });
    }

    /// Whether a session grant covers a read request, consuming
    /// one-time grants. A prompt-exempt request never consults the
    /// grants: consuming a one-time paste password on a listing would
    /// burn the grant before the follow-up data read.
    fn kittyClipboardReadGranted(
        self: *StreamHandler,
        pw: []const u8,
        mimes_len: usize,
    ) bool {
        if (terminal.kitty.clipboard.readPromptExempt(mimes_len)) return false;
        return self.kitty_clipboard_grants.use(self.alloc, pw, .read);
    }

    /// Begin a Kitty clipboard write transaction (type=write).
    fn kittyClipboardWriteBegin(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        // A new write silently replaces any in-flight transaction.
        self.kittyClipboardWriteAbort();

        // A write denied by policy can never succeed, so fail the
        // transaction up front instead of spooling data we'd only
        // throw away. Later wdata packets are ignored.
        if (self.clipboard_write == .deny) {
            log.info("application attempted to write clipboard, but 'clipboard-write' is set to deny", .{});
            try self.kittyClipboardWriteStatus(
                .EPERM,
                meta.id,
                terminator,
            );
            return;
        }

        const state = try self.alloc.create(terminal.kitty.clipboard.WriteState);
        errdefer self.alloc.destroy(state);
        state.* = try .init(self.alloc, meta, .{
            .max_size = self.clipboard_write_limit,
        });
        self.kitty_clipboard_write = state;
    }

    /// Accumulate one wdata chunk, or commit the transaction when the
    /// chunk carries no MIME type.
    fn kittyClipboardWriteData(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        payload: []const u8,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        // Data without a transaction is silently ignored, matching
        // kitty.
        const state = self.kitty_clipboard_write orelse return;

        // A wdata packet without a MIME type commits the transaction.
        if (meta.mime.len == 0) return self.kittyClipboardWriteCommit(
            state,
            terminator,
        );

        state.data(
            self.alloc,
            meta,
            payload,
        ) catch |err| switch (err) {
            // Failing to spool matches kitty's EIO for a failed buffer write.
            error.OutOfMemory => {
                try self.kittyClipboardWriteFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // Data over the write limit aborts the transaction and is
            // reported to the client.
            error.TooLarge => try self.kittyClipboardWriteFinish(
                state,
                .EFBIG,
                terminator,
            ),

            // An invalid base64 payload stream aborts the transaction.
            error.Invalid => try self.kittyClipboardWriteFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };
    }

    /// Register aliases from a walias packet.
    fn kittyClipboardWriteAlias(
        self: *StreamHandler,
        meta: *const terminal.kitty.clipboard.Metadata,
        payload: []const u8,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        // Aliases without a transaction are silently ignored. Once a
        // transaction exists, a missing target MIME type is invalid and
        // aborts the transaction.
        const state = self.kitty_clipboard_write orelse return;
        if (meta.mime.len == 0) return self.kittyClipboardWriteFinish(
            state,
            .EINVAL,
            terminator,
        );

        state.alias(
            self.alloc,
            meta,
            payload,
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.kittyClipboardWriteFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // An undecodable alias payload aborts the transaction.
            error.Invalid => try self.kittyClipboardWriteFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };
    }

    /// Commit the transaction: resolve the final contents and forward
    /// them to the surface thread, which owns policy, any permission
    /// prompt, the clipboard write itself, and the final reply.
    fn kittyClipboardWriteCommit(
        self: *StreamHandler,
        state: *terminal.kitty.clipboard.WriteState,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        self.kittyClipboardWriteSend(
            state,
            terminator,
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                try self.kittyClipboardWriteFinish(
                    state,
                    .EIO,
                    terminator,
                );
                return error.OutOfMemory;
            },

            // The last MIME type's payload stream was not correctly
            // padded, which aborts the transaction.
            error.Invalid => return try self.kittyClipboardWriteFinish(
                state,
                .EINVAL,
                terminator,
            ),
        };

        // The transaction is complete; the surface owns the reply.
        self.kittyClipboardWriteAbort();
    }

    fn kittyClipboardWriteSend(
        self: *StreamHandler,
        state: *terminal.kitty.clipboard.WriteState,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, Invalid }!void {
        const committed = try state.commit(self.alloc);
        defer committed.deinit(self.alloc);

        // Per the spec a password without a name is no password. A
        // stored session grant for it lets the surface skip its
        // permission prompt.
        const pw: []const u8 = if (committed.name.len > 0) committed.pw else "";
        const granted = self.kitty_clipboard_grants.use(self.alloc, pw, .write);

        // Everything about the request, including the request struct
        // itself, lives in a single arena that crosses to the surface
        // thread, which owns it from the moment the message is sent.
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const req = try alloc.create(apprt.ClipboardRequest.KittyWrite);
        const contents = try alloc.alloc(
            apprt.ClipboardContent,
            committed.contents.len,
        );
        for (committed.contents, contents) |src, *dst| dst.* = .{
            .mime = try alloc.dupeSentinel(u8, src.mime, 0),
            .data = try alloc.dupeSentinel(u8, src.data, 0),
        };
        const id = try alloc.dupe(u8, committed.id);
        const pw_owned = try alloc.dupe(u8, pw);
        const name_owned = try alloc.dupeSentinel(u8, committed.name, 0);
        req.* = .{
            // The arena must be copied in last so it tracks every
            // allocation above.
            .arena = arena,
            .location = switch (committed.loc) {
                .primary => .primary,
                else => .standard,
            },
            .contents = contents,
            .id = id,
            .pw = pw_owned,
            .name = name_owned,
            .granted = granted,
            .terminator = terminator,
        };

        self.surfaceMessageWriter(.{ .kitty_clipboard_write = req });
    }

    /// Answer the write transaction with its final status and drop it.
    /// The id echoed is the one from the transaction's opening write
    /// packet, matching kitty.
    fn kittyClipboardWriteFinish(
        self: *StreamHandler,
        state: *const terminal.kitty.clipboard.WriteState,
        status: terminal.kitty.clipboard.Status,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        defer self.kittyClipboardWriteAbort();
        try self.kittyClipboardWriteStatus(status, state.id, terminator);
    }

    /// Reply to a write transaction with a single status packet.
    fn kittyClipboardWriteStatus(
        self: *StreamHandler,
        status: terminal.kitty.clipboard.Status,
        id: []const u8,
        terminator: terminal.osc.Terminator,
    ) error{ OutOfMemory, WriteFailed }!void {
        var stream: std.Io.Writer.Allocating = .init(self.alloc);
        defer stream.deinit();
        try (terminal.kitty.clipboard.Response{
            .op = .write,
            .status = status,
            .id = id,
            .terminator = terminator,
        }).encode(&stream.writer);
        self.messageWriter(.{ .write_alloc = .{
            .alloc = self.alloc,
            .data = try stream.toOwnedSlice(),
        } });
    }

    /// Drop any in-flight write transaction without responding.
    fn kittyClipboardWriteAbort(self: *StreamHandler) void {
        if (self.kitty_clipboard_write) |state| {
            state.deinit(self.alloc);
            self.alloc.destroy(state);
            self.kitty_clipboard_write = null;
        }
    }

    fn semanticPrompt(
        self: *StreamHandler,
        cmd: Stream.Action.SemanticPrompt,
    ) !void {
        switch (cmd.action) {
            .end_input_start_output => {
                self.surfaceMessageWriter(.start_command);
            },

            .end_command => {
                // The specification does not give the type; other terminals
                // accept 32 bits and so does a Windows exit code, which can
                // be an NTSTATUS or an installer code far outside 0-255.
                const code: i32 = cmd.readOption(.exit_code) orelse 0;

                self.surfaceMessageWriter(.{ .stop_command = code });
            },

            // A new shell prompt means the program that reported status is
            // gone. There are no records to end before the first report.
            .fresh_line_new_prompt,
            .new_command,
            => if (self.program_status_reported) {
                self.surfaceMessageWriter(.{ .program_status = .prompt });
            },

            // Handled by Terminal, no special handling by us
            .end_prompt_start_input,
            .end_prompt_start_input_terminate_eol,
            .fresh_line,
            .prompt_start,
            => {},
        }

        // We do this last so failures are still processed correctly
        // above.
        try self.terminal.semanticPrompt(cmd);
    }

    fn reportPwd(self: *StreamHandler, url: []const u8, conemu: bool) !void {
        // Special handling for the empty URL. We treat the empty URL
        // as resetting the pwd as if we never saw a pwd. I can't find any
        // other terminal that does this but it seems like a reasonable
        // behavior that enables some useful features. For example, the macOS
        // proxy icon can be hidden when a program reports it doesn't know
        // the pwd rather than showing a stale pwd.
        if (url.len == 0) {
            // Blank value can never fail because no allocs happen.
            self.terminal.setPwd("") catch unreachable;

            // If we haven't seen a title, we're using the pwd as our title.
            // Set it to blank which will reset our title behavior.
            if (!self.seen_title) {
                try self.windowTitle("");
                assert(!self.seen_title);
            }

            // Report the change.
            self.surfaceMessageWriter(.{ .pwd_change = .{ .stable = "" } });
            return;
        }

        // ConEmu's OSC 9;9 usually carries a plain Windows path (the form
        // Windows Terminal documents, oh-my-posh's `osc99` and nushell send),
        // which is not a URI. OSC 7 stays strict and never takes this branch.
        // 9;9 carries no host, so there is no locality check, as in Windows
        // Terminal; the path is screened as an OSC 7 path is. Its scratch is
        // its own, so upstream's below stays where upstream has it.
        if (comptime builtin.os.tag == .windows) if (conemu) plain: {
            var arena_alloc: std.heap.ArenaAllocator = .init(self.alloc);
            // 0.15's `stackFallback(1024, ...)`: 0.17's BufferFirstAllocator.
            var stack_alloc_buf: [1024]u8 = undefined;
            var stack_alloc: std.heap.BufferFirstAllocator = .init(&stack_alloc_buf, arena_alloc.allocator());
            defer arena_alloc.deinit();
            const path = internal_os.local_path.pwd(stack_alloc.allocator(), .{ .conemu = url }) catch |err| switch (err) {
                // Not a plain path: a URL, read below (noctty's cmd
                // integration sends `kitty-shell-cwd://localhost/%P`).
                error.NotPlainPath => break :plain,
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.warn("OSC 9;9 pwd refused: {t}", .{err});
                    return;
                },
            };
            return self.setReportedPwd(path);
        };

        // Attempt to parse this file-style URI using options appropriate
        // for this OSC 7 context (e.g. kitty-shell-cwd expects the full,
        // unencoded path).
        const uri: std.Uri = internal_os.uri.parse(url, .{
            .mac_address = comptime builtin.target.os.tag != .macos,
            .raw_path = std.mem.startsWith(u8, url, "kitty-shell-cwd://"),
        }) catch |e| {
            log.warn("invalid url in OSC 7: {}", .{e});
            return;
        };

        if (!std.mem.eql(u8, "file", uri.scheme) and
            !std.mem.eql(u8, "kitty-shell-cwd", uri.scheme))
        {
            log.warn("OSC 7 scheme must be file or kitty-shell-cwd, got: {s}", .{uri.scheme});
            return;
        }

        var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = osc7Host(uri, &host_buffer) catch |err| switch (err) {
            error.UriMissingHost => {
                log.warn("OSC 7 uri must contain a hostname: {}", .{err});
                return;
            },
            error.NameTooLong => {
                log.warn("failed to get full hostname for OSC 7 validation: {}", .{err});
                return;
            },
        };

        // OSC 7 is a little sketchy because anyone can send any value from
        // any host (such an SSH session). The best practice terminals follow
        // is to valid the hostname to be local.
        const host_valid = internal_os.hostname.isLocal(host) catch |err| switch (err) {
            error.PermissionDenied,
            error.Unexpected,
            => {
                log.warn("failed to get hostname for OSC 7 validation: {}", .{err});
                return;
            },
        };
        if (!host_valid) {
            log.warn("OSC 7 host ({f}) must be local", .{internal_os.redact.bytes(host)});
            return;
        }

        // We need the raw path, which might require unescaping. We try to
        // avoid making any heap allocations by using the stack first.
        var arena_alloc: std.heap.ArenaAllocator = .init(self.alloc);
        var stack_alloc_buf: [1024]u8 = undefined;
        var stack_alloc: std.heap.BufferFirstAllocator = .init(&stack_alloc_buf, arena_alloc.allocator());
        defer arena_alloc.deinit();
        const scratch = stack_alloc.allocator();
        const raw = try uri.path.toRawMaybeAlloc(scratch);
        const path = if (comptime builtin.os.tag == .windows)
            internal_os.local_path.pwd(scratch, .{ .url_path = raw }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.warn("OSC 7 pwd refused: {t}", .{err});
                    return;
                },
            }
        else
            raw;

        try self.setReportedPwd(path);
    }

    /// Record `path` as the working directory and tell the surface.
    fn setReportedPwd(self: *StreamHandler, path: []const u8) !void {
        log.debug("terminal pwd: {f}", .{internal_os.redact.bytes(path)});
        try self.terminal.setPwd(path);

        // Report it to the surface. If creating our write request fails
        // then we just ignore it.
        if (apprt.surface.Message.WriteReq.init(self.alloc, path)) |req| {
            self.surfaceMessageWriter(.{ .pwd_change = req });
        } else |err| {
            log.warn("error notifying surface of pwd change err={}", .{err});
        }

        // If we haven't seen a title, use our pwd as the title.
        if (!self.seen_title) {
            try self.windowTitle(path);
            self.seen_title = false;
        }
    }

    fn colorOperation(
        self: *StreamHandler,
        op: terminal.osc.color.Operation,
        requests: *const terminal.osc.color.List,
        terminator: terminal.osc.Terminator,
    ) !void {
        // We'll need op one day if we ever implement reporting special colors.
        _ = op;

        // return early if there is nothing to do
        if (requests.count() == 0) return;

        var buffer: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buffer);
        const alloc = fba.allocator();

        var response: std.Io.Writer.Allocating = .init(alloc);

        var it = requests.constIterator(0);
        while (it.next()) |req| {
            switch (req.*) {
                .set => |set| {
                    switch (set.target) {
                        .palette => |i| {
                            self.terminal.flags.dirty.palette = true;
                            self.terminal.colors.palette.set(i, set.color);
                        },
                        .dynamic => |dynamic| switch (dynamic) {
                            .foreground => self.terminal.colors.foreground.set(set.color),
                            .background => self.terminal.colors.background.set(set.color),
                            .cursor => self.terminal.colors.cursor.set(set.color),
                            .pointer_foreground,
                            .pointer_background,
                            .tektronix_foreground,
                            .tektronix_background,
                            .highlight_background,
                            .tektronix_cursor,
                            .highlight_foreground,
                            => log.info("setting dynamic color {s} not implemented", .{
                                @tagName(dynamic),
                            }),
                        },
                        .special => log.info("setting special colors not implemented", .{}),
                    }

                    // Notify the surface of the color change
                    self.surfaceMessageWriter(.{ .color_change = .{
                        .target = set.target,
                        .color = set.color,
                    } });
                },

                .reset => |target| switch (target) {
                    .palette => |i| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(i);

                        self.surfaceMessageWriter(.{
                            .color_change = .{
                                .target = target,
                                .color = self.terminal.colors.palette.current[i],
                            },
                        });
                    },
                    .dynamic => |dynamic| switch (dynamic) {
                        .foreground => {
                            self.terminal.colors.foreground.reset();

                            if (self.terminal.colors.foreground.default) |c| {
                                self.surfaceMessageWriter(.{ .color_change = .{
                                    .target = target,
                                    .color = c,
                                } });
                            }
                        },
                        .background => {
                            self.terminal.colors.background.reset();

                            if (self.terminal.colors.background.default) |c| {
                                self.surfaceMessageWriter(.{ .color_change = .{
                                    .target = target,
                                    .color = c,
                                } });
                            }
                        },
                        .cursor => {
                            self.terminal.colors.cursor.reset();

                            if (self.terminal.colors.cursor.default) |c| {
                                self.surfaceMessageWriter(.{ .color_change = .{
                                    .target = target,
                                    .color = c,
                                } });
                            }
                        },
                        .pointer_foreground,
                        .pointer_background,
                        .tektronix_foreground,
                        .tektronix_background,
                        .highlight_background,
                        .tektronix_cursor,
                        .highlight_foreground,
                        => log.warn("resetting dynamic color {s} not implemented", .{
                            @tagName(dynamic),
                        }),
                    },
                    .special => log.info("resetting special colors not implemented", .{}),
                },

                .reset_palette => {
                    const mask = &self.terminal.colors.palette.mask;
                    var mask_it = mask.iterator(.{});
                    while (mask_it.next()) |i| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(@intCast(i));
                        self.surfaceMessageWriter(.{
                            .color_change = .{
                                .target = .{ .palette = @intCast(i) },
                                .color = self.terminal.colors.palette.current[i],
                            },
                        });
                    }
                    mask.* = .empty;
                },

                .reset_special => log.warn(
                    "resetting all special colors not implemented",
                    .{},
                ),

                .query => |kind| report: {
                    if (self.osc_color_report_format == .none) break :report;

                    const color = switch (kind) {
                        .palette => |i| self.terminal.colors.palette.current[i],
                        .dynamic => |dynamic| switch (dynamic) {
                            .foreground => self.terminal.colors.foreground.get().?,
                            .background => self.terminal.colors.background.get().?,
                            .cursor => self.terminal.colors.cursor.get() orelse
                                self.terminal.colors.foreground.get().?,
                            .pointer_foreground,
                            .pointer_background,
                            .tektronix_foreground,
                            .tektronix_background,
                            .highlight_background,
                            .tektronix_cursor,
                            .highlight_foreground,
                            => {
                                log.info(
                                    "reporting dynamic color {s} not implemented",
                                    .{@tagName(dynamic)},
                                );
                                break :report;
                            },
                        },
                        .special => {
                            log.info("reporting special colors not implemented", .{});
                            break :report;
                        },
                    };

                    switch (self.osc_color_report_format) {
                        .@"16-bit" => switch (kind) {
                            .palette => |i| try response.writer.print(
                                "\x1b]4;{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}",
                                .{
                                    i,
                                    @as(u16, color.r) * 257,
                                    @as(u16, color.g) * 257,
                                    @as(u16, color.b) * 257,
                                },
                            ),
                            .dynamic => |dynamic| try response.writer.print(
                                "\x1b]{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}",
                                .{
                                    @backingInt(dynamic),
                                    @as(u16, color.r) * 257,
                                    @as(u16, color.g) * 257,
                                    @as(u16, color.b) * 257,
                                },
                            ),
                            .special => unreachable,
                        },

                        .@"8-bit" => switch (kind) {
                            .palette => |i| try response.writer.print(
                                "\x1b]4;{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}",
                                .{
                                    i,
                                    @as(u16, color.r),
                                    @as(u16, color.g),
                                    @as(u16, color.b),
                                },
                            ),
                            .dynamic => |dynamic| try response.writer.print(
                                "\x1b]{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}",
                                .{
                                    @backingInt(dynamic),
                                    @as(u16, color.r),
                                    @as(u16, color.g),
                                    @as(u16, color.b),
                                },
                            ),
                            .special => unreachable,
                        },

                        .none => unreachable,
                    }

                    try response.writer.writeAll(terminator.string());
                },
            }
        }

        if (response.writer.end > 0) {
            // If any of the operations were reports, finalize the report
            // string and send it to the terminal.
            const msg = try termio.Message.writeReq(self.alloc, response.writer.buffered());
            self.messageWriter(msg);
        }
    }

    fn showDesktopNotification(
        self: *StreamHandler,
        title: []const u8,
        body: []const u8,
    ) !void {
        var message = apprt.surface.Message{ .desktop_notification = undefined };

        const title_cut = utf8Prefix(title, message.desktop_notification.title.len);
        @memcpy(message.desktop_notification.title[0..title_cut.len], title_cut);
        message.desktop_notification.title[title_cut.len] = 0;

        const body_cut = utf8Prefix(body, message.desktop_notification.body.len);
        @memcpy(message.desktop_notification.body[0..body_cut.len], body_cut);
        message.desktop_notification.body[body_cut.len] = 0;

        self.surfaceMessageWriter(message);
    }

    /// The longest prefix of `text` that fits in `max` bytes without ending
    /// inside a UTF-8 sequence. A cut through one leaves invalid UTF-8, which
    /// the WinRT toast conversion rejects, so the notification would fall back
    /// to the banner.
    fn utf8Prefix(text: []const u8, max: usize) []const u8 {
        if (text.len <= max) return text;
        // The first byte that does not fit is a continuation byte (10xxxxxx)
        // when the cut is inside a sequence. Back up to its lead byte, which
        // goes with the sequence.
        var end = max;
        while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
        return text[0..end];
    }

    /// Send a report to the pty.
    pub fn sendSizeReport(self: *StreamHandler, style: terminal.SizeReportStyle) void {
        switch (style) {
            .csi_14_t => self.messageWriter(.{ .size_report = .csi_14_t }),
            .csi_16_t => self.messageWriter(.{ .size_report = .csi_16_t }),
            .csi_18_t => self.messageWriter(.{ .size_report = .csi_18_t }),
            .csi_19_t => self.messageWriter(.{ .size_report = .csi_19_t }),
            .csi_21_t => self.surfaceMessageWriter(.{ .report_title = .csi_21_t }),
        }
    }

    fn kittyColorReport(
        self: *StreamHandler,
        request: terminal.kitty.color.OSC,
    ) !void {
        var stream: std.Io.Writer.Allocating = .init(self.alloc);
        defer stream.deinit();
        const writer = &stream.writer;

        for (request.list.items) |item| {
            switch (item) {
                .query => |key| {
                    // If the writer buffer is empty, we need to write our prefix
                    if (stream.written().len == 0) try writer.writeAll("\x1b]21");

                    const color: terminal.color.RGB = switch (key) {
                        .palette => |palette| self.terminal.colors.palette.current[palette],
                        .special => |special| switch (special) {
                            .foreground => self.terminal.colors.foreground.get(),
                            .background => self.terminal.colors.background.get(),
                            .cursor => self.terminal.colors.cursor.get(),
                            else => {
                                log.warn("ignoring unsupported kitty color protocol key: {f}", .{key});
                                continue;
                            },
                        },
                    } orelse {
                        try writer.print(";{f}=", .{key});
                        continue;
                    };

                    try writer.print(
                        ";{f}=rgb:{x:0>2}/{x:0>2}/{x:0>2}",
                        .{ key, color.r, color.g, color.b },
                    );
                },
                .set => |v| switch (v.key) {
                    .palette => |palette| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.set(palette, v.color);
                    },

                    .special => |special| switch (special) {
                        .foreground => self.terminal.colors.foreground.set(v.color),
                        .background => self.terminal.colors.background.set(v.color),
                        .cursor => self.terminal.colors.cursor.set(v.color),
                        else => {
                            log.warn(
                                "ignoring unsupported kitty color protocol key: {f}",
                                .{v.key},
                            );
                            continue;
                        },
                    },
                },
                .reset => |key| switch (key) {
                    .palette => |palette| {
                        self.terminal.flags.dirty.palette = true;
                        self.terminal.colors.palette.reset(palette);
                    },

                    .special => |special| switch (special) {
                        .foreground => self.terminal.colors.foreground.reset(),
                        .background => self.terminal.colors.background.reset(),
                        .cursor => self.terminal.colors.cursor.reset(),
                        else => {
                            log.warn(
                                "ignoring unsupported kitty color protocol key: {f}",
                                .{key},
                            );
                            continue;
                        },
                    },
                },
            }
        }

        // If we had any writes to our buffer, we queue them now
        if (stream.written().len > 0) {
            try writer.writeAll(request.terminator.string());
            self.messageWriter(.{
                .write_alloc = .{
                    .alloc = self.alloc,
                    .data = try stream.toOwnedSlice(),
                },
            });
        }

        // Note: we don't have to do a queueRender here because every
        // processed stream will queue a render once it is done processing
        // the read() syscall.
    }

    /// Display a GUI progress report.
    fn progressReport(self: *StreamHandler, report: terminal.osc.Command.ProgressReport) void {
        if (self.program_status_reported) return;
        self.surfaceMessageWriter(.{ .progress_report = report });
    }

    fn programStatus(
        self: *StreamHandler,
        cmd: terminal.osc.Command.ProgramStatus,
    ) void {
        switch (cmd) {
            // The reply is always the same fixed bytes, `?` and the lists
            // of states and kinds we accept, ended the way the query was.
            // The specification never allows sending anything a program
            // reported back to it.
            .query => |terminator| {
                const reply = "\x1b]7501;" ++ terminal.osc.program_status.query_reply;
                self.messageWriter(.{
                    .write_stable = switch (terminator) {
                        .st => reply ++ "\x1b\\",
                        .bel => reply ++ "\x07",
                    },
                });
            },

            .report => |report| {
                const data = apprt.surface.Message.WriteReq.init(
                    self.alloc,
                    report.data,
                ) catch |err| {
                    log.warn("dropping program status report err={}", .{err});
                    return;
                };
                self.program_status_reported = true;
                self.surfaceMessageWriter(.{ .program_status = .{ .report = .{
                    .state = report.state,
                    .data = data,
                } } });
            },
        }
    }
};

/// Returns the raw (percent-decoded) host of an OSC 7 URI.
///
/// This deliberately does not check that the host is a valid RFC 1123
/// hostname. The host only has to match the local hostname (see
/// `internal_os.hostname.isLocal`), and local hostnames are often not
/// valid RFC 1123 hostnames: macOS allows names like "Foo's MacBook Pro",
/// some systems use underscores, and some report a MAC address.
fn osc7Host(
    uri: std.Uri,
    buffer: *[std.Io.net.HostName.max_len]u8,
) error{ UriMissingHost, NameTooLong }![]const u8 {
    const component = uri.host orelse return error.UriMissingHost;
    return component.toRaw(buffer) catch |err| switch (err) {
        error.NoSpaceLeft => error.NameTooLong,
    };
}

test "osc7Host accepts hostnames that are not RFC 1123" {
    const testing = std.testing;

    const Case = struct {
        url: []const u8,
        host: []const u8,
        mac_address: bool = false,
    };
    const cases = [_]Case{
        .{ .url = "kitty-shell-cwd://Foo MacBook Pro/tmp", .host = "Foo MacBook Pro" },
        .{ .url = "file://Foo's MacBook Pro/tmp", .host = "Foo's MacBook Pro" },
        .{ .url = "file://my_host/tmp", .host = "my_host" },
        .{ .url = "file://h%C3%B6st/tmp", .host = "höst" },
        .{ .url = "file://example.com/tmp", .host = "example.com" },
        .{
            .url = "file://12:34:56:78:90:aa/tmp",
            .host = "12:34:56:78:90:aa",
            .mac_address = true,
        },
    };

    for (cases) |case| {
        const uri = try internal_os.uri.parse(case.url, .{
            .mac_address = case.mac_address,
            .raw_path = std.mem.startsWith(u8, case.url, "kitty-shell-cwd://"),
        });
        var buf: [std.Io.net.HostName.max_len]u8 = undefined;
        try testing.expectEqualStrings(case.host, try osc7Host(uri, &buf));
    }
}

test "osc7Host requires a host" {
    const testing = std.testing;

    const uri = try internal_os.uri.parse("file:///tmp", .{});
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    try testing.expectError(error.UriMissingHost, osc7Host(uri, &buf));
}

test "semantic output capture follows real stream handler parser" {
    // The pty reader feeds the stream (PLAN.md §2.7 RQ8).
    const role = thread_role.fixture(.reader);
    defer role.exit();

    var term = try terminal.Terminal.init(std.testing.io, std.testing.allocator, .{
        .cols = 80,
        .rows = 24,
    });
    defer term.deinit(std.testing.allocator);

    var termio_mailbox = try termio.Mailbox.initSPSC(std.testing.allocator);
    defer termio_mailbox.deinit(std.testing.allocator);
    var renderer_mutex: renderer.StateMutex = .{};
    var renderer_state: renderer.State = undefined;
    renderer_state.mutex = &renderer_mutex;
    renderer_state.terminal = &term;
    var rt_app: apprt.App = undefined;
    rt_app.ui_thread_id = 0;
    const AppMailbox = @TypeOf(@as(apprt.surface.Mailbox, undefined).app);
    const app_queue = try AppMailbox.Queue.create(std.testing.allocator);
    defer app_queue.destroy(std.testing.allocator);
    // `Mailbox.push` reads the surface's id; the stand-in has only that.
    const stand_in = try std.testing.allocator.create(std.meta.Child(@FieldType(apprt.surface.Mailbox, "surface")));
    defer std.testing.allocator.destroy(stand_in);
    stand_in.id = 1;
    const surface_mailbox: apprt.surface.Mailbox = .{
        .surface = stand_in,
        .app = .{
            .rt_app = &rt_app,
            .mailbox = app_queue,
        },
    };

    var stream = StreamHandler.Stream.init(.{
        .allocator = std.testing.allocator,
        .handler = .{
            .alloc = std.testing.allocator,
            .size = undefined,
            .terminal = &term,
            .termio_mailbox = &termio_mailbox,
            .surface_mailbox = surface_mailbox,
            .renderer_state = &renderer_state,
            .renderer_mailbox = undefined,
            .renderer_wakeup = undefined,
            .enquiry_response = "",
            .osc_color_report_format = .none,
            .clipboard_write = .allow,
            .clipboard_write_limit = 64 * 1024 * 1024, // clipboard-write-limit-bytes' default
            .xt_checksum_report = false, // vt-xt-checksum-report's default
        },
    });
    defer stream.deinit();

    stream.handler.semantic_output.begin(false);
    stream.nextSlice("uninterested");
    const uninterested = stream.handler.semantic_output.finish();
    try std.testing.expectEqual(
        @as(usize, 0),
        uninterested.len,
    );

    stream.handler.semantic_output.begin(true);
    stream.nextSlice("A\xf0\x9f");
    const split_lead = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("A", split_lead.slice());

    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\x99\x82B");
    const split_tail = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("🙂B", split_tail.slice());

    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\x1b[3b");
    const repeated = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("BBB", repeated.slice());

    term.fullReset();
    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\x1b[2b");
    const reset_repeat = stream.handler.semantic_output.finish();
    try std.testing.expectEqual(
        @as(usize, 0),
        reset_repeat.len,
    );

    stream.handler.semantic_output.begin(true);
    stream.nextSlice("X\r\n\tY");
    const controls = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("X\r\n\tY", controls.slice());

    stream.handler.semantic_output.begin(true);
    stream.nextSlice(
        "left\x1b[31mright" ++
            "\x1b]8;;https://secret.example\x1b\\link\x1b]8;;\x1b\\" ++
            "\x1bPqDCS-SECRET\x1b\\done",
    );
    const escaped = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("leftrightlinkdone", escaped.slice());

    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\x1b[1$}\r\n\thidden\x1b[0$}visible");
    const status_display = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("visible", status_display.slice());

    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\x1b(0`\x1b(B");
    const special_graphics = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("◆", special_graphics.slice());

    stream.handler.semantic_output.begin(true);
    stream.nextSlice("before\x1bcafter");
    const full_reset = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("after", full_reset.slice());
    try std.testing.expectEqual(@as(?usize, 0), full_reset.reset_at);
    try std.testing.expect(!full_reset.omitted_after);

    term.fullReset();
    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\xcc\x81");
    const combining_noop = stream.handler.semantic_output.finish();
    try std.testing.expectEqual(@as(usize, 0), combining_noop.len);

    // The alternate screen is a cursor-addressed display. What a program
    // prints there is a stream of changed cells, not text to speak, so capture
    // stops at the switch and resumes after it, also inside one batch, for
    // each of the three modes that select the alternate screen.
    inline for (.{ "47", "1047", "1049" }) |mode| {
        stream.handler.semantic_output.begin(true);
        stream.nextSlice(
            "main\x1b[?" ++ mode ++ "h" ++
                "\x1b[1;1H12:00:01\x1b[2;1H12:00:02\r\n\tX\x1b[3b" ++
                "\x1b[?" ++ mode ++ "lback",
        );
        const alternate = stream.handler.semantic_output.finish();
        try std.testing.expectEqualStrings("mainback", alternate.slice());
        try std.testing.expect(!alternate.omitted_after);
        try std.testing.expect(term.screens.active_key == .primary);
    }

    // A batch that ends inside the alternate screen, and the next one that
    // starts there, record nothing until the program leaves it.
    stream.handler.semantic_output.begin(true);
    stream.nextSlice("before\x1b[?1049hinside");
    const entered = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("before", entered.slice());
    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\x1b[1;1Hstill inside\r\n");
    const still_alternate = stream.handler.semantic_output.finish();
    try std.testing.expectEqual(@as(usize, 0), still_alternate.len);
    stream.handler.semantic_output.begin(true);
    stream.nextSlice("\x1b[?1049lafter");
    const left = stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("after", left.slice());
}

test "semantic output capture asks the consumer to forget typed input on a screen switch" {
    var h: TestStream = undefined;
    try h.init(std.testing.allocator, .{ .seen_title = false });
    defer h.deinit(std.testing.allocator);

    // Typed input that the print stream was still waiting to see echoed is
    // stale once the screen changes: a full-screen program's own redraws no
    // longer reach the stream to mismatch it, and a primary-screen line that
    // starts with the same characters would be taken for the echo. Entering
    // and leaving each alternate-screen mode tells the consumer to forget it
    // at that point of the stream, so what was printed before the switch in
    // the same batch (the echo of what was typed) is still matched against it.
    inline for (.{ "47", "1047", "1049" }) |mode| {
        h.stream.handler.semantic_output.begin(true);
        h.stream.nextSlice("ls\x1b[?" ++ mode ++ "h");
        const enter = h.stream.handler.semantic_output.finish();
        try std.testing.expectEqual(@as(?usize, 2), enter.reset_at);
        try std.testing.expectEqualStrings("ls", enter.slice());

        h.stream.handler.semantic_output.begin(true);
        h.stream.nextSlice("\x1b[2J\x1b[1;1Hredraw");
        const redraw = h.stream.handler.semantic_output.finish();
        try std.testing.expectEqual(@as(?usize, null), redraw.reset_at);

        h.stream.handler.semantic_output.begin(true);
        h.stream.nextSlice("\x1b[?" ++ mode ++ "lls foo");
        const leave = h.stream.handler.semantic_output.finish();
        try std.testing.expectEqual(@as(?usize, 0), leave.reset_at);
        try std.testing.expectEqualStrings("ls foo", leave.slice());

        // Leaving the screen the program is not on switches nothing.
        h.stream.handler.semantic_output.begin(true);
        h.stream.nextSlice("x\x1b[?" ++ mode ++ "ly");
        const unchanged = h.stream.handler.semantic_output.finish();
        try std.testing.expectEqual(@as(?usize, null), unchanged.reset_at);
        try std.testing.expectEqualStrings("xy", unchanged.slice());
    }

    // Both switches of a batch, with output on each side of them.
    h.stream.handler.semantic_output.begin(true);
    h.stream.nextSlice("a\x1b[?1049hhidden\x1b[?1049lb");
    const round_trip = h.stream.handler.semantic_output.finish();
    try std.testing.expectEqual(@as(?usize, 1), round_trip.reset_at);
    try std.testing.expectEqualStrings("ab", round_trip.slice());

    h.stream.handler.semantic_output.begin(true);
    h.stream.nextSlice("\x1b[?25h\x1b[?2004hplain\x1b[?25l");
    const other_modes = h.stream.handler.semantic_output.finish();
    try std.testing.expectEqual(@as(?usize, null), other_modes.reset_at);
    try std.testing.expectEqualStrings("plain", other_modes.slice());
}

/// Send exactly one run so these tests control the batch boundaries
/// independently of how the stream splits its input.
fn printRun(h: *TestStream, text: []const u8) !void {
    var cps: [256]u32 = undefined;
    var len: usize = 0;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |cp| : (len += 1) cps[len] = cp;
    h.stream.handler.vt(.print_slice, .{ .cps = cps[0..len] });
}

test "semantic output capture prints a run of text in one batch" {
    // A single print notes the codepoint it committed and the batched print
    // does not, so a note left behind means the run was taken apart. Taking it
    // apart is what made output in an armed pane several times slower.
    for ([_][]const u8{
        "a plain line that is longer than one vector of codepoints",
        "编译模块完成，没有发现错误。한국어 출력",
        "mixed 日本語 and ASCII",
    }) |text| {
        var h: TestStream = undefined;
        try h.init(std.testing.allocator, .{});
        defer h.deinit(std.testing.allocator);
        h.stream.handler.semantic_output.begin(true);
        try printRun(&h, text);
        try std.testing.expectEqual(@as(?u21, null), h.term.committedPrintCodepoint());
        try std.testing.expectEqualStrings(text, h.stream.handler.semantic_output.finish().slice());
    }
}

test "semantic output capture prints in batches once it has omitted" {
    var h: TestStream = undefined;
    try h.init(std.testing.allocator, .{});
    defer h.deinit(std.testing.allocator);

    // Mapped characters print one at a time while they are recorded, and in
    // one batch when the omission already covers them.
    h.stream.nextSlice("\x1b(0");
    h.stream.handler.semantic_output.begin(true);
    try printRun(&h, "qx");
    try std.testing.expectEqual(@as(?u21, '│'), h.term.committedPrintCodepoint());
    h.stream.handler.semantic_output.omitRemainder();
    h.term.last_printed_codepoint = null;
    try printRun(&h, "qx");
    try std.testing.expectEqual(@as(?u21, null), h.term.committedPrintCodepoint());
    const batch = h.stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("─│", batch.slice());
    try std.testing.expect(batch.omitted_after);
}

test "semantic output capture records only what a run commits" {
    var h: TestStream = undefined;
    try h.init(std.testing.allocator, .{});
    defer h.deinit(std.testing.allocator);

    // Select G1 for GL, leaving G0 unchanged.
    h.stream.nextSlice("\x1b)0\x0e");
    h.stream.handler.semantic_output.begin(true);
    try printRun(&h, "qx");
    try std.testing.expectEqualStrings("─│", h.stream.handler.semantic_output.finish().slice());

    // Select G0 again and map '#' through the British character set.
    h.stream.nextSlice("\x0f\x1b(A");
    h.stream.handler.semantic_output.begin(true);
    try printRun(&h, "#");
    try std.testing.expectEqualStrings("£", h.stream.handler.semantic_output.finish().slice());

    // Even with wraparound a wide character cannot fit in one column.
    h.term.fullReset();
    try h.term.resize(std.testing.allocator, .{ .cols = 1, .rows = 4 });
    h.stream.handler.semantic_output.begin(true);
    try printRun(&h, "日a");
    const batch = h.stream.handler.semantic_output.finish();
    try std.testing.expectEqualStrings("a", batch.slice());
    try std.testing.expect(!batch.omitted_after);
}

test "semantic output capture records a run as it records single prints" {
    const alloc = std.testing.allocator;
    const setups = [_][]const u8{
        "",
        "\x1b[1;78H\x1b[?2027h", // grapheme clustering, about to wrap
        "\x1b[1;78H\x1b[?7l", // no wraparound: a wide character can vanish
        "\x1b[4h", // insert mode
        "\x1b[?69h\x1b[3;4s\x1b[1;3H", // margins two columns apart
        "\x1b(0", // special graphics
        "\x1b*0\x1bN", // one special graphics character, then ASCII
    };
    const texts = [_][]const u8{
        "plain ASCII, enough of it to wrap past the last column of the row it starts in",
        "aq日本語 e\u{301}\u{302} 한 \u{A0}é x",
        "\u{301}\u{FE0F}👩\u{200D}🚀 👍🏽 ❤\u{FE0F} 🇯🇵 \u{10EEEE}\u{305}",
        "ก\u{E33}ล\u{E31}ง क\u{94D}ष",
    };
    // The room left in the batch when the run starts, down to none, so the
    // omission falls before, inside and after multi-byte codepoints.
    const rooms = [_]usize{ SemanticOutputCapture.capacity, 40, 9, 8, 7, 6, 5, 3, 1, 0 };
    const Printed = struct {
        batch: SemanticOutputCapture.Batch,
        screen: []const u8,
        x: usize,
        y: usize,
        pending_wrap: bool,

        fn init(setup: []const u8, text: []const u8, room: usize, as_run: bool) !@This() {
            var h: TestStream = undefined;
            try h.init(std.testing.allocator, .{});
            defer h.deinit(std.testing.allocator);
            h.stream.nextSlice(setup);
            const capture = &h.stream.handler.semantic_output;
            capture.begin(true);
            capture.len = SemanticOutputCapture.capacity - room;
            @memset(capture.bytes[0..capture.len], '.');
            if (as_run) try printRun(&h, text) else {
                var it = (try std.unicode.Utf8View.init(text)).iterator();
                while (it.nextCodepoint()) |cp| h.stream.handler.vt(.print, .{ .cp = cp });
            }
            return .{
                .batch = capture.finish(),
                .screen = try h.term.plainString(std.testing.allocator),
                .x = h.term.screens.active.cursor.x,
                .y = h.term.screens.active.cursor.y,
                .pending_wrap = h.term.screens.active.cursor.pending_wrap,
            };
        }

        fn compare(setup: []const u8, text: []const u8, room: usize) !void {
            const single: @This() = try .init(setup, text, room, false);
            defer alloc.free(single.screen);
            const run: @This() = try .init(setup, text, room, true);
            defer alloc.free(run.screen);
            try std.testing.expectEqualStrings(single.batch.slice(), run.batch.slice());
            try std.testing.expectEqual(single.batch.omitted_after, run.batch.omitted_after);
            try std.testing.expectEqualStrings(single.screen, run.screen);
            try std.testing.expectEqual(single.batch.reset_at, run.batch.reset_at);
            try std.testing.expectEqual(single.x, run.x);
            try std.testing.expectEqual(single.y, run.y);
            try std.testing.expectEqual(single.pending_wrap, run.pending_wrap);
        }
    };
    for (setups) |setup| for (texts) |text| for (rooms) |room| {
        try Printed.compare(setup, text, room);
    };

    // Overwrite graphemes on both sides of the batch boundary, with
    // capture continuing into the second batch and ending just before it.
    const overwrite = "\x1b[1;64Ha\u{301}b\u{301}\r";
    try Printed.compare(overwrite, texts[0], SemanticOutputCapture.capacity);
    try Printed.compare(overwrite, texts[0], 64);
}

fn expectIssue149Write(mailbox: *termio.Mailbox, expected: []const u8) !void {
    const message = switch (mailbox.*) {
        .spsc => |*value| value.queue.pop(std.testing.io) orelse return error.TestExpectedEqual,
    };
    switch (message) {
        .write_small => |value| try std.testing.expectEqualStrings(
            expected,
            value.data[0..value.len],
        ),
        .write_alloc => |value| {
            defer value.alloc.free(value.data);
            try std.testing.expectEqualStrings(expected, value.data);
        },
        else => return error.TestExpectedEqual,
    }
}

fn countIssue149ColorSchemeReports(mailbox: *termio.Mailbox) usize {
    var count: usize = 0;
    switch (mailbox.*) {
        .spsc => |*value| while (value.queue.pop(std.testing.io)) |message| {
            if (message == .color_scheme_report) count += 1;
        },
    }
    return count;
}

test "issue149 config change queues no color scheme report, even into a full mailbox" {
    // `Termio.changeConfig` calls this on the IO thread, the only reader of
    // the termio mailbox, and then writes the mode 2031 report itself. A
    // report queued here would arrive twice, and with the mailbox full the
    // send would wait for the IO thread, which is this thread, forever.
    // So the test thread is the IO thread (PLAN.md §2.7 RQ8): a send it
    // made with the renderer mutex would be recorded as .termio.
    const role = thread_role.fixture(.termio);
    defer role.exit();

    var term = try terminal.Terminal.init(std.testing.io, std.testing.allocator, .{
        .cols = 80,
        .rows = 24,
        .colors = .{
            .foreground = .init(.{ .r = 0x12, .g = 0x34, .b = 0x56 }),
            .background = .init(.{ .r = 0xAB, .g = 0xCD, .b = 0xEF }),
            .cursor = .unset,
            .palette = .default,
        },
    });
    defer term.deinit(std.testing.allocator);

    var termio_mailbox = try termio.Mailbox.initSPSC(std.testing.allocator);
    defer termio_mailbox.deinit(std.testing.allocator);
    var renderer_mutex: renderer.StateMutex = .{};
    var renderer_state: renderer.State = undefined;
    renderer_state.mutex = &renderer_mutex;
    renderer_state.terminal = &term;
    var rt_app: apprt.App = undefined;
    rt_app.ui_thread_id = 0;
    const AppMailbox = @TypeOf(@as(apprt.surface.Mailbox, undefined).app);
    const app_queue = try AppMailbox.Queue.create(std.testing.allocator);
    defer app_queue.destroy(std.testing.allocator);
    // `Mailbox.push` reads the surface's id; the stand-in has only that.
    const stand_in = try std.testing.allocator.create(std.meta.Child(@FieldType(apprt.surface.Mailbox, "surface")));
    defer std.testing.allocator.destroy(stand_in);
    stand_in.id = 1;
    const surface_mailbox: apprt.surface.Mailbox = .{
        .surface = stand_in,
        .app = .{
            .rt_app = &rt_app,
            .mailbox = app_queue,
        },
    };

    var stream = StreamHandler.Stream.init(.{
        .allocator = std.testing.allocator,
        .handler = .{
            .alloc = std.testing.allocator,
            .size = undefined,
            .terminal = &term,
            .termio_mailbox = &termio_mailbox,
            .surface_mailbox = surface_mailbox,
            .renderer_state = &renderer_state,
            .renderer_mailbox = undefined,
            .renderer_wakeup = undefined,
            .enquiry_response = "",
            .osc_color_report_format = .@"16-bit",
            .clipboard_write = .allow,
            .clipboard_write_limit = 64 * 1024 * 1024, // clipboard-write-limit-bytes' default
            .xt_checksum_report = false, // vt-xt-checksum-report's default
        },
    });
    defer stream.deinit();
    _ = countIssue149ColorSchemeReports(&termio_mailbox);

    var config = try configpkg.Config.default(std.testing.allocator);
    defer config.deinit();
    var dark = try termio.DerivedConfig.init(std.testing.allocator, &config, .{ .theme = .dark });
    defer dark.deinit();

    stream.handler.changeConfig(&dark);
    try std.testing.expectEqual(
        @as(usize, 0),
        countIssue149ColorSchemeReports(&termio_mailbox),
    );

    // A burst of query replies from the reader can fill the mailbox before a
    // reload reaches the IO thread.
    const queue = termio_mailbox.spsc.queue;
    while (queue.push(std.testing.io, .{ .inspector = false }, .{ .instant = {} }) > 0) {}
    var light = try termio.DerivedConfig.init(std.testing.allocator, &config, .{ .theme = .light });
    defer light.deinit();
    stream.handler.changeConfig(&light);
    try std.testing.expectEqual(
        @as(usize, 0),
        countIssue149ColorSchemeReports(&termio_mailbox),
    );
}

test "issue149 OSC 10 and 11 queries format replies and preserve terminators" {
    // The pty reader feeds the stream (PLAN.md §2.7 RQ8).
    const role = thread_role.fixture(.reader);
    defer role.exit();

    var term = try terminal.Terminal.init(std.testing.io, std.testing.allocator, .{
        .cols = 80,
        .rows = 24,
        .colors = .{
            .foreground = .init(.{ .r = 0x12, .g = 0x34, .b = 0x56 }),
            .background = .init(.{ .r = 0xAB, .g = 0xCD, .b = 0xEF }),
            .cursor = .unset,
            .palette = .default,
        },
    });
    defer term.deinit(std.testing.allocator);

    var termio_mailbox = try termio.Mailbox.initSPSC(std.testing.allocator);
    defer termio_mailbox.deinit(std.testing.allocator);
    var renderer_mutex: renderer.StateMutex = .{};
    var renderer_state: renderer.State = undefined;
    renderer_state.mutex = &renderer_mutex;
    renderer_state.terminal = &term;
    var rt_app: apprt.App = undefined;
    rt_app.ui_thread_id = 0;
    const AppMailbox = @TypeOf(@as(apprt.surface.Mailbox, undefined).app);
    const app_queue = try AppMailbox.Queue.create(std.testing.allocator);
    defer app_queue.destroy(std.testing.allocator);
    // `Mailbox.push` reads the surface's id; the stand-in has only that.
    const stand_in = try std.testing.allocator.create(std.meta.Child(@FieldType(apprt.surface.Mailbox, "surface")));
    defer std.testing.allocator.destroy(stand_in);
    stand_in.id = 1;
    const surface_mailbox: apprt.surface.Mailbox = .{
        .surface = stand_in,
        .app = .{
            .rt_app = &rt_app,
            .mailbox = app_queue,
        },
    };

    var stream = StreamHandler.Stream.init(.{
        .allocator = std.testing.allocator,
        .handler = .{
            .alloc = std.testing.allocator,
            .size = undefined,
            .terminal = &term,
            .termio_mailbox = &termio_mailbox,
            .surface_mailbox = surface_mailbox,
            .renderer_state = &renderer_state,
            .renderer_mailbox = undefined,
            .renderer_wakeup = undefined,
            .enquiry_response = "",
            .osc_color_report_format = .@"16-bit",
            .clipboard_write = .allow,
            .clipboard_write_limit = 64 * 1024 * 1024, // clipboard-write-limit-bytes' default
            .xt_checksum_report = false, // vt-xt-checksum-report's default
        },
    });
    defer stream.deinit();

    stream.nextSlice("\x1b]10;?\x07");
    try expectIssue149Write(&termio_mailbox, "\x1b]10;rgb:1212/3434/5656\x07");

    stream.handler.osc_color_report_format = .@"8-bit";
    stream.nextSlice("\x1b]11;?\x1b\\");
    try expectIssue149Write(&termio_mailbox, "\x1b]11;rgb:ab/cd/ef\x1b\\");
}

test "a stopped reader gives up waiting on a full mailbox and sends nothing after" {
    // Set when the IO thread tears the terminal down. By then nothing drains
    // either mailbox: the IO thread is joining the reader, and the app thread
    // is joining the IO thread.
    var stop: std.atomic.Value(bool) = .init(false);
    var h: TestStream = undefined;
    try h.init(std.testing.allocator, .{
        .stopping = &stop,
        // Longer than a small write, so the reply owns its bytes.
        .enquiry_response = &@as([60]u8, @splat('x')),
        .osc_color_report_format = .@"16-bit",
        .seen_title = false,
    });
    defer h.deinit(std.testing.allocator);

    while (h.app_queue.push(std.testing.io, .{ .quit = {} }, .{ .instant = {} }) != 0) {}
    const termio_queue = h.termio_mailbox.spsc.queue;
    while (termio_queue.push(std.testing.io, .{ .linefeed_mode = false }, .{ .instant = {} }) != 0) {}

    // An OSC 52 write longer than a small surface message, so it owns its
    // bytes too; the testing allocator reports a dropped message not freed.
    const clipboard = "\x1b]52;c;" ++ &@as(["QUJD".len * 75]u8, std.simd.repeat("QUJD".len * 75, "QUJD".*)) ++ "\x07";

    // Feeds output with the renderer mutex held, as the reader does.
    const Feed = struct {
        stream: *StreamHandler.Stream,
        /// Not `mutex`: the lock inventory would take the queues' `.mutex`
        /// locks below for this one (test-harnesses.md INVENTORY-NAME-MATCH-01).
        renderer_mutex: *renderer.StateMutex,
        input: []const u8,
        done: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            // As the pty reader, on a helper thread or nested in the test
            // thread's TestStream fixture (PLAN.md §2.7 RQ9, §19.5).
            const role = thread_role.enter(.reader);
            defer role.exit();
            self.renderer_mutex.lockUncancelable();
            defer self.renderer_mutex.unlock();
            self.stream.nextSlice(self.input);
            self.done.set(std.testing.io);
        }

        /// Feed on another thread until it waits on the full `queue`, stop
        /// the reader, and expect the feed to give up and return.
        fn stoppedWhileWaiting(self: *@This(), queue: anytype, flag: *std.atomic.Value(bool)) !void {
            flag.store(false, .release);
            const thread = try std.Thread.spawn(.{}, run, .{self});
            const io = std.testing.io;
            const started: std.Io.Timestamp = .now(io, .awake);
            const waited = while (started.untilNow(io, .awake).toNanoseconds() < 5 * std.time.ns_per_s and !self.done.isSet()) {
                queue.mutex.lockUncancelable(io);
                const waiting = queue.not_full_waiters;
                queue.mutex.unlock(io);
                if (waiting == 1) break true;
                std.Thread.yield() catch {};
            } else false;
            flag.store(true, .release);
            self.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {
                // Make room so the waiting feed can finish, then fail.
                _ = queue.pop(io);
                thread.join();
                return error.StoppedReaderKeptWaiting;
            };
            thread.join();
            if (!waited) return error.ReaderDidNotWait;
        }
    };

    var to_surface: Feed = .{ .stream = &h.stream, .renderer_mutex = &h.renderer_mutex, .input = clipboard };
    try to_surface.stoppedWhileWaiting(h.app_queue, &stop);
    var to_termio: Feed = .{ .stream = &h.stream, .renderer_mutex = &h.renderer_mutex, .input = "\x05" };
    try to_termio.stoppedWhileWaiting(termio_queue, &stop);

    // Once stopped, a title, a status report, a clipboard write and an
    // answerback are all dropped at once, and both queues keep what they held.
    var after: Feed = .{
        .stream = &h.stream,
        .renderer_mutex = &h.renderer_mutex,
        .input = "\x1b]2;closing\x07\x1b[5n" ++ clipboard ++ "\x05",
    };
    after.run();
    try std.testing.expectEqual(@as(TestStream.AppMailbox.Queue.Size, 64), h.app_queue.len);
    try std.testing.expectEqual(@as(@TypeOf(termio_queue.len), 64), termio_queue.len);
}

test "a reader's answerback into a full termio mailbox lets the IO thread take the lock and takes it back (the relock tests' reader-side fill test)" {
    // PLAN.md §2.7 acceptance test 7, §19.6: the UI relock test from the pty
    // reader's side, with room made, where the test above stops the reader.
    // The test thread feeds as the reader does (TestStream's `.reader`
    // fixture), with the renderer-state mutex held, an answerback, so
    // messageWriter calls send with that mutex on a full termio mailbox with
    // a `.focused` message ahead. send drops the mutex, waits for room and
    // takes it back; the IO thread's drain takes the mutex inside that window
    // (its hook), and focusGained takes it for the `.focused` message.
    var h: TestStream = undefined;
    try h.init(std.testing.allocator, .{});
    defer h.deinit(std.testing.allocator);

    const queue = h.termio_mailbox.spsc.queue;
    try std.testing.expect(queue.push(std.testing.io, .{ .focused = true }, .{ .instant = {} }) > 0);
    while (queue.push(std.testing.io, .{ .linefeed_mode = false }, .{ .instant = {} }) != 0) {}

    const Io = struct {
        mailbox: *termio.Mailbox,
        state: *renderer.State,
        hook: termio.Thread.DrainHook = .{},
        err: ?anyerror = null,

        fn drainAsIoThread(self: *@This()) void {
            // The IO thread's role, as its `threadMain` enters it (RQ9).
            const role = thread_role.enter(.termio);
            defer role.exit();
            termio.Thread.drainForTest(self.mailbox, self.state, &self.hook) catch |err| {
                self.err = err;
                // Make room, so the waiting reader does not wait forever.
                while (self.mailbox.spsc.queue.pop(std.testing.io)) |message| message.deinit();
            };
        }
    };
    var io: Io = .{ .mailbox = &h.termio_mailbox, .state = &h.renderer_state };

    // The IO thread's hook waits for the mutex until send drops it.
    h.renderer_mutex.lockUncancelable();
    const thread = std.Thread.spawn(.{}, Io.drainAsIoThread, .{&io}) catch |err| {
        h.renderer_mutex.unlock();
        return err;
    };
    h.stream.nextSlice("\x05");
    // send's relock took the mutex back through the wrapper (PN2).
    h.renderer_mutex.assertHeld();
    const drains = io.hook.count.load(.acquire);
    h.renderer_mutex.unlock();
    thread.join();
    if (io.err) |err| return err;
    try std.testing.expect(drains >= 1);
    try std.testing.expect(h.stream.handler.termio_messaged);
}

test "PKG16 integrated cmd prompt clears stale keyboard modes" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // Use the production integration to construct PROMPT, then expand the
    // default cmd prompt codes into the bytes ConPTY forwards to this handler.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(arena.allocator());
    const integration = try @import("shell_integration.zig").setup(
        arena.allocator(),
        "C:\\unused",
        .{ .shell = "cmd.exe" },
        &env,
        null,
        false,
    );
    try std.testing.expect(integration != null);
    var drawn: std.ArrayList(u8) = .empty;
    defer drawn.deinit(alloc);
    const prompt = env.get("PROMPT").?;
    var i: usize = 0;
    while (i < prompt.len) : (i += 1) {
        if (prompt[i] != '$') {
            try drawn.append(alloc, prompt[i]);
            continue;
        }
        i += 1;
        switch (prompt[i]) {
            'E' => try drawn.append(alloc, 0x1b),
            'P' => try drawn.appendSlice(alloc, "C:\\work"),
            'G' => try drawn.append(alloc, '>'),
            else => return error.UnexpectedPromptCode,
        }
    }
    // A generic prompt mark must leave a Kitty-aware shell's modes alone.
    h.stream.nextSlice("\x1b[>1u\x1b[>31u\x1b[>4;2m\x1b]133;A\x07");
    try std.testing.expectEqual(@as(u5, 31), h.term.screens.active.kitty_keyboard.current().int());
    try std.testing.expect(h.term.flags.modify_other_keys_2);
    h.stream.nextSlice(drawn.items);
    try std.testing.expectEqual(@as(u5, 0), h.term.screens.active.kitty_keyboard.current().int());
    try std.testing.expect(!h.term.flags.modify_other_keys_2);
    // Pop every entry, not just the most recent pushed flags.
    h.term.screens.active.kitty_keyboard.pop(1);
    try std.testing.expectEqual(@as(u5, 0), h.term.screens.active.kitty_keyboard.current().int());
}

test "cmd OSC 9;9 URI updates terminal pwd" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    // The pty reader feeds the stream (PLAN.md §2.7 RQ8).
    const role = thread_role.fixture(.reader);
    defer role.exit();

    const alloc = std.testing.allocator;
    var term = try terminal.Terminal.init(std.testing.io, alloc, .{
        .cols = 80,
        .rows = 24,
    });
    defer term.deinit(alloc);

    var termio_mailbox = try termio.Mailbox.initSPSC(alloc);
    defer termio_mailbox.deinit(alloc);
    var renderer_mutex: renderer.StateMutex = .{};
    var renderer_state: renderer.State = undefined;
    renderer_state.mutex = &renderer_mutex;
    renderer_state.terminal = &term;
    var rt_app: apprt.App = undefined;
    rt_app.ui_thread_id = 0;
    const AppMailbox = @TypeOf(@as(apprt.surface.Mailbox, undefined).app);
    const app_queue = try AppMailbox.Queue.create(alloc);
    defer app_queue.destroy(alloc);
    // `Mailbox.push` reads the surface's id; the stand-in has only that.
    const stand_in = try std.testing.allocator.create(std.meta.Child(@FieldType(apprt.surface.Mailbox, "surface")));
    defer std.testing.allocator.destroy(stand_in);
    stand_in.id = 1;
    const surface_mailbox: apprt.surface.Mailbox = .{
        .surface = stand_in,
        .app = .{
            .rt_app = &rt_app,
            .mailbox = app_queue,
        },
    };

    var stream = StreamHandler.Stream.init(.{
        .allocator = alloc,
        .handler = .{
            .alloc = alloc,
            .size = undefined,
            .terminal = &term,
            .termio_mailbox = &termio_mailbox,
            .surface_mailbox = surface_mailbox,
            .renderer_state = &renderer_state,
            .renderer_mailbox = undefined,
            .renderer_wakeup = undefined,
            .enquiry_response = "",
            .osc_color_report_format = .none,
            .clipboard_write = .allow,
            .clipboard_write_limit = 64 * 1024 * 1024, // clipboard-write-limit-bytes' default
            .xt_checksum_report = false, // vt-xt-checksum-report's default
        },
    });
    defer stream.deinit();
    stream.handler.seen_title = true;

    stream.nextSlice("\x1b]9;9;kitty-shell-cwd://localhost/C:\\Users\\test\\project\x1b\\");
    try std.testing.expectEqualStrings("C:\\Users\\test\\project", term.getPwd().?);

    var message = app_queue.pop(std.testing.io).?;
    message.deinit(alloc);
    try std.testing.expect(app_queue.pop(std.testing.io) == null);

    // A network or device cwd is refused whole: the previous pwd stays and
    // the surface is not told about a change.
    stream.nextSlice("\x1b]9;9;kitty-shell-cwd://localhost/\\\\server\\share\\dir\x1b\\");
    stream.nextSlice("\x1b]7;file://localhost/%5C%5Cserver%5Cshare\x1b\\");
    stream.nextSlice("\x1b]7;file://localhost//server/share\x1b\\");
    try std.testing.expectEqualStrings("C:\\Users\\test\\project", term.getPwd().?);
    try std.testing.expect(app_queue.pop(std.testing.io) == null);
}

test "OSC 7 pwd refuses network and device paths" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b]7;file://localhost/C:/Users/test\x1b\\");
    try h.expectPwd("C:\\Users\\test");
    var first = try h.expectSurfaceMessage();
    first.deinit();

    // A share, percent-encoded: the previous pwd stays and the surface hears
    // nothing (`local_path.pwd` has every spelling).
    h.stream.nextSlice("\x1b]7;file://localhost/%5C%5Cserver%5Cshare\x1b\\");
    try h.expectPwd("C:\\Users\\test");
    try std.testing.expect(h.nextSurfaceMessage() == null);
}

/// A stream handler wired to a real terminal and an app mailbox, for tests
/// that feed it escape sequences and read back what it reported.
const TestStream = struct {
    term: terminal.Terminal,
    termio_mailbox: termio.Mailbox,
    renderer_mutex: renderer.StateMutex,
    renderer_state: renderer.State,
    rt_app: apprt.App,
    app_queue: *AppMailbox.Queue,
    /// `Mailbox.push` reads the surface's id; the stand-in has only that.
    stand_in: *std.meta.Child(@FieldType(apprt.surface.Mailbox, "surface")),
    stream: StreamHandler.Stream,
    /// The fixture's role: a test feeds the stream as the pty reader does
    /// (PLAN.md §2.7 RQ8). Entered last in `init`, exited last in `deinit`,
    /// so a test that holds a TestStream enters no fixture of its own.
    role: thread_role.Scope,

    const AppMailbox = @TypeOf(@as(apprt.surface.Mailbox, undefined).app);

    /// The handler settings a test can change; the rest are the same for all.
    const Options = struct {
        stopping: *const std.atomic.Value(bool) = &never_stopped,
        enquiry_response: []const u8 = "",
        osc_color_report_format: configpkg.Config.OSCColorReportFormat = .none,
        /// As if a program had set a title, so a reported pwd does not
        /// become one.
        seen_title: bool = true,
    };

    /// `self` holds pointers into itself, so it must not move after this.
    fn init(self: *TestStream, alloc: Allocator, options: Options) !void {
        // The fork's cursor defaults (block, blinking) used to be the
        // handler's fields; upstream c594031d5 moved them into Terminal,
        // whose `default_cursor_blink` defaults to false.
        self.term = try terminal.Terminal.init(std.testing.io, alloc, .{
            .cols = 80,
            .rows = 24,
            .default_cursor_blink = true,
        });
        errdefer self.term.deinit(alloc);
        self.termio_mailbox = try termio.Mailbox.initSPSC(alloc);
        errdefer self.termio_mailbox.deinit(alloc);
        self.renderer_mutex = .{};
        self.renderer_state = undefined;
        self.renderer_state.mutex = &self.renderer_mutex;
        self.renderer_state.terminal = &self.term;
        self.rt_app = undefined;
        self.rt_app.ui_thread_id = 0;
        self.app_queue = try AppMailbox.Queue.create(alloc);
        errdefer self.app_queue.destroy(alloc);
        self.stand_in = try alloc.create(std.meta.Child(@FieldType(apprt.surface.Mailbox, "surface")));
        errdefer alloc.destroy(self.stand_in);
        self.stand_in.id = 1;

        self.stream = StreamHandler.Stream.init(.{
            .allocator = alloc,
            .handler = .{
                .alloc = alloc,
                .size = undefined,
                .terminal = &self.term,
                .termio_mailbox = &self.termio_mailbox,
                .stopping = options.stopping,
                .surface_mailbox = .{
                    .surface = self.stand_in,
                    .app = .{ .rt_app = &self.rt_app, .mailbox = self.app_queue },
                },
                .renderer_state = &self.renderer_state,
                .renderer_mailbox = undefined,
                .renderer_wakeup = undefined,
                .enquiry_response = options.enquiry_response,
                .osc_color_report_format = options.osc_color_report_format,
                .clipboard_write = .allow,
                .clipboard_write_limit = 64 * 1024 * 1024, // clipboard-write-limit-bytes' default
                .xt_checksum_report = false, // vt-xt-checksum-report's default
            },
        });
        self.stream.handler.seen_title = options.seen_title;
        self.role = thread_role.fixture(.reader);
    }

    fn deinit(self: *TestStream, alloc: Allocator) void {
        self.stream.deinit();
        while (self.app_queue.pop(std.testing.io)) |value| {
            var message = value;
            message.deinit(alloc);
        }
        self.app_queue.destroy(alloc);
        alloc.destroy(self.stand_in);
        self.termio_mailbox.deinit(alloc);
        self.term.deinit(alloc);
        self.role.exit();
    }

    /// The next surface message, or null when none is left. Skips the mouse
    /// shape a full reset sends.
    fn nextSurfaceMessage(self: *TestStream) ?apprt.surface.Message {
        while (self.app_queue.pop(std.testing.io)) |message| {
            const payload = message.surface_message.message;
            if (payload == .set_mouse_shape) continue;
            return payload;
        }
        return null;
    }

    /// Like `nextSurfaceMessage`, but a missing message fails the test
    /// instead of panicking.
    fn expectSurfaceMessage(self: *TestStream) !apprt.surface.Message {
        return self.nextSurfaceMessage() orelse error.NoSurfaceMessage;
    }

    /// Fails the test, rather than panicking, when the pwd is unset.
    fn expectPwd(self: *TestStream, expected: []const u8) !void {
        const pwd = self.term.getPwd() orelse return error.PwdNotSet;
        try std.testing.expectEqualStrings(expected, pwd);
    }
};

test "ConPTY window visibility reaches the surface mailbox in order" {
    var fixture: TestStream = undefined;
    try fixture.init(std.testing.allocator, .{});
    defer fixture.deinit(std.testing.allocator);
    fixture.stream.nextSlice("\x1b[2t\x1b[1t");
    try std.testing.expectEqual(false, (try fixture.expectSurfaceMessage()).window_visibility);
    try std.testing.expectEqual(true, (try fixture.expectSurfaceMessage()).window_visibility);
    try std.testing.expect(fixture.nextSurfaceMessage() == null);
}

test "OSC 133 D carries the whole 32-bit exit code to the surface" {
    var fixture: TestStream = undefined;
    try fixture.init(std.testing.allocator, .{});
    defer fixture.deinit(std.testing.allocator);

    // A code past a byte (msiexec's 1603), an NTSTATUS crash and the extremes
    // arrive as sent. D with no code is a success.
    const cases = [_]struct { []const u8, i64 }{
        .{ "\x1b]133;D;1603\x07", 1603 },
        .{ "\x1b]133;D;256\x07", 256 },
        .{ "\x1b]133;D;-1073741819\x07", -1073741819 },
        .{ "\x1b]133;D;3221225477\x07", -1073741819 },
        .{ "\x1b]133;D;4294967295\x07", -1 },
        .{ "\x1b]133;D;-1\x07", -1 },
        .{ "\x1b]133;D;2147483647\x07", 2147483647 },
        .{ "\x1b]133;D;127\x07", 127 },
        .{ "\x1b]133;D;0\x07", 0 },
        .{ "\x1b]133;D\x07", 0 },
    };
    for (cases) |case| {
        fixture.stream.nextSlice(case[0]);
        const message = try fixture.expectSurfaceMessage();
        try std.testing.expectEqual(case[1], @as(i64, message.stop_command.?));
    }
    try std.testing.expect(fixture.nextSurfaceMessage() == null);
}

test "OSC 9;9 sets the pwd from a plain Windows path" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // A plain path, as Windows Terminal's docs, oh-my-posh's `osc99` and
    // nushell send it (`local_path.pwd` has every form).
    h.stream.nextSlice("\x1b]9;9;\"C:\\Users\\test\\my project\"\x1b\\");
    try h.expectPwd("C:\\Users\\test\\my project");
    var message = try h.expectSurfaceMessage();
    defer message.deinit();
    try std.testing.expect(message == .pwd_change);
    try std.testing.expect(h.nextSurfaceMessage() == null);

    // The UNC form `wslpath -w` prints, the recipe Windows Terminal documents
    // for WSL, is the distro's own path, as in an OSC 7 URL.
    h.stream.nextSlice("\x1b]9;9;\\\\wsl.localhost\\Ubuntu\\home\\me\x1b\\");
    try h.expectPwd("/home/me");
    var wsl_message = try h.expectSurfaceMessage();
    wsl_message.deinit();

    // The URL form the cmd integration sends still works beside them.
    h.stream.nextSlice("\x1b]9;9;kitty-shell-cwd://localhost/C:\\Users\\cmd\x1b\\");
    try h.expectPwd("C:\\Users\\cmd");
    var url_message = try h.expectSurfaceMessage();
    url_message.deinit();
}

test "OSC 9;9 pwd keeps the network and device screening" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b]9;9;C:\\Users\\test\x1b\\");
    try h.expectPwd("C:\\Users\\test");
    var first = try h.expectSurfaceMessage();
    first.deinit();

    // A share falls through to the URL parse, which refuses it; a drive path
    // with DEL, the one control byte the OSC parser passes on, is refused by
    // the screening. Either way the previous pwd stays and the surface hears
    // nothing, the same as for OSC 7.
    for ([_][]const u8{ "\\\\server\\share", "C:\\a\x7fb" }) |value| {
        var seq: std.ArrayList(u8) = .empty;
        defer seq.deinit(alloc);
        try seq.print(alloc, "\x1b]9;9;{s}\x1b\\", .{value});
        h.stream.nextSlice(seq.items);
        h.expectPwd("C:\\Users\\test") catch |err| {
            std.debug.print("accepted: {s}\n", .{value});
            return err;
        };
        try std.testing.expect(h.nextSurfaceMessage() == null);
    }
}

test "OSC 7 stays strict: a plain path or a host that is not this machine" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b]7;file://localhost/C:/Users/test\x1b\\");
    try h.expectPwd("C:\\Users\\test");
    var first = try h.expectSurfaceMessage();
    first.deinit();

    // OSC 7 is a file URL. The plain path 9;9 takes is not one, and OSC 7 has
    // no business reporting a path with no host to check.
    h.stream.nextSlice("\x1b]7;C:\\Windows\x1b\\");
    h.stream.nextSlice("\x1b]7;\"C:\\Windows\"\x1b\\");
    h.stream.nextSlice("\x1b]7;C:/Windows\x1b\\");
    // A report from another machine, such as an ssh session's shell.
    h.stream.nextSlice("\x1b]7;file://not-this-machine/C:/Windows\x1b\\");
    h.stream.nextSlice("\x1b]7;file://not-this-machine.example.com/C:/Windows\x1b\\");
    try h.expectPwd("C:\\Users\\test");
    try std.testing.expect(h.nextSurfaceMessage() == null);
}

test "OSC 7 accepts this machine's name in any letter case" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // Git Bash, WSL, fish and nushell send the real-case DNS name where the
    // NetBIOS name is upper-case. Derive every form from this machine, so the
    // test names none.
    var name_buf: [internal_os.hostname.computer_name_max]u8 = undefined;
    const ours = internal_os.hostname.computerName(.netbios, &name_buf) orelse
        return error.SkipZigTest;
    const lower = try std.ascii.allocLowerString(alloc, ours);
    defer alloc.free(lower);
    const upper = try std.ascii.allocUpperString(alloc, ours);
    defer alloc.free(upper);
    const absolute = try std.fmt.allocPrint(alloc, "{s}.", .{lower});
    defer alloc.free(absolute);

    for ([_][]const u8{ ours, lower, upper, absolute, "LocalHost" }) |host| {
        var seq: std.ArrayList(u8) = .empty;
        defer seq.deinit(alloc);
        try seq.print(alloc, "\x1b]7;file://{s}/C:/Users/test\x1b\\", .{host});
        h.stream.nextSlice(seq.items);
        h.expectPwd("C:\\Users\\test") catch |err| {
            std.debug.print("rejected host: {s}\n", .{host});
            return err;
        };
        var message = try h.expectSurfaceMessage();
        message.deinit();

        // Reset, so the next host has to set it again.
        h.stream.nextSlice("\x1b]7;\x1b\\");
        try std.testing.expect(h.term.getPwd() == null);
        var reset = try h.expectSurfaceMessage();
        reset.deinit();
    }
}

test "utf8Prefix never cuts a UTF-8 sequence" {
    const text = "a" ++ "é" ++ "€" ++ "😀" ++ "é" ++ "b";
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));

    // Every cut gives the longest prefix that fits and is still valid UTF-8.
    var max: usize = 0;
    while (max <= text.len + 2) : (max += 1) {
        const prefix = StreamHandler.utf8Prefix(text, max);
        try std.testing.expect(prefix.len <= max);
        try std.testing.expect(std.unicode.utf8ValidateSlice(prefix));
        try std.testing.expectEqualStrings(text[0..prefix.len], prefix);
        if (prefix.len < text.len) {
            // The next code point would not have fit.
            const next_len = try std.unicode.utf8ByteSequenceLength(text[prefix.len]);
            try std.testing.expect(prefix.len + next_len > max);
        }
    }

    // The case from the report: 40 two-byte letters against a 63-byte title.
    const title = &@as(["é".len * 40]u8, std.simd.repeat("é".len * 40, "é".*));
    try std.testing.expectEqual(@as(usize, 62), StreamHandler.utf8Prefix(title, 63).len);
    // Text that fits, ASCII or not, is returned whole.
    try std.testing.expectEqualStrings(title, StreamHandler.utf8Prefix(title, 80));
    try std.testing.expectEqualStrings("hello", StreamHandler.utf8Prefix("hello", 63));
    try std.testing.expectEqualStrings("", StreamHandler.utf8Prefix("", 0));
    // A code point wider than the limit leaves nothing.
    try std.testing.expectEqualStrings("", StreamHandler.utf8Prefix("😀", 3));
}

test "desktop notifications are cut on a code point boundary" {
    const alloc = std.testing.allocator;

    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // A 63-byte title and 255-byte body cannot end inside a two-byte letter.
    var seq: std.ArrayList(u8) = .empty;
    defer seq.deinit(alloc);
    try seq.appendSlice(alloc, "\x1b]777;notify;");
    try seq.appendSlice(alloc, &@as(["é".len * 40]u8, std.simd.repeat("é".len * 40, "é".*)));
    try seq.append(alloc, ';');
    try seq.appendSlice(alloc, &@as(["é".len * 200]u8, std.simd.repeat("é".len * 200, "é".*)));
    try seq.appendSlice(alloc, "\x1b\\");
    h.stream.nextSlice(seq.items);

    var message = try h.expectSurfaceMessage();
    defer message.deinit();
    try std.testing.expect(message == .desktop_notification);
    const title = std.mem.sliceTo(&message.desktop_notification.title, 0);
    const body = std.mem.sliceTo(&message.desktop_notification.body, 0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(title));
    try std.testing.expect(std.unicode.utf8ValidateSlice(body));
    try std.testing.expectEqual(@as(usize, 62), title.len);
    try std.testing.expectEqual(@as(usize, 254), body.len);
}

fn popProgramStatusTestWrite(mailbox: *termio.Mailbox) ?[]const u8 {
    while (true) {
        const message = switch (mailbox.*) {
            .spsc => |*value| value.queue.pop(std.testing.io) orelse return null,
        };
        switch (message) {
            .write_stable => |value| return value,
            // A full reset reports the palette for mode 2031.
            .color_scheme_report => continue,
            else => return "unexpected termio message",
        }
    }
}

test "OSC 7501 answers the query once and forwards reports, prompts and resets" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{ .seen_title = false });
    defer h.deinit(alloc);

    // The query gets exactly one fixed reply, `?` and the states and
    // kinds we accept, ended the way it was, and the surface hears
    // nothing.
    const reply = "\x1b]7501;?:states=idle,working,done,blocked,error" ++
        ":kinds=permission,question,auth";
    h.stream.nextSlice("\x1b]7501;?\x1b\\");
    try std.testing.expectEqualStrings(reply ++ "\x1b\\", popProgramStatusTestWrite(&h.termio_mailbox).?);
    try std.testing.expect(popProgramStatusTestWrite(&h.termio_mailbox) == null);
    h.stream.nextSlice("\x1b]7501;?\x07");
    try std.testing.expectEqualStrings(reply ++ "\x07", popProgramStatusTestWrite(&h.termio_mailbox).?);
    try std.testing.expect(popProgramStatusTestWrite(&h.termio_mailbox) == null);
    try std.testing.expect(h.nextSurfaceMessage() == null);

    // Before any report, OSC 9;4 reaches the surface and a prompt has no
    // records to end.
    h.stream.nextSlice("\x1b]9;4;1;20\x1b\\");
    {
        const message = h.nextSurfaceMessage().?;
        try std.testing.expectEqual(@as(?u8, 20), message.progress_report.progress);
    }
    h.stream.nextSlice("\x1b]133;A\x07");
    try std.testing.expect(h.nextSurfaceMessage() == null);

    // A report reaches the surface with its body. One longer than a small
    // message is allocated and freed with the message.
    const long_msg = &@as(["QUFB".len * 80]u8, std.simd.repeat("QUFB".len * 80, "QUFB".*));
    h.stream.nextSlice("\x1b]7501;state=working:progress=40:msg=" ++ long_msg ++ "\x1b\\");
    {
        var message = h.nextSurfaceMessage().?;
        defer message.deinit();
        const report = message.program_status.report;
        try std.testing.expectEqual(.working, report.state);
        try std.testing.expectEqualStrings("state=working:progress=40:msg=" ++ long_msg, report.data.slice());
    }

    // A report that breaks the specification never leaves the IO thread.
    h.stream.nextSlice("\x1b]7501;state=sleeping\x1b\\");
    h.stream.nextSlice("\x1b]7501;state=done:msg=YQpi\x1b\\");
    try std.testing.expect(h.nextSurfaceMessage() == null);

    // From the first report on, OSC 9;4 is no longer mapped.
    h.stream.nextSlice("\x1b]9;4;1;50\x1b\\");
    try std.testing.expect(h.nextSurfaceMessage() == null);

    // A new prompt, OSC 133 A or N, ends the program's records.
    h.stream.nextSlice("\x1b]133;A\x07\x1b]133;N\x07");
    try std.testing.expectEqual(.prompt, h.nextSurfaceMessage().?.program_status);
    try std.testing.expectEqual(.prompt, h.nextSurfaceMessage().?.program_status);
    try std.testing.expect(h.nextSurfaceMessage() == null);

    // A full reset clears the records before the progress bar, and OSC
    // 9;4 drives the progress bar again.
    h.stream.nextSlice("\x1bc");
    try std.testing.expectEqual(.reset, h.nextSurfaceMessage().?.program_status);
    try std.testing.expectEqual(.remove, h.nextSurfaceMessage().?.progress_report.state);
    try std.testing.expect(h.nextSurfaceMessage() == null);
    h.stream.nextSlice("\x1b]9;4;1;60\x1b\\");
    try std.testing.expectEqual(@as(?u8, 60), h.nextSurfaceMessage().?.progress_report.progress);

    // Nothing a program reported was written back to it.
    try std.testing.expect(popProgramStatusTestWrite(&h.termio_mailbox) == null);
}

test "OSC 22 with an empty shape gives the pointer back" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{ .seen_title = false });
    defer h.deinit(alloc);

    const S = struct {
        fn nextShape(queue: anytype) ?terminal.MouseShape {
            while (queue.pop(std.testing.io)) |message| switch (message.surface_message.message) {
                .set_mouse_shape => |shape| return shape,
                else => {},
            };
            return null;
        }
    };

    // Without mouse tracking the pointer goes back to the text shape.
    h.stream.nextSlice("\x1b]22;crosshair\x1b\\");
    try std.testing.expectEqual(@as(?terminal.MouseShape, .crosshair), S.nextShape(h.app_queue));
    h.stream.nextSlice("\x1b]22;\x1b\\");
    try std.testing.expectEqual(@as(?terminal.MouseShape, .text), S.nextShape(h.app_queue));

    // While a program tracks the mouse it goes back to the shape that
    // turning tracking on set.
    h.stream.nextSlice("\x1b[?1000h");
    try std.testing.expectEqual(@as(?terminal.MouseShape, .default), S.nextShape(h.app_queue));
    h.stream.nextSlice("\x1b]22;crosshair\x1b\\");
    try std.testing.expectEqual(@as(?terminal.MouseShape, .crosshair), S.nextShape(h.app_queue));
    h.stream.nextSlice("\x1b]22;\x1b\\");
    try std.testing.expectEqual(@as(?terminal.MouseShape, .default), S.nextShape(h.app_queue));
    try std.testing.expect(S.nextShape(h.app_queue) == null);
}

test "DECRQM answers a mode past 15 bits as not recognized" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // Cut to 15 bits, these would read wraparound (7) and insert (4).
    h.stream.nextSlice("\x1b[?32775$p");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?32775;0$y");
    h.stream.nextSlice("\x1b[4h\x1b[32772$p");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[32772;0$y");
    h.stream.nextSlice("\x1b[4$p");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[4;1$y");
}

test "DECXCPR reports the cursor position with page 1" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b[5;3H\x1b[?6n");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?5;3;1R");

    // In origin mode the position is relative to the scrolling region.
    h.stream.nextSlice("\x1b[5;20r\x1b[?6h\x1b[3;5H\x1b[?6n");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?3;5;1R");
}

test "DECRQSS SGR reports the underline style and overline" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b[4:3;53m\x1bP$qm\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1bP1$r0;4:3;53m\x1b\\");

    // Every attribute and two direct colors still fit the reply buffer.
    h.stream.nextSlice("\x1b[0;1;2;3;4:5;53;5;7;8;9;38:2::255:255:255;48:2::255:255:255m\x1bP$qm\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1bP1$r0;1;2;3;4:5;53;5;7;8;9;38:2::255:255:255;48:2::255:255:255m\x1b\\");
}

test "DECSTR restores the configured cursor style and keeps the screen" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("hello\x1b[4h\x1b[?6h\x1b[6 q\x1b[3;4H\x1b[!p");
    try std.testing.expect(!h.term.modes.get(.insert));
    try std.testing.expect(!h.term.modes.get(.origin));
    try std.testing.expectEqual(terminal.CursorStyle.block, h.term.screens.active.cursor.cursor_style);
    try std.testing.expect(h.term.modes.get(.cursor_blinking));
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 3), h.term.screens.active.cursor.x);
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 2), h.term.screens.active.cursor.y);

    const str = try h.term.plainString(alloc);
    defer alloc.free(str);
    try std.testing.expectEqualStrings("hello", str);
}

test "CHA, VPA, HPR and VPR stay relative to the margins in origin mode" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // Margins rows 3-8 and columns 4-9, origin mode, cursor at 2;2 in
    // the region (absolute row 3, column 4, both 0-based).
    h.stream.nextSlice("\x1b[?69h\x1b[3;8r\x1b[4;9s\x1b[?6h\x1b[2;2H");
    const cursor = &h.term.screens.active.cursor;

    h.stream.nextSlice("\x1b[1G");
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 3), cursor.x);
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 3), cursor.y);

    h.stream.nextSlice("\x1b[1d");
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 3), cursor.x);
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 2), cursor.y);

    h.stream.nextSlice("\x1b[2a\x1b[2e");
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 5), cursor.x);
    try std.testing.expectEqual(@as(terminal.size.CellCountInt, 4), cursor.y);
}

test "CSI 19 t asks for the size in characters" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b[19t");
    const message = switch (h.termio_mailbox) {
        .spsc => |*value| value.queue.pop(std.testing.io) orelse return error.NoTermioMessage,
    };
    try std.testing.expectEqual(termio.Message.SizeReport.csi_19_t, message.size_report);
}

test "a cancelled or aborted Kitty graphics APC runs nothing" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;

    // CAN and SUB cancel the APC, and CSI (0x9B) aborts it.
    for ([_][]const u8{ "\x18", "\x1a", "\x9b" }) |ending| {
        h.stream.nextSlice("\x1b_Ga=t,f=24,s=1,v=1,i=7,q=2;AAAA");
        h.stream.nextSlice(ending);
        try std.testing.expect(storage.imageById(7) == null);
    }

    // The same command ended by ST stores the image.
    h.stream.nextSlice("\x1b_Ga=t,f=24,s=1,v=1,i=7,q=2;AAAA\x1b\\");
    try std.testing.expect(storage.imageById(7) != null);
}

test "glyph APC gets no reply from the app stream handler" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // A well-formed glyph query would elicit a reply if dispatched.
    h.stream.nextSlice("\x1b_25a1;q;cp=E0A0\x1b\\");
    try std.testing.expect(h.termio_mailbox.spsc.queue.pop(std.testing.io) == null);

    // A supported request still reaches the same reply queue.
    h.stream.nextSlice("\x1b[?6n");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?1;1;1R");
}

/// Fails the test when the handler queued a termio message.
fn expectNoTermioMessage(h: *TestStream) !void {
    const message = h.termio_mailbox.spsc.queue.pop(std.testing.io) orelse return;
    message.deinit();
    return error.UnexpectedTermioMessage;
}

/// Drops every queued termio message.
fn dropTermioMessages(h: *TestStream) void {
    while (h.termio_mailbox.spsc.queue.pop(std.testing.io)) |message| message.deinit();
}

// The VISGATE tests are §3.6's rows for mode 2033 and `CSI ? 998 n` while
// `StreamHandler.report_visibility_available` is off. Each fails with it on.

test "VISGATE: a set or reset of mode 2033 is ignored, and the set sends no report" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // A set leaves the mode off and queues no report (upstream's set sends
    // one at once, forced).
    h.stream.nextSlice("\x1b[?2033h");
    try std.testing.expect(!h.term.modes.get(.report_visibility));
    try expectNoTermioMessage(&h);

    // A reset leaves the mode as it found it, shown on a set mode, which the
    // stream cannot make while 2033 is unavailable.
    h.term.modes.set(.report_visibility, true);
    h.stream.nextSlice("\x1b[?2033l");
    try std.testing.expect(h.term.modes.get(.report_visibility));
    try expectNoTermioMessage(&h);
}

test "VISGATE: DECRQM 2033 is answered as not recognized" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b[?2033$p");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?2033;0$y");

    // Also after a set, which is ignored.
    h.stream.nextSlice("\x1b[?2033h");
    dropTermioMessages(&h);
    h.stream.nextSlice("\x1b[?2033$p");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?2033;0$y");

    // Another mode is still answered from its state.
    h.stream.nextSlice("\x1b[?2004$p");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?2004;2$y");
}

test "VISGATE: an occlusion change after CSI ? 2033 h sends nothing" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    // What the set itself sends is the first VISGATE test's.
    h.stream.nextSlice("\x1b[?2033h");
    dropTermioMessages(&h);

    var buf: [terminal.device_status.max_visibility_report_encode_size]u8 = undefined;
    for ([_]bool{ false, true }) |visible| {
        // What Surface.occlusionCallback asks of the IO thread, under the
        // renderer state mutex: no report to queue.
        const report = termio.Termio.occlusionReport(&h.term, visible);
        try std.testing.expect(report == null);
        // The change is still recorded for synchronous queries.
        try std.testing.expectEqual(visible, h.term.flags.visible);
        // And the IO thread writes no bytes for it.
        try std.testing.expect(try termio.Termio.visibilityReportBytes(&h.term, visible, false, &buf) == null);
    }
}

test "VISGATE: CSI ? 998 n is dropped" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try h.init(alloc, .{});
    defer h.deinit(alloc);

    h.stream.nextSlice("\x1b[?998n");
    try expectNoTermioMessage(&h);

    // Also after a set of 2033, which is ignored.
    h.stream.nextSlice("\x1b[?2033h");
    dropTermioMessages(&h);
    h.stream.nextSlice("\x1b[?998n");
    try expectNoTermioMessage(&h);

    // A supported query still reaches the same reply queue.
    h.stream.nextSlice("\x1b[?6n");
    try expectIssue149Write(&h.termio_mailbox, "\x1b[?1;1;1R");
}

/// The pixels of `kittyTestImage`: red, white and blue, RGB.
const kitty_test_pixels = [_]u8{ 255, 0, 0, 255, 255, 255, 0, 0, 255 };

/// Transmits a 3x1 RGB image with ID `id`, quietly.
fn kittyTestImage(h: *TestStream, id: u32) !void {
    var buf: [64]u8 = undefined;
    h.stream.nextSlice(try std.fmt.bufPrint(&buf, "\x1b_Ga=t,f=24,s=3,v=1,i={},q=2;/wAA////AAD/\x1b\\", .{id}));
    const img = h.term.screens.active.kitty_images.imageById(id) orelse return error.KittyTestImageMissing;
    try std.testing.expectEqualSlices(u8, &kitty_test_pixels, img.data.bytes().?);
}

/// Expects image `id` as `kittyTestImage` made it: one frame with its
/// pixels, no animation state, and no chunked load in the storage.
fn expectKittyTestImageKept(h: *TestStream, id: u32) !void {
    const storage = &h.term.screens.active.kitty_images;
    const img = storage.imageById(id) orelse return error.KittyTestImageMissing;
    try std.testing.expect(img.animation == null);
    try std.testing.expect(img.frameData(2) == null);
    try std.testing.expectEqualSlices(u8, &kitty_test_pixels, img.data.bytes().?);
    try std.testing.expect(storage.loading == null);
}

/// A graphics API whose textures need no cleanup, for the renderer's image
/// state in a test.
const KittyTestImages = @import("../renderer/image.zig").ForAPI(struct {
    pub const Texture = struct {
        pub fn deinit(self: @This()) void {
            _ = self;
        }
    };
});

/// Expects the renderer to draw a placement of image `id`.
fn expectKittyImageDrawn(h: *TestStream, id: u32) !void {
    const alloc = std.testing.allocator;
    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);
    try render_state.update(alloc, &h.term);
    var images: KittyTestImages.State = .empty;
    defer images.deinit(alloc);
    try images.kittyUpdate(alloc, &h.term, &render_state);
    for (images.kitty_placements.items) |p| switch (p.image_id) {
        .kitty => |drawn| if (drawn == id) return,
        else => {},
    };
    return error.KittyImageNotDrawn;
}

/// Opens a TestStream whose terminal has pixel metrics, as the renderer's
/// placements need.
fn initKittyTestStream(h: *TestStream, alloc: Allocator) !void {
    try h.init(alloc, .{});
    h.term.width_px = 800;
    h.term.height_px = 480;
}

test "KITTYANIM: PNG banner plays and repaints without output, then exhausts its loop budget" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    // One opaque red pixel, then one opaque blue pixel, as PNGs. As in
    // an animated MOTD, transmit first, place once and start quietly.
    h.stream.nextSlice("\x1b_Ga=t,i=1,f=100,q=2;iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==\x1b\\" ++
        "\x1b_Ga=f,i=1,f=100,z=40,q=2;iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==\x1b\\" ++
        "\x1b_Ga=p,i=1,p=7,q=2\x1b\\");
    try expectNoTermioMessage(&h);
    try testing.expectEqual(@as(usize, 8), storage.total_bytes);

    var sim: @import("../renderer/pacer_sim.zig") = .{ .kitty_terminal = &h.term };
    var pacer: renderer.Pacer = .init(sim.clock());
    sim.start();
    try sim.run(&pacer, 250);
    try testing.expect(!sim.pending(.animation));

    var render_state: terminal.RenderState = .empty;
    defer render_state.deinit(alloc);
    var images: KittyTestImages.State = .empty;
    defer images.deinit(alloc);
    try render_state.update(alloc, &h.term);
    try images.kittyUpdate(alloc, &h.term, &render_state);
    const first = images.images.get(.{ .kitty = 1 }) orelse return error.KittyImageNotDrawn;
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, first.image.pending.dataSlice());

    // A control-only read must wake the renderer, even on a clean grid.
    const dirty = @import("../terminal/render_dirty.zig");
    const drawn = dirty.Undirtied.init(&h.term);
    try testing.expect(!dirty.needsFrame(&h.term, drawn));
    h.stream.nextSlice("\x1b_Ga=a,i=1,r=1,z=200,s=3,v=2,q=2\x1b\\");
    try expectNoTermioMessage(&h);
    try testing.expect(dirty.needsFrame(&h.term, drawn));
    sim.output(.{});
    try sim.run(&pacer, 0);
    const start = sim.now_ns;
    try testing.expectEqual(start + 200 * std.time.ns_per_ms, sim.dueNs(.animation).?);
    const before = sim.presents().len;
    try sim.run(&pacer, 199);
    try testing.expectEqual(before, sim.presents().len);
    try testing.expect(!sim.pending(.followup));
    try sim.run(&pacer, 20);
    try testing.expectEqual(before + 1, sim.presents().len);
    const repaint = sim.presents()[before];
    try testing.expectEqual(renderer.Pacer.Trigger{ .due = .animation }, repaint.trigger);
    try testing.expect(repaint.update);
    try render_state.update(alloc, &h.term);
    try testing.expect(images.kittyRequiresUpdate(&h.term, &render_state));
    try images.kittyUpdate(alloc, &h.term, &render_state);
    const next = images.images.get(.{ .kitty = 1 }) orelse return error.KittyImageNotDrawn;
    try testing.expect(next.generation > first.generation);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, next.image.pending.dataSlice());
    try sim.run(&pacer, 500);
    try testing.expect(!sim.pending(.animation) and !sim.pending(.followup));
    try testing.expectEqual(@as(u32, 1), storage.imageById(1).?.animation.?.current_index);
}

/// Start a looping pair of 1x1 frames with a 50 ms gap each.
fn kittyTestLoop(h: *TestStream) !void {
    h.stream.nextSlice("\x1b_Ga=T,i=1,f=24,s=1,v=1,q=2;/wAA\x1b\\" ++
        "\x1b_Ga=f,i=1,f=24,s=1,v=1,z=50,q=2;AAD/\x1b\\" ++
        "\x1b_Ga=a,i=1,r=1,z=50,s=3,v=1\x1b\\");
    try expectNoTermioMessage(h);
}

test "KITTYANIM: a banner in history stops scheduling until it scrolls back" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestLoop(&h);
    var sim: @import("../renderer/pacer_sim.zig") = .{ .kitty_terminal = &h.term };
    var pacer: renderer.Pacer = .init(sim.clock());
    sim.start();
    try sim.run(&pacer, 0);
    try testing.expect(sim.pending(.animation));
    for (0..30) |_| h.stream.nextSlice("\r\n");
    try testing.expectEqual(1, h.term.screens.active.kitty_images.imageById(1).?.metadata.placement_count);
    sim.output(.{});
    try sim.run(&pacer, 300);
    try testing.expect(!sim.pending(.animation));
    const idle = sim.presents().len;
    try sim.run(&pacer, 300);
    try testing.expectEqual(idle, sim.presents().len);

    // A slower visible image must not inherit the hidden banner's gap.
    h.stream.nextSlice("\x1b_Ga=T,i=2,f=24,s=1,v=1,q=2;/wAA\x1b\\" ++
        "\x1b_Ga=f,i=2,f=24,s=1,v=1,z=500,q=2;AAD/\x1b\\" ++
        "\x1b_Ga=a,i=2,r=1,z=500,s=3,v=1\x1b\\");
    sim.output(.{});
    try sim.run(&pacer, 0);
    try testing.expectEqual(sim.now_ns / std.time.ns_per_ms + 500, pacer.kitty_due_ms orelse return error.MissingAnimation);
    h.term.scrollViewport(.top);
    sim.expose();
    try sim.run(&pacer, 0);
    const resumed = sim.presents().len;
    try sim.run(&pacer, 150);
    try testing.expect(sim.presents().len > resumed);
    try testing.expect(sim.pending(.animation));
}

test "KITTYANIM: a full app mailbox cannot lose the last quiet frame" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestLoop(&h);
    h.stream.nextSlice("\x1b_Ga=a,i=1,s=3,v=2\x1b\\");
    const anim = h.term.screens.active.kitty_images.imageById(1).?.animation.?;
    var sim: @import("../renderer/pacer_sim.zig") = .{ .kitty_terminal = &h.term, .saver = true };
    var pacer: renderer.Pacer = .init(sim.clock());
    sim.start();
    try sim.run(&pacer, 0);
    sim.fail_present = true;
    try sim.run(&pacer, 250);
    try testing.expectEqual(1, anim.current_index);
    try testing.expectEqual(1, anim.current_loop);
    try testing.expectEqual(1, sim.presents().len);
    try testing.expect(!sim.pending(.animation));
    try testing.expect(sim.pending(.followup));
    try testing.expect(!sim.reserved);
    sim.fail_present = false;
    try sim.run(&pacer, 250);
    try testing.expectEqual(2, sim.presents().len);
    try testing.expect(!pacer.repaint_owed and !pacer.update_owed);
    try testing.expect(!sim.pending(.followup) and !sim.pending(.animation));
}

test "KITTYANIM: a failed snapshot after a tick retries at the pane cadence without output" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestLoop(&h);
    const anim = h.term.screens.active.kitty_images.imageById(1).?.animation.?;
    var sim: @import("../renderer/pacer_sim.zig") = .{ .kitty_terminal = &h.term, .saver = true };
    var pacer: renderer.Pacer = .init(sim.clock());
    sim.start();
    try sim.run(&pacer, 0);
    try testing.expectEqual(1, sim.presents().len);
    try testing.expect(!sim.pending(.followup));
    sim.fail_update = true;
    sim.advanceTo(sim.runsAtNs(.animation) orelse return error.MissingAnimation);
    try sim.run(&pacer, 0);
    try testing.expectEqual(1, anim.current_index);
    try testing.expect(pacer.update_owed);
    try testing.expect(!sim.reserved);
    try testing.expect(!sim.pending(.animation));
    // A persistent failure retries once per saver interval, with no
    // new output, paint completion, shader or blink to drive it.
    for (0..3) |i| {
        const due = sim.dueNs(.followup) orelse return error.MissingRetry;
        try testing.expectEqual(sim.now_ns / std.time.ns_per_ms + 34, due / std.time.ns_per_ms);
        sim.advanceTo(sim.runsAtNs(.followup).?);
        try sim.run(&pacer, 0);
        try testing.expectEqual(i + 1, sim.followup_updates);
        try testing.expectEqual(1, sim.presents().len);
    }
    sim.fail_update = false;
    sim.advanceTo(sim.runsAtNs(.followup) orelse return error.MissingRetry);
    try sim.run(&pacer, 0);
    try testing.expect(!pacer.update_owed);
    try testing.expect(!sim.pending(.followup));
    try testing.expectEqual(2, sim.presents().len);
    try testing.expectEqual(renderer.Pacer.Trigger{ .due = .followup }, sim.presents()[1].trigger);
    const current = anim.current_index;
    sim.advanceTo(sim.runsAtNs(.animation) orelse return error.MissingAnimation);
    try sim.run(&pacer, 0);
    try testing.expect(anim.current_index != current);
    try testing.expectEqual(3, sim.presents().len);
}

test "KITTYANIM: an update failure on the last shader tick still gets a retry" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestLoop(&h);
    var sim: @import("../renderer/pacer_sim.zig") = .{
        .kitty_terminal = &h.term,
        .shader = .always,
        .saver = true,
    };
    var pacer: renderer.Pacer = .init(sim.clock());
    sim.start();
    try sim.run(&pacer, 49);
    // The UI found no shader pipelines. The next tick is also due
    // to advance Kitty, and discovers the change after the update.
    sim.shader = null;
    sim.fail_update = true;
    sim.advanceTo(sim.runsAtNs(.animation).?);
    try sim.run(&pacer, 0);
    try testing.expect(pacer.update_owed);
    try testing.expect(!sim.pending(.animation));
    sim.fail_update = false;
    sim.advanceTo(sim.runsAtNs(.followup) orelse return error.MissingRetry);
    try sim.run(&pacer, 0);
    try testing.expect(!pacer.update_owed);
    try testing.expectEqual(3, sim.presents().len);
    try testing.expect(sim.pending(.animation));
}

test "KITTYANIM: changing a gap can shorten a deadline without drawing at a stale one" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestLoop(&h);
    h.stream.nextSlice("\x1b_Ga=a,i=1,r=1,z=500\x1b\\");
    var sim: @import("../renderer/pacer_sim.zig") = .{ .kitty_terminal = &h.term };
    var pacer: renderer.Pacer = .init(sim.clock());
    const start = sim.now_ns;
    sim.start();
    try sim.run(&pacer, 50);
    try testing.expectEqual(start + 500 * std.time.ns_per_ms, sim.dueNs(.animation).?);

    // The gap is relative to when the frame was shown, even if changed later.
    h.stream.nextSlice("\x1b_Ga=a,i=1,r=1,z=200\x1b\\");
    sim.output(.{});
    try sim.run(&pacer, 50);
    try testing.expectEqual(start + 200 * std.time.ns_per_ms, sim.dueNs(.animation).?);
    h.stream.nextSlice("\x1b_Ga=a,i=1,r=1,z=400\x1b\\");
    sim.output(.{});
    try sim.run(&pacer, 0);
    const before = sim.presents().len;
    try sim.run(&pacer, 130);
    try testing.expectEqual(before, sim.presents().len);
    try testing.expectEqual(start + 400 * std.time.ns_per_ms, sim.dueNs(.animation).?);
    try sim.run(&pacer, 200);
    try testing.expectEqual(before + 1, sim.presents().len);
    try testing.expectEqual(@as(u32, 1), h.term.screens.active.kitty_images.imageById(1).?.animation.?.current_index);
}

test "KITTYANIM: hidden, held and stopped frames do not repaint, showing and ESU resume playback" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestLoop(&h);
    const img = h.term.screens.active.kitty_images.images.getPtr(1).?;
    var sim: @import("../renderer/pacer_sim.zig") = .{ .kitty_terminal = &h.term };
    var pacer: renderer.Pacer = .init(sim.clock());
    sim.start();
    try sim.run(&pacer, 0);
    try testing.expect(sim.pending(.animation));
    sim.send(.{ .visible = false });
    try sim.run(&pacer, 300);
    try testing.expect(!sim.pending(.animation));
    try testing.expectEqual(@as(usize, 1), sim.presents().len);
    try testing.expectEqual(@as(u32, 0), img.animation.?.current_index);
    sim.send(.{ .visible = true });
    try sim.run(&pacer, 0);
    try testing.expectEqual(@as(u32, 1), img.animation.?.current_index);

    // A synchronized-output hold begins without any visible output.
    sim.output(.{ .bsu = true, .work = false });
    const held = sim.presents().len;
    try sim.run(&pacer, 200);
    try testing.expectEqual(held, sim.presents().len);
    try testing.expectEqual(@as(u32, 1), img.animation.?.current_index);
    sim.output(.{ .esu = true, .work = false });
    try sim.run(&pacer, 30);
    try testing.expectEqual(@as(u32, 0), img.animation.?.current_index);
    try testing.expect(sim.pending(.animation));

    h.stream.nextSlice("\x1b_Ga=a,i=1,s=1\x1b\\");
    sim.output(.{});
    try sim.run(&pacer, 0);
    const stopped = sim.presents().len;
    try sim.run(&pacer, 300);
    try testing.expectEqual(stopped, sim.presents().len);
    try testing.expect(!sim.pending(.animation) and !sim.pending(.followup));
}

test "KITTYANIM: shader ticks share the paced slot, a queued paint owns the retry" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestLoop(&h);
    const img = h.term.screens.active.kitty_images.images.getPtr(1).?;
    var sim: @import("../renderer/pacer_sim.zig") = .{
        .kitty_terminal = &h.term,
        .shader = .always,
        .saver = true,
    };
    var pacer: renderer.Pacer = .init(sim.clock());
    sim.start();
    try sim.run(&pacer, 49);
    try testing.expectEqual(@as(usize, 2), sim.presents().len);
    try testing.expect(!sim.presents()[1].update);
    try sim.run(&pacer, 34);
    try testing.expectEqual(@as(usize, 3), sim.presents().len);
    try testing.expect(sim.presents()[2].update);
    try testing.expectEqual(@as(u32, 1), img.animation.?.current_index);

    sim.saver = false;
    sim.holdPaint();
    sim.send(.{ .config = .{ .shader = .false, .pacing = sim.config } });
    try sim.run(&pacer, 300);
    try testing.expect(!sim.pending(.animation));
    try testing.expectEqual(@as(u32, 1), img.animation.?.current_index);
    sim.releasePaint();
    try sim.run(&pacer, 0);
    try testing.expectEqual(@as(u32, 0), img.animation.?.current_index);
    try testing.expect(sim.pending(.animation));
    h.stream.nextSlice("\x1b_Ga=d,d=I,i=1\x1b\\");
    sim.output(.{});
    try sim.run(&pacer, 250);
    try testing.expect(!sim.pending(.animation) and !sim.pending(.followup));
}

test "KITTYANIM: control and compose use frame numbers, report errors and respect quiet" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    try kittyTestImage(&h, 1);
    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=1,v=1;AP8A\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=2;OK\x1b\\");
    h.stream.nextSlice("\x1b_Ga=a,i=1,c=2,s=1\x1b\\");
    try expectNoTermioMessage(&h);
    const img = storage.images.getPtr(1).?;
    try std.testing.expectEqual(@as(u32, 1), img.animation.?.current_index);
    const generation = img.generation;
    h.stream.nextSlice("\x1b_Ga=c,i=1,r=1,c=2,x=2,w=1,h=1\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1;OK\x1b\\");
    try std.testing.expect(img.generation > generation);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255, 0, 0, 0, 0, 255, 0, 0, 255 }, img.frameData(2).?);
    h.stream.nextSlice("\x1b_Ga=c,i=1,r=9,c=1,q=1\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1;ENOENT: source frame not found\x1b\\");
    h.stream.nextSlice("\x1b_Ga=c,i=1,r=9,c=1,q=2\x1b\\");
    h.stream.nextSlice("\x1b_Ga=a,i=9,q=2\x1b\\");
    try expectNoTermioMessage(&h);
    h.stream.nextSlice("\x1b_Ga=a,i=9,q=1\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=9;ENOENT: image not found\x1b\\");
}

test "KITTYANIM: decode errors identify the requested frame even across chunks" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestImage(&h, 1);
    const reply = "\x1b_Gi=1,r=1;ENODATA: insufficient data\x1b\\";
    h.stream.nextSlice("\x1b_Ga=f,i=1,r=1,f=24,s=3,v=1;/wAA\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, reply);
    h.stream.nextSlice("\x1b_Ga=f,i=1,r=1,f=24,s=3,v=1,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(&h);
    h.stream.nextSlice("\x1b_Gm=0;////\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, reply);
}

test "KITTYANIM: frame continuations inherit quiet and survive a playback tick" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    try kittyTestImage(&h, 1);
    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=3,v=1,q=2,m=1;/wAA\x1b\\" ++
        "\x1b_Ga=f,m=1;AAD/\x1b\\\x1b_Gm=0;AP8A\x1b\\" ++
        "\x1b_Ga=p,i=1,q=2\x1b\\\x1b_Ga=a,i=1,r=1,z=10,s=3\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expectEqual(@as(?u64, 10), storage.animationTick(std.testing.io, 100));
    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=3,v=1,m=1;/wAA\x1b\\");
    try std.testing.expect(storage.loading.?.frame != null);
    try expectNoTermioMessage(&h);
    try std.testing.expectEqual(@as(?u64, 40), storage.animationTick(std.testing.io, 110));
    h.stream.nextSlice("\x1b_Ga=f,m=1;AAD/\x1b\\");
    try expectNoTermioMessage(&h);
    h.stream.nextSlice("\x1b_Gm=0;AP8A\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=3;OK\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading == null);
    try std.testing.expectEqual(@as(usize, 1), storage.images.count());
    const img = storage.imageById(1).?;
    try std.testing.expectEqualSlices(u8, img.frameData(2).?, img.frameData(3).?);

    // Removing the displayed middle frame promotes the following frame
    // into its slot. Invalidate the texture even if the bytes match.
    h.stream.nextSlice("\x1b_Ga=d,d=f,i=1,r=2\x1b\\");
    const after = storage.imageById(1).?;
    try std.testing.expectEqual(@as(u32, 1), after.animation.?.current_index);
    try std.testing.expect(after.generation > img.generation);
    try std.testing.expectEqual(@as(usize, 24), storage.total_bytes);
}

test "KITTYANIM: rejected frame consumes its tail without starting a stray image" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=3,v=1,m=1;/wAA\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1;ENOENT: image not found\x1b\\");
    h.stream.nextSlice("\x1b_Gm=1;////\x1b\\");
    try std.testing.expect(storage.loading == null);
    h.stream.nextSlice("\x1b_Gm=0;AAD/\x1b\\");
    try expectNoTermioMessage(&h);
    h.stream.nextSlice("\x1b_Ga=f,i=1,I=2,m=1,q=2;AAAA\x1b\\\x1b_Ga=f,m=1;AAAA\x1b\\\x1b_Gm=0;AAAA\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expectEqual(@as(usize, 0), storage.images.count());
    try expectKittyStaticLoad(&h);
}

test "KITTYANIM: a rejected frame's tail can finish on the other screen" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const primary = &h.term.screens.active.kitty_images;
    h.stream.nextSlice("\x1b_Ga=f,i=9,f=24,s=3,v=1,m=1,q=2;/wAA\x1b\\");
    h.stream.nextSlice("\x1b[?1049h\x1b_Gm=1;////\x1b\\");
    try testing.expectEqual(.alternate, h.term.screens.active_key);
    try testing.expect(h.term.screens.active.kitty_images.loading == null);
    h.stream.nextSlice("\x1b_Gm=0;AAD/\x1b\\\x1b[?1049l");
    try testing.expectEqual(.primary, h.term.screens.active_key);
    try testing.expect(!primary.discarding_frame);
    try expectKittyStaticLoad(&h);

    // A delete on the other screen also cancels the rejected upload.
    h.stream.nextSlice("\x1b[?1049h\x1b_Ga=f,i=9,m=1,q=2;/wAA\x1b\\");
    const alternate = &h.term.screens.active.kitty_images;
    try testing.expect(alternate.discarding_frame);
    h.stream.nextSlice("\x1b[?1049l\x1b_Ga=d,d=I,i=2\x1b\\");
    try testing.expect(!alternate.discarding_frame);
    try expectKittyStaticLoad(&h);
}

test "KITTYANIM: fully clipped frame edits keep RGB storage and still change the gap" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    storage.total_limit = 6;
    h.stream.nextSlice("\x1b_Ga=t,f=24,s=1,v=1,i=1,q=2;/wAA\x1b\\" ++
        "\x1b_Ga=t,f=24,s=1,v=1,i=2,q=2;////\x1b\\");
    h.stream.nextSlice("\x1b_Ga=f,i=1,r=1,f=24,s=1,v=1,x=1;AP8A\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=1;OK\x1b\\");
    try testing.expect(storage.imageById(2) != null);
    try testing.expect(storage.imageById(1).?.animation == null);
    h.stream.nextSlice("\x1b_Ga=f,i=1,r=1,f=24,s=1,v=1,y=1,z=67;AP8A\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=1;OK\x1b\\");
    const img = storage.imageById(1).?;
    try testing.expectEqual(67, img.animation.?.gapAt(0));
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, img.data.bytes().?);
    try testing.expectEqual(6, storage.total_bytes);
    try testing.expect(storage.imageById(2) != null);
}

test "KITTYANIM: an impossible append preserves the animation and every other image" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    storage.total_limit = 20;
    const append = "\x1b_Ga=f,i=1,f=24,s=1,v=1;AP8A\x1b\\";
    h.stream.nextSlice("\x1b_Ga=t,f=32,s=2,v=1,i=1,q=2;//////////8=\x1b\\" ++ append ++
        "\x1b_Ga=T,f=32,s=1,v=1,i=2,q=2;/wAA/w==\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=2;OK\x1b\\");
    try testing.expectEqual(20, storage.total_bytes);
    const generation = storage.generation;
    const pins = h.term.screens.active.pages.countTrackedPins();
    h.stream.nextSlice(append);
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=3;ENOSPC: animation frame storage full\x1b\\");
    try testing.expect(storage.imageById(2) != null);
    try testing.expectEqual(pins, h.term.screens.active.pages.countTrackedPins());
    try testing.expectEqual(1, storage.placements.count());
    try testing.expectEqual(generation, storage.generation);
    try testing.expectEqual(20, storage.total_bytes);
    try testing.expectEqual(2, storage.imageById(1).?.animation.?.frameCount());
}

test "KITTYANIM: rejected RGB append leaves the root untouched" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    storage.total_limit = 23;
    try kittyTestImage(&h, 1);
    const generation = storage.generation;
    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=1,v=1;AP8A\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=2;ENOSPC: animation frame storage full\x1b\\");
    try expectKittyTestImageKept(&h, 1);
    try testing.expectEqual(generation, storage.generation);
    try testing.expectEqual(9, storage.total_bytes);
}

test "KITTYANIM: RGB growth evicts only what the final append, edit or composition needs" {
    const testing = std.testing;
    const alloc = testing.allocator;
    for ([_]struct { cmd: []const u8, reply: []const u8, size: usize }{
        .{ .cmd = "a=f,i=1,f=24,s=1,v=1,c=1;AP8A", .reply = "i=1,r=2;OK", .size = 24 },
        .{ .cmd = "a=f,i=1,f=24,s=1,v=1,r=1;AP8A", .reply = "i=1,r=1;OK", .size = 12 },
        .{ .cmd = "a=c,i=1,r=1,c=1,x=2,w=1,h=1", .reply = "i=1;OK", .size = 12 },
    }) |case| {
        var h: TestStream = undefined;
        try initKittyTestStream(&h, alloc);
        defer h.deinit(alloc);
        const storage = &h.term.screens.active.kitty_images;
        storage.total_limit = case.size + 3;
        // Fill the quota exactly. Evicting image 2 alone makes room.
        try kittyTestImage(&h, 1);
        if (case.size == 24) {
            h.stream.nextSlice("\x1b_Ga=t,f=24,s=5,v=1,i=2,q=2;////////////////////\x1b\\");
        } else {
            h.stream.nextSlice("\x1b_Ga=t,f=24,s=1,v=1,i=2,q=2;////\x1b\\");
        }
        h.stream.nextSlice("\x1b_Ga=t,f=24,s=1,v=1,i=3,q=2;////\x1b\\");
        try testing.expectEqual(storage.total_limit, storage.total_bytes);
        h.stream.nextSlice("\x1b_G");
        h.stream.nextSlice(case.cmd);
        h.stream.nextSlice("\x1b\\");
        var buf: [48]u8 = undefined;
        try expectIssue149Write(&h.termio_mailbox, try std.fmt.bufPrint(&buf, "\x1b_G{s}\x1b\\", .{case.reply}));
        try testing.expect(storage.imageById(2) == null);
        try testing.expect(storage.imageById(3) != null);
        try testing.expectEqual(case.size, storage.imageById(1).?.storageSize());
        try testing.expectEqual(storage.total_limit, storage.total_bytes);
        h.stream.nextSlice("\x1b_Ga=d,d=I,i=1\x1b\\");
        try testing.expectEqual(3, storage.total_bytes);
    }
}

test "KITTYANIM: RGBA expansion and each full canvas respect image-storage-limit" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    storage.total_limit = 9;
    try kittyTestImage(&h, 1);
    h.stream.nextSlice("\x1b_Ga=c,i=1,r=1,c=1,x=2,w=1,h=1\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1;ENOSPC: animation frame storage full\x1b\\");
    try expectKittyTestImageKept(&h, 1);
    try std.testing.expectEqual(@as(usize, 9), storage.total_bytes);

    storage.total_limit = 24;
    const frame = "\x1b_Ga=f,i=1,f=24,s=1,v=1;AP8A\x1b\\";
    h.stream.nextSlice(frame);
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=2;OK\x1b\\");
    for (0..3) |_| {
        h.stream.nextSlice(frame);
        try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=3;ENOSPC: animation frame storage full\x1b\\");
        try std.testing.expectEqual(@as(usize, 24), storage.total_bytes);
        try std.testing.expectEqual(@as(u32, 2), storage.imageById(1).?.animation.?.frameCount());
    }
    h.stream.nextSlice("\x1b_Ga=d,d=I,i=1\x1b\\");
    try std.testing.expectEqual(@as(usize, 0), storage.total_bytes);
    try expectNoTermioMessage(&h);
}

test "KITTYANIM: a static three-chunk a=T loads and displays as upstream's" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;

    // After a chunked a=f ends, the next chunks are a load of their own.
    try kittyTestImage(&h, 1);
    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=3,v=1,m=1,q=2;/wAA\x1b\\");
    h.stream.nextSlice("\x1b_Gm=1;AAD/\x1b\\");
    h.stream.nextSlice("\x1b_Gm=0;AP8A\x1b\\");
    try expectNoTermioMessage(&h);

    h.stream.nextSlice("\x1b_Ga=T,f=24,s=3,v=1,i=2,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading != null);
    h.stream.nextSlice("\x1b_Gm=1;////\x1b\\");
    try expectNoTermioMessage(&h);
    h.stream.nextSlice("\x1b_Gm=0;AAD/\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=2;OK\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading == null);

    const img = storage.imageById(2) orelse return error.KittyTestImageMissing;
    try std.testing.expectEqualSlices(u8, &kitty_test_pixels, img.data.bytes().?);
    try expectKittyImageDrawn(&h, 2);
}

/// Writes `data` to a file in `dir` and returns the file's absolute path,
/// base64 encoded, as a file (t=f) transmission's payload. The caller owns
/// the returned memory. (graphics_exec.zig's `testFilePayload`.)
fn kittyFilePayload(alloc: Allocator, dir: std.Io.Dir, data: []const u8) ![]u8 {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "image.data", .data = data });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPathFile(io, "image.data", &path_buf);
    const encoder = std.base64.standard.Encoder;
    const result = try alloc.alloc(u8, encoder.calcSize(len));
    _ = encoder.encode(result, path_buf[0..len]);
    return result;
}

test "KITTYANIM: a t=f command abandons a chunked a=f load and runs" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    try kittyTestImage(&h, 1);

    storage.image_limits.file = true;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const payload = try kittyFilePayload(alloc, tmp_dir.dir, &.{ 1, 2, 3 });
    defer alloc.free(payload);

    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=3,v=1,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading.?.frame != null);

    // A file transmission can't be a chunk: it abandons the load and runs.
    const file_cmd = try std.fmt.allocPrint(alloc, "\x1b_Ga=t,t=f,f=24,s=1,v=1,i=2;{s}\x1b\\", .{payload});
    defer alloc.free(file_cmd);
    h.stream.nextSlice(file_cmd);
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=2;OK\x1b\\");
    const from_file = storage.imageById(2) orelse return error.KittyTestImageMissing;
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, from_file.data.bytes().?);

    // A direct transmit is a command of its own again.
    h.stream.nextSlice("\x1b_Ga=t,f=24,s=1,v=1,i=3;AAD/\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=3;OK\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.imageById(3) != null);
    try expectKittyTestImageKept(&h, 1);
}

/// Sends a static three-chunk a=T for image 2 with `kittyTestImage`'s pixels
/// and expects it loaded, answered on its last chunk, and drawn.
fn expectKittyStaticLoad(h: *TestStream) !void {
    const storage = &h.term.screens.active.kitty_images;
    h.stream.nextSlice("\x1b_Ga=T,f=24,s=3,v=1,i=2,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(h);
    try std.testing.expect(storage.loading != null);
    h.stream.nextSlice("\x1b_Gm=1;////\x1b\\");
    try expectNoTermioMessage(h);
    h.stream.nextSlice("\x1b_Gm=0;AAD/\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=2;OK\x1b\\");
    try expectNoTermioMessage(h);
    try std.testing.expect(storage.loading == null);
    const img = storage.imageById(2) orelse return error.KittyTestImageMissing;
    try std.testing.expectEqualSlices(u8, &kitty_test_pixels, img.data.bytes().?);
    try expectKittyImageDrawn(h, 2);
}

test "KITTYANIM: RIS ends a chunked a=f load, and a static a=T loads after it" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestImage(&h, 1);

    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=3,v=1,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(h.term.screens.active.kitty_images.loading.?.frame != null);

    // RIS rebuilds the image storage, which abandons upstream's load. What it
    // reports itself (the mode 2031 report) is not this test's.
    h.stream.nextSlice("\x1bc");
    dropTermioMessages(&h);
    try std.testing.expect(h.term.screens.active.kitty_images.imageById(1) == null);

    try expectKittyStaticLoad(&h);
}

test "KITTYANIM: the reset binding ends a chunked a=f load, and a static a=T loads after it" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    try kittyTestImage(&h, 1);

    h.stream.nextSlice("\x1b_Ga=f,i=1,f=24,s=3,v=1,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(h.term.screens.active.kitty_images.loading.?.frame != null);

    // What Surface's `reset` binding runs under the renderer state mutex. It
    // keeps the Win32 input mode ConPTY asked for.
    h.term.modes.set(.win32_input, true);
    h.stream.handler.resetFromBinding();
    try expectNoTermioMessage(&h);
    try std.testing.expect(h.term.modes.get(.win32_input));
    try std.testing.expect(h.term.screens.active.kitty_images.imageById(1) == null);

    try expectKittyStaticLoad(&h);
}

test "KITTYANIM: a direct a=f chunk during a static chunked load joins it, as upstream's" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;

    // The middle chunk repeats a=f: upstream's transmitAnimationFrame hands it
    // to transmit, which continues the static load with its data.
    h.stream.nextSlice("\x1b_Ga=T,f=24,s=3,v=1,i=2,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(&h);
    h.stream.nextSlice("\x1b_Ga=f,m=1;////\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading != null);
    h.stream.nextSlice("\x1b_Gm=0;AAD/\x1b\\");
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=2;OK\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading == null);

    const img = storage.imageById(2) orelse return error.KittyTestImageMissing;
    try std.testing.expectEqualSlices(u8, &kitty_test_pixels, img.data.bytes().?);
    try std.testing.expect(img.animation == null);
    try expectKittyImageDrawn(&h, 2);
}

test "KITTYANIM: an a=f with another medium abandons a static chunked load and adds a frame" {
    const alloc = std.testing.allocator;
    var h: TestStream = undefined;
    try initKittyTestStream(&h, alloc);
    defer h.deinit(alloc);
    const storage = &h.term.screens.active.kitty_images;
    try kittyTestImage(&h, 1);

    storage.image_limits.file = true;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const payload = try kittyFilePayload(alloc, tmp_dir.dir, &.{ 1, 2, 3 });
    defer alloc.free(payload);

    h.stream.nextSlice("\x1b_Ga=T,f=24,s=3,v=1,i=2,m=1;/wAA\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading != null);

    // Upstream's execute abandons the load for a file command before it
    // dispatches the a=f.
    const file_cmd = try std.fmt.allocPrint(alloc, "\x1b_Ga=f,t=f,i=1,f=24,s=1,v=1;{s}\x1b\\", .{payload});
    defer alloc.free(file_cmd);
    h.stream.nextSlice(file_cmd);
    try expectIssue149Write(&h.termio_mailbox, "\x1b_Gi=1,r=2;OK\x1b\\");
    try expectNoTermioMessage(&h);
    try std.testing.expect(storage.loading == null);
    try std.testing.expect(storage.imageById(2) == null);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, storage.imageById(1).?.frameData(2).?[0..4]);
}

test "kitty clipboard read: targets-only never consumes a one-time grant" {
    const testing = std.testing;

    var handler: StreamHandler = undefined;
    handler.alloc = testing.allocator;
    handler.kitty_clipboard_grants = .{};
    defer handler.kitty_clipboard_grants.deinit(testing.allocator);
    try handler.kitty_clipboard_grants.grant(testing.allocator, "otp", .read, true);

    // A listing request must not burn the one-time paste password...
    try testing.expect(!handler.kittyClipboardReadGranted("otp", 0));
    // ...so the follow-up data read is still granted, exactly once.
    try testing.expect(handler.kittyClipboardReadGranted("otp", 1));
    try testing.expect(!handler.kittyClipboardReadGranted("otp", 1));
}

test "kitty clipboard write: oversized text replies EFBIG" {
    const testing = std.testing;

    var mailbox = try termio.Mailbox.initSPSC(testing.allocator);
    defer mailbox.deinit(testing.allocator);

    // A fork-side fix to this inherited test (upstream 70f006575, 1B.5):
    // upstream locks the renderer-state mutex with no thread role and leaves
    // `handler.stopping` undefined, which the fork's role layer (a PN4
    // panic) and its stopped-reader check (`messageWriter`) reject. So it
    // runs as the pty reader, which runs the stream handler with the
    // renderer-state mutex held (PLAN.md 2.7 RQ9).
    const role = thread_role.fixture(.reader);
    defer role.exit();

    // The fork's renderer-state mutex is its StateMutex (PLAN.md 2.7). Not
    // `mutex`: the lock inventory would take the queues' `.mutex` locks in
    // this file for this one (test-harnesses.md INVENTORY-NAME-MATCH-01).
    var renderer_mutex: renderer.StateMutex = .{};
    renderer_mutex.lockUncancelable();
    defer renderer_mutex.unlock();

    var renderer_state: renderer.State = .{
        .mutex = &renderer_mutex,
        .terminal = undefined,
    };
    var handler: StreamHandler = undefined;
    handler.alloc = testing.allocator;
    handler.termio_mailbox = &mailbox;
    handler.renderer_state = &renderer_state;
    // The fork's stopped-reader check (messageWriter) reads it; an
    // undefined handler has no default.
    handler.stopping = &never_stopped;
    handler.clipboard_write = .allow;
    handler.clipboard_write_limit = 4;
    handler.kitty_clipboard_write = null;
    defer handler.kittyClipboardWriteAbort();

    const begin: terminal.kitty.clipboard.Metadata = .{
        .op = .write,
        .id = "macos",
    };
    try handler.kittyClipboardWriteBegin(&begin, .st);
    const state = handler.kitty_clipboard_write.?;
    try state.data(
        testing.allocator,
        &.{ .op = .wdata, .mime = "text/plain" },
        "SGVsbA==", // "Hell"
    );
    try testing.expectError(error.TooLarge, state.data(
        testing.allocator,
        &.{ .op = .wdata, .mime = "text/plain" },
        "bw==", // "o"
    ));
    try handler.kittyClipboardWriteFinish(state, .EFBIG, .st);
    try testing.expect(handler.kitty_clipboard_write == null);

    const response = mailbox.spsc.queue.pop(global.io());
    try testing.expect(response != null);
    const msg = response.?;
    defer msg.deinit();
    switch (msg) {
        .write_alloc => |v| try testing.expectEqualStrings(
            "\x1B]5522;type=write:status=EFBIG:id=macos\x1B\\",
            v.data,
        ),
        else => try testing.expect(false),
    }

    // Teardown leaves no transaction that could be committed and
    // forwarded to the macOS clipboard path.
    try testing.expect(mailbox.spsc.queue.pop(global.io()) == null);
}
