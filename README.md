# Session Dots

A small floating widget that shows your Claude Code sessions: which are working, which have
finished, and which are waiting for you to answer.

It's one small native app and a few hooks: no window to manage, no menu bar icon, nothing to
configure.

![The closed widget: a black capsule with four session dots and the words 1 needs you](docs/capsule.png)

Hover over it and it opens into a list:

![The open widget, listing api (Needs you), web-app (Working), docs (Done) and infra (Ready)](docs/list.png)

## Install

This repo is a Claude Code plugin and its own marketplace.

Requirements:

- macOS 14 or later.
- The Xcode Command Line Tools (`xcode-select --install`): the app is built on your Mac
  from the source in this repo.

So far it has only been run on one MacBook with a notch. It's written to work on other Macs
too, so please open an issue if it doesn't.

```sh
claude plugin marketplace add solid0x/session-dots
claude plugin install session-dots@session-dots
```

Start a new Claude Code session and you're done. There's no separate install step for the app:

- The plugin's `SessionStart` hook (`scripts/ensure-app.sh`) builds `SessionDots.app` into the
  plugin's data folder (`~/.claude/plugins/data/session-dots-session-dots/`) on first use and
  launches it.
- The build takes about 3 s and runs in the background, so it doesn't delay the session.
  Build output goes to `build.log` in that folder. If the Command Line Tools are missing or a
  build fails, Claude Code tells you when a session starts.
- On later sessions the hook checks in about 90 ms that the app is running, and relaunches it
  if it was quit.
- When the Swift source changes, as in a plugin update, the next session rebuilds the app and
  restarts it.

The app runs from the first Claude Code session onward. No login item is needed.

### Updating

To get a newer version:

```sh
claude plugin marketplace update session-dots
claude plugin update session-dots@session-dots
```

Then start a new session, which rebuilds the app. Restart sessions that are already open so
they use the new hooks.

### If the widget never appears

- Start a new session: sessions opened before you installed the plugin don't report.
- Check that the app is running: `pgrep -x session-dots`.
- Read `~/.claude/plugins/data/session-dots-session-dots/build.log`.

### Uninstall

The app quits by itself when you uninstall the plugin. If you only disable it, the app quits
the next time a session changes state, and comes back when you enable it and start a session.

```sh
claude plugin uninstall session-dots@session-dots
claude plugin marketplace remove session-dots
rm -rf ~/.claude/session-dots          # session state
```

## What you see

A capsule with **one dot per session** and a few words about the most pressing one:
`1 needs you`, `2 done`, `3 working` or `Ready`. **Hover over it** and it opens into a list,
one row per session, with the session's name (or its folder's) and its state.

| Dot | State | Meaning |
|---|---|---|
| White ring | Ready | Just opened, nothing asked of it yet |
| White spinner | Working | Busy, including background commands and monitors |
| Blue | Done | Finished, or you interrupted it |
| Orange | Needs you | Asking for permission or an answer |

- **Placement:** bottom right, above the Dock, to start with. **Drag it** anywhere; it stays
  there, on every desktop and full-screen app, and remembers the place.
- **Look:** solid black with white text, in light and dark mode alike. In the list, `Ready` and
  `Working` are dimmed so that they stand apart from the session names.
- A working session's dot spins, at up to 30 fps. The widget hops once when a session
  finishes or needs you. With the macOS Reduce Motion setting on, neither happens: working is
  a plain white dot.
- With no Claude Code session open, there's nothing on screen.

## How it works

```
Claude Code ──hooks──▶ scripts/hook.sh ──▶ ~/.claude/session-dots/sessions/<session_id>
     │                                      one file per waiting session, with its PID
     │                                                     │
     └──writes──▶ ~/.claude/sessions/<pid>.json            │ kqueue
                  busy, idle or waiting                    ▼
                              └────────kqueue────────▶ session-dots app ──▶ the widget
```

| Hook event                          | Effect                       |
|-------------------------------------|------------------------------|
| `SessionStart`                      | builds the app if needed and launches it if it isn't running |
| `Stop`                              | session is waiting (file written) |
| `PermissionRequest`                 | session is waiting           |
| `Notification` (`idle_prompt`)      | session is waiting           |
| `UserPromptSubmit`                  | session is working (file removed) |
| `PostToolUse`, `PostToolUseFailure` | session is working (file removed) |
| `SessionEnd`                        | session removed              |

The app is event-driven and never polls. The kernel wakes it when a session file is added
or removed, when Claude Code updates a status file, or when the `claude` process of a
session exits. That last case clears sessions that crashed or were killed without
firing `SessionEnd`. When nothing changes the app uses no CPU and about 13 MB of its own
memory. Activity Monitor may show about 50 MB, because that figure includes system
frameworks shared with other apps. While a session is working, macOS's WindowServer spends some
CPU turning the spinner, roughly 5 to 13% of one core on the Mac it was measured on. The hook adds about 15 ms to each event.

### Notes

- Permission prompts use `PermissionRequest`. The `permission_prompt` notification arrives
  about 6 seconds late or not at all.
- The list of sessions and whether each is working come from Claude Code's status files. They
  also cover the two things no hook reports: a permission approved, and Esc. Those files are
  internal to Claude Code and could change in any release. If they do, only sessions the hooks
  have marked as waiting are listed, as `Claude`.
- A session with a background command or monitor still running counts as working, even though
  Claude's reply has ended. That includes one you leave running, such as a dev server.

## Privacy

The app makes no network connections. To know what your sessions are doing, it reads its own
session files, Claude Code's status files in `~/.claude/sessions/`, and
`~/.claude/settings.json` (only to see whether you disabled the plugin). From the status files it takes each
session's name and the name of the folder it runs in, and shows one of the two in the widget. The hook reads the
session ID from each event and stores nothing else from it.

## Where it works

It works for any Claude Code session that runs **on this Mac, under this user**, from any
terminal or project, because the plugin is installed at user scope.

It does not work in these cases:

- Claude running on another machine (SSH, Herdr remotes, cloud and web sessions).
- Sessions using a different `CLAUDE_CONFIG_DIR`.
- Sessions where hooks are turned off (`disableAllHooks`, or a managed policy that allows
  only managed hooks).
- Sessions started before the plugin was installed.

Disabling the plugin for a single project stops its hooks there, but doesn't quit the app, so
those sessions may still be listed.

If Claude Code runs under a process not named `claude`, the widget still works, but if that
session crashes its entry may not clear on its own.

## Development

```sh
mkdir -p build && swiftc -O -swift-version 5 SessionDots.swift -o build/session-dots
SESSION_DOTS_DIR=/tmp/session-dots-test build/session-dots   # run against a scratch directory
scripts/test-hook.sh                                # hook state-transition tests
scripts/test-app.sh                                 # which sessions count, their color, quitting
scripts/test-ensure.sh                              # build-failure messages and relaunching
claude --plugin-dir .                               # try local changes without reinstalling
```

`SESSION_DOTS_DIR` overrides the sessions directory for both the app and the hook, and
`SESSION_DOTS_STATUS_DIR` the directory of Claude Code's status files.

## License

[MIT](LICENSE)
