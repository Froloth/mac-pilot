# Companion Protocol v1

> The key words MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY in this document are to be interpreted as described in BCP 14 (RFC 2119 and RFC 8174).

Status: wire contract, version 1. Publisher: the `mac-cu` daemon (`CompanionProtocol.swift`, `CompanionPublisher.swift`). Subscriber: a desktop companion app.

License of this specification: the text of this document and its JSON vectors are dedicated to the public domain under [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/). A subscriber is an independent implementation of this text. It does not need, and SHOULD NOT copy, code from mac-pilot.

## 1. Purpose

The protocol tells a companion what kind of desktop automation is in progress and which screen areas to keep clear. It carries activity categories, counters, clocks and rectangles. It never carries content.

## 2. Transport

- Socket: `~/Library/Application Support/mac-cu/companion-v1.sock`, a Unix-domain `SOCK_STREAM` socket.
- The parent directory MUST be a real directory (not a symlink), owned by the daemon's effective UID, mode `0700`. The publisher tightens an existing directory to `0700`.
- The socket MUST be mode `0600` and owned by the same UID. The publisher refuses to start when a non-socket or a socket of another owner occupies the path. It unlinks only the socket it bound, on daemon quit.
- The publisher listens only in the menu bar daemon (`mac-cu --daemon`). Unit tests, MCP probes and CLI helpers never open it.
- Direction is strictly one way: publisher to subscriber. A subscriber MUST NOT write. The publisher closes a connection on any received byte, end of stream or error. It accepts no commands.

## 3. Peer authentication

The publisher accepts a connection only when all of these hold for the peer:

| Check | Source | Required value |
| --- | --- | --- |
| UID | `getpeereid` | the daemon's `geteuid()` |
| Code identity | `LOCAL_PEERTOKEN` audit token → `SecCodeCopyGuestWithAttributes` | resolvable |
| Signature | `SecCodeCheckValidity` with `anchor apple generic` | valid |
| Ad-hoc flag | `SecCodeCopySigningInformation` flags | `kSecCodeSignatureAdhoc` clear |
| Team ID | `kSecCodeInfoTeamIdentifier` | `HY47J4787Q` |
| Signing identifier | `kSecCodeInfoIdentifier` | `com.froloth.pacepup` |

A rejected peer is closed before any byte is sent. At most four subscribers are connected at once. The check mirrors, but does not share or change, the RemoteSudo approval broker's peer check.

## 4. Framing

Each message is a 4-byte unsigned big-endian payload length `N` with `1 ≤ N ≤ 4096`, followed by `N` bytes of UTF-8 JSON holding one object. A subscriber MUST close the connection on a length outside that range. A subscriber MUST tolerate a truncated final frame followed by end of stream: the publisher can drop a slow subscriber in the middle of a frame.

## 5. Message

The object has exactly these keys. Any other key, or a missing required key, makes the message invalid. Key order is not significant; the publisher emits sorted keys without whitespace.

| Key | Type | Meaning |
| --- | --- | --- |
| `v` | integer | `1` |
| `epoch` | string | UUID, generated once per publisher launch |
| `seq` | integer | starts at 1 and strictly increases within an epoch (gaps allowed) |
| `issuedMs` | integer | host monotonic continuous milliseconds (`mach_continuous_time` scaled by `mach_timebase_info`) |
| `ttlMs` | integer | `3000` when `mode != "idle"` or `outcome != "none"`, otherwise `0` |
| `mode` | string | `idle`, `queued`, `observing`, `operating`, `foreground`, `tutor`, `approval`, `protected` |
| `risk` | string | `none`, `caution` |
| `queued` | boolean | another agent session is waiting for a mac-cu resource |
| `outcome` | string | `none`, `completed`, `failed`, `takeover`, `killswitch` |
| `tutor` | object | present if and only if `mode == "tutor"` (section 5.2) |
| `space` | string | `cg-global-pt-v1` |
| `primaryHeight` | number | primary display height in logical points; `0` when `avoid` is empty |
| `avoid` | array | 0–8 rectangles `[x, y, width, height]` |

### 5.1 Geometry

`avoid` rectangles are in global Quartz/Accessibility coordinates: logical points, origin at the top-left of the primary display, y growing downward. Every number is finite, `width > 0` and `height > 0`. The publisher snaps rectangles outward to whole points. To convert to AppKit's bottom-left space, use `y_appkit = primaryHeight - y - height`. Only `foreground`, `operating` and `tutor` carry rectangles.

### 5.2 Tutor summary

```json
{"completed":false,"current":2,"resolution":"focused","stepVerified":true,"tone":"verified","total":4}
```

| Key | Type | Values |
| --- | --- | --- |
| `tone` | string | `active`, `verified`, `warning` (`protected` never appears; see 6) |
| `stepVerified` | boolean | the current step's expectation is met |
| `completed` | boolean | the walkthrough finished |
| `resolution` | string | `focused`, `window_only`, `offscreen`, `window_hidden`, `target_not_found` |
| `current` | integer | 1-based step number, `1 ≤ current ≤ total` |
| `total` | integer | `1 ≤ total ≤ 20` |

## 6. Privacy invariants

- The message MUST NOT contain typed text, accessibility values, titles, labels or identifiers, app names, bundle IDs, PIDs, window titles, URLs, paths, session IDs, agent names, goals or tutor copy. The only strings on the wire are the enum values above, `cg-global-pt-v1` and the epoch UUID. The publisher's hook API accepts no strings.
- When `mode` is `protected` or `approval`: `risk` is `none`, `queued` is `false`, `tutor` is absent, `primaryHeight` is `0` and `avoid` is `[]`.
- A Tutor walkthrough on an OS security, settings or approval surface is published as `mode: "protected"`, with no step counts and no geometry.
- A subscriber MUST reject a message that violates these rules.

## 7. Activity reduction

Several activities can run at once (for example, an agent's `act` inside a foreground chain while a Tutor walkthrough is open). Each activity is a scope with its own token; a scope's end never removes another scope. The published `mode` is the highest-priority live scope:

`protected` > `approval` > `foreground` > `operating` > `tutor` > `observing` > `queued` > `idle`

Equal priorities resolve to the newest scope. `risk` is `caution` while any live non-sealed scope is cautionary. `avoid` lists the winning scope's rectangles first, then other live geometric scopes', without duplicates, at most eight. `queued` (and `mode: "queued"` when nothing else runs) reflects the coordination wait queue.

| mac-cu event | Published |
| --- | --- |
| `get_app_state` | `observing` for the read |
| `act` | `operating` with the window last read; `risk: caution` once an advisory risk is detected; ends with `outcome` `completed` or `failed` |
| Foreground chain | `foreground` with the target window, entered before the window is raised and ended after held inputs are released |
| User input during a chain / `Esc` twice | `outcome: takeover` / `outcome: killswitch` |
| Refusal on a protected target, secure field or credential sheet | `protected` for 1.5 s |
| Waiting for local or RemoteSudo app approval | `approval` |
| Tutor walkthrough | `tutor` with the window, the target and the Tutor pane as `avoid` |

`outcome` is a pulse: it stays for 1.5 s after the transition, then returns to `none`. A more significant outcome replaces an active pulse (`killswitch` > `takeover` > `failed` > `completed`), a less significant one does not.

## 8. Timing

- Mode, risk, queue, outcome and tutor changes are sent at once. Geometry-only changes are coalesced to at most one message per 100 ms, and the latest geometry is always delivered.
- While `ttlMs > 0` the publisher re-sends the current state every second. A subscriber SHOULD treat a non-idle state as expired `ttlMs` after `issuedMs` (same host clock) and fall back to idle.
- A new authenticated subscriber receives the current state immediately.
- Sockets are non-blocking with `SO_NOSIGPIPE`. Each subscriber keeps at most one started frame plus the newest unsent frame; older unsent frames are superseded. A subscriber that does not drain a started frame within 2 s is disconnected. The publisher's serial queue is the only place that waits on a socket.

## 9. Golden vectors

Epoch in all vectors: `00000000-0000-4000-8000-000000000001`. Each line is one payload (without the 4-byte length).

Idle:

```json
{"avoid":[],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":1000,"mode":"idle","outcome":"none","primaryHeight":0,"queued":false,"risk":"none","seq":1,"space":"cg-global-pt-v1","ttlMs":0,"v":1}
```

Operating with an advisory risk while another session waits:

```json
{"avoid":[[100,200,800,600]],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":2000,"mode":"operating","outcome":"none","primaryHeight":982,"queued":true,"risk":"caution","seq":2,"space":"cg-global-pt-v1","ttlMs":3000,"v":1}
```

Tutor, step 2 of 4 verified:

```json
{"avoid":[[100,200,800,600],[920,240,320,280]],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":3000,"mode":"tutor","outcome":"none","primaryHeight":982,"queued":false,"risk":"none","seq":3,"space":"cg-global-pt-v1","ttlMs":3000,"tutor":{"completed":false,"current":2,"resolution":"focused","stepVerified":true,"tone":"verified","total":4},"v":1}
```

Waiting for approval:

```json
{"avoid":[],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":4000,"mode":"approval","outcome":"none","primaryHeight":0,"queued":false,"risk":"none","seq":4,"space":"cg-global-pt-v1","ttlMs":3000,"v":1}
```

Completion pulse:

```json
{"avoid":[],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":5000,"mode":"idle","outcome":"completed","primaryHeight":0,"queued":false,"risk":"none","seq":5,"space":"cg-global-pt-v1","ttlMs":3000,"v":1}
```

The framed idle vector starts with the length bytes `00 00 00 CB` (203 bytes). `mac-computer-use/tests/companion-selfcheck.swift` checks these vectors byte for byte.
