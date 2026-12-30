# Computers and Sessions

One window that shows every computer you work on with sketerm, how busy it
is, and what runs there. Open it with `Ctrl+Shift+Y`, or with "Computers and
Sessions…" in the main menu, the menu of a terminal and the command palette.
The key is the action `app_windows` in `config.conf`.

## What it shows

- **Each computer** with its system, how long it has been up, and three
  gauges: processor, memory and disk. They turn orange, then red, when it gets
  tight.
- **Its sessions**, each under what it is called (next section), else its
  folder. Below it: the
  subject when the name is another one, what the assistant noted that it is
  doing (or that title), the folder and the program. A session that waits for
  you comes first, then those that work. Point at a row to read what does not
  fit on it.
- **Shells with nothing in them** and no name are folded into one line.
- **Windows of forwarded applications**, and the sessions assistants opened for
  themselves (terminals, applications, browsers), below the computers.

Enter or a click goes to a session: to the tab it has, or into a new one. The
window closes when you have chosen something, unless you press its pin.

Type to search. Every word has to match something of the session: its name,
its subject, the alias or the note of its assistant, its title, folder,
program or command, its computer, or its state ("waiting", "claude archdev").
A row says what it was found by when you cannot read that on it, such as
"Alias: shop-2". The sessions assistants opened are searched too, by the
assistant, the title or web page, the folder, the program and the computer. The
small buttons under the search field are such searches.

The menu at the end of a row can also watch a session without typing into it,
show its folder in the file manager, or end it. The menu of a computer opens
all its sessions at once.

## What a session is called

Several things name a session or say what it is about, and each has one job.

| What | Who sets it | What it is for |
| --- | --- | --- |
| Session name | you: `sketerm mux new NAME`, "Rename Session…"; else sketerm makes one up (`s85382-4`) | Which session it is. One computer has each name once; it is what `sketerm mux` lists, attaches and ends. |
| Alias | sketerm, from the session name, else the title, else the folder; or you: `sketerm peer alias` | What the assistants of all linked computers call the one in it. Each is there once: a second `kozze` is `kozze-1`. |
| Pane or tab title | you: "Set Pane Title…", "Rename Tab…" | What you see. Two can be the same. |
| Program title | the program | What you see when there is nothing better. |
| Subject | you: "Set Subject…", `sketerm peer subject` | What the assistant in it works on. |
| Note | the assistant itself | What it is doing right now. |

A tab, the title bar of a pane, the window and the list of computers all go by
the same one of them: the title you gave, else the session name you gave, else
the subject, else the program's title. A file, a folder or a web page in front
of a terminal shows its own title while it is there, and the title of a tab is
not repeated in the bars of its panes.

**Names and Subject…** in the menu of a terminal and in the command palette (the
action `session_names`) shows all of it on one card. The name of the session,
the title of its pane and the subject can be changed right there: Enter saves,
and a name that another session on that computer has is refused at the field.
Below them are the alias, what the program and the assistant say of themselves,
and what that one is at. For a session on another computer the card is a part
of what a click on the computer's name shows (next section). A session that
ends with its tab, which is every plain tab of this computer, keeps the name
sketerm gave it: give its pane a title.

Rename a session and its alias goes along; what it was called before still
reaches the assistant, until another session is called that. An alias you set
yourself stays. A title or a subject changes neither name.

## In a terminal

A pane whose session runs on another computer names it at the start of its title
bar, before the title. Panes of this computer have no such label, so a label
always means another computer. It shows the name of the `[domain.<name>]`, else
the address you connected with; a computer reached by its number goes by its own
name once that is known. The tooltip has the whole name and the address.

The label has the two colours of the title bar (`title_active_fg`,
`title_active_bg` and the inactive ones) the other way round. An editor, a file
browser or a web page in front of the terminal takes it away while it shows
something of another computer than the pane's. A typed `ssh` is not known here.

A click on the label shows how that computer is doing: its system, how long it
has been up, the address you connected with, its address on its own network and
the three gauges. All of it comes over the connection the terminal has, so
looking costs no login. The buttons beside the name and the addresses copy them.
Below that is the card with the names of the session.
"Show Its Files" opens the folder the terminal is in. When the connection is
lost the last values stay, in grey, with when they were seen.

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
with the sessions they had when they last answered and the subjects of the
assistants in them. Nothing else is stored there and nothing leaves your
computers. "Forget This Computer" removes one.

A computer with an open session is followed all the time, over the connection
that session has anyway. The others are asked only while the window is open,
since that is a login. To have sketerm look at them regularly as well, and
tell you when one was restarted, set

```
computer_check_minutes = 15
```

or use "Other computers" in the Preferences.

A computer with a `sketerm-mux` from before 23 December 2026 tells its
sessions, their folders and their names, but no gauges and no programs, and
not which assistant works in which session. When its assistants are linked
with those of this computer (`docs/mcp.md`, "Federation"), the `sketerm-mux`
here knows them, and the window gets their subject, alias, note and state from
there. It asks only this computer for that, so it costs no login. While that
link is down you see the subject, but not what the assistant is at.
`docs/REMOTE.md` tells how a new `sketerm-mux` gets there.

## From a terminal

```
sketerm mux list                  the sessions here, each by its name, with the
                                  alias of its assistant where that is another:
                                  Local (local-1)
sketerm mux list --all            the same list, as text
sketerm mux list --all --json     for a script, with "subject" and "alias";
                                  "again" is the command that would be typed
```

The last two ask every computer at once and update the memory, so a cron job can keep
it current without a window.

## How it is built

| Part | File |
| --- | --- |
| which computers there are, and their names | `src/machines/hosts.zig` |
| the memory: what ran where, what a restart ended | `src/machines/memory.zig` |
| the assistants of an older computer, from those this one knows | `src/machines/peers.zig` |
| what a session is called, and which names sketerm made up | `src/mux/sessname.zig` |
| what is shown and in which words, the command that is typed | `src/machines/view.zig` |
| asking the daemons, saving the memory, the message after a restart | `src/ui/machinewatch.zig` |
| the window | `src/ui/machineswin.zig` |
| what a click on the label of a terminal shows | `src/ui/hostpop.zig` |
| the card with the names of a session | `src/ui/namescard.zig` |
| the labels and gauges of both | `src/ui/machineparts.zig` |
| tabs for sessions: go to, attach, start again | `src/ui/sessionopen.zig` |
| `mux list --all` | `src/ipc/machines_cli.zig` |

All but the windows and tabs are free of GTK. What a daemon reports is described in
`docs/internals/mux.md`, "The computer and its sessions in the `.list` reply".
`zig build smoke-machines` drives the window against two pretend computers
behind a fake ssh. One of them runs the real daemon of 0.2.6 when
`zig build test-skew` has built that before.
