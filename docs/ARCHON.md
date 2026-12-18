# Archon — implementation decisions

Companion to the design doc. That says what Archon should be; this records
what was actually built, and the choices made where the design left room.
Written as it was built, for review — anything here is changeable.

Status: **all pieces built and wired**, and revised on 2026-12-18 against the
review in `REVIEW-2026-12-18.md`. Still untested against real hosts — see
[Open](#open).

---

## The shape of it

Archon is **an ordinary chat** on a host you pick, with a skill that makes it
behave like a manager and a `archon` command that gives it reach.

That was the biggest decision. The design says Archon's LLM is "a session on
the host, the same kind a regular AgentHorde agent uses", and taking that
literally pays for itself: transcript, streaming, reconnect, multi-device sync
and the permission system all already work and are not reimplemented. The
alternative — a bespoke Archon runtime — duplicates ~3000 lines of chat
machinery and every reconnect edge case.

Consequences:

| | |
|---|---|
| Archon's chat id | reserved (`archon`), not a schema column — only one is active at a time, and moving hosts repoints its row rather than making a second |
| Hidden from the Agents list | filtered where the list is built, not in the database, so storage and catalog sync keep treating it as the ordinary chat it is |
| No Fork button | forking the manager would make a second manager |
| Changing its host | Archon settings (the gear), not the tab — once placed, the tab is its chat |
| Its workspace | `~/.agentdock/archon/workspace`, its own folder — Archon directs agents and never executes, so it has no reason to sit inside code it might be asked about but must not touch |

## Permissions

**Archon acts with the user's permissions. It is not a second authority.**

- **Allow all** — Archon may command the agent.
- **Ask** — the user wants to approve each tool on their own device. Archon is
  not that device, so it may look but not touch.
- **Not recorded** — treated as Ask.

That last row is a decision. Records written before this feature predate the
field, and an unknown permission is not a granted one. It fails closed; the
alternative would have silently handed Archon every pre-existing agent.

The choice was **never written down** before this — the app kept it per session
and passed it to `agents.ensure`, which dropped it. The daemon now records it
on the agent record, which is what the gate reads. The record is the *only*
durable copy: the app still keeps its own choice per session, so anything that
needs to know what the user decided has to read the host.

An agent Archon cannot drive is **still listed**, with the reason. Hiding it
would leave Archon unable to explain why work is not happening, where *"that
one is on Ask, switch it if you want me to run it"* is the useful answer.

The gate is applied in `archon goals`, inside `prompt`/`stop`, and — since
2026-12-18 — **on the relay path too**. That was the hole: `remote prompt` had
no gate at all, and bringing the agent's worker up to deliver the prompt passed
Allow all unconditionally, which `agents.ensure` then wrote onto the record. So
one relayed prompt to an agent on Ask rewrote the user's own choice
permanently, silently, and for good. The relay reads the record, refuses with
the same words `directory.refusal_for` uses, and passes the recorded policy
into `ensureForRelay` rather than a constant.

Reading those records is also what lets an agent on another host carry
`permission`/`commandable`, and what brings `archon done` back: that command
writes its note onto the host record, while the Archon tab reads the app's own
`archon_managed` table, so a finished goal went on reporting itself as running.
The relay reconciles the two while it lists agents.

## Auto-management

The user switches an agent on and gives it a goal. Archon works toward it, and
when it is met **switches the agent off and leaves a note, in one step**. A
toggle left on beside a note would read as work still running.

- **A goal is optional.** Switching an agent on works on its own; without a
  goal Archon keeps that chat moving the way the user would and interrupts
  them only when it matters. Asking for a brief first turned switching an
  agent on into paperwork, and the common case needs no brief at all.
- **An agent on the default goal has no finish line** and stays on until the
  user says otherwise. Only a written goal can be "met".
- The **permission gate still decides**. The toggle is the user's intent; the
  permission is their authority, and the narrower wins.
- The note must carry the fact that settles it — *"CI green on main since
  14:02; the flake was a missing await"* — not "completed successfully". The
  skill says so explicitly, and also says not to mark a goal done because an
  agent claimed it was.

Kept in its own table (`archon_managed`), not columns on `chats`: this is
Archon's brief *about* an agent rather than something the agent has, and it is
deleted with the chat.

## Reaching other hosts

Archon runs on one host but manages agents on all of them, and **has no
credentials for the others** — those are the user's and live in the app, which
already holds a connection to each host it can see.

So the app is the route:

```
Archon (host A) → host A's daemon → a live app → host B
```

- A relayed call goes to **one app at a time**, oldest route first, falling
  through to the next on a write failure or when that route's share of the
  budget runs out. It used to be broadcast to every connected app on the
  theory that whoever could do it would reply — but every app that received it
  *performed* it, so a user with a phone and a laptop open got each of Archon's
  prompts twice. There is still no routing table: the fall-through is what
  replaces it.
- The **call id is per-run and per-call, not a counter**. The app remembers
  which calls it has performed so a redelivery cannot prompt an agent twice,
  and a restarted daemon numbering from `relay-1` again made every call look
  like one already answered — Archon heard "No app answered within 60s" with
  the app sitting right there. The app also clears that memory when the link
  re-establishes.
- The **one call id is kept across the fall-through**, and the app derives the
  agent's message id from it. If a second route does end up running the same
  work, the host's own repeat guard sees one prompt rather than two.
- **No app connected is an answer, not an error.** The user's app being closed
  at 3am is normal. Unanswered calls time out for the same reason, and a second
  app replying after the first is ignored. `archon.routes` answers from the
  daemon rather than through an app, because "can anything route for me?" is
  the one question an app has to be present to answer.
- A route is **expired if it goes quiet**. A wedged SSH tunnel keeps accepting
  writes long after the app behind it stopped answering, so the app
  re-subscribes on a timer and a subscriber unheard-from for five minutes is
  dropped. Without that, Archon's calls kept being handed to a dead route.
- Hosts are **probed in parallel** when listing agents, 8s each. Sequentially,
  four hosts could spend 48s answering a call Archon waited 20s for, and was
  told "no route" by a relay that was working perfectly.
- A relay subscriber **never receives the token stream** — only the calls meant
  for it, the same discipline as the digest subscription.

## Visibility

**Every command Archon runs is written down and shown in its tab** — what ran,
on which agent, whether it worked.

- Recorded **by the command runner, not inside each command**, so acting
  without it being visible is not something Archon can choose.
- **Refusals are logged too.** What it was stopped from doing matters as much
  as what it did.
- **Reading and listing are left out.** Archon runs those on every wake;
  logging them would bury the real actions under its own housekeeping. `read`,
  `status` and `remote read` were logged anyway until 2026-12-18, so the tab
  disagreed with its own description of itself.
- The app reads the log **from the daemon, not from Archon** — the point of a
  log is that it can be checked without asking the thing being checked. That
  read is **read-only**: opening Archon's store creates its folder and an empty
  database, which on a host Archon has never run on is a lie told in files.
- Bounded, because it grows with every wake forever otherwise — trimmed by the
  command runner, not only by the wake loop, since a host whose Archon is only
  ever spoken to never wakes. A failed log write never fails the command that
  already happened.
- The store is **WAL with a 30s busy timeout**. Three processes open it: the
  `archon` command, the wake loop, and the daemon answering the app. On the
  default journal a wake landing while the user read the log failed the whole
  command with "database is locked".

## Waking

Four triggers: a chat message, a due schedule entry, a carried-over Automate
job, and a proactive tick every 15–30 minutes.

**ADSM is the process that runs the loop.** It is already long-lived on the
machine Archon lives on, and it is the only thing that can hand Archon's
session a prompt. It starts the loop only where `agents/archon.json` exists —
every host runs ADSM, one runs Archon — and a wake brings that session up from
its own record first, because a wake delivered into no session does nothing at
all. Until this, nothing started the loop: `archon schedule` wrote rows no
process ever read, and the skill's promise of waking on a timer was
prompt-level fiction.

Three behaviours worth naming:

- **A missed repeat rolls forward in whole periods.** A daemon asleep for an
  hour fires a five-minute timer *once* on waking, not twelve times.
- **A proactive tick decides from records before touching a host.** ADSM stops
  idle workers after 15 minutes, and a tick on that same cadence that
  reconnected regardless would keep resurrecting exactly the workers the reaper
  had just stopped. A tick that finds nothing pending sleeps without opening a
  bridge.
- **A wake can reach this host and no other.** The relay needs an app, and at
  3am there is not one. That is the designed state, not a degraded one.

## Voice

Deepgram, both directions — transcription in, spoken replies out. It handles
**speech only**; the reply comes from Archon's agent session, so nothing in the
voice path talks to a model.

- Returns **audio as bytes rather than playing it**, keeping playback a
  separate decision and the class testable without a device.
- Settings are **resolved per call**, so a key added in settings takes effect
  immediately.
- Settings are **passed in rather than read from `SecureStore`** — on desktop
  that store reads files through `path_provider`, which no unit test can reach.
- A **cancelled recording never reaches Deepgram**, and a failed transcription
  cannot strand the mic in "transcribing…". Both are pinned by tests.
- A take **ends at 90 seconds and is sent**, not discarded. Hands-free latches
  the mic and offers no Stop button, so a conversation turn the user walked
  away from held the microphone open for as long as the app stayed in the
  foreground. Sent rather than dropped because they did say something; the
  service signals the cap and the bar decides, since only the bar knows where
  the text goes.

Capture is 16 kHz mono WAV: what Deepgram wants, and a fraction of the bytes of
anything richer, which matters on a phone connection. Playback needed a package
the repo lacked (`audioplayers`); `record` captures but cannot play.

## Shipping

Archon rides the same upload as ADSM, with a test asserting **every module is
listed in the app's assets** — one left out reaches no host, and the failure
would look like Archon simply not working.

Anything that changes what a host runs needs the **ADSM version bumped on both
sides**, or already-provisioned hosts never receive it. That mistake shipped
once already (`chats.fork` was unreachable on every existing host) and there is
now a test reading `VERSION` out of `protocol.py` and asserting the app agrees.

---

## Built in parallel

Four pieces were built concurrently by subagents, each confined to new files
with tests, and integrated here. The shared wiring — providers, the composer,
the coordinator — was kept out of them deliberately: it is the one thing
concurrent work reliably corrupts.

- **Relay (app side)** — subscribes on Archon's host only, not every host;
  Archon runs in one place and subscribing everywhere would open SSH bridges
  for nothing. Every action answers within a budget under the daemon's
  timeout, so a call never dies in silence. A `callId` is claimed before the
  work runs, so a redelivered call cannot prompt an agent twice. **Archon may
  not prompt itself** — that loop would bill every lap.
- **Skill deploy** — Claude root only, and it throws rather than degrading: a
  skill written to a relative path is exactly the silent "Archon acts like a
  plain agent" failure it exists to prevent.
- **Wake loop** — surveys from records; only counts agents Archon may actually
  drive, because waking a paid turn over an agent set to Ask is the worst
  trade available. Only wakes that produced work are logged, so the tab is not
  filled with "nothing happened".
- **Voice bar** — hold-to-talk with slide-away-to-cancel on a raw pointer
  listener, so the gesture arena cannot steal a take mid-word.

Relayed commands bring a stopped worker up on **the permission the user
already set**, never a widened one. The relay refuses anything on Ask before it
gets that far, and the policy it passes is read from the record rather than
assumed — this was the claim the documentation made while the code did the
opposite, which is worse than not making it.

## Moving hosts

Archon's state is one folder, `~/.agentdock/archon`, precisely so that moving
is a folder move. **Placement carries it**: gzipped tar out through the app and
in on the far side, workspace excluded (placement recreates it), and the
database deleted on the target before extracting — a stale write-ahead log left
beside a replaced database is how a copy becomes a corrupt copy.

A failed copy **fails the move**, in the same order and for the same reason as
a failed skill install: an Archon on the new host with no timers, no memory and
no record of what it has done is a different Archon, and settings promises the
move brings its memory along.

## Open

1. **Nothing has run against a real host.** Every layer is unit-tested and the
   app builds, but Archon has not yet been placed, woken, or asked to manage
   anything end to end. That is the next thing to find out, and the most
   likely source of surprises.
2. **The wake loop reaches ADSM only on a version bump.** It is started from
   `Daemon.start`, so a host already running a current ADSM keeps the daemon it
   has until `protocol.VERSION` and `kRequiredAdsmVersion` move. The same is
   true of every relay change here.
3. **Absorbing the Automate jobs.** The editor moved under `/archon/schedule`;
   Archon does not run those jobs yet.
4. **"Changed since I last looked" is an in-memory watermark.** After a restart
   the first tick treats every managed agent as changed and gives Archon one
   catch-up look — cheap and self-correcting, but it is a restart-triggered
   paid turn. Worth persisting if that is not wanted.
5. **The relay reads agent records over SSH, once per host per listing.** It is
   one `cat` of a small directory, and it runs beside the daemon's own listing
   rather than after it, but a host-side RPC would be cheaper. Adding one needs
   a method name, which this change deliberately avoided.

## Deliberately not done

- **Merging context across hosts.** The design rules it out unless the work is
  genuinely shared, and how "same repo" is detected is still an open question
  in the design itself.
- **Archon executing anything.** Enforced by not giving it the means: its tools
  are a directory, a prompt command and a scheduler.
