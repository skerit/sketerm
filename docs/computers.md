# Computers and Sessions

One window that shows every computer you work on with sketerm, how busy it
is, and what runs there. Open it with `Ctrl+Shift+Y`, or with "Computers and
Sessions…" in the main menu, the menu of a terminal and the command palette.
The key is the action `app_windows` in `config.conf`.

## What it shows

- **Each computer** with its system, how long it has been up, and three
  gauges: processor, memory and disk. They turn orange, then red, when it gets
  tight.
- **Its sessions**, under the name you gave their tab, else the name you gave
  the session, else what they work on, else their folder. Beside it: what a
  coding assistant or a program there is at, the folder, and the state. A
  session that waits for you comes first, then those that work.
- **Shells with nothing in them** and no name are folded into one line.
- **Windows of forwarded applications**, and the sessions assistants opened for
  themselves (terminals, applications, browsers), below the computers.

Enter or a click goes to a session: to the tab it has, or into a new one. Type
to search; every word has to match the name, the folder, the program, the
computer or the state ("waiting", "claude archdev"). The small buttons under
the search field are such searches. The window closes when you have chosen
something, unless you press its pin.

The menu at the end of a row can also watch a session without typing into it,
show its folder in the file manager, or end it. The menu of a computer opens
all its sessions at once.

## After a restart

Sessions on another computer survive a restart of yours: open the window and
bring back the ones you want, or all of them.

What a restart ended, or a crash of sketerm's own program in the background,
stays on the list as "ended 2 hours ago" with a button
**Start Again**. That opens a shell in the same folder, under the same name,
and types the command you had typed there, without running it: press Enter, or
change it first. For Claude Code the command names the very conversation that
was open, so two sessions in one folder do not get mixed up; its hooks tell
sketerm which one (`sketerm mcp setup`). Without them, and for opencode, the
command takes the last conversation in that folder.
When a saved layout brought the tab back already, the command is typed there.

This also works for what ended because you closed its window. Closing a tab, or
ending a session yourself, takes it off the list. To keep the shell and drop
the offer, choose "Forget What Ran Here" in its menu.

sketerm knows the typed command when the shell tells it: fish 4 does by
itself, zsh, bash and older fish through sketerm's shell integration. bash
tells only what goes into its history. Where it does not know it, Start Again
only brings back the shell in its folder.

## Which computers

- this one,
- every `[domain.<name>]` in `config.conf`,
- those with a session open in a window,
- those you worked on before.

The last ones are remembered in `~/.local/state/sketerm/machines.json`,
with the sessions they had when they last answered. Nothing else is stored
there and nothing leaves your computers. "Forget This Computer" removes one.

A computer with an open session is followed all the time, over the connection
that session has anyway. The others are asked only while the window is open,
since that is a login. To have sketerm look at them regularly as well, and
tell you when one was restarted, set

```
computer_check_minutes = 15
```

or use "Other computers" in the Preferences.

From a computer with an older `sketerm-mux` you see its sessions, their folders
and their names, but no gauges, programs or assistants. `docs/REMOTE.md` tells
how a new one gets there.

## From a terminal

```
sketerm mux list --all            the same list, as text
sketerm mux list --all --json     for a script; "again" is the command that
                                  would be typed
```

Both ask every computer at once and update the memory, so a cron job can keep
it current without a window.

## How it is built

| Part | File |
| --- | --- |
| which computers there are, and their names | `src/machines/hosts.zig` |
| the memory: what ran where, what a restart ended | `src/machines/memory.zig` |
| what is shown and in which words, the command that is typed | `src/machines/view.zig` |
| asking the daemons, saving the memory, the message after a restart | `src/ui/machinewatch.zig` |
| the window | `src/ui/machineswin.zig` |
| tabs for sessions: go to, attach, start again | `src/ui/sessionopen.zig` |
| `mux list --all` | `src/ipc/machines_cli.zig` |

The first three are free of GTK. What a daemon reports is described in
`docs/internals/mux.md`, "The computer and its sessions in the `.list` reply".
`zig build smoke-machines` drives the window against two pretend computers
behind a fake ssh.
