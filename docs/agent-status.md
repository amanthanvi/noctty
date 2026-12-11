# Coding agents and long commands in background tabs

noctty shows what a program in a pane is doing on that pane's tab: working,
blocked on you, done or failed. The program reports it with the
[program status protocol](windows.md#program-status-osc-7501) (OSC 7501).
"Go to Tab Needing Attention" takes you to the tab, the taskbar shows the
active pane's status, and a notification tells you when a tab you are not
looking at needs you.

This page says what to set up for Claude Code, Codex and your shell prompt,
and [what was tested](#what-was-tested). It was tested with the ConPTY that
noctty ships, which noctty uses unless `noctty +version` says
`ConPTY : inbox`.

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

Codex's `notify` program can't report status: Codex starts it without a
console window and with its input and output connected to nothing, so what
it writes never reaches the pane.

## Notifications from the agents themselves

Claude Code and Codex can also send desktop notifications of their own, which
noctty shows as notifications too, apart from the ones program status brings.
If one event gives you two, turn the agent's own off:
`"preferredNotifChannel": "notifications_disabled"` in Claude Code's
`~/.claude/settings.json`, or `notifications = false` under `[tui]` in Codex's
`~/.codex/config.toml`. Whether either agent sends them in noctty has not been
tested.

## Long commands in your shell

These snippets mark a tab done, or failed, when a command that ran for at
least 10 seconds ends. Open a few tabs, start a build or a test run in each,
and "Go to Tab Needing Attention" takes you to whichever finished. A tab
you are looking at when the command ends shows nothing, since you have
already seen it.

Each report says `command is done` or `command failed` and nothing else.
The command line never appears in the tab's status or in a notification.
Both snippets leave the exit status where it was, so your prompt and noctty's
shell integration still see whether the command failed.

### PowerShell

Add this to your profile (`notepad $PROFILE`), after anything else that sets
your prompt, such as oh-my-posh or Starship:

```powershell
# noctty: when a command that ran for 10 seconds or more ends, mark its tab
# done, or failed when it failed. Load this after anything else that sets
# your prompt (oh-my-posh, Starship).
$global:NocttyStatusAfter = 10
$global:__nocttyStatusSeen = Get-History -Count 1 | ForEach-Object Id
$function:global:prompt = & {
    $inner = $function:prompt
    {
        $ok = $?
        try {
            $last = Get-History -Count 1
            if ($last -and $last.Id -ne $global:__nocttyStatusSeen) {
                $global:__nocttyStatusSeen = $last.Id
                $took = ($last.EndExecutionTime - $last.StartExecutionTime).TotalSeconds
                if ($took -ge $global:NocttyStatusAfter) {
                    $state = if ($ok) { 'done' } else { 'error' }
                    [Console]::Write("$([char]27)]7501;state=${state}:app=command$([char]27)\")
                }
            }
        } catch {}
        # Give the prompt you had the same $? the command left.
        if (-not $ok) { Write-Error -Message '' -ErrorAction Ignore }
        if ($inner) { & $inner } else { "PS $($PWD.Path)> " }
    }.GetNewClosure()
}
```

It wraps the prompt you have, reads how long the last command took from
PowerShell's history, and counts a command as failed when `$?` is false. It
runs nothing native, so `$LASTEXITCODE` keeps the command's exit code.

### Bash

Add this to `~/.bashrc`. It needs bash 4.4 or later, which Git for Windows
has:

```bash
# noctty: when a command that ran for 10 seconds or more ends, mark its tab
# done, or failed for a nonzero exit status.
NOCTTY_STATUS_AFTER=10
__noctty_status() {
  local status=$? start=$__noctty_status_start
  __noctty_status_start=
  if [[ -n $start ]] && (( SECONDS - start >= NOCTTY_STATUS_AFTER )); then
    if (( status == 0 )); then
      printf '\e]7501;state=done:app=command\e\\'
    else
      printf '\e]7501;state=error:app=command\e\\'
    fi
  fi
  return "$status"
}
if [[ ${PROMPT_COMMAND[*]} != *__noctty_status* ]]; then
  # PS0 runs as each command starts; this records the time and prints nothing.
  __noctty_status_start= __noctty_status_nil=
  PS0+='${__noctty_status_nil:$((__noctty_status_start=SECONDS,0)):0}'
  if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == "declare -a"* ]]; then
    PROMPT_COMMAND=(__noctty_status "${PROMPT_COMMAND[@]}")
  else
    PROMPT_COMMAND="__noctty_status${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
  fi
fi
```

It puts itself first in `PROMPT_COMMAND`, whether that is a list or a single
command, and returns the status it found, so the handlers after it see the
command's status. Sourcing `~/.bashrc` again adds nothing.

### Taskbar progress after a report

Once anything in a pane has reported program status, OSC 9;4 progress from
that pane no longer moves the taskbar button, until a full reset (`ESC c`).
The protocol asks for this, so that another progress report doesn't
overwrite a program's status. That is why the snippets report only after
long commands, and not at every prompt: until the first such command ends,
tools that report progress with OSC 9;4 still drive the taskbar. If that
progress matters to you in a tab, raise the threshold or leave the snippet
out of that shell. A coding agent's own reports have the same effect.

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
a status. The snippets were the text on this page, with the threshold set to
1 second.

| Recipe | How it was run | Result |
| --- | --- | --- |
| Claude Code reports by itself | Emulated, not the real Claude Code: a Node program reading its terminal in raw mode, as Claude Code does, asked `OSC 7501 ; ?`, then reported working, blocked on a permission with a message, and done. | Verified. The answer reached it in the background tab within 30 ms. The tab read "claude is working", then "claude needs permission: Allow edit?", then "claude is done". |
| Codex reports by itself | Emulated, not the real Codex: the program in the tab wrote the sequences Codex's source writes, in turn: a startup permission dialog under its id and its clear, working, a question, failed, done, idle, and a clear of everything. | Verified. The tab read "codex needs permission", nothing, "codex is working", "codex has a question", "codex failed", "codex is done", nothing, nothing. |
| PowerShell snippet | PowerShell 7.6 and Windows PowerShell 5.1, each with noctty's shell integration and a prompt function of its own, with commands typed into the background tab. | Verified on both. A 1.5-second command that failed read "command failed", and one that succeeded read "command is done". A quick failing command and an empty line changed nothing. The prompt function saw `$?` and `$LASTEXITCODE` as each command left them. |
| Bash snippet | Git for Windows' bash 5.3, with noctty's shell integration and a `PROMPT_COMMAND` handler of its own, run the same way. | Verified, with the same results. The handler saw each command's exit status. |
| A hook or `notify` program writing OSC 7501 to its console (not recommended above) | A writer started three ways: like Node's `child_process.spawn` with piped input and output, the same with `windowsHide: true`, and the way Codex starts `notify` (no console window, input and output to nothing). | Only the first reached the pane. In the other two, the writer wrote to a console of its own that no terminal shows. |
| The real Claude Code and Codex | Not run. What they send comes from Anthropic's documentation and Codex's source code. | Not tested. |
| Notifications, the taskbar, a finished tab clearing once you look at it | A private desktop has no foreground window and no taskbar, so none of these can be seen there. noctty's unit tests cover the rules. | Not tested here. |
