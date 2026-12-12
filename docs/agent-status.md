# Coding agents in background tabs

noctty shows what a program in a pane is doing on that pane's tab: working,
blocked on you, done or failed. The program reports it with the
[program status protocol](windows.md#program-status-osc-7501) (OSC 7501).
"Go to Tab Needing Attention" takes you to the tab, the taskbar shows the
active pane's status, and a notification tells you when a tab you are not
looking at needs you.

This page says what Claude Code and Codex need (nothing), what to check when
a tab shows no status, and [what was tested](#what-was-tested). It was tested
with the ConPTY that noctty ships, which noctty uses unless `noctty +version`
says `ConPTY : inbox`. A running noctty can also fall back to the in-box ConPTY
after it starts, when the bundled one fails to create a pseudo console; it then
shows a ConPTY fallback banner and logs a warning, while `noctty +version`,
which creates no pseudo console, still says bundled.

## Claude Code

Nothing to set up. Claude Code 2.1.295 or later asks the terminal whether it
supports the protocol, and then reports working, waiting on you and done by
itself ([Claude Code docs](https://code.claude.com/docs/en/terminal-config#see-session-status-in-your-terminal)).
noctty answers that question. In a terminal that answers, Claude Code also
leaves the status glyph out of the tab title.

If a Claude Code tab shows no status:

- Check the version with `claude --version`; reporting needs 2.1.295 or later.
- Inside tmux, Claude Code asks tmux instead of noctty. Start it outside tmux.
- A background session reports only while you are attached to it, and only
  from 2.1.326. If an attached session still runs an older version after you
  update, restart it with `claude respawn <id>`.
- `CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1` turns the question and the reports
  off. Unset it.
- With Windows' built-in console host (`noctty +version` says
  `ConPTY : inbox`), noctty's answer never reaches Claude Code, so it reports
  nothing.

Don't add hooks that write OSC 7501. Claude Code already reports, so a hook's
report would overwrite its record, and a hook cannot reach the terminal
reliably: Claude Code runs hooks without a terminal of their own, captures
their output (a `UserPromptSubmit` hook's output becomes part of the prompt),
and the `terminalSequence` field hooks use to send escape sequences does not
allow OSC 7501.

## Codex

Nothing to set up. The Codex CLI reports working and blocked by itself since
0.163.0, and done and failed since 0.164.0, whenever its output goes to a
terminal. It doesn't ask first and has no setting for it. Its record names
`codex`, so a tab reads "codex needs permission" or "codex is done".

If a Codex tab shows no status:

- Check the version with `codex --version`; done and failed need 0.164.0 or
  later.
- Codex reports only when its output goes to the terminal, so not when you
  pipe or redirect it.

Codex's `notify` program can't report status: Codex starts it without a
console window and with its input and output connected to nothing, so what
it writes never reaches the pane.

## When the tab shows status but nothing else happens

- A notification for a background tab needs `desktop-notifications = true`
  (the default). When Windows refuses the toast, noctty shows an in-app
  banner instead.
- The taskbar button shows the active pane's status only, and only while it
  is working, blocked or failed: done shows no bar. `progress-style = false`
  turns it off.

## Notifications from the agents themselves

Claude Code and Codex can also send desktop notifications of their own, which
noctty shows as notifications too, apart from the ones program status brings.
If one event gives you two, turn the agent's own off:
`"preferredNotifChannel": "notifications_disabled"` in Claude Code's
`~/.claude/settings.json`, or `notifications = false` under `[tui]` in Codex's
`~/.codex/config.toml`. Whether either agent sends them in noctty has not been
tested.

## Long commands in your shell

For a shell command that runs long, noctty can ring the bell or send a
notification when it ends: set `notify-on-command-finish = unfocused` (it
needs noctty's shell integration, or a shell that marks its commands with
OSC 133), add `notify-on-command-finish-action = bell,notify` for a
notification (which also needs `desktop-notifications`), and change the
5-second threshold with `notify-on-command-finish-after`. This does not mark the tab for "Go to Tab
Needing Attention", which follows program status only.

## Go to the tab that needs you

Open the command palette and run "Go to Tab Needing Attention", or bind the
`goto_attention` action to a key in your config:

```text
keybind = ctrl+shift+g=goto_attention
```

It goes to the most urgent other tab: blocked first, then failed, then done,
in every window. Done and failed clear once you look at the tab, so
pressing the key again goes to the next one. Scripts can run it with
`noctty +perform-action goto_attention`.

## What was tested

Tested on 2026-12-10 with a scratch portable copy of noctty 1.4.0-dev and its
bundled ConPTY, on a private desktop. Each test opened two tabs, made the
second one active, ran the recipe in the first, and read both tabs' status
through UI Automation (each tab's `ItemStatus`, which says what a screen
reader announces). Every check also required the active tab to stay without
a status.

| Recipe | How it was run | Result |
| --- | --- | --- |
| Claude Code reports by itself | Emulated, not the real Claude Code: a Node program reading its terminal in raw mode, as Claude Code does, asked `OSC 7501 ; ?`, then reported working, blocked on a permission with a message, and done. | Verified. The answer reached it in the background tab within 30 ms. The tab read "claude is working", then "claude needs permission: Allow edit?", then "claude is done". |
| Codex reports by itself | Emulated, not the real Codex: the program in the tab wrote the sequences Codex's source writes, in turn: a startup permission dialog under its id and its clear, working, a question, failed, done, idle, and a clear of everything. | Verified. The tab read "codex needs permission", nothing, "codex is working", "codex has a question", "codex failed", "codex is done", nothing, nothing. |
| A hook or `notify` program writing OSC 7501 to its console (not recommended above) | A writer started three ways: like Node's `child_process.spawn` with piped input and output, the same with `windowsHide: true`, and the way Codex starts `notify` (no console window, input and output to nothing). | Only the first reached the pane. In the other two, the writer wrote to a console of its own that no terminal shows. |
| The real Claude Code and Codex | Not run. What they send comes from Anthropic's documentation and Codex's source code. | Not tested. |
| Notifications, the taskbar, a finished tab clearing once you look at it | A private desktop has no foreground window and no taskbar, so none of these can be seen there. noctty's unit tests cover the rules. | Not tested here. |
