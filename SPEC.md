# DrivePark: v1 Engine Spec

Name: DrivePark (settled 2026-09-01). CLI command: `park`. Date: 2026-08-31.
Evidence base: live diagnostic session on mac-lan with a TerraMaster 3-bay DAS
(volumes Backup, Plex, Bottom Drawer; all APFS; TDAS USB bridge). Behavior was
identical with the enclosure connected through the ProDock TB4 and connected
directly to the Mac, so the enclosure bridge is the governing hardware fact.

## 1. Problem statement (what the evidence showed)

1. Eject tools in this category act on the synthesized APFS container
   (disk5/7/9), never the physical disk underneath it (disk4/6/8). Disk
   Arbitration reports success in ~8 ms and macOS re-synthesizes the container
   from the still-attached physical store. The mapping that would prevent this,
   APFS container to physical store, is absent from the source I read.
2. Even a correct physical-disk eject does not stick: the TDAS bridge reports
   its media as Fixed (non-removable), so the eject verb cannot detach it.
   `diskutil eject disk4` printed "ejected" while disk4 remained attached with
   identical IORegistry ids (no re-enumeration ever occurred).
3. One volume unmount needed 3 solicitations over ~11 s with zero user
   feedback. Slow unmounts with silent progress read as "broken."
4. No existing tool verifies outcomes. They report the request's callback
   status, not the machine's actual state afterward.

Conclusion: on fixed-media multi-bay enclosures, "eject" is the wrong verb.
The correct product verb is PARK: unmount everything, verify it, hold it
unmounted, and state plainly when the enclosure is safe to power off.

## 2. Definitions

- Enclosure: all physical disks sharing one USB device ancestry (matched by
  vendor/product/serial and topology so it survives replug and port changes).
- Parked: every volume on every disk of the enclosure is verified unmounted
  AND remount attempts are being vetoed.
- Verified: a state read back from the system after the operation, never
  inferred from an operation's return status.
- Blocker: a process holding open files on a volume, causing a busy dissent.

## 3. Core loop

DISCOVER -> WAKE -> UNMOUNT -> VERIFY -> PARK (hold) -> REPORT, plus UNPARK.

1. DISCOVER. Enumerate external physical disks; map each APFS synthesized
   container to its physical store and each volume to its container; group
   disks into enclosures via IORegistry USB ancestry.
2. WAKE. One uncached 64 KB read from one volume on every disk this run will
   unmount, all at once, bounded at 15 s (less before sleep), so drives that
   had spun down are spinning before any unmount is asked for. Without it,
   fseventsd's approval times out on a sleeping tower and the drive it had
   not reached spins up inside its unmount (2026-10-11, section 10).
3. UNMOUNT. Per disk, sequentially (never parallel ejects at one bridge):
   unmount every volume in the container via Disk Arbitration. On busy
   dissent, enumerate blocker PIDs (libproc/proc_listpidspath), report app
   names, offer remedies (quit app, pause Spotlight for the volume, wait).
   Retry ladder: immediate, +2 s, +5 s, +10 s. Force is opt-in only, never
   default.
4. VERIFY. Re-read mount table and Disk Arbitration descriptions. A volume
   counts as unmounted only if the fresh read says so. Report per disk.
5. PARK. Register a Disk Arbitration mount-approval callback and dissent any
   automount of managed volume UUIDs while parked. This is the feature the
   incumbents lack: it keeps a re-presenting bridge from silently remounting.
   Additionally attempt a physical-disk eject as a courtesy spin-down (many
   fixed-media bridges spin drives down on STOP UNIT), only on disks this run
   unmounted a volume on (field test 2026-10-02), and report its true
   effect honestly: "spun down" or "no effect", never "ejected" unless the
   device actually detached on re-read.
6. REPORT. Single line of truth: "Tower parked. Safe to power off." or the
   named reason why not, per disk, with the blocking process when known.
7. UNPARK. Drop the veto, mount volumes, verify mounts, report.

## 4. Failure taxonomy

- Busy dissent -> name blockers, remedies, retry ladder.
- Timeout/slow unmount -> live progress ("Plex: flushing, attempt 2/4").
- Fixed media -> park semantics; never promise detach.
- Disk vanished mid-operation -> treat as parked if volumes gone; re-discover.
- Partial park (2 of 3 disks) -> overall state is NOT PARKED; say which disk
  and why. No green light on partial success. The disks that did park stay
  held (2026-10-10, section 10); the one that refused is left mounted and
  unvetoed.

## 5. CLI v1 surface

- `park status`   read-only tree: enclosures, disks, volumes, mount state.
- `park now`      run the core loop; `--hold` keeps the veto active until
                  Ctrl-C or `park mount`.
- `park mount`    unpark (mount managed volumes). Named `park release`
                  until 2026-09-07; dated entries below keep the old name.
- Exit codes: 0 parked/ok, 1 partial, 2 failed, 64 usage.

## 6. Non-goals for v1

No privileged helper (user-level unmounts sufficed in the diagnostic; add a
helper in v1.5 only if real dissents demand it), no encrypted-APFS unlocking,
no localization.

Superseded 2026-09-01: this section used to rule out the menu bar UI and sleep
automation. Both shipped. The menu bar app wraps the engine, and automatic
parking on sleep, display-off and screen lock landed in v0.2.

## 7. Verification principle (the product)

Never report success from a callback. Every claim the tool makes is a fresh
read of system state. This is the differentiator: on the day of the diagnosis,
both `diskutil` and a paid ejection utility reported "ejected" while all three
disks stayed attached.

## 8. Test plan (this hardware is the test bench)

- T1 park while idle (baseline; today's conditions).
- T2 park while Plex is actively serving a file (blocker naming).
- T3 park during a Finder copy onto Bottom Drawer (busy dissent + retry).
- T4 while parked, try to mount from Disk Utility (veto must dissent).
- T5 park, power tower off, power on, unpark (rediscovery by serial).
- T6 fourteen consecutive days of daily use with a one-line log per run.
Exit criterion for v1: 14/14 clean parks with truthful reporting.

## 9. Tech

Swift 6, SwiftPM executable, macOS 14+. DiskArbitration + IOKit + libproc.
v0 discovery parses `diskutil list -plist` / `diskutil info -plist` (stable,
read-only); all mutating operations go through Disk Arbitration natively.
Reference implementation for DA patterns: nielsmouthaan/ejectify-macos (MIT),
consulted but not copied.

## 10. Backlog from field tests

- T2 (2026-08-31, passed): blocker naming worked; IINA correctly identified.
  Two improvements surfaced:
  1. Translate DA status codes to plain words ("volume is busy") instead of
     raw hex like `DA status 0xc010`.
  2. Partial park should still hold: when 2 of 3 disks park, `--hold` should
     veto remounts for the parked subset instead of exiting. Today it exits 1
     before the hold engages. DONE 2026-10-10, in the engine for the app and
     the CLI alike; see "Partial parks keep what parked" below.
  3. Consider naming the file(s) the blocker has open, not just the process.
- T4 (2026-08-31, passed): with `--hold` active, `diskutil mount disk9s1`
  failed with the veto's own message: Parked by park. Release restored 3/3.
  Improvement surfaced:
  4. Flush stdout after each print (setvbuf/FileHandle) so `--hold` progress
     is visible when stdout is a pipe, not only a terminal.
- Notifications refused at registration (2026-09-01, OPEN).
  UNUserNotificationCenter reports authorizationStatus denied with
  "Notifications are not allowed for this application", and no prompt is ever
  shown. The app never appears in ncprefs at all, so macOS refuses before any
  of our code runs. Chimes are unaffected, because NSSound carries no such
  requirement, and that is the only reason the undock signal survives this.

  Ruled out by test rather than by reasoning, each one its own build and
  relaunch. Ad-hoc signing: re-signed with Developer ID, hardened runtime,
  timestamped, still denied. A stale daemon: usernoted killed and restarted,
  still denied. Install location: run from /Applications rather than the home
  folder, still denied. Notarization: submitted, Accepted by Apple, ticket
  stapled, installed by mounting the disk image and copying across the way a
  buyer would, still denied. An incomplete bundle: NSPrincipalClass, PkgInfo,
  a Resources directory, CFBundleInfoDictionaryVersion and the other keys
  Xcode always writes, all added, still denied.

  Untested and worth a fresh look. Whether LSUIElement is the blocker, though
  many menu bar apps post notifications happily. Whether this is macOS 27
  behaviour on build 26A5406e rather than anything about this app, which is
  the one hypothesis nothing here can rule out from inside. The diagnostics
  that produced every answer above live in the app and read back with
  `defaults read com.wiltonblake.drivepark`.
- Notch cards through Transom (2026-09-03, passed on hardware). The way
  around the banner refusal above, and the first working visual signal this
  app has had. Transom is a notch app on this Mac with a token-secured HTTP
  API on 127.0.0.1 and a transom:// URL scheme; DrivePark posts the same three
  sentences the notifier writes. Verified end to end: a real park of the three
  TDAS bays posted "Safe to undock" at 16:19:21, and a scoped park of Plex
  against a held file posted "Park failed, do not undock. Still mounted: Plex.
  Blocked by Plex: sleep (pid 61786)", persistent. Both confirmed in Transom's
  own history file, not inferred from an exit code.

  Two doors. The HTTP one needs a token and returns a real 200, which is the
  only channel that can tell delivered from swallowed. The transom:// one
  needs nothing, which is why it is the default: the notch works the moment
  DrivePark is installed. Transom's Keychain item is not readable from another
  process here (errSecItemNotFound, recorded as diag_transomKeychain), so the
  token is pasted in once through Set Transom token…, and the Keychain read is
  kept only as a first attempt in case that ever changes.

  Known limit, and it matters for this particular signal: Transom holds
  automation posts while a Focus mode is on, and shows them in the digest
  afterwards. Both verified cards came back with held: true. A card that says
  do not unplug is not the same kind of message as a build notification, and
  there is no field in schema v1 to say so. Raised as a Transom question, not
  a DrivePark one.

- Global shortcut (2026-09-01, passed on hardware). Control Option Command P
  registered through Carbon RegisterEventHotKey with no Accessibility
  permission requested, fired from outside the app, and toggled correctly in
  both directions: one press parked the tower, a second press released it, with
  all three volumes verified mounted afterward on a fresh read. This is the
  trigger that matters on a machine where idle sleep is held off by a power
  assertion, because it is the only one the user drives deliberately.
- Park timing, measured (2026-09-01). Six scoped parks across two TDAS bays,
  each followed by a release. Unmount durations in order: 11.26, 0.59, 0.79,
  0.51, 0.91, 10.83 seconds. Median sits under a second, and end to end a park
  runs about two seconds including discovery and the verify re-read.

  The distribution is bimodal rather than an average with noise around it. Four
  runs finished under a second, two took roughly eleven, and nothing in
  between. Both slow runs completed on a single solicitation instead of
  climbing the retry ladder, so the Disk Arbitration unmount call itself
  blocked for eleven seconds, and neither named a blocking process. The eleven
  seconds in the founding diagnostic came from three solicitations spread over
  a similar span, which is a different mechanism landing on the same number.
  What imposes the eleven is not yet known and is worth chasing.

  For the sleep path the tail matters and the median does not. Three volumes
  each drawing the slow case is thirty-three seconds against a twenty second
  budget, inside a macOS grace window of roughly thirty, so a sleep-triggered
  park of a full enclosure can genuinely run out of time. That is what the
  deadline is for. The report then has to say two of three parked and name the
  one it did not reach.
- Manage list, and a false assurance (2026-09-01). Volumes DrivePark must
  never touch, keyed on volume UUID. Disk-level identity is not reachable on
  this hardware: all three TDAS bays report the same IORegistryEntryName, the
  same MediaName and the same DeviceTreePath, and two of them the same byte
  size. There is no whole-disk serial to key on. `diskutil list -plist`
  already carries VolumeUUID for APFS volumes and for plain partitions, so the
  key costs no extra process launch and no extra place to hang. Ignored is
  absolute. Park Tower does not override it, naming the drive does not override
  it, and a disk carrying a mounted ignored volume is never spun down, because
  spinning the disk down under that volume breaks the same promise by another
  route.

  Building it produced a lie of the exact kind this project exists to prevent.
  `UserDefaults.standard` resolves per process, so `park ignore T7` wrote to a
  domain named after the CLI executable while the app read its own bundle
  domain and saw an empty set. The CLI printed "DrivePark will not unmount it"
  anyway, about a drive that was mid-copy at the time. Both processes now share
  one explicit suite. The general form is worth keeping: a setting is not saved
  until the process that acts on it has read it back.
- Veto ownership (2026-09-01, two defects out of one incident). The menu bar
  app was holding a mount veto over Plex and Backup. It survived a full power
  cycle of the enclosure and refused every remount attempt afterward, which is
  the standing-park-rule differentiator working correctly on real hardware, and
  it is also how the two defects surfaced. Killing the app cleared it and both
  volumes mounted on the next attempt. Scope note, because the first draft of
  this entry overreached: Bottom Drawer was never part of the test, so nothing
  here establishes whether the veto covered it. Wekesa mounted that one
  himself.
  1. `park release` cannot clear a veto the app holds. `parkedVolumeUUIDs`
     lives in process memory, so the CLI clears its own empty copy, reports the
     app's dissent string back to the user, and stops there. No remedy short of
     quitting the app. Telling the truth and offering no way out is half a
     product. The CLI needs to reach the app, or at minimum name the app as the
     holder and point at the menu.
  2. A park that unmounts nothing still arms the veto. After a run that
     verified three unmounts, `stillMounted.isEmpty` is true. When nothing was
     mounted in the first place it is true as well, and the code has no way to
     tell those two events apart, so a stray park against already-unmounted
     drives arms a standing veto over them and says nothing about it. Parked
     has to mean this run verified these volumes unmounted.
- Attributing a state change to your own fix (2026-09-01, the reasoning error
  behind the entry above). That draft claimed all three volumes mounted on
  their own once the veto died, and leaned on Bottom Drawer as the proof.
  Bottom Drawer was never in the experiment. A person unparked it by hand while
  the session was reading status. A fresh read tells you what is true and never
  tells you who did it, so an isolation test covers exactly what it toggled and
  nothing else, and on a machine with someone sitting at it that gap is where
  false causes get written down.
- Sleep acknowledgement, a v0.2 design rule. kIOMessageSystemWillSleep holds
  sleep open until IOAllowPowerChange answers, and macOS waits roughly 30 s
  before it stops caring. The retry ladder alone can burn 17 s in sleeps before
  any unmount work happens, so a sleep-triggered park runs against a 20 s
  deadline, and a backstop acknowledges at 22 s whatever the park managed.
  Sleep is never vetoed. A drive tool that keeps your Mac awake is a worse bug
  than an unparked drive.
- Enclosure stall (2026-08-31, found by accident, fixed the same night). The
  TDAS bridge stopped answering `diskutil info` on all three bays while
  `diskutil list`, `df`, and `diskutil info` on the internal disk kept working.
  Every diskutil call the tool made blocked in read() with no timeout, so the
  CLI hung forever and the menu bar app's 30-second refresh timer stacked up a
  new hung child process every cycle, in silence, six of them before anyone
  looked. A tool that promises the truth about stuck drives cannot hang on one.
  Fixed: a 10 s timeout on every diskutil call, both pipes drained because an
  undrained stderr is its own deadlock, a timed-out disk reported as NOT
  ANSWERING instead of with "?" in every field, and a refresh timer that
  refuses to overlap itself. Verified against the live stall: 30 s to a full
  honest report, where the previous build never returned at all.
- Non-APFS support shipped (2026-08-31): discovery now includes direct
  partitions (exFAT, FAT32, NTFS, HFS+); proven against a software exFAT
  drive that DrivePark unmounted, ejected, and fully detached. `--only diskN`
  scopes park/release to one disk. Remaining edge cases: partitionless
  "superfloppy" volumes, and APFS containers spanning multiple physical
  stores (Fusion-style).

### Turning the watchdog off killed the app, 2026-09-03

Wekesa flipped "Keep DrivePark running" and the menu bar icon disappeared. It
never came back, and there was no crash report, because nothing crashed.

The log is unambiguous:

```
12:18:19.681  agent [61239]  xpcproxy spawned with pid 61239
12:19:16.419  DrivePark[61239] (AppKit) perform action for menu item
12:19:16.439  agent [61239]  removing job: caller = smd
12:19:16.443  agent [61239]  exited due to SIGTERM | sent by launchd[1]
12:19:16.443  gui/501        removing service: com.wiltonblake.drivepark.agent
```

Twenty milliseconds from the click to `caller = smd`, which is
`SMAppService.unregister()`. Four more to a dead process. The LaunchAgent's
`BundleProgram` pointed at `Contents/MacOS/DrivePark`, so the running app was the
job, and launchd removes a job by killing it. Switching the watchdog off killed
the thing it was watching, every time, and no code could have caught it: the code
that would have noticed was inside the process being killed.

Two smaller defects rode along. The status verification in `setEnabled` sits after
the `unregister()` call and was unreachable on that path, so a function whose own
comment says never swallow the failure swallowed it by ending mid-body. And
`SingleInstance.claim()` would have killed any replacement copy launched before
the unregister, because that copy was unsupervised and saw the old one still
alive.

DrivePark also appears in `JetsamEvent-2026-09-03-121822.ips`, at 1930 resident
pages, state active. That report snapshots all 777 live processes. Reading its
presence there as the cause would repeat the 2026-09-01 error of asking what
changed and answering with who changed it.

**The fix, and the two versions of it that did not work.**

First attempt: a separate `DriveParkWatchdog` executable in `Contents/MacOS`, with
the agent pointed at it. It compiled, and run by hand it worked, printing
`watching /Users/blake/Applications/DrivePark.app`. launchd refused to spawn it:

```
Could not find and/or execute program specified by service
Service could not initialize: copy_bundle_path(...), error 0x6f
last exit reason = OS_REASON_CODESIGNING
LWCR = { signing-identifier => com.wiltonblake.drivepark,
         team-identifier => 4G2DZU69L8, validation-category => 6 }
```

The job carries a launch requirement generated from the app that registered it. A
nested helper signed under its own identifier fails that requirement. Signed under
the app's identifier it fails code-signing validation instead. Both were tried.

What ships is one binary in two modes. launchd sets `XPC_SERVICE_NAME` to the job
label, so the agent-started process knows what it is and enters the watch loop
before SwiftUI builds a scene, putting nothing in the menu bar. `BundleProgram`
never changes, which means no installed copy has to be re-registered to receive
the fix. Unregistering now kills a process that owns no window and holds no veto.

**A third thing, found on the way.** The plist said `DriveParkWatchdog`,
`backgroundtaskmanagementd` had read `DriveParkWatchdog`, and launchd still
reported `program identifier = Contents/MacOS/DrivePark`. launchd keeps whatever
job definition it was handed at registration; `launchctl kickstart` runs that
stale one rather than the plist sitting on disk. `launchctl bootstrap` is no way
out, since `BundleProgram` resolves only inside the SMAppService context and the
call fails with an I/O error. So the app fingerprints its own agent plist now and
re-registers when the digest changes. That covers every future update that
touches the agent.

**And a fourth, caught by the compiler.** `Watchdog()` was built as a temporary,
so every `[weak self]` capture in the observer and the timer resolved to nil the
moment `run()` was called. It would have reported for duty and watched nothing, in
complete silence. It is a static now.

**And a fifth, caught by the test.** Quit was implemented as a ten-second stamp.
The watchdog read it, honoured it, cleared it, and five seconds later the poll
found no stamp and relaunched an app a human had just closed. Quit is not a
window, it is a state. The watchdog latches until it sees the app running again,
and the stamp still expires so a stale one cannot wedge a fresh watchdog after a
reboot, where launching the app is the right thing to do.

**Regression suite, 7 of 7 on live hardware.** One UI copy and one watchdog with
the agent running. The job removed while the app keeps its process id, which is
the defect. `kill -9` on the app answered by a relaunch. An orderly quit that
stays quit through later polls. A manual reopen that clears the stand-down and
resumes the watch. Exactly one icon throughout. Count instances with `pgrep`, not
by eye: two processes can render one visible icon while the menu bar refreshes.

### `park release` can now clear a veto the app holds, 2026-09-04

Open since 2026-09-03, and the last item in this file that broke a promise
rather than leaving one unverified.

The veto is a Disk Arbitration mount-approval callback registered on a DASession
and gated by `parkedVolumeUUIDs`. Both live in one process's memory, and that is
not an implementation detail that can be factored away: DA dissent comes from
the process that registered the callback. `park release` in a second process was
clearing its own empty copy of the set, attempting a mount, catching the app's
own dissent string, and printing it. It told the exact truth and offered no way
out.

So the holder publishes the fact that it is holding, and a release is now a
message to the holder rather than a reach into its memory. `VetoBroker` carries
the state in the shared preferences suite and rings a distributed notification
as a doorbell. Three things fall out of that:

`park status` names the holder by process and pid. A `park now --hold` in
another terminal holds a real veto and listens for nothing, so the CLI says so
and points at the Ctrl-C rather than pretending it can help.

The holder record carries a pid and is checked for liveness on every read. A
veto dies with the process that registered it, so a record left behind by a
crash describes a hold that no longer exists, and acting on it would block a
release that would otherwise have worked. Confirmed by test: after the holding
process was killed, the next `park status` stopped naming it and swept the
record.

The requester never assumes. It reads the answer back, and an unanswered request
is reported as unanswered.

**The wrong answer this produced first, and the fix for it.** The first version
had one signal doing two jobs. A remount of three volumes took longer than the
fifteen second wait, so the CLI printed "DrivePark did not answer, the veto is
still up" while the app was mid-remount, and the answer landed seconds later
reading 3 of 3 mounted. The stored answer key was the proof:

```
{ mounted = 3; nonce = "1696670A-CAE6-4975-8040-30BC6ABD0FFB"; total = 3; }
```

Being early is not the same as being ignored, and a drive tool that confuses
them tells the user the opposite of the truth. There are two acknowledgements
now. The holder writes an ack the instant it picks the request up, before it
starts work, and the CLI waits five seconds for that. Then it waits up to three
minutes for the result, saying that it is waiting. Past three minutes it refuses
to guess which way it went and sends you to `park status`, which reads the disks
instead of the conversation.

**Verified on the tower, both branches.** With `park now --hold` holding, status
named `park` and its pid, `park release` refused and pointed at the Ctrl-C, and
killing the holder swept the record. With the app holding after a park driven by
its own global shortcut, status named `DrivePark` and its pid, and `park
release` printed the handover and then 3 of 3 mounted, which a fresh read
confirmed.

One rough edge left on purpose. `park now` without `--hold` publishes a holder
record and then exits, so for a moment the store names a pid that is already
gone. The liveness check is what covers it, which is the job it exists for, and
teaching the CLI to predict its own lifetime would buy nothing the check does
not already give.

### Shortcut recorder, watched working, 2026-09-04

Nobody had ever opened this panel. The code shipped, no one saw it run, and that
is the same standing as not built. Driven through the menu with System Events on
the tower:

The menu item opens a panel titled DrivePark Shortcut carrying Save, Use Default
and Cancel, and Save stays disabled until it captures something. Pressing ⌃⌥⌘K
printed ⌃⌥⌘K in the preview and lit Save. Saving stored code 40, modifiers 6400,
display ⌃⌥⌘K, and the app re-registered and reported no conflict.

Then the part that matters, because a stored shortcut isn't a working one. With
all three volumes mounted, the old ⌃⌥⌘P did nothing and status still read 3 of 3
mounted. The newly recorded ⌃⌥⌘K parked all three and left the app holding the
veto. Use Default put ⌃⌥⌘P back and re-registered it.

**One path stays unverified, and this method can't reach it.** The guard that
refuses a combination macOS already owns never fired, because System Events
can't deliver a real system combination to the app. macOS claims it first, which
is precisely the premise the guard rests on. Reaching it needs either a stubbed
SystemShortcuts table or a combination the table lists that Wekesa has switched
off in System Settings. Recorded here rather than counted as passing.

### Disk images get a real switch, 2026-09-04

Last v0.2 parity item. `PARK_INCLUDE_VIRTUAL=1` had been doing this job since
the filesystem tests, and an environment variable is not a setting.

**Dropping `physical` is not how you opt in.** Measured on the tower:
`diskutil list external physical` returns 3 whole disks and `diskutil list
external` returns 22. Only sixteen of the extra nineteen are disk images. The
other three are disk8, disk9 and disk11, the APFS synthesized containers for the
tower itself, which discovery already maps back to their physical stores.
Admitting those as whole disks would count every volume on the tower twice and
offer to eject a container.

So the wide list is a candidate list. Each candidate survives only if diskutil
calls its protocol Disk Image, which costs no extra process launch because the
info call already runs for every disk. An enclosure that won't answer an info query
doesn't get the benefit of the doubt, because an unanswered query isn't evidence
of anything.

`external` itself is never relaxed. It is the one thing keeping the boot disk
out of a tool whose whole job is unmounting volumes, and on this Mac the
internal SSD reports Device Location: Internal.

Off by default. Whether it's safe to unplug the enclosure shouldn't change
because a .dmg happens to be open. `park images [on|off]` in the CLI, a toggle
under Drives in the menu, and `park status` says so in the listing so a volume count is never unexplained. Verified: 3 disks off, 19 on, 3 off again, set from
the menu and read back by the CLI and the reverse, and the env variable still
forces it regardless of the setting.

**SD cards are not covered and were not guessed at.** A card in a USB reader is
already an external physical disk and always worked. A card in a built-in slot
reports Device Location: Internal on some Macs, so covering it means relaxing
the one guard that keeps the boot disk out, filtered on a Secure Digital
protocol string that can't be tested here: this Mac has no built-in reader,
only Apple Fabric internal and USB. Shipping that blind isn't worth it.

### The shortcut conflict guard still cannot be reached, 2026-09-04

Five combinations tried through the recorder panel, and none of them reach the alert:

`⌃←`, `⌃Space` and `⌥⌘D` are consumed by macOS before the app sees them, which
is exactly the premise the guard rests on. `⌘W` closes the panel, and `⌘Q` would
quit, because AppKit handles both as window and application commands before
keyDown reaches the capture view. So the two entries in `alwaysReserved` that
macOS doesn't consume are unreachable through the UI too, by a different
mechanism.

That last one is a small rough edge in its own right: pressing ⌘W in the
recorder closes the panel with no explanation rather than telling you the
combination is spoken for.

I read the overlay parser rather than assuming it, and it's correct: an entry
with enabled false becomes a nil override, and a nil override skips the default
entirely, so a system shortcut you've switched off is correctly freed up.

Reaching the alert needs a stubbed SystemShortcuts table, which means a test
target and moving that file into DriveParkKit. Recorded as open rather than counted as passing.

### A test target, and a mutation that caught the tests lying, 2026-09-04

`SystemShortcuts` now lives in DriveParkKit behind a test target, so the
conflict guard's decision runs where keystrokes cannot go. AppKit went with it:
the file used that framework for four modifier masks, which are fixed bit
positions. Spelling them out means the CLI that links this library no longer
drags in a UI framework for four numbers.

Eight tests went green on the first run. Then I broke the enabled check in the
override parser on purpose, and all eight still passed.

They were testing nothing. Every one of them handed the decision a table that
was already built, so the parser, which is where "the user switched this off in
System Settings" actually gets decided, had no coverage at all. I had read that
parser by eye an hour earlier and called it correct, which is not testing it.

So I split the parse out from the read and put six tests on the parser. The
same mutation now produces two failures. Fourteen tests, and the suite can go
red, which is the only property that makes green mean anything.

Covered now: the shipped default is unclaimed, Spotlight is claimed from the
defaults table, Command Tab beats an empty table, a disabled entry frees its
combination end to end through both halves, a rebind moves the claim rather than
copying it, an override outside the curated table is still respected, Caps Lock
bits are dropped before comparison, and a malformed plist entry is skipped
rather than trapping.

### Auto-release on wake, and the two defects it was hiding, 2026-09-04

It never worked, and it had two separate reasons not to. Neither was visible
from outside, because both failed silently.

**The first ate the flag.** `parkedByTrigger` decides whether a wake remounts,
and it lived in a `TriggerCoordinator` field. Any restart between the park and
the wake reset it to false, and the wake then declined and said nothing. I
watched it happen: a rebuild landed between a screen-lock park and the unlock,
and the drives stayed down. A restart in that window isn't exotic, either. The
watchdog relaunches after a crash and an update replaces the app, and those are
exactly the moments when quietly forgetting to remount is worst. It persists
now.

**The second was worse, because it lied.** With the flag fixed, the diagnostics
read `the screen unlocked: release running now` while the drives sat unmounted
and the veto stayed armed. `AppState.release` opens with `guard !busy else {
return }`, so a wake landing on top of a still-running park dropped the release
on the floor, and `release(reason:)` set the message to "Remounted after the
screen unlocked" either way. Drives parked, veto up, app reporting it had put
them back. That's the precise thing this project exists to refuse, sitting in its own
code.

Release returns whether it ran now. The wake path waits its turn, six tries at
five seconds, which covers the slow end of a measured park, and running out of
tries says so instead of going quiet. It sets no message of its own: the release
writes one when it finishes and has counted what actually mounted.

**Verified end to end on the tower**, screen lock to unlock with no rebuild in
between:

```
diag_wakeArm  screenLock park, parkedByTrigger set
diag_wake     the screen unlocked: release started
result        3 of 3 mounted, veto cleared, flag reset
```

**Getting there needed instrumentation, and that is the lasting part.** The first
two attempts produced a wrong diagnosis each. The guard looked guilty and was
innocent; then the notification looked dead and was fine. `PowerWatch` and the
wake path now record what arrived and which of the three guards declined, so the
next person who asks why nothing remounted gets an answer instead of an absence.

### Safe to undock now goes out urgent, 2026-09-04

Reported from the desk: Transom was holding the card. Filtering on VIPs, codes
and urgent left the failure cards coming through and the success card held, which is backwards. The failure cards say keep your hands off, and doing nothing is the
safe default anyone would take anyway. The success card is the only one you act
on, and one that arrives after you've walked away is the same as no card.

Both it and the partial-park card are urgent now. Still ten seconds rather than
persistent: neither is a warning and neither should need dismissing.

### Release is now Mount, 2026-09-07

The action that undoes a park was called Release: in the menu, in the CLI as
`park release`, and through the code as `engine.release`, `AppState.release`,
`autoReleaseOnWake`, `VetoBroker.requestRelease`. It never said what it did.
Release of what? The word was borrowed from the veto (a release lets go of a
hold), and to anyone who has not read VetoBroker the veto is invisible. What
the user sees is a drive that is parked and a drive that is mounted, so the two
verbs are Park and Mount, and that is now what everything says.

Renamed end to end rather than at the surface, because a product that says
Mount over code that says release is a tax on every future reader. Menu items
are `Park Tower` / `Mount Tower` and `Park <drive>` / `Mount <drive>`; the wake
toggle is "Mount automatically on wake"; the CLI is `park mount [--only diskN]`
with no alias for the old name. Identifiers follow: `engine.mount`,
`AppState.mount`, `serveMountRequest`, `autoMountOnWake`, `wakeMountDelay`,
`VetoBroker.requestMount`, notification `…drivepark.mountRequested`, handshake
keys `vetoMountRequest/Ack/Answer`. Diagnostics now read `mount started`,
`auto-mount is off`, `mounting in 5s`. Where a verb refers to the veto itself
being let go, it now says dropped, so the two ideas stop sharing a word.

Two consequences carried real risk and both are handled.

The wake preferences are persisted under their key names, so a bare rename
would have silently switched auto-mount off for anyone who had it on. A
one-time carry-over in `Preferences` copies `autoReleaseOnWake` and
`wakeReleaseDelay` to the new keys on first read and deletes the old ones.
**Proven on the tower**: seeded the legacy keys with `defaults write`, ran
`park triggers`, read `ARMED  Mount automatically on wake (12s after wake)`,
and the store afterward held only the new keys. Then cleaned up, since the
setting had never actually been on here.

The handshake keys and the distributed notification are transient, consumed
inside a minute, so they needed no migration. But the CLI and the app must
agree on them, and until the renamed app is installed the old app is still
listening for the old doorbell. **`park mount` from the new build will time out
against the old app** with "did not pick up the request", which is the honest
answer and the correct one. Reinstall the app before relying on the new CLI.

`park triggers` also gained one line, the mount-on-wake state and delay,
because it was the only wake setting with no read-out outside the menu, and
proving the migration needed one.

Left as written: the dated entries above, `.attic/`, and commit messages. They
quote what actually printed at the time, and rewriting evidence to match a
vocabulary change would make the record less true, not more consistent.

### A disk image backed by a managed drive, SHIPPED AND VERIFIED 2026-09-09

Nothing in the codebase knows disk images exist once discovery is done.
`grep -i image Sources/DriveParkKit/Blockers.swift Sources/DriveParkKit/Engine.swift`
returns nothing. That is fine for the case the `images` setting covers, and
wrong for the case underneath it.

A .dmg attached from a file that lives on a managed volume pins that volume.
The park fails, the retry ladder spends its full 17 seconds failing, and the
blocker line names whichever helper process holds the backing file. That is a
true sentence and a useless one: nobody can act on `diskimages-helper (pid
812)` the way they can act on Preview. The actionable fact is that
`/Volumes/Backup/scratch.dmg` is attached, and DrivePark never says it.

**This is not the `images` setting and must not be gated on it.** That setting
answers whether a mounted .dmg counts as a parkable drive, and the answer is
still no by default, for the reason already recorded above: whether the
enclosure is safe to unplug should not change because a .dmg happens to be
open. This answers a different question, whether an attached image stands
between a managed drive and being safe to unplug. Gating the detach on
`Preferences.includeDiskImages` would turn an off-by-default setting into a way
to make parks fail, which is the opposite of what off means.

**Detection.** `hdiutil info -plist` returns an `images` array. Each entry
carries `image-path` (the backing file), `hdid-pid`, and `system-entities`,
each entity having a `dev-entry` and, for the mounted one, a `mount-point`.
Shape verified on the tower 2026-09-09 against the one image attached at the
time, `/Users/blake/Downloads/SlowBooksPro-macos-arm64.dmg`, entities
`/dev/disk10`, `/dev/disk10s1`, `/dev/disk11`, `/dev/disk11s1`, mounted at
`/Volumes/SlowBooks Pro`.

An image is in the way of volume V when its `image-path` sits under V's mount
point. Match on the mount point plus a trailing slash, so `/Volumes/Backup`
does not swallow `/Volumes/Backup2`, and resolve symlinks on both sides first,
because a backing file reached through a link still pins the volume it actually
lives on.

**Ordering: before the unmount loop, not inside the retry ladder.** The ladder
exists to wait a blocker out, and an attached image will never time out on its
own. Putting the detach in the ladder would only pay 17 seconds to learn that.
So `Engine.park` resolves images after discovery and before the concurrent
unmount, sequentially, since there are few of them and the point is that they
are gone before the first unmount is solicited.

**What it does.** Unmounts the image's own volumes, then ejects its outermost
whole disk, both through the Disk Arbitration session the engine already holds.
No shelling out to hdiutil for the action, and `hdiutil detach` is deprecated on
this macOS anyway; hdiutil is read-only here, for `info -plist`.

**The order matters and cost one failed end-to-end run to learn.** `DADiskEject`
on the whole disk with the image's volume still mounted comes back busy, DA
status 0xc010. The first build did exactly that and reported "still attached"
against an image with nothing open in it. `diskutil eject` looks like a
one-step detach only because it unmounts the volumes first, and so must this.
Unit tests could not have caught it: the matcher was right, the sequence was
wrong, and only real hardware says so.

Polite by default. Force here would tear down a filesystem with open files,
which is exactly what park refuses to do unless a human asks for it by name.
When park itself runs with `--force`, the unmount of the image's volumes
inherits it, under the same contract as everywhere else: one-shot, human-asked,
never reachable from a trigger.

A refusal stops the unmount of that volume rather than proceeding into a park
that cannot succeed, and names what is open inside the image by running the
existing `lsofBlockers` against the image's own mount point. "held by Python
(pid 31388)" is actionable; "DA status 0xc010" is not.

**The ignore list still wins.** An image backed by a file on an ignored volume
is left attached. That volume is not being unmounted, so nothing is in the way,
and the ignore list is absolute.

**Detached images are not reattached on `park mount`.** DrivePark's job stops
at the drives. Reattaching would put an installer volume back on the desktop
after a wake, which nobody asked for. Same instinct as not undoing the courtesy
spin-down: report what happened and let the human decide.

**Reporting.** One note per detached image in `ParkOutcome.notes`, in the
existing vocabulary of "left alone, on the ignore list" and "left spinning":
`<path>: disk image detached, it was backed by a file on <volume>`. `park
status` should name an image that is in the way, so a park failure is predicted
instead of discovered.

**Shape.** A new `DiskImages.swift` in DriveParkKit: read `hdiutil info -plist`
into a small struct, plus a matcher from (images, mount point) to the entries in
the way. The matcher is a pure function of a plist fixture and a path, so it is
testable with no hardware, the way `OverrideParsingTests` already tests the
override parser. `Engine.park` calls it; `Blockers.swift` stays as it is, since
this is not an lsof question.

**Non-goal.** DrivePark does not manage disk images. No listing, no attaching,
no eject-every-dmg command. It detaches an image only when that image stands
between a managed drive and being safe to unplug.

**Measured on the tower 2026-09-09**, scratch APFS image on /Volumes/Backup.

The pin is real and fails fast, not slow: `diskutil unmount /Volumes/Backup`
returned `dissented by PID 29138 (diskimages-helper)` in 0.28s. Nothing hangs,
and nothing clears either, which is what makes the retry ladder the wrong place
for it.

The blocker string really is unactionable. `lsof -Fpc +f`, exactly as
Blockers.swift calls it, answered `p29138 / cdiskimages-helper` and nothing
else. Worth noting for later: plain `lsof +f` prints the backing path in its
NAME column, so the current code is throwing away the useful field by asking
only for `p` and `c`. Adding `n` to that format string would improve every
blocker message, image or not. Not done here, because it is a separate change
with its own failure modes.

A polite detach against a busy image fails cleanly, no hang: `hdiutil detach`
returned `couldn't unmount "disk13" - Resource busy`, rc 16, in 0.86s, and
`diskutil eject` refused in 0.87s while naming the dissenting process, which is
the better message and the reason the implementation reports the holder.

End to end, four paths, all through the release CLI:

- `park status` printed the image and the volume it sits on before any park ran.
- Idle image: detached in 0.40s, Backup unmounted in 0.19s on the first
  attempt, PARKED. `2.14s total (discover 0.80, images 0.40, unmount 0.19,
  verify 0.74, spin-down 0.01)`. The same park before this change failed.
- File held open inside the image: refused, `still attached, held by Python
  (pid 31388)`, and the run reported NOT PARKED rather than claiming a park it
  did not achieve.
- `--force` with that same file open: image volume torn down, image detached,
  Backup parked in 2.14s.

Machine left as found: scratch image and its folder deleted, all three volumes
remounted.

### System disk images are never a drive, BUILT AND TESTED 2026-09-10

With images switched on, Xcode's eight simulator runtimes (17 GB each, backed
under /System/Library/AssetsV2, mounted under
/Library/Developer/CoreSimulator/Volumes) counted as eight of eleven volumes.
Every park tried to unmount them out from under CoreSimulator and failed on
them, so every park ended "Not parked. Still mounted: iOS 26.2 Simulator...".

Two defects, both in `discoverExternalDisks`:

- **Phantom rows.** The protocol filter was trusted to keep synthesized APFS
  containers out. It does for the tower's own containers. It does not for a
  container inside an image: disk11, inside image disk10, reports Protocol: Disk
  Image like its parent. It was admitted as a whole disk with no volumes, and the
  menu rendered each one as a blank "— ignored" row. Candidates that carry
  `APFSPhysicalStores` in `diskutil list` are now skipped.
- **System images admitted.** `isSystemManagedImage` drops an image when its
  backing file is under /System/ or /Library/Developer/CoreSimulator/, or when
  any of its volumes is mounted outside /Volumes/. Either signal is enough; the
  mount point still decides when hdiutil does not answer. An image with nothing
  mounted and no known path stays in, so a parked .dmg keeps its Mount action.

Applies with the setting on or off, the same way the ignore list is absolute.
Verified with `park status` from the debug build against the live tower, images
on: 3 disks, "Safe to power off"; the installed release build listed all 8
simulators. 29 of 29 tests pass (6 new in SystemImageTests). Discovery time
unchanged at ~5.3s with images on; the extra hdiutil call is 0.02s.

### Park is 12 to 20 s: one defect, one Spotlight setting, FIXED 2026-10-02

Wekesa asked why a park takes 12 to 20 s when the unmount itself should be a
few. Measured through the installed app unless marked CLI, pmset disksleep 10,
Ejectify not running:

| Run | Unmount | Spin-down | Total |
|---|---|---|---|
| Bottom Drawer only, real use, 12:41 | 11.08 s | 0.03 s | 12.30 s |
| Tower, Backup mounted, other two parked, 12:51 / 13:05 / 13:06 | 0.29 to 0.49 s | 18.38 to 18.59 s | 19.71 to 20.13 s |
| Spin-down fix installed. Tower, 13:56 / 14:02 | 12.64 / 14.90 s | 0.09 / 0.13 s | 15.64 / 16.51 s |
| Bottom Drawer and Plex excluded from Spotlight at 14:08:06 and 14:08:19. Tower, 14:08:44 | 10.66 s | 0.03 s | 12.46 s |
| CLI, Plex alone / Bottom Drawer alone, 14:10 | 0.84 / 0.65 s | 0.01 s | 2.48 / 2.25 s |
| Backup alone, 14:12 | 15.15 s, 2 attempts | 0.01 s | 16.18 s |
| Tower, four runs 14:13 to 14:17 | 1.56 to 1.78 s | 0.03 to 0.06 s | 2.65 to 3.00 s |

**Defect: the courtesy spin-down woke drives that were already parked.**
`Engine.park` sent the eject to every disk in scope with nothing mounted,
including bays an earlier run had parked and that had gone to sleep.
DADiskEject on a sleeping drive spins it up first: 8.2 s then 10.2 s, in
sequence, every run. Now only a disk this run unmounted a volume on gets it.
`Engine.spinDownDecision(for:unmountedThisRun:isIgnored:)` is the rule, pure and
tested: `.send`, `.notThisRun`, `.stillMounted`, `.leftSpinningForIgnored`. 34 of
34 tests pass (5 new in SpinDownTests). Mutation: deleting the `.notThisRun`
guard fails 2 of them, including the tower scenario. Installed with
build-app.sh.

The fix also made the spin-down work. Under the old rule Backup remounted in
0.87 s about 90 s after its eject, twice, so it looked as if this bridge ignored
STOP UNIT. It was the later ejects, waking the other two bays, that brought it
back. Now all three stay down: three mounts after a park paid full spin-up
(Backup 12.4 s, Bottom Drawer 8.7, Plex 10.4).

**Setting: Spotlight indexing on Bottom Drawer and Plex.** The ~10.6 s
diskarbitrationd "not responding" timeout fired only when Bottom Drawer or
Plex was in the park, awake or asleep. `mdutil -s` showed indexing on for those
two and off for Backup. Every mdworker_shared that Spotlight launches registers
an unmount and an eject approval callback: 16 of 16 registrations between
13:55:20 and 13:56:20 landed 30 to 60 ms after an mdworker spawn. A worker busy
importing does not answer, and the stalled approval holds every queued unmount,
so Backup waited too. mds itself answered in under 0.4 s. A first reading
blamed disk spin-up, because a 64 KB read from idle Backup took 12.00 s; the
13:56 and 14:02 runs on awake drives disproved it.

Wekesa excluded both volumes in System Settings, Spotlight, Search Privacy (mds
logged `generalExclusion:1` for each). Changing it from this side was refused by
the session's permission check, so it is a setting he owns. Afterward, four
tower parks through the app: 2.65 to 3.00 s, no "not responding". The 14:08:44
park, 25 s after the exclusion, still stalled while mds was closing the stores.
The 14:12 Backup-alone stall (approval answered at 12.4 s, "orphaned", unmount
failed busy 0xC010, cleared on the +2 s rung) is not explained; it fell inside
the same few minutes. If a stall returns, the trace to run is the
`not responding` / `orphaned` query in the diskarbitrationd log with an lsof on
the mount points during the wait (the 14:13 to 14:17 harness did exactly that).

### Partial parks keep what parked, DECIDED, BUILT AND TESTED 2026-10-10

A partial park used to drop the whole veto. Measured on the tower through the
app: Backup held busy by a `sleep` whose working directory was on it (it writes
nothing), Park Tower by the shortcut. Xbox, Bottom Drawer and Plex unmounted,
Backup refused four rungs, and the park ended with no veto at all. A plain
`diskutil mount disk8s1` 23 s later mounted Plex with nothing in the way. So
the drives a person had just asked to park could come straight back from any
app, any Finder click or any re-enumeration of the bridge, while the report
pointed at Backup.

Wekesa's decision: keep what parked. The audit's H5 rule, "a failed run leaves
no standing hold nobody asked for", is unchanged in spirit: a person did ask
for these drives to be parked.

The rule, in `Engine.vetoAfterIncompletePark`: when a park does not verify as a
whole, the veto follows the fresh read. Kept: every volume in the run's scope
that the read shows unmounted, or that the run removed on purpose (a detached
disk image). Dropped: anything still mounted, and anything the read cannot
find, because not found is not unmounted. With no fresh read at all, nothing
new is kept and the veto goes back exactly as it was (audit C1). The ignore
list is untouched: an ignored volume is never a target, so never held. A
partial park still gets no courtesy spin-down. `ParkOutcome.keptParked` names
what stayed held; the menu line, the banner and the notch card end with "Kept
parked: …", and the menu adds "Mount brings them back." `park now --hold` on a
partial park holds the parked subset until Ctrl-C (exit 1) instead of exiting
before the hold; without `--hold` it says what verified and that nothing holds
it once the command exits. An automatic park already recorded what it took
down even when the whole did not verify, so mount on wake undoes exactly that.

Tests: 138 pass (135 plus 3 new; four existing tests that asserted an empty
veto after a partial park now assert the exact subset). Mutations: restoring
the old drop-everything rule fails 9 assertions in 5 tests; holding every
target, the refusing one included, fails 15.

Checked by hand on the tower with the CLI, so the running app and its veto
were never touched: all four mounted, Backup held busy, `park now --hold`.
Xbox 0.12 s, Bottom Drawer 0.60 s, Plex 0.19 s, Backup FAILED after four
attempts in 20.91 s. The CLI printed "Remount veto kept on Xbox, Bottom Drawer,
Plex, verified unmounted, and dropped from Backup, which did not park" and held;
`park status` showed the CLI holding 3 volumes. `diskutil mount disk8s1` was
refused with "Parked by DrivePark", rc 1, and the CLI logged the vetoed
remount. Ctrl-C dropped the veto and exited 1. The app then parked the tower
again and the tower was left as found: four volumes unmounted, the app holding
the veto.

Then through the app, build 53, installed with the four drives mounted so no
parked drive went unvetoed across the restart: Backup held busy again, Park
Tower by the shortcut. 30.67 s; Xbox, Bottom Drawer and Plex unmounted,
Backup FAILED after four attempts. `park status` afterwards: "Remount veto
held by DrivePark (pid 78042), 3 volume(s)", Backup mounted. `diskutil mount
disk8s1` refused with "Parked by DrivePark", rc 1. The card went to Transom
(`diag_lastPost` "accepted: Park failed"); its text could not be read back,
because Transom's history.json is now encrypted, so the card and menu wording
rest on the unit tests. Hold removed, Park Tower again: 3.91 s, all four
unmounted, the app holding the veto on all four. Left that way.

Seen on the way, not explained: the ~10.6 s "not responding" approval stall
came back on the first partial park of the day, 35 s after a mount, with
Spotlight off on Plex and Backup (each unmount ~11 s, one diskarbitrationd
"not responding" at 06:05:44). The park a minute later was 4.62 s, and the CLI
park 70 s after a mount had no stall. Traced the same morning: see "A slow park
is the drives waking up" below. Plex Media Server was not the cause.

### A slow park is the drives waking up, TRACED 2026-10-10

After the October 2 Spotlight fix, parks were 2.65 to 3.00 s. On October 10
they were 8 to 25 s again: each unmount waiting 7.7 to 11.4 s, sometimes with
one diskarbitrationd "not responding" at 10.1 s, sometimes without. Fourteen
parks through the app and the CLI, 06:05 to 07:42, with the Disk Arbitration
log, launchd's process log and timed reads alongside.

Ruled out by test, in order:
- System Settings' Storage page. Open since October 8, opening ~55 Disk
  Arbitration sessions a second, and it does register unmount approvals (the
  appex and StorageManagementService, seen at 07:19:04). Quitting it gave one
  clean park, but with it quit the stall came back (07:24, 9.9 s) and with a
  fresh copy open it stalled too (07:22, 11.4 s).
- DrivePark's own sessions. A CLI park stalled as well (07:27, Xbox 6.4 s).
  DiskEvents only schedules a read and returns, on its own queue.
- Xbox, NTFS, mounted in user space by userfsd's UVFSService. Its service
  exits at the end of some stalls, but with Xbox ignored and never mounted the
  three APFS drives still waited 7.7 to 8.1 s (07:32).
- Spotlight. Indexing is off on all four volumes, Xbox included. mds does
  SIGKILL its workers on every unmount (4 to 17 at once), stalled or not; the
  count does not track the stall.

What it is: the drives go idle. An uncached 64 KB read 60 s after a mount, with
nothing touching the drives, took 7.62 s on Xbox (spun down) and about 0.5 s on
Plex and Backup (a lighter idle state they reach within 10 s even under reads
every 10 s); the same read right after took 0.01 to 0.04 s. A park that lands
on idle drives waits for them: whatever must touch the disk does, an approval
client that looks at the volume can miss Disk Arbitration's 10 s answer
window, and the waits run one after another rather than side by side. The
worst case, 07:36, three minutes after a mount: 25.03 s, a 9.3 s approval wait
then kernel unmounts of 8.5 and 12.3 s from "ongoing" to "success", which is
spin-up time (Bottom Drawer 8.7 s, Plex 10.4, Backup 12.3, measured
2026-09-08).

The control: the drives touched shortly before the park, three times (the
Storage page scanning them, a file search, an uncached read every 10 s), three
clean parks of 2.88 to 3.53 s with every unmount under 1.3 s. Untouched, 8 of
9 parks soon after a mount stalled. Real parks usually come after long idle,
so on this tower a 10 to 25 s park is the normal case now, not the exception.

Why it matters: 25 s is past `Preferences.sleepParkBudget` (20 s). A sleep park
against idle drives can run out of time and stop with drives still mounted;
safe, because nothing is forced and the report says so, but not parked.

Built and measured the same day, and it did not pay: a wake-first park.
After the veto goes up and before any unmount request, one uncached 64 KB read
per disk, all at once, bounded at 15 s (less before sleep), then the unmounts.
155 tests, three mutations caught. On the tower, through the CLI:
- About 3 minutes idle: wake 8.44 s (Xbox 8.2, Bottom Drawer 8.4, Plex 5.2,
  Backup 5.2), then a 10.7 s "not responding" with every drive awake, then
  unmounts of 0.05 to 0.66 s in the kernel. 24.46 s, against 25.03 s without.
- About 90 s idle: wake 8.22 s (Xbox 8.2, Plex 5.2), no approval stall, Plex
  needed a second attempt. 15.17 s, inside the 10 to 17 s range without.
What it showed: the wake does remove the spin-up from the unmounts, but the
approval stall is not the drives. It came with every drive awake. Waking first
only moves the spin-up wait from after the approvals to before them, and the
total is unchanged. Overlapping the two (reads and unmount requests at once)
would make the park's own open file a busy refusal whenever approvals clear
before a drive is up. Decision, Wekesa, 2026-10-10: shelved, not shipped. The
code and its tests are on the branch `experiment/wake-first-park` (pushed);
main and the installed app stay without it.

What remained, NAMED the same day (next entry): the approval client was Leawo
Blu-ray Player, and the Xbox-only hold is Xbox spinning up.

Found while testing, FIXED the same day: an unattended `park now` (no
terminal on stdout) posts a Transom card, which read the token from the
Keychain. The item is in the login keychain, which trusts only the binary
that created it, and every `swift build` of the CLI is a new binary, so macOS
showed an "allow access" dialog and the CLI waited on it: three times on
2026-10-10 (06:21, 07:27, 08:16), 77 s the last time, on exactly the path with
nobody to answer. Nothing silences that dialog for a login-keychain item:
kSecUseAuthenticationUIFail and LAContext.interactionNotAllowed apply only to
the Data Protection keychain (SecItem.h: "Legacy keychain items will still
activate UI if needed"), and SecKeychainSetUserInteractionAllowed is
deprecated since 10.10. So the unattended CLI no longer asks:
`Transom.neverReadKeychain()` is called first thing in postCardIfUnattended,
and the token comes from TRANSOM_TOKEN or the card goes by link. The app is
unchanged. 143 tests (5 new, on the token choice, with the Keychain as a
closure so no test touches the real one); dropping the switch fails one
test on two assertions. Checked by hand: `park now --only disk7 | cat` parked Backup in 4 s
with 0 Keychain reads and 0 SecurityAgent launches; the diagnostic read
"Keychain not read: nobody at a terminal to answer its prompt" and the card
went by url scheme.

### The slow approver is Leawo Blu-ray Player; the Xbox hold is spin-up, NAMED 2026-10-10

With a configuration profile that shows diskarbitrationd's private log data
for its own subsystem only (`diagnostics/DiskArbitration-Log-Names.mobileconfig`,
payload com.apple.system.logging, Subsystems com.apple.DiskArbitration.diskarbitrationd,
Enable-Private-Data and Default-Privacy-Setting Public; installed by Wekesa,
admin password), session names read like "Leawo Blu-ray Player [42721]".

Two separate holds, told apart by where the wait sits in the log:

1. All drives wait for approvals that come back late, or one client times out
   at ~10 s ("not responding"). Leawo Blu-ray Player, open since 2026-10-08
   15:11 (after the October 2 fix, when parks were 3 s), was opening and
   closing about 8 Disk Arbitration sessions a second (99 in 12 s). In the
   08:50 park the late answers followed a burst of its sessions closing at
   31.72; in the 07:27 park nine sessions closed 3 ms before the re-send.
   Relaunched with names on, it registered "disk unmount approval" from two
   sessions, and its QtWebEngineProcess helper from a third: every unmount on
   the Mac waits for Leawo's yes. Leawo quit: 4 parks soon after a mount, none
   with this pattern (with it running since Thursday, 6 of 8 comparable parks
   had stalled). Leawo relaunched fresh: 1 clean park, 4.56 s. So a fresh copy
   answers; the copy that had run 40-odd hours did not. Not a login item, no
   launch agent: it was opened by hand and left running.

2. Only Xbox waits, and Disk Arbitration does not even send Xbox's approvals
   until about 7 s after the request (08:57: queued 24.133, approvals sent
   31.120, all 63 answered in 13 ms, kernel unmount 8 ms). Xbox is NTFS,
   mounted in user space, and the first drive to spin down: an uncached read
   after 45 to 60 s idle takes 7.25 to 7.62 s. Woken first, it unmounted in
   0.09 s (09:01, and 0.08 s at 09:04). The hold is its spin-up, paid
   alongside the other drives, so a park with Xbox asleep is about 7 to 10 s,
   inside the 20 s sleep budget. Waking it first only moves the wait.

What to do: quit Leawo Blu-ray Player when no disc is playing; nothing in
DrivePark can answer for another app's approval. Remove the logging profile
once no more names are needed (System Settings, General, Device Management).

### fseventsd waits on a sleeping drive, and wake-first now pays, MEASURED 2026-10-11

Wekesa's park through the app on the morning of 2026-10-11 took 22.97 s, with
fseventsd and the Photos helpers "not responding". Leawo was not running.
Ten parks followed through the CLI, each on a fully asleep tower (mount,
4 minutes untouched, park), with the named Disk Arbitration log alongside.

With the Photos helpers running (PhotosPosterProvider up since October 7,
PhotosReliveWidget since October 9), the current build (A) against the
shelved wake-first build (B), alternating:
- A1 26.42 s. fseventsd and PhotosPosterProvider timed out at the same
  instant (11:41:38.280); Backup's kernel unmount then took 12 s.
- B1 16.26 s. Wake 12.03 s, unmounts under 0.8 s, no timeout.
- A2 16.37 s. fseventsd timed out; both slow drives were up just after.
- B2 26.76 s. Wake 12.29 s, then PhotosPosterProvider timed out with every
  drive awake.
Read at the time as "no gain", because the one Photos stall landed on B2.

Then both Photos helpers were killed at 12:28; neither had relaunched by
12:57. Same conditions, nothing else changed:
- Current build: P1 24.58 s, P2 26.04 s, P3 24.76 s. fseventsd timed out
  every time, and no other client did.
- Wake-first build: W1 17.16 s (wake 12.22), W2 16.97 s (wake 12.25), W3
  5.30 s (the drives had not gone to sleep; wake 0.61). No timeout in any.

What the log shows (P1 and P2, full diskarbitrationd output): every other
approval answers within 0.6 s of the request. fseventsd does not. The likely
reason, inferred and not seen directly: it writes each volume's change journal
before it lets go, which needs the drive spinning (it never timed out on an
awake tower). Disk Arbitration gives up on it at 10.3 to 10.7 s and starts
all three kernel unmounts at once. The drives fseventsd has already brought
up finish in 0.2 to 2 s. The one it has not reached spins up from rest inside
its kernel unmount: P1, Plex, "ongoing" 14.003 to "success" 24.284, 10.3 s,
which is Plex's spin-up; P2, Backup, 56.837 to 09.016, 12.2 s, which is
Backup's. fseventsd's own answers arrive at that same moment, "orphaned".
The left-behind drive follows the order of the requests (P1 asked for Backup
first and Plex was left; P2 asked for Plex first and Backup was left). So
the two waits run back to back, 10.7 s and then 10 to 12 s, and the park is
about 25 s. A2 at 16.37 s is the same chain with a lucky order.

Across every asleep park on 2026-10-11: without the wake, 6 of 6 had the
fseventsd timeout (16.4 to 26.4 s, five of six over 22 s); with the wake, 0
of 4 did (16.3 to 17.2 s, plus B2 at 26.8 s from Photos).

Why this reverses the October 10 shelving: that measurement's stall with
every drive awake was Leawo, named afterwards and now quit, and this
morning's comparison had the Photos stall on a wake-first run. Take the
third-party approvers away and the two builds separate cleanly. The worst
case does not change: an app that stalls adds its 10.7 s after the wake (B2),
where without the wake it overlaps fseventsd's timeout (A1). The common case
drops from about 25 s to about 17 s, which also brings a sleep park inside
`Preferences.sleepParkBudget` (20 s). On an awake tower the wake costs 0.6 s
(W3). The busy-refusal objection applies only to an overlapped wake; the
branch reads, closes and then requests the unmounts.

Decision, Wekesa, 2026-10-11: bring `experiment/wake-first-park` (1a15b67,
based on 3bc0a06, 7 files) onto main and install it. The change lands in its
own commit. PhotosPosterProvider timed out twice this morning,
once on an awake tower; a fresh copy will relaunch on its own, and whether it
behaves, as a fresh Leawo did, is not yet known.

SHIPPED the same day as c1d7b90, build 57, installed (comments updated to
this finding, code unchanged from the branch; 160 tests; the three mutations
fail 11, 1 and 7 tests). Two parks through the app by the shortcut, each
about 4 minutes after an app mount:
- 18:02:51, 25.44 s: wake 12.04 s, then PhotosPosterProvider "not
  responding" at 10.7 s with every drive awake; each volume unmounted
  11.1 to 11.5 s after its request.
- 18:07:32, 25.49 s: wake 12.09 s, the same PhotosPosterProvider timeout.
No fseventsd timeout in either: the wake does what it was built for. But a
fresh PhotosPosterProvider (spawned 17:48:19) was back, and it stalled both
times. launchd's log names who starts it: Messages.app (pid 59730, open since
October 7). It is not the wallpaper
(the wallpaper store has no Photos provider) and not the Photos widget
(PhotosReliveWidget, never named in a timeout). Fresh does not help this one,
unlike Leawo.

Where that leaves the numbers. PhotosPosterProvider was running in 7 asleep
parks today and stalled in 5 (the 22.97 s app park, A1, B2 and both build 57
parks); the two where it answered were 16.3 and 16.4 s. With it stalling, a
park is 23.0 to 26.4 s without the wake (its timeout overlaps fseventsd's,
then the left-behind drive spins up, Plex 10.4 s or Backup 12.3 s) and 25.4
to 25.5 s with it (the spin-up first, then its timeout). With it quiet or
absent, the wake makes a park about 17 s every time where the old build
ranged 16 to 26 s. So the wake can cost up to about 2.5 s when the poster
provider stalls and the left-behind drive would have been Plex, and saves
about 8 s whenever it behaves. The poster provider is now the whole remaining
gap, and DrivePark cannot answer for another app's approval. The name and the
spawner suggest Messages draws contact posters with it; that is inferred, not
traced. Not tried yet: whether quitting Messages takes PhotosPosterProvider
down with it.

Hiding the poster provider's 10.7 s behind the spin-up would need the
unmount requests sent while the wake reads are still open. Disk Arbitration
starts the kernel unmounts when that timeout fires, at 10.7 s, before
Backup's 12.3 s spin-up ends; the read's open file makes Backup's unmount a
busy refusal, and a retry asks every approver again, the poster provider
included (it stalled on both build 57 parks, so a timed-out session is asked
again). Not built.

### "Park failed" over drives that were parked, FIXED 2026-10-14

Wekesa saw "Park failed, do not undock" on the notch card and the checkmark in
the menu bar at the same time, after the 18:52 park through the app. All three
parks that day did it: 15:39 (46.83 s, verify 35.10), 17:05 (48.22 s, verify
35.35), 18:52 (50.36 s, verify 36.56).

The diskarbitrationd log for 18:52: the four volumes were unmounted by
18:51:47.40. The read after the unmount finished at 47.40 to 48.27 and verified
everything unmounted, which is why the spin-down ran: four ejects between 48.27
and 48.33, each "success" within a millisecond. Then the second full read
(audit H5, 983794a, 2026-10-06). Its `diskutil list` calls answered in 0.02 s.
Its `diskutil info` calls, one disk after another, took 5.6, 7.7, 10.3 and
12.1 s. The last two ran past the 10 s runTool timeout, discovery threw, and at
18:52:24 the run reported "Could not verify the spin-down" with the persistent
failure card. The app's owed read started at 18:52:24.08 and found nothing
mounted in 1.3 s, so the checkmark went up while the persistent card stayed
on screen. No volume mounted between the unmount and the tower going away at
18:53:25.

That read cost two more things. It had no snapshot, so `vetoAfterIncompletePark`
put the veto back as it was before the run and nothing held the drives for
that last minute. And it woke the drives the spin-down had just stopped.

Why `diskutil info` waited is inferred, not traced. Each call reached its drive
within seconds of that drive's STOP UNIT, and the times fall in this tower's
spin-up range (8.7 to 12.3 s, 2026-09-08), so each call probably brought its
drive back up. Reads against drives already at rest have not woken them:
after a park, the next mount pays full spin-up every time (2026-10-02).

The fix:
- `DiskSnapshot.kernelMounts` keeps the kernel mount table that discovery
  already reads for its cross-check.
- After the spin-down, `Engine.recheckAfterSpinDown` reads only the kernel's
  mount table (getfsstat with MNT_NOWAIT, so no process and no disk is asked)
  and compares it with the verified read's copy. `Engine.mountsAppeared`
  counts a mount as new when it is backed by a disk, sits outside / and
  /System/Volumes, and was not in the copy. If nothing is new, the verified
  read stands. If something is new, it does the full read as before, to name
  it. It also does the full read when the table cannot be read or the
  verified read kept no copy.
- If that full read fails, the veto follows the read before the spin-down
  instead of going back to how it was before the run, and the note says so.
  If no read finished at all, audit C1 still applies.
- The app no longer reads the disks for a disk event the last park's own check
  already saw. DiskEvents now passes on the time of a burst's last event, and
  `ParkOutcome.answersDiskChange` compares it with `checkedAt`. Without this,
  the park's own unmount burst would start the same slow read and take the
  checkmark down. That burst is reported 1.5 s after its last event, which now
  lands just after the spin-down. A read owed for any other reason still runs.
  A disk that appears with nothing mounted, or a volume that unmounts after
  the verified read, waits for the next event or the 5-minute backstop.
  Neither can make the menu say safe when it is not.

Not covered, and no worse than before: a CLI park while the app is running.
The app's read for that burst still lands near the CLI's spin-down and can
show "cannot verify" until the next read.

Tests: 171 pass. That is the 160 from before, plus 12 new ones in
AfterSpinDownTests, minus testFailedReadAfterTheSpinDownIsNotParked, which
the regression test replaces. Two other tests were re-scripted from three
reads to two. Mutations:
- Doing a full read after every spin-down fails 3 tests.
- Dropping the fallback to the read before the spin-down fails 1.
- Letting a failed park answer disk events fails 1.

Owed: a field test on the tower. The next park through the app should log a
verify of about 1 s instead of 35 s, post "Safe to undock", and keep the
checkmark.

### Parks refused while Throw Away sleeps, FIXED 2026-10-24

Wekesa: DrivePark had not been able to park Backup 2026 "for a while." At
17:30 Backup 2026 (disk4s2, HFS+) and Plex were mounted, and Bottom Drawer
and Throw Away were parked under the app's veto (build 58).

`park status` named the cause: "disk9 NOT ANSWERING ... diskutil info -plist
disk9 did not answer in 10s", "COULD NOT VERIFY". Throw Away's bay, parked and
asleep, took 12.32 s to answer `diskutil info`, and 0.78 s, then 0.18 s, once
awake. Discovery throws when any one disk's answer is missing, and
`Engine.run` refuses before touching anything: "Could not read the disks
before parking, so nothing was touched." That holds for a scoped park too, so
"Park Backup 2026" was refused over a different drive. Throw Away falls asleep
again within about seven minutes of idle, so most parks found it asleep. The
10-14 entry already had one of these answers at 12.1 s; that fix removed the
read after the spin-down, not the read before the park.

It went unnoticed because `record()` logged a refused park as "nothing to
do". The screen-lock parks at 11:42, 12:55, 16:09 and 16:39 that day all said
so, with two volumes mounted. `diag_lastPost` ("accepted: Park failed") was
the only other trace.

Ruled out: Time Machine (no destinations), the ignore list (its one UUID
matches no current volume), open files on Backup 2026 (none). Spotlight is on
for Backup 2026, which costs its unmount about 10 s (2026-10-02) but does not
refuse it.

Tested on the tower with a scratch probe. Throw Away was stopped with
DADiskEject, as the courtesy spin-down does, and read three ways 20 s later:
Disk Arbitration's description 0.001 s, the IORegistry 0.002 s, and
`diskutil info` 12.09 s. Repeated with a 29 s gap after the description and
the IORegistry read: `diskutil info` still took 12.13 s, so neither of them
wakes the drive. `diskutil info` on the partition (disk9s2) woke it as well,
12.28 s. A stop sent to a drive already asleep took 11.91 s (it wakes it
first, as found 2026-10-02); sent to an awake one, 0.01 s.

The fix:
- Discovery reads each disk's details from Disk Arbitration instead of
  `diskutil info` (DiskDescription.swift: `describeDisk`, which maps the
  description onto diskutil's key names in `diskutilShapedInfo`, so
  `assembleDisks` and its captured-plist tests are unchanged). The same goes
  for the volume UUID fallback and for placing an unaccounted mount. Only
  `diskutil info -plist /` remains, once per process, for the startup disk.
- Mapping, captured from the same disks: MediaName is DADeviceModel
  ("TDAS"), BusProtocol is DADeviceProtocol except that a disk image
  ("Virtual Interface", model "Disk Image") stays "Disk Image", Internal
  defaults to false, the volume UUID arrives as a CFUUID. Ejectable differs
  (diskutil true, Disk Arbitration false for the bays); nothing reads it.
- `describeDisk` runs on a worker with a 5 s limit and reports a timeout as a
  stall, the way every tool call does.
- A refused park is logged "REFUSED, nothing was touched", with the reason as
  a private note, never "nothing to do".

What it gives up: on 2026-08-31 the bridge stopped answering `diskutil info`
on every bay while `diskutil list` worked, and that call's limit is what said
so. A description cannot see a stalled bridge. The verdict never rested on
it (what is mounted comes from `diskutil list` and the kernel's mount table),
and a stall still shows in the wake read and the unmount, which have limits
of their own.

Tests: 178 pass, the 171 from before plus 7 in DiskDescriptionTests, built on
the descriptions captured that day. Mutations, each caught: media name from
DAMediaName (4 tests fail), no "Disk Image" mapping (1), every virtual
interface called an image (1), the CFUUID not converted (1), Internal left
absent (1). On the tower, with Throw Away stopped 20 s earlier, the new
`park status` read all four bays in 2.02 s, then 0.55 s, with nothing "NOT
ANSWERING", and `diskutil info disk9` right after still took 12.05 s, so the
drive had slept through it. `.build/release/park` is rebuilt.

Installed 18:09 with build-app.sh (the bundle still says build 58: the
number is the commit count, and nothing is committed since 10-14). The
restart dropped the veto on Bottom Drawer and Throw Away; both stayed
unmounted.

Field test, 18:11, Throw Away stopped at about 18:07 and not read by diskutil since: Wekesa
clicked "Park Backup 2026". `park (manual, one drive): 17.19s total
(discover 0.10, wake 5.96, images 0.02, unmount 10.80, verify 0.28,
spin-down 0.01)`, disk4s2 unmounted in 1 attempt, card "Backup 2026 parked",
veto held on it. Discovery, the step that refused every park, took 0.10 s.
The 10.80 s unmount is the open Photos stall (2026-10-11): diskarbitrationd
logged PhotosReliveWidget and PhotosPosterProvider "not responding" at
18:11:41.18. This is the first time PhotosReliveWidget has been named.

### The Time Machine drive: parks around a backup, unlocks to mount, comes back by itself, BUILT 2026-12-02

Wekesa made a bay of the tower his Time Machine destination (volume "Time
Machine", APFS, Backup role, encrypted, 4 TB) and asked for two things: park
it as normal when the screensaver starts, and mount only that drive by itself
when the MacBook is plugged back into the dock, so backups run whenever the
tower is connected. Reading the code and the Mac that evening turned up three
defects that stood between him and that, none of them visible until a
destination existed.

**Decided by Wekesa, 2026-12-02.** (1) A backup running when an automatic
park fires: park the other drives now, wait for the backup, park the
destination when it ends; before sleep, where there is no time to wait, stop
the backup and park. (2) After an undock only the Time Machine drive returns
by itself; the others stay parked until he asks. (3) The drive's password may
be kept in the keychain under DrivePark, typed once.

**Defect 1: a parked encrypted volume could never be mounted again.** Measured
on a scratch FileVault APFS volume in a disk image, macOS 27.2.1:

| Step | Answer |
|---|---|
| `diskutil unmount` | volume reads `Locked: Yes` |
| DADiskMount on it | refused in 0.06 s, status 0xc04d, no dissenter string |
| `diskutil mount` | "This is an encrypted and locked APFS Volume; use diskutil apfs unlockVolume" |
| Either, with macOS's own keychain item in place (Encrypted Volume Password, service and account the volume UUID) | the same refusals: neither reads the keychain |
| `diskutil apfs unlockVolume -nomount -stdinpassphrase`, right password | status 0, "Unlocked but did not mount" |
| The same, wrong password | status 1, "Passphrase incorrect or user does not exist" |
| DADiskMount after the unlock | mounted in 0.07 s |
| `diskutil apfs unlockVolume -user <volume UUID> -verify -stdinpassphrase` | "Passphrase valid" (0) or "Passphrase not valid" (1), lock state untouched, mounted or not |

So every park of the destination, by hand or by trigger, left it down until
it was replugged, and DrivePark's own Mount could not help. Now a mount reads
the lock from IOKit (`Encrypted` and `Locked` on the APFS volume, in-process,
readable while the volume is unmounted and the drive asleep), unlocks with
the password DrivePark holds for that volume UUID, and then mounts through
Disk Arbitration as before (VolumeLock.swift, `Engine.unlockThenMount`). The
password goes to diskutil on standard input, never in the arguments, a log,
a note or a message. One keychain item per volume, DrivePark's own. Only the
app reads them; the CLI never opens the keychain and says to use the menu.

A locked volume with no password, or a refused one, is told apart from every
other failure (`MountOutcome.lockedOut`). Someone who just chose Mount gets
the prompt and the mount runs again. A mount nobody asked for (wake,
reconnect, the CLI through the app) says what it needs on the menu and a card
and stops: a password prompt that appears when nobody asked for anything is
how people learn to type passwords into whatever asks. The menu warns about
an encrypted drive with no password before it is ever parked, and Set
Password checks what is typed against the drive (`-verify`) before keeping
it, so a typo is found at the desk and not at the first unattended mount.

**Defect 2: a screen lock that landed in a backup parked nothing.** The
automatic park was refused whole, every drive stayed mounted, and nothing
tried again when the backup ended. With hourly backups that is most days.
`BackupPolicy.parkTheRest`: the destination comes out of the run entirely
(not unmounted, not vetoed, not spun down, not counted against the verifying
read), everything else parks, and the outcome names the destination in
`backupInProgress`. TriggerCoordinator then asks `tmutil status` every 20 s
and runs the same park again when the backup ends; if another has started it
waits again. The wait checks for itself that the screen is still locked (or
the displays still off) before it parks anything, so it can never park the
backup drive under someone who has come back. The card for the first park is
"Parked, but not safe to undock yet", fifteen seconds and not persistent:
nobody is at the desk, and a persistent card from last night would be read
in the morning long after it stopped being true. The ordinary "Safe to
undock" follows when the destination goes down.

`.stopBackupIfRunning` used to unmount under the backup and hope. It now runs
`tmutil stopbackup` and asks each second, up to 8 s (never inside the last
10 s before sleep), whether the backup has stopped, then unmounts either way
and says which it was. The sleep trigger uses it: sleep cuts the backup off
regardless, and a lid closing is usually an undock.

**Defect 3: a wake away from the dock unparked the whole tower.** After an
automatic park, unlocking the MacBook somewhere else ran the wake mount with
no drives attached. It found nothing, spent its record, and lifted the veto
from every volume it had been asked for, so the next redock mounted all of
them. `runMount` now lifts the veto only from volumes on the fresh read. And
the wake mount no longer spends what it cannot find at once: volumes the
automatic park took down that are not attached are owed a mount for 90 s
(`owedAfterWake`), which covers a dock still enumerating after a wake, and
after that they stay parked and held.

**The destination mounts by itself** (one switch in Automation, on unless
turned off), in two cases. Reconnect: `ReconnectTracker` follows the attached
volume UUIDs from one successful read to the next, and a destination that
was missing for at least 30 s and is back, unmounted, is mounted alone with
`mount(volumeUUIDs:)`, which lifts the veto from it alone. Thirty seconds
because a fixed-media bridge can drop off the bus and return in a few, and a
backup drive mounted on a blink, screen locked and "Safe to undock" already
posted, is how it gets pulled mid-write. Nothing counts at the first read
after launch. Wake: with "Mount automatically on wake" off (his setting), a
wake or unlock still brings back a destination an automatic park took down,
and only that. A destination parked by hand stays parked through a wake, like
any drive parked by hand, and comes back on a reconnect.

Everything else that reconnects is taken off the automatic-park record, so an
unlock at the desk afterwards does not bring it back. One limit, stated
rather than hidden: with "Mount automatically on wake" on, a lid closed at
the dock, carried away and reopened at the dock without the Mac waking in
between looks exactly like a sleep at the desk, and every drive the sleep
park took down comes back. DrivePark reads nothing while asleep.

A destination is known by the APFS Backup role, read from IOKit, which was
confirmed readable on an unmounted, locked volume. The plan had a remembered
list of destination UUIDs; the role made it unnecessary. An HFS+ destination
has no role and is known only while mounted, so it parks correctly and does
not come back by itself.

**tmutil, captured from a real backup at last** (20:30, mid-copy). `tmutil
status -X`: Running, BackupPhase, DestinationID, DestinationMountPoint,
Progress. `tmutil destinationinfo -X`: Kind, ID, Name, LastDestination,
MountPoint. Both as the 2026-10-06 code assumed from the documentation; the
capture is now a test.

**Also read that evening, and his to settle.** The only trigger armed is
"Park when the Mac sleeps", the Mac never sleeps on AC, and "Mount
automatically on wake" is off. His screensaver starts at 20 minutes with the
lock immediate, so "when the screensaver starts" is the screen-lock trigger,
which is off. Until it is on, nothing parks at the screensaver.

Tests at the first install: 213, the 178 from before plus 35: UnlockTests (17), TimeMachineDriveTests
(16), BackupCardTests (1), and ScratchVolumeTests (1), which is skipped unless a scratch volume is
named and then drives the real IOKit read, the real unlock and the real mount
against it; it passed on the scratch image. Ten mutations, each caught: mount
a locked volume without unlocking, lift the veto from absent volumes, park
the destination under parkTheRest, count a blink as a reconnect, read "not
valid" as valid, never ask Time Machine to stop, count the destination
against the park, keep the veto on it, report a wrong password as a plain
failure, report everything attached at launch as reconnected.

Owed, all on the tower after an install: the password set and checked from
the menu; park and Mount of the destination by hand; a screen lock during a
backup, through to the second park; a lid-close sleep during a backup, to
learn how long `tmutil stopbackup` takes against the 20 s budget; an undock
and redock; and whether Time Machine starts a backup on its own once the
destination mounts.

**Installed 21:07** with build-app.sh (build 59, Developer ID, timestamped).
The restart dropped the veto on Plex and Backup 2026; both stayed unmounted.
Wekesa set the password from the menu warning (keychain item "DrivePark:
password for Time Machine") and switched on "Park when the screen locks".

**First field test, 21:12, and what it found.** Park Tower by the shortcut,
Time Machine idle: `park (manual): 21.29s total (discover 0.09, wake 8.29,
images 0.01, unmount 11.38, verify 0.46, spin-down 1.04)`, all four volumes
unmounted and held. The card said "Tower parked, but not safe to unplug",
and it was right. Time Machine keeps its backups mounted as snapshots of the
destination, one mount each under /Volumes/.timemachine/<volume UUID>/, with
a source like `com.apple.TimeMachine.2026-12-02-160852.backup@/dev/disk23s2`.
There were 24. The park unmounted the volume and left all 24 mounted, and
while any snapshot is mounted the volume stays unlocked (`Mounted: No,
Locked: No`). The mount table cross-check (audit H2) is what caught it: the
menu never said safe.

A snapshot has no BSD name of its own. Both of these took one down, with
nothing running as root: `diskutil unmount <its mount point>` (0.26 s), and
DADiskCreateFromVolumePath on its mount point followed by DADiskUnmount
(0.60 s, described by Disk Arbitration with no BSD name and the volume name
"Time Machine@snap-8501").

Fix, BUILT 21:20, NOT YET INSTALLED: a park unmounts a volume's mounted
snapshots, all at once, right before the volume itself
(`Engine.snapshotMounts`, `Engine.unmountSnapshots`,
`DiskOperating.unmount(mountPoint:)`). A snapshot that refuses does not stop
the park; it is named in a note, and the verifying read withholds "safe to
power off" as it did tonight. The snapshots of a destination left to its
backup are left with it. Nothing remounts them afterwards: macOS does when it
wants them. 217 tests, 4 more in SnapshotMountTests.

The mount back, 21:16, through the app from `park mount --only`: Time Machine
in 0.60 s and Bottom Drawer in 8.95 s (spin-up). Time Machine was never
locked in this test, because its snapshots were still mounted, so the unlock
with the stored password has still not run on the real drive. It will the
first time a park takes the snapshots down.

**Second install 21:18, with the snapshot fix, and the second field test.**
Park Tower by the shortcut, 21:18:53: `park (manual): 8.97s total (discover
0.15, wake 0.19, images 0.02, unmount 6.94, verify 0.44, spin-down 1.20)`.
19 of the 20 snapshots then mounted came down. One answered busy
(diskarbitrationd logged busy vnodes at 21:18:57) and nothing held it a
moment later: the same unmount by hand at 21:19 succeeded. With all of them
down the volume read `Locked: Yes` and `park status` said "all 4 volume(s)
unmounted. Safe to power off the enclosure." The snapshot unmount now makes
up to three passes, 0, 1 and 2 s apart, for that one.

**The unlock does not work on the real drive, OPEN.** `park mount --only
disk22` through the app at 21:20: `mount (command line): 0.37s total`,
disk23s2 FAILED in 0.15 s, the volume still locked. The reason is a private
note in the log. Run from a test process against the same volume, the same
DiskOps calls answered:

- unlock: "Error unlocking APFS Volume: This operation is restricted by
  Sandbox; check your settings in System Settings > Privacy & Security >
  Files and Folders (-69464)", status 1, 0.16 s
- password check (`-verify`): the same refusal, 0.13 s

That is macOS's privacy control over external drives, decided by the app
that started diskutil, and the scratch disk image never met it: an image is
not an external drive. The app failed in the same 0.15 s without naming a
password problem, which fits the same refusal, but that is not yet read from
the app itself. It also means the password Wekesa typed was most likely kept
unchecked. Until this is settled DrivePark can park the destination and
cannot mount it: Disk Utility's Mount, which uses the password macOS saved,
is the way back.

Built, NOT YET INSTALLED (221 tests): the refusal is told apart from a wrong
password (`LockProblem.notAllowed`, never a password prompt, the menu says
what to allow); every unlock and password check records what macOS answered
under `diag_unlock` and `diag_passwordCheck`, never the password, so the
app's own reason can be read with `defaults read`.

Left at 21:24: Bottom Drawer mounted; Time Machine unmounted, locked, not
vetoed; Plex and Backup 2026 unmounted and held.

**Third install 21:27, and the cause, read from the app this time.** Wekesa
confirmed Removable Volumes is on for DrivePark under Files and Folders.
Mount through the app at 21:28:41 failed the same way, and `diag_unlock` now
holds the app's own answer: the privacy refusal. The system log for that
second says which permission:

    sandboxd rejected approval request from diskutil for
    kTCCServiceSystemPolicyAllFiles (/dev/disk23s2): denied

with `com.wiltonblake.drivepark` as the responsible process. The unlock
opens the raw device, and that is Full Disk Access, not Removable Volumes.
macOS's own message ("Files and Folders") points at the wrong pane; the
app's message now names Full Disk Access (built, not installed). No public
API unlocks an APFS volume, and a privileged helper is a non-goal (section
6), so the choices are his: grant DrivePark Full Disk Access, or keep the
destination out of automatic parks.

**Full Disk Access granted, fourth install 21:32, and the unlock works.**
Wekesa chose to grant DrivePark Full Disk Access. With the tower parked and
the destination locked, `park mount --only disk22` through the app at
21:32:47: `mount (command line): 1.26s total (discover 0.12, mount 0.69,
verify 0.45)`, `diag_unlock` "disk23s2: unlocked", the volume `Mounted: Yes,
Locked: No`. The 0.69 s is the unlock with the stored password and the Disk
Arbitration mount together, which also proves the password he typed, the one
the check could not verify, is the right one. The park before it, Bottom
Drawer alone: 1.42 s, "Tower parked, safe to unplug". Bottom Drawer back in
9.23 s (spin-up).

Left at 21:33 as found: Time Machine and Bottom Drawer mounted, Plex and
Backup 2026 unmounted and held. 221 tests. Not committed.

Still owed, none of it seen yet: a screen lock that lands in a backup,
through to the second park; a lid-close sleep during a backup and how long
`tmutil stopbackup` takes; an undock and redock, including whether macOS
unlocks the volume itself on attach while the veto refuses the mount; the
wake mount after a screen-lock park; and whether Time Machine starts a
backup on its own once the destination mounts (none had started 20 s after
this mount, with the last backup 35 minutes old).

**Decision 1 changed, 21:35: stop the backup at a screen lock too.** Once the
drive was really parking, Wekesa asked for the screensaver park to stop a
running backup and park, as the sleep park does, instead of waiting for it.
Measured first, on the tower, with a backup started for the purpose and in
its Copying phase: `tmutil stopbackup` returned at once, needed no root, and
`tmutil status` read not running 3 s later. Both behaviours stay, behind one
Automation switch, "Stop a Time Machine backup to park", on unless switched
off (`Preferences.stopBackupToPark`). On: an automatic park stops the backup
and parks the destination with the rest. Off: the 18:09 decision, park the
rest and park the destination when the backup ends. A park that was told to
stop a backup and did not come out parked while one is still running falls
back to the same wait. A backup stopped this way is not lost: Time Machine
picks it up on its next run. What it costs is a long backup, the first one or
one after a big change, being cut short at every screensaver until he is at
the desk long enough for it to finish. BUILT, NOT YET INSTALLED.

Installed 21:39 (fifth install of the evening, build 59 still: nothing is
committed). The switch is at its default, on. Not yet seen from a real screen
lock. Left as found: Time Machine and Bottom Drawer mounted, Plex and Backup
2026 unmounted, no longer held after the restart.
