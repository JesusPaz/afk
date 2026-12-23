# Using AFK

How the Mac and iPhone apps work day to day. For installing, see the [README](../README.md).

## Pair an iPhone

1. On Mac, a local shell opens immediately. Open **Devices** and choose **Pair iPhone**.
2. On iPhone, choose **Pair Mac**, scan the QR (or paste the invitation), and confirm the displayed server. Compare the code on both screens, then approve on the Mac with local authentication.
3. On Mac, open **Devices → Sessions and permissions** and explicitly share sessions. Pairing alone exposes none. Choose read-only or temporary control (15 minutes, 1 hour, 8 hours); creation and closing are separate permissions. On iPhone, open a shared session and take control if allowed.
4. On Mac, choose **Type here** (`⌘⇧L`) to write locally again.
5. Manage linked phones and access history under **Devices**. Five minutes without accepted input downgrades control to read-only. **Stop all remote access** clears session grants; revocation also removes device trust. Both leave local terminals running. Temporary session grants are cleared when AFK quits; [trusted devices](#trusted-devices) keep their access.

On Mac, drag files from Finder onto the active terminal to insert their shell-quoted
paths. Multiple files, spaces and quotes are supported; dropping never presses Enter.
The Mac must have typing control. This inserts local paths, not file uploads.

AFK connects to the saved relay when the Mac app opens, unless remote access was explicitly paused. Pausing persists across launches.

If an iPhone session cannot open, its error remains visible and **Copy diagnostics**
copies the failure time, connection stage/category, iOS version and AFK build.
Diagnostics contain no terminal text, file paths, server addresses or credentials.
After reconnecting, the phone waits for the authorized session list before restoring
the selected session.

The secure invitation expires in five minutes and works once. Saved device credentials live in Keychain.

## Mac keyboard shortcuts

Everything in the Mac window works from the keyboard. **⌘/** shows this list in the app.

| Shortcut | Action |
| --- | --- |
| ⌘N | New session in the current group |
| ⌘T | New plain terminal, in no group |
| ⇧⌘B | New bot |
| ⇧⌘O | Overview: every terminal of the profile, live |
| ⌥⌘P | Show or hide your panel |
| ⇧⌘, | Customize AFK |
| ⌘W | Close the selected session: ↩ or type `yes` to confirm, esc to cancel |
| ⇧⌘W | Close the window; sessions keep running |
| ⌘K | Go to any terminal by name, folder, group or profile; ⇧⌘⌫ closes the highlighted one |
| ⌘⌥↑ / ⌘⌥↓ | Previous / next terminal in sidebar order, stopping on empty groups so ⌘N opens one there |
| ⌘1 … ⌘9 | Jump to the Nth terminal |
| ⌘⌥← / ⌘⌥→ | Previous / next profile |
| ⌃⌘1 … ⌃⌘9 | Switch profile |
| ⌘⇧L | Take or release typing control on the Mac |
| ⌘R | Rename the session |
| ⇧⌘M | Move the session to a group or profile (type to filter, ↩ to move) |
| ⇧⌘H | Hide the session on this Mac, or show it again |
| ⇧⌘P | Session permissions |
| ⇧⌘N / ⇧⌘G | New group / edit the selected group |
| ⌥⌘N | New profile |
| ⌘Y / ⇧⌘D / ⇧⌘C | Saved history / Devices / Connection |
| ⌘, | Settings (live-session limit, reopening terminals, open at login) |
| ⌘/ | Keyboard shortcuts |

The toolbar **+** creates a session next to the selected one; hold it for a plain
terminal, bot, group or profile. At the bottom of the sidebar are the remote access
status (click it for **Connection**), **Saved history**, **Devices** (where you pair an
iPhone) and **Customize**.

## Reading the window

Each terminal is one line that only says what changes:

- Moving bars and a time: its agent, such as Claude Code, is working.
- **Done** in blue: it finished and you have not looked yet. Opening it on the Mac or the
  iPhone clears it. Profile tabs count how many wait in the other profiles.
- **iPhone** in amber: a phone is typing; the terminal's border turns amber too.
- An eye: read-only here. The pill in the toolbar shows who types and switches with ⌘⇧L.
- A crown: the group's main session. In plain terminals, the command that is running.

The state comes from the title the agent gives its terminal, so an agent that does not
animate its title shows nothing. The window takes a soft tint of the selected group's color.

A **main session** is an ordinary session listed first in its group and in its own color,
handy for the Claude that coordinates the others. Create it from the group's context menu,
or choose **Make main session** on any session in a group. Each group has one.

## Bots

A bot is a Claude Code conversation with a name that is always in the sidebar and always
does the same job. Choose **New bot** and start from a template (PR reviews, PRs to merge,
cluster logs, missing alerts, alert tuning, AWS costs), describe the job and let Claude set
it up, or write it yourself. The templates only read and report: they tell Claude not to
post, merge or change anything until you approve. That is an instruction, not a lock; what
Claude may do is still decided by your Claude Code permissions.

A bot runs in its own folder, keeps one conversation, and picks it up after closing its
terminal or restarting the Mac. It can run once a day or every few minutes between two
times. A run sends the bot's message in its conversation; it is skipped while the bot is
still working and waits while you are typing to it. A pre-check that fails means nothing to
do, and Claude does not start. **Start over** begins a new conversation, and so does
changing its instructions or folder. Runs need the Mac awake and AFK open. Trusted
iPhones can open, run, create and edit bots.

## Questions and notifications

Claude Code can ask you to decide something and carry on with your answer, so you need not
watch its terminal. Each question is short: what to decide, a line or two of context, maybe
a link, and its answers: **yes or no**, **one of several**, **several at once** or **OK**.

- **On the Mac** it arrives as a notification with the answers as buttons. The bell in the
  toolbar (⇧⌘A) lists what is waiting and what you answered before; the Dock shows the count.
  macOS asks once whether AFK may show notifications.
- **On a trusted iPhone** the questions are at the top of AFK's first screen, and the bell opens
  the notification center: answer or dismiss what is waiting, open the terminal of whoever asked,
  and see earlier questions, answers and notices. The app icon shows how many were waiting when
  you last had AFK open. While AFK is open, news arrives as a banner with its text.
- **With the iPhone app closed** you get “A bot has something for you”, without saying what:
  tap it, unlock, and the notification center opens. The text stays between your Mac and iPhone.
  This needs a server with [push notifications](self-hosting.md#push-notifications) set up; if
  yours has none, the notification center says so. iOS asks once for permission.
- The first answer counts, on either device. Dismissing or ignoring a question is never a yes;
  it expires after a day unless Claude sets another time.

**Who asks.** Bots and scheduled agents are told to ask this way instead of stopping in their
terminal. A bot whose terminal closed or restarted meanwhile is opened again with your answer.
Any other Claude Code conversation does it once **Teach Claude Code to change AFK** is on; if
you had turned it on before, choose **Add Permissions** there. In any AFK terminal,
`afk ask '{"title": "Deploy now?"}'` works for your own scripts too.

**Keeping it quiet.** Claude is told to interrupt only for decisions that block it or news you
would want right away. AFK also enforces limits: short texts, five waiting questions and six
notices an hour from each bot or terminal, and the same subject replaces its earlier question.

In **Settings › Notifications** turn questions, notices or sound off, or set quiet hours:
questions then wait and are shown together when they end, except urgent ones. Or ask Claude
(“mute the AWS costs bot”, “no notifications after 9 pm”): it changes `notifications` in
`afk.json`, explained in the customization folder's README. There, `command` runs a command of
yours for each alert, for example to forward it to another app.
Whatever it forwards to can read the question, and you still answer in AFK.

## Customizing AFK

Choose **Customize AFK** and say what you want: Claude Code opens in AFK's own folder,
`~/Library/Application Support/AFK/Customize`, and changes these files. AFK applies them
within a second, with nothing to build; the folder's README explains each one, so you can
also edit them by hand.

- `afk.json`: colors, terminal palette and font, sidebar density and order, names, and your
  own action buttons. Mistakes are explained in `afk.error.txt` and never lose the rest.
- `Panels/<Name>.html`: your own view beside the terminal (Mac only).
- `Templates/<name>.json`: more bot templates.
- `Languages/<code>.json`: another language, or your own wording (Mac only).

Colors, order, names and action buttons that open a new terminal also reach the iPhone.
**Restore original** brings back AFK's look and keeps a copy of yours.

### Let Claude organize AFK

Turn on **Teach Claude Code to change AFK** in **Customize AFK**. Then tell any Claude Code
conversation, such as a main session, what you want: “close the finished ones, put the API
ones in a group and rename them”. It can open, close, rename, move, order, hide and show
terminals; create, change and delete groups; create profiles; manage and run bots and
scheduled agents; and change the look. It does so without asking you each time, and AFK
answers within about a second.

- A terminal that is working is not closed unless Claude insists, which it is told to do
  only when you know. Closed terminals keep their saved history.
- Changes that carry a new command to run still ask for your permission in Claude Code.
- It never sees what is on the other terminals' screens, and cannot type in them.

Behind it is the `afk` command, available in every AFK terminal: `afk state` lists what is
open, `afk change` and `afk run` apply JSON, and `afk help` explains all of it. Other tools
and your own scripts can use it too. The switch adds a skill and eight rules to the
`settings.json` of each of your Claude Code folders; turning it off removes them. New
conversations pick it up.

## Typing and dictating from the iPhone

A session opens with the terminal filling the screen and the keyboard hidden. Status,
control expiry and **Switch to read-only** live in the **…** menu; notices float over
the terminal and can be dismissed. Without control, one bar at the bottom shows the
state and **Type from here** (or **Back to live** while reading history).

While the iPhone has control, a single bar holds the keyboard toggle, the microphone,
Esc, Tab, ^C, a **Ctrl** menu (Ctrl+C/D/Z/L/R/A/E/U/W/K, ⇧Tab and `/clear`, `/compact`,
`/resume` for agents), the arrows and Enter. Tapping the terminal or the keyboard
button opens a text field above the bar; tapping the button again or swiping the bar
down puts the keyboard away. While typing or dictating, the navigation and status bars
hide so only the terminal and the input remain.

Type or use iOS dictation in that field: each edit appears on the Mac's terminal line
as you speak, including corrections, and Enter runs it. The microphone button dictates
without opening the keyboard; partial results replace the text live, on the iPhone
when the language supports on-device recognition (otherwise Apple's speech service).
Tap it again to stop; any key or Enter ends dictation and no late result is typed.
Using a special key hands the line back to the terminal. Smart quotes and dashes are
converted to plain ASCII. Pinch the terminal to change the font size; a smaller font
offers more columns when the iPhone controls the size. See
[dictation behavior and validation](dictation.md).

## Sessions, groups and profiles

On Mac, rename a session or use its automatic terminal title, then organize sessions
into named groups with a symbol and color. A manual name takes precedence over OSC
0/2 titles; OSC 7 supplies directory context when the shell announces it. iPhone
shows the same authorized names and groups. Group editing is currently Mac-only.
Choose a flat system symbol or a single emoji using the macOS character picker.
Groups remain saved and visible even after their last session closes, including
after restarting AFK. Open terminals are [reopened at launch](#reopening-terminals-after-a-restart);
their earlier processes are not.

A group can also set where its terminals start: a folder (empty means `~`) and a
command typed once the prompt appears, such as `claude`, `codex` or `opencode`.
Leaving the command returns to the shell. If the folder no longer exists, the terminal
opens a plain shell in `~` without running the command, and AFK says so. A new group
starts from the folder and command chosen for the last group created.

On iPhone, the list follows the same profiles (a switcher at the top remembers the last
one) with ungrouped sessions first, then groups. **+** asks for the profile and group,
starting from the current profile and the group you last used there; a group's empty row
or its context menu creates a terminal right in it. A terminal created from the iPhone in
a group runs that group's start command in its folder. A trusted iPhone sees every profile
and group; any other iPhone, even one allowed to create sessions for a while, only sees the
profiles and groups of the sessions shared with it, and can create there or in Personal.

On Mac, use the profile tabs at the top of the sidebar (or ⌘⌥← / ⌘⌥→, ⌃⌘1…9) to switch between
**Personal**, **Work**, and custom profiles created with **+ → New profile…** in the
toolbar; beyond three profiles the tabs become a menu. Switching back to a profile
reopens the terminal you last used there.
Each profile shows its own groups, ungrouped sessions, hidden sessions and ended
sessions. Existing organization starts in Personal. New groups and sessions belong
to the selected profile. Use **Move to profile** in a group or session's context
menu; moving a group includes its sessions, while moving a single session removes
it from its old group. Switching profiles clears the selected terminal and keeps
all shells and renderers running without changing typing control.
Ungrouped sessions sit in **Terminals**, before the groups. Drag sessions
onto a group header or another session in that group to move them; drop them on an
ungrouped session or on empty sidebar space to remove their group. Profile names, group assignments and the selected profile survive app
relaunch; shells start again (see below).
Restoring a terminal recording yields between bounded batches and shows progress;
input remains disabled until restoration completes. An unavailable history archive
shows a notice while the remote live screen continues updating.

Profiles organize the Mac workspace locally. iPhone access still follows the
existing session permissions, and Saved history remains a shared archive.

Hide keeps a session running and can be undone. Hidden state is local to each device.
Closing a session removes it from the Mac and iPhone lists at once; the shell and its
foreground process group exit in the background (SIGHUP, then SIGKILL after ten
seconds if a job ignores it). A process that survives even that comes back to the list as
Closing… so it can be forced again. Saved history is preserved. Detached processes and external
services are outside that guarantee. Ended sessions have a separate section and do
not consume the live-session limit. Hiding or removing the selected session
never transfers typing to another terminal automatically.

See [the feature plans and validation](plans/session-organization/README.md).

## Trusted devices

New pairings use Secure Enclave identities. iPhone requires enrolled Face ID/Touch ID
for each connection; the Mac proves possession of its own pinned hardware key.
In **Devices**, explicitly choose **Trust this device…** to grant persistent access
to all current/future sessions and permission to create/close them. Mac authentication
is required. **Remove trust** disconnects the phone; **Stop all remote access** also
removes persistent grants. Session permissions remain available from the Session menu.

For an existing software identity, choose **Protect Mac identity…** first and confirm
removing old pairings. Then pair the updated iPhone app again and grant trust.
Changing enrolled phone biometrics requires pairing again. Secure Enclave is required
for new identities; simulator/software fallback is not enabled in the app.
See [security boundaries](security.md) and [protocol](e2ee.md).

## Connection recovery

The Mac checks its relay connection when returning to the foreground or waking,
and periodically while running. A linked iPhone checks the authenticated path to
the Mac when opened and while active. Failed connections retry with increasing
waits capped at 30 seconds; health checks run every 30 seconds with a 10-second
response deadline. The phone suspends connections in the background and reconnects
on return. Manual Mac remote-access pause remains in effect until explicitly resumed.
Authentication cancellation or identity/protocol rejection requires user action;
recovery never replays uncertain input or automatically reclaims typing control.

## Reopening terminals after a restart

When AFK opens, it reopens the terminals that were open when it last ran: after
quitting, a crash, restarting the Mac or a power cut with no clean shutdown. Each
keeps its order, name, group, profile and hidden state, and starts a new shell in the
folder it was last in (read from the shell process, so the shell need not announce
it), else its group's folder, else `~`. A group with a start command always starts in
its own folder, so the command never runs somewhere else; if that folder is gone, it
opens a plain shell in `~` without the command. The rows appear at once; each shell starts
after the last screens of its previous recording are drawn above it (at most 200 rows,
read from the last 256 KiB of the recording, prepared off the main thread), followed by
**Reopened by AFK · the previous processes ended**. That earlier output is shown but not
recorded again, so it does not pile up across restarts. A shell whose earlier output is not
ready within two seconds starts without it. If AFK quits unexpectedly while drawing
that output, the next launch reopens the terminals without it once.

The processes themselves cannot come back: they ended with AFK or the Mac. AFK never
replays earlier input. The only command that runs again is the group's own start
command, exactly as when a new terminal opens in that group, so a group set to
`claude --continue` picks up its last conversation. Ungrouped terminals get a plain
shell. Terminals you closed and sessions that had already ended are not reopened.
Reopening counts toward the live-session limit: AFK reopens up to the limit, says
how many it left out, and keeps those for the next launch. Phone permissions are not
reopened: per-session grants ended with AFK; trusted devices keep their access. An
iPhone that was showing a session reloads it, because the same session now runs a new
shell.

The list is kept in `~/Library/Application Support/AFK/Restore.json` (owner-only,
`0600` in a `0700` folder). It is replaced atomically and flushed to disk about a
second after a terminal, folder or group changes, so a power cut loses at most that
second. It holds session ids, names, groups, profiles, folders and group start
commands, never terminal output. If it is missing, damaged or could not be written,
nothing reopens and the organization comes from AFK's preferences; this is also why
the first launch after upgrading to a version with this feature starts with one new
terminal. Recordings are flushed to disk every few seconds, so a power cut loses at
most the last seconds of earlier output.

Quitting with ⌘Q still asks before stopping the terminals. When macOS logs out,
restarts or shuts down, AFK stops them without asking, since they reopen at the next
launch (unless reopening is turned off).

In **Settings** (⌘,), turn off **Reopen terminals at launch** to start with one new
terminal instead, and turn on **Open AFK at login** to have AFK open by itself after
the Mac starts (off by default; macOS may ask you to allow it under **System Settings ›
General › Login Items**). For a Mac that should come back on its own after a power
cut, also turn on **Start up automatically after a power failure** in **System
Settings › Energy** (on some Macs, `sudo pmset -a autorestart 1`).

## Saved terminal history

Mac sessions now record all output and ordered size changes under
`~/Library/Application Support/AFK/Session History`. Recordings survive quitting AFK
and restarting the Mac until explicitly deleted in **Saved history**. They do not
restart the shell or execute recorded commands. Active recordings cannot be deleted;
end the session first. Existing sessions from an older app cannot recover output
already discarded before this feature was installed.

Switching sessions keeps each live renderer attached, including its alternate screen
and background updates. The live Mac terminal retains 10,000 scrollback lines in RAM.
**Saved history** provides a recording-position slider and previous/next controls to
browse the complete disk recording in bounded batches, including earlier output
outside live scrollback. Opening a recording of an active session captures its current
length; reopen it to refresh. Reopening a live window reconstructs the renderer from
the recording, which can take time for long sessions.

On iPhone, scroll backward in the terminal to load older rows automatically. There is
no separate history menu and opening a session does not download its full recording.
In alternate-screen applications such as Codex, history belongs to the application:
while controlling the session, a vertical drag sends wheel events just like the Mac.
Take control with **Type from here** to browse that application-owned history.
Pages for normal shell history contain at most 256 rows / 192 KiB (older iPhones keep
64-row pages). Right after showing the current screen the phone keeps fetching pages in
the background until about 2048 rows are buffered ahead, and tops that buffer up as
you scroll, so most scrolling reads rows already on the phone. The cache is bounded and
lasts for the current attachment, including when returning to live. It renders at most 768
historical rows plus the current screen; leaving the session clears the cache. Scrolling forward fetches newer pages and returns to live
output. New output does not move the row being read. Choosing **Type from here**
returns to the current screen before enabling input.

The Mac builds an owner-only, disk-indexed row archive alongside its original ANSI
recording. Rows retain their rendered text and colors at the width where they entered
history; the raw recording remains available in Mac **Saved history**, including
terminal redraws. The iPhone uses bounded memory rather than a complete disk copy.

The recording files are owner-only (directories `0700`, files `0600`), contain terminal
output that may include secrets, and are not separately encrypted by AFK. They never
go to the relay. There is no automatic age/size deletion; available disk space is the
limit. A recording failure is shown in the session while the shell continues running.
Normal termination flushes the file, and new output is flushed every few seconds; a crash/power loss can leave an incomplete tail,
reported when reading it. This does not guarantee recovery of unwritten output.

## Languages

The Mac and iPhone apps support English and Spanish. Each app follows the device’s preferred languages (including regional variants such as es-CO and en-GB), with English as the fallback. macOS/iOS per-app language settings are supported; relaunch AFK after changing the language. No in-app language picker is required. On the Mac you can [add another language](#customizing-afk).


## Current boundaries

- Up to 24 live sessions by default (adjustable in Settings, 1–64) and eight connected clients per Mac; iPhone remembers one Mac.
- The current controller determines the shared terminal size: Mac window or iPhone viewport (including rotation and keyboard). Observers retain that grid and can scroll when it is larger than their screen. Updated iPhones open the current screen immediately and fetch older history automatically when scrolling backward. The Mac keeps the complete recording on disk. Older iPhones still use the 256 KiB snapshot protocol; update both apps for long sessions.
- Sessions survive closing the Mac window, **not quitting AFK, reboot or sleep with an active network connection**. There is no separate background helper yet. After a restart AFK reopens the terminals as new shells in their last folders; their processes are not restored.
- Reconnection is automatic (see above), but there is no offline keystroke queue and input is never replayed after a disconnect.
- SwiftUI screens implement the functional flows; final visual polish and accessibility/device validation remain.
- No App Store release, accounts, file transfer, audio, screen mirroring, Android, Windows or Linux host.

See [architecture](architecture.md), [protocol](protocol.md), [roadmap](roadmap.md).
