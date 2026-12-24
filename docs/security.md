# Security boundary

AFK v2 is a personal beta with end-to-end encrypted terminal transport. It has not
had an independent security audit. See [protocol and tests](e2ee.md) and the
[RustDesk comparison](security-rustdesk.md). Do not describe it as production-ready
or universally more secure than another product.

## Enforced controls

- Mutual TLS 1.3 between pinned device identities, inside CA-verified WSS/TLS 1.3.
  Missing/changed identities fail closed. The relay cannot grant shell access.
- Local 256-bit, five-minute, single-use invitation; five persisted attempts.
  Authorization and invitation consumption commit atomically before acknowledgement.
- New native identities use Secure Enclave P-256 keys, stored as device-bound opaque
  blobs in Keychain. TLS CertificateVerify signs inside hardware through the supported
  NIOSSL custom-key API. No plaintext private key is exported for these identities.
- New iPhone identities require the current Face ID/Touch ID enrollment to use the key,
  with no device-passcode fallback for signing. Every new TLS connection gets a fresh
  authentication context. Changing biometrics invalidates the key; deliberately re-pair.
  Mac identity signing works unattended after first unlock; granting permissions and
  replacing the Mac identity require local device-owner authentication.
- Local revocation precedes network revocation. Persistence failures disconnect.
  No automatic replacement of an identity, legacy fallback or uncertain input replay.
- The host validates the authorized certificate on every application packet, then
  enforces explicit per-device/session permissions before exclusive input ownership,
  epoch and sequence checks. Pairing grants no session visibility or shell access.
- New sessions are private except to explicitly authorized trusted devices. Trusted
  access includes all existing/future sessions and creation/closing, persists in the
  Mac identity trust record, and is bound to the exact paired certificate. It is never
  granted merely by pairing. The UI requires confirmation and Mac authentication.
  Removing trust disconnects that phone; stopping all remote access clears trusted
  grants. Other devices keep the existing per-session permission model.
- Read, temporary control, timed creation and timed closing
  permissions are distinct. Both session lists and every output/control event are
  filtered locally. An authorized creator receives control only of its new session,
  until the original creation deadline, with no permission to close it.
- Control lasts 15 minutes, 1 hour or 8 hours as selected on Mac; 5 minutes without
  accepted input after the first claim downgrades to read-only. Heartbeats, resize,
  repeated claims and reconnects cannot extend that idle window or the absolute
  deadline. Clock checks use wall time and monotonic uptime. Read access remains
  until explicitly removed, all access is stopped, or the Mac process exits.
- Mac device-owner authentication gates permission grants. Offline phones can be
  authorized in advance. Disconnect releases control; grants stay bounded by their
  original deadlines. Stopping access clears all grants and pending invitations;
  revoke-all atomically persists device removal. Neither action closes local shells.
- A local, bounded history retains the last 200 authorization/access/security events
  across launches, with timestamps and device/session IDs, never terminal content.
  It is not tamper-proof auditing against a compromised Mac user account.
- Bounded HTTP bodies, TLS application packets, WebSocket frames, queues, peers,
  traffic rates and connection lifetime. Native-only WebSocket origins, no cookies,
  no automatic redirects or compression. Binary opaque relay traffic only.
- PostgreSQL stores SHA-256 hashes of random transport tokens, not private keys,
  invitation capabilities or terminal contents. Metrics contain only aggregate
  counters/gauges, with no device labels, token values or terminal text.
- iPhone backgrounding closes remote access and clears terminal display memory.
  No automatic links, OSC clipboard integration or remote configuration endpoint.
- On the Mac, ⌘-click opens only `http`, `https` and `mailto` links from terminal
  output in the default handler (`mailto` without its query, so output can't prefill
  recipients or attachments). File URLs, paths and other schemes are ignored. An OSC 8
  link's text can differ from its target; hovering shows the real URL before ⌘-click.
- Reopening a terminal after a restart types `claude --resume <id>` only when Claude
  Code's own session file for that terminal's foreground process gave a UUID id and
  an absolute folder without newlines. Anything else reopens a plain shell.
- Scheduled agents run your own Claude Code with your Claude Code permissions. Their
  prompt is one line, single-quoted for the shell; a precheck runs as you with a
  120-second limit, its output discarded and `AFK_*`/`DATABASE_URL` removed from its
  environment. Only trusted devices see, change, run or delete agents, or move
  sessions between groups; temporary grants never do.
- Bots and extra commands have the same boundary as scheduled agents: only trusted
  devices see or use them, and the commands in `afk.json` are never sent to a phone, only
  their names. A phone cannot backdate a schedule or choose a bot's conversation.
- The customization folder (`~/Library/Application Support/AFK/Customize`) is read with
  size and count limits. Anything able to write there already runs as your user. Panels
  are pages without network, other files, navigation or persistent storage; they receive
  names and activity, never terminal contents, folders or commands, and can only open a
  session or bot, run a bot or run one of your own actions.
- `state.json` (owner-only) lists the names, folders and activity of open sessions for
  Claude Code to organize them. It never contains terminal output.
- The optional Claude Code skill is written only when you turn it on. The same switch adds
  `Skill(afk)`, `Bash(afk state)`, `Bash(afk help)` and `Bash(afk change *)` to the allowed
  rules in your Claude Code settings, keeping the rest of the file, and removes them when
  turned off.
- `afk change` therefore runs without asking, so AFK rejects anything in it that carries a
  command to execute (`command`, `precheck`, `actions`) or moves an existing one to another
  folder; those need `afk run`, which Claude
  Code asks about. A misled Claude could still close, rename or hide terminals, start a
  bot you already have, or open Claude Code with a prompt, always under your own Claude
  Code permissions. Prompts can never become Claude Code options.
- `afk` cannot read or type in other terminals.
- `afk ask`, `notify`, `answer` and `cancel` also run without asking: the same switch allows
  them, and AFK passes them as allowed tools to the bots and scheduled agents it opens. They
  only show bounded text without control characters, and read answers. There is no command that
  answers a question: that takes the Mac's window or notification, or a trusted iPhone. A locked
  Mac asks for authentication before accepting an answer from a notification.
- An answer is information for Claude, not an enforced permission. Claude Code's own permissions
  still decide what it may do, and a misled Claude could ask a misleading question. Other
  software running as your user could also write to the folder and forge one.
- Questions and answers are kept in `Agents/Decisions` (owner-only): the last 50 finished ones,
  and uncollected answers for up to a week. They reach only trusted phones, inside the encrypted
  transport. macOS keeps delivered notifications in its own Notification Center.
- An open trusted iPhone shows a banner with the text, which does not stay in Notification Center.
- Push notifications to a closed iPhone are optional and carry no content: the relay always asks
  Apple to show the same fixed text, and never receives titles, answers, or bot or session names.
  They are only a hint. Questions are read and answered solely inside the encrypted transport,
  after unlocking.
- The Mac names the phones to wake, always and only those it trusts at that moment, so a phone
  without trust, or removed on the Mac alone, is not woken even if the relay still knows it. The
  relay takes the host from its credential and sends only to that host's own non-revoked clients.
- A phone can store or remove only its own Apple device token, one per client. Registering it again
  under another client moves it there. Revoking a client deletes it in the same transaction, and a
  token Apple rejects is dropped. Anyone who learned a device token could register it as theirs and
  send that phone the fixed text, or stop its notifications until it next connects.
- Pushes go only to Apple's two fixed addresses, without redirects, at most 60 an hour per Mac,
  with bounded concurrency and timeouts. Tokens, the signing key and bodies are never logged.
- What push reveals: the relay learns each phone's Apple device token, when your Mac alerts, which
  phones it wakes and whether it sounds. Apple learns the token, the time and that AFK sent it.
  A stolen relay database includes the tokens, which are useless without the signing key.
- `notifications.command` in `afk.json` is your own command and needs `afk run` to be set. It gets
  the text in environment variables, never inside the command. It may send questions to a third party.
- The agent folder (`~/Library/Application Support/AFK/Agents`) accepts JSON files
  from anything running as your user, which could already change AFK's preferences.
  Files are bounded (16 files, 16 KiB each), rejections are written as fixed text, and
  the README listing prompts and prechecks is owner-only.
- Keep awake holds the same idle-sleep assertions as `caffeinate`; it never changes
  `pmset` or needs administrator rights.

## Remaining boundaries

A compromised operating system or injected process is outside this protection.
Secure Enclave protects key extraction; it does not prove that every operation was
requested by the intended person or that the app/OS is uncompromised. Hardware
biometric signing still needs acceptance testing on a physical iPhone.

Legacy identities remain exportable software keys for compatibility and retain only
explicit session grants. They are never upgraded silently. The Mac's “Protect Mac
identity” action removes old pairings and creates a hardware key after local approval;
new iPhone enrollment creates a biometric key. Unsupported hardware fails closed for
new identities; there is no production software fallback. Mac authentication can use
Touch ID or the account password; the Mac mini has no built-in biometric sensor.

The peer's biometric-key capability is an assertion by the locally approved app,
recorded during pairing and authenticated by its pinned TLS certificate. It is **not
Apple remote attestation** of the Secure Enclave or app integrity. App Attest is not
implemented. Do not present a capability flag, certificate or matching PIN as hardware
attestation. The trust ceremony assumes the user is pairing the genuine app on their
own devices. An attacker-controlled app approved by the user can misrepresent its
capabilities. TLS still requires possession of the exact approved key on every connection.

Only share invitations through a channel you trust. A stolen unused invitation
allows an enrollment attempt during its short lifetime; local authenticated Mac
approval is still required. Pair using the local QR scanner or explicit paste,
verify the server origin and compare the eight-digit code on both devices. The relay sees host/client routing metadata, addresses,
timing and ciphertext lengths, and can deny service; it cannot be made availability-
trusted by encryption. Registration abuse is rate/budget limited, not eliminated.
The single-instance limiter sees the TCP peer, which may be a shared reverse proxy,
unless `AFK_CLIENT_IP_HEADER` names a header that proxy overwrites. IPv6 callers are
limited per /64. `AFK_REGISTRATION=closed` stops new hosts from registering.
Phones can register only while the Mac has an invitation open, for five minutes at most, and
each invitation has a new code. When it ends, and on every connection, the Mac names the
phones it trusts and the relay revokes the rest and closes their tunnels, so a revoked phone
or an old invitation cannot fill the Mac's eight channels. Someone who sees an invitation
while it is open still can until it ends. A Mac older than this keeps its permanent code
until it is updated. The relay rechecks a connected Mac every 25 seconds. There is no remote
rotation of a stolen Mac token, since the thief could rotate it first: close registration
and delete the row from `hosts`. That token gives no access to content or shells.
Transport enrollment allows up to 64 non-revoked registrations per host in a rolling
24-hour window, serialized by a database host-row lock. Older attempts no longer
consume that budget; revoked rows remain to reject reuse of their credentials.
This budget does not confer device trust or replace local pairing approval.
Native HTTP registration and revocation responses are bounded to 64 KiB, including
responses without a declared content length.

Controlling even one shared shell runs commands as the Mac user and can access
that user's files and credentials, including other processes. Per-session permissions
are access controls, not OS isolation or command-level restrictions. Closing permission
only gates AFK's close action: a controller can still run `exit` or kill processes.
Read-only access can expose secrets printed by that session. The phone does not
expose a remote shell. No VM or sandbox is introduced by these controls.
Apple, SwiftTerm, NIO/BoringSSL and shell programs remain part of the trusted base.
Network replay is bounded in RAM. The Mac app also persists complete terminal output
and geometry in owner-only local session recordings until the user explicitly deletes
them. This intentionally includes any secrets printed by a shell; AFK does not apply
additional at-rest encryption. Rendered screens and requested history pages are sent only inside the authenticated
encrypted device transport; the relay cannot read them. The iPhone retains a bounded
window in memory, cleared on leave, disconnect, backgrounding or permission removal.
The disk row index on the Mac has the same owner-only permissions as its recording.
The list of terminals to reopen at launch (`Restore.json`) is owner-only and holds
session names, groups, folders and group start commands, never output; it never goes
to the relay, and reopening never replays earlier input or restores phone grants.
Browsing history cannot send input to a shell. OS crash reports, swap, backups and shell history are separate.
No secure memory-erasure guarantee is made.

Identity certificates expire after five years and fail closed. Automatic key
rotation, recovery and device migration are not implemented: re-pair deliberately;
never accept a changed fingerprint automatically. Reinstall/Keychain deletion can
require new enrollment. Unattended background host lifecycle, signed/notarized
public distribution, independent review, sustained fuzz/load tests, physical-device
validation and tested backup/restore remain release gates owned by @JesusPaz in #3.

## Reporting and monitoring

Report security issues privately to the maintainer without credentials or terminal
content. `/healthz` is process liveness, `/readyz` checks PostgreSQL, and `/metrics`
is Prometheus text with aggregate transport activity and rejects. Keep metrics
internal to the homelab; probes do not prove that a particular phone is authorized.
