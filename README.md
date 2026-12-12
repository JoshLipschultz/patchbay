# Patchbay

A prototype macOS audio utility. It shows which devices exist and which are the defaults, who
holds what exclusively, which apps play or record where, where along the way the audio is
changed, and what changed and who most likely changed it. It can also set an app's level, mute
it or play it on another device, record apps to files, build aggregate devices, and switch whole
setups with profiles.

Menu bar popover plus a window. Everything except per-app rules uses public CoreAudio HAL
properties and needs no permission; per-app rules use process taps and need System Audio
Recording.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/apps-dark.png">
  <img alt="The Apps page: each app with its volume, mute, level meter, output, record and reset controls" src="docs/screenshots/apps-light.png" width="800">
</picture>

<table>
<tr><th>Menu bar popover</th><th>Where the audio is changed</th></tr>
<tr valign="top"><td>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/popover-dark.png">
  <img alt="The menu bar popover: outputs, inputs, and the apps using audio with their volume" src="docs/screenshots/popover-light.png" width="360">
</picture>

</td><td>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/signal-path-dark.png">
  <img alt="A device page with the signal path from each app through Patchbay and the mixer to the device" src="docs/screenshots/signal-path-light.png" width="420">
</picture>

</td></tr>
<tr><th>What changed, and who most likely did it</th><th>Profiles</th></tr>
<tr valign="top"><td>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/history-dark.png">
  <img alt="The History page: routing changes with their time, cause and confidence" src="docs/screenshots/history-light.png" width="420">
</picture>

</td><td>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/profiles-dark.png">
  <img alt="The Profiles page: a profile that turns on when headphones connect" src="docs/screenshots/profiles-light.png" width="420">
</picture>

</td></tr>
</table>

Patchbay's own views showing sample data: the apps, devices and times are made up. The popover
is shown in a plain window, not under the menu bar.

```
swift test                                   # logic tests on fixtures
swift run patchbay-dump                      # print the live state
swift run patchbay-dump --watch 30 --processes
swift run patchbay-dump --aggregate-selftest # private aggregate, edited and removed
swift run patchbay-dump --aggregate-selftest --second-output <uid>
                                             # also two-output aggregates: which stacked value adds up channels
scripts/make_app.sh                          # build/Patchbay.app (signing: see the script)
scripts/make_tone_app.sh                     # build/ToneTest.app, an inaudible test tone
swift Resources/AppIcon/make_icon.swift      # redraw the app icon (--alternates for the others)
open build/Patchbay.app --args -initialView apps
```

`-initialView` takes `apps`, `profiles`, `history`, `recordings`, `input`, `newAggregate` or
`inspector`; `-developerMode YES` shows the property inspector for that run.

## Layout

- `RoutingKit`: pure logic, Foundation only, tested on fixtures. The snapshot model, grouping
  processes into apps, findings with one-click fixes, events with a cause and a confidence, the
  tap planner, aggregate compositions, profiles and their planner, the history log, and the
  signal path with a provenance on every stage.
- `RoutingKitHAL`: reads the HAL into a snapshot and watches it (listeners coalesced over 20 ms
  on one serial queue); default devices, rate and volume; aggregates; the property catalog for
  the inspector; reading the format of files apps have open.
- `RoutingKitTap`: process taps. A private tap and private aggregate per app, and a real-time
  IOProc that applies gain and measures level; recording sessions and the file writer; a
  read-only probe of TCC's answer for System Audio Recording.
- `Patchbay`: the SwiftUI app. `RoutingStore` holds the snapshot; feature controllers (app
  audio, profiles, aggregates, history) hook into it.
- `PatchbayDump`: the same state as text, for debugging without the UI.

Every change Patchbay makes is checked against the next snapshot, because the HAL can return
noErr for a change it then ignores.

## Learned on a real Mac (macOS 27.2)

Exclusive use and defaults:
- With one app holding the only output exclusively, the default output and alert output read as
  none, while the device still reports it can be the default. When the app quits, both come
  back in the same snapshot. Not documented in the headers.
- Setting that held device as the default returns noErr and changes nothing.
- An app that plays to the default output then fails at once (`afplay`: AudioQueueStart -66680)
  and never appears as a process object, so "blocked" apps can't be listed.
- While a device is held exclusively only its owner can change its format, so a rate change
  then is credited to the owner.
- Restoring defaults on quit: Patchbay started with the AirPods as output, alerts and input;
  with all three moved to the built-in devices, quitting put all three back. With the setting
  off they stayed where they were moved.

Processes:
- A process becomes a HAL process object only once it does more than a one-shot read.
- `CoreSpeech` runs input with an empty device list.
- Chrome's main process runs from a code-signing clone (`…/code_sign_clone.X/Google
  Chrome.app.bundle/…`) while its helpers run from /Applications; apps are grouped by bundle ID.

Aggregates:
- The header says `stacked` = 0 means "the output streams are all fed the same data". It has it
  backwards: with the speakers and AirPods (2 channels each), `stacked` = 0 made a 4-channel
  device and `stacked` = 1 a 2-channel one, so Patchbay's Combine (0) and Mirror (1) are right.
  (That's by channel count; nothing was played.) Changing it on a live aggregate reshaped the device within about 20 ms under the same object
  ID. No rate changed: the AirPods stayed at 48 kHz in an aggregate running at 88.2 kHz.
- The composition dictionary is settable. Setting the sub-device list, even to the same list,
  resets every sub-device's drift correction; Patchbay re-applies it.
- `ClockDevice` accepts an ordinary device's UID, and setting it doesn't turn on drift
  correction, contrary to the header.
- A public aggregate made through the API outlives the process that made it. Created as device
  124 by a process that then exited, it was still listed, as device 84: the object ID changes,
  the UID stays. Another process removed it with `AudioHardwareDestroyAggregateDevice`.

Profiles and login (no second device needed):
- Switching at runtime: a profile triggered by that aggregate connecting turned on when it
  appeared and set an app's rule (the tap started and became a muting one within 0.1 s), and
  when it left Default turned on, the rule went back to normal and the tap stopped. Nothing was
  left tracked afterwards.
- Rules a profile left behind at quit go back to neutral at the next launch unless changed
  since, and either way stop being tracked (by seeding `profiles.json`).
- Open at login: turning it on registered Patchbay with Background Task Management as enabled
  and allowed, with no approval asked of a certificate-signed build; turning it off left it
  disabled. Whether it then opens at login wasn't tried.

Taps and recording (tested with Music and Chrome on the built-in speakers):
- No status code says System Audio Recording was denied: calls return noErr and the tap delivers
  zeros. Patchbay infers the permission from whether it hears anything; it flipped to granted
  about 3 s after launch, once the prompt was answered.
- Two taps on one process work: a volume rule (muted while tapped, gain 0.25) and a recording
  (unmuted) ran on Music together; the rule's output measured exactly a quarter of its input.
- A tap reports its own format (48 kHz) but an aggregate clocked by a device at another rate
  (the speakers at 88.2 kHz) hands it to the IOProc at the device's rate. Recordings are written
  at the aggregate's nominal rate; trusting the tap's format made a file play 1.84x too slowly.
- Recordings verified: WAV 15.145 s of file for 15.139 s of IO; AAC (resampled to 44.1 kHz)
  15.157 s for 15.151 s. Quitting stops every tap with each call undone in order.
- With System Audio Recording turned off (tccd: "Denied (System Set)"), every tap call still
  returned noErr and IO ran at full rate; a 15 s recording of Chrome was 15.145 s of exact
  zeros, and the recording showed "hearing nothing" 6 s in.
- A denied tap still mutes: a volume rule (muted while tapped, gain 0.25) on Chrome with the
  permission off silenced Chrome completely, since the tap hands over only zeros to play back.
  Nothing reported an error. So volume and output rules now start with an unmuted tap at gain 0
  and switch to a muting one only once a tap has heard audio; mute rules mute from the start.
- With Don't Allow answered (tccd: "Denied (User Consent)"), that listening tap started at once,
  ran 1065 IO cycles of exact zeros, and Patchbay concluded the permission was off at 6.2 s.
  Chrome played at its usual volume throughout, and quitting undid every call in order.
- With the permission on, the listening tap heard Chrome 0.2 s after it started. Patchbay built
  the muting tap at once and stopped the listening one 0.15 s later, so Chrome was at full volume
  for about a third of a second before the rule took hold. Output was then exactly a quarter of
  the input (peak 0.3736 in, 0.0934 out), and Chrome came back to full volume on quit.
- The permission is tied to the code signature. Each ad hoc rebuild is a new app to TCC: the
  previous build's setting doesn't apply, and macOS asks again at the first tap. `make_app.sh`
  now signs with an Apple Development certificate when there is one; its designated requirement
  (bundle ID and certificate) is the same for every build. Checked: after the person allowed it
  once, a rebuild with a different CDHash got no prompt and tccd answered "Allowed (User
  Consent)".
- coreaudiod asks tccd when the tap's aggregate is created, and while the prompt is open
  `AudioDeviceCreateIOProcIDWithBlock` on that aggregate doesn't return. In one run the prompt
  stayed open for 25 s, so no IO ran and the permission stayed undetermined; Chrome, under a
  volume rule's listening tap, played at its usual volume. Patchbay then quit, and its teardown,
  queued behind that call, didn't finish within its 1 s wait. The prompt stayed on screen after
  Patchbay had gone, and its answer still reached tccd 4 s later. Left open for 10 minutes in
  another run, the call returned noErr after 60 s and `AudioDeviceStart` returned noErr after
  30 s, with no IO; stopping the session then waited again on each call, about 3 minutes in
  all. An answer given later applies to taps made after it.

Rebuilding taps, tested with ToneTest (below) at -80 dBFS, so nothing audible changed:
- A second instance of the app joining and then leaving each rebuilt the tap for the new process
  list. The old tap ran until the new one was ready (0.15-0.18 s), and the input peak rose to the
  sum of both tones and fell back.
- An app sending exact zeros made Patchbay conclude the permission was off at 6.2 s, the case an
  idle app holding its output open would hit. Coming back to Patchbay ran "Try again", which
  rebuilt the listening tap and, still hearing zeros, concluded the same 6 s later. When an
  audible second instance joined, the rebuilt tap heard it within 0.06 s, so the permission
  flipped to on and the tap was rebuilt again as a muting one while the first rebuild was still
  handing over. Four sessions started and four stopped.
- With `-tapTestFailRebuild YES`, the rebuilds to a muting tap, then for a second instance
  joining and leaving, each failed and the listening tap kept running without a break (its IO
  cycle count kept rising). One attempt per change, none on the snapshots in between.
- A failed rebuild from a muting tap to a listening one (a mute rule turned into a volume rule
  while the permission wasn't confirmed) stops the muting tap too, so the app plays as it would
  without Patchbay instead of staying muted against the rule.
- A rebuild started while the previous one hadn't taken over yet drops the unfinished one (it
  stopped within 4 ms) and keeps the playing tap until the newest takes over (0.19 s later).
- A real failure: two instances started and quit within a second, and a tap for a process list
  that still named one that had just quit failed with `'!obj'`. The previous tap stayed, and the
  next snapshot's rebuild, 40 ms later, worked.

Rerouting, tested with ToneTest at -100 dBFS between the speakers (88.2 kHz) and AirPods Pro:
- Speakers to AirPods: the listening tap heard the tone and was rebuilt as a muting one 0.46 s
  after it started. It then ran about 97 IO cycles a second (48 kHz, 512 frames) with drift
  compensation on, and the output peak matched the input.
- AirPods to speakers: the tap stays at 48 kHz and the aggregate runs at the speakers' 88.2 kHz,
  about 173 cycles a second, with the same levels in and out.
- The AirPods stayed at 48 kHz both ways, and their microphone, a separate 24 kHz device, wasn't
  running when checked partway through each run.
- Quitting stopped the tap with each call undone in order, and the app was back on its own
  device.
- By ear: ToneTest at -26 dBFS playing to the AirPods and rerouted to the MacBook speakers was
  heard from the speakers. That the AirPods went silent wasn't confirmed: the answer named only
  the speakers. Hearing nothing in an earlier run with the speakers muted doesn't show it either,
  since the half second before the tap muted went unheard too. (`-tapTestMuteFirst` and
  ToneTest's `-quietFor` let the muting tap settle before the tone gets loud.)

Muted devices (ToneTest playing to the built-in speakers under a volume rule):
- Muting the speakers showed the warning and the app's "Can't be heard" note in the window by the
  first look, about a second later. Unmute in the warning, and the one on the device page, each
  cleared the mute and the warning. The tap ran on at the same levels throughout.

## Testing taps without sound

`scripts/make_tone_app.sh` builds `build/ToneTest.app` (bundle ID `local.patchbay.tonetest`),
which plays a tone far below hearing whose every sample is non-zero (`-amplitude 0` sends exact
zeros instead), to the default output or to `-outputUID <uid>`; `-quietFor <seconds>` holds it
near silence before fading up, for audible checks. Point the test hooks at it:
`-tapTestBundleID <id> -tapTestGain 0.25 [-tapTestOutputUID <uid>] [-tapTestFailRebuild YES]
[-tapTestMuteFirst <seconds>]`
and `-recordTestBundleID <id> -recordTestSeconds 15 -recordTestFormat wav|m4a`. A test run writes
nothing to saved history or profiles, and a tap test doesn't apply or save app rules. Read the results
with `/usr/bin/log show --last 2m --info --predicate 'subsystem == "local.patchbay.prototype"'`.

## Not verified yet

- That an app's own device goes silent, by ear, while it's rerouted.
- The muted-device warning for an app with no rule, for one rerouted to a muted device, in the menu
  bar popover, and on anything but the built-in speakers (the rules are tested on fixtures).
- The signal path of an app Patchbay plays on another device, with real taps (its rules are tested
  on fixtures).
- Audio through a two-output aggregate: the channel counts settle which mode is which, but not
  what each device plays, or what an app does when the mode changes while it plays.
- Turning System Audio Recording off while Patchbay runs. Once a tap has been heard Patchbay
  doesn't check again, so a muting tap that then delivered zeros would silence its app until
  Patchbay quits. TCC's private preflight call (`CapturePreflight`) can't close this: a process
  keeps the answer it got first. It answered 2 (not determined) before the person allowed it and
  went on answering 2 after, while a process started later answered 0. It's logged once at
  launch, where it is right, and could replace the inference there; 1 (denied) is unconfirmed.
- Opening at login itself, and the property inspector on a device held exclusively.
- Patchbay in the macOS 26 style with live audio. `make_app.sh` now records the SDK it built with,
  which moves the app from the pre-macOS 26 style to the current one; every page was checked in a
  sample-data build, but the menu bar popover wasn't opened there. Nor has the History filter been
  seen on macOS 15, where it keeps its regular size.

## License

MIT. See [LICENSE](LICENSE).
