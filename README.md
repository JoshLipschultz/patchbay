# Patchbay

A prototype macOS audio utility. It shows which devices exist and which are the defaults, who
holds what exclusively, which apps play or record where, where along the way the audio is
changed, and what changed and who most likely changed it. It can also set an app's level, mute
it or play it on another device, record apps to files, build aggregate devices, and switch whole
setups with profiles.

Menu bar popover plus a window. Everything except per-app rules uses public CoreAudio HAL
properties and needs no permission; per-app rules use process taps and need System Audio
Recording.

```
swift test                                   # logic tests on fixtures
swift run patchbay-dump                      # print the live state
swift run patchbay-dump --watch 30 --processes
swift run patchbay-dump --aggregate-selftest # private aggregate, edited and removed
scripts/make_app.sh                          # build/Patchbay.app, signed ad hoc
open build/Patchbay.app --args -initialView apps
```

`-initialView` takes `apps`, `profiles`, `history`, `input`, `newAggregate` or `inspector`;
`-developerMode YES` shows the property inspector for that run.

## Layout

- `RoutingKit`: pure logic, Foundation only, tested on fixtures. The snapshot model, grouping
  processes into apps, findings with one-click fixes, events with a cause and a confidence, the
  tap planner, aggregate compositions, profiles and their planner, the history log, and the
  signal path with a provenance on every stage.
- `RoutingKitHAL`: reads the HAL into a snapshot and watches it (listeners coalesced over 20 ms
  on one serial queue); default devices, rate and volume; aggregates; the property catalog for
  the inspector; reading the format of files apps have open.
- `RoutingKitTap`: process taps. A private tap and private aggregate per app, and a real-time
  IOProc that applies gain and measures level.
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

Processes:
- A process becomes a HAL process object only once it does more than a one-shot read.
- `CoreSpeech` runs input with an empty device list.
- Chrome's main process runs from a code-signing clone (`…/code_sign_clone.X/Google
  Chrome.app.bundle/…`) while its helpers run from /Applications; apps are grouped by bundle ID.

Aggregates:
- The header says `stacked` = 0 means "the output streams are all fed the same data", the
  opposite of the usual reading. Unsettled until tried with two output devices.
- The composition dictionary is settable. Setting the sub-device list, even to the same list,
  resets every sub-device's drift correction; Patchbay re-applies it.
- `ClockDevice` accepts an ordinary device's UID, and setting it doesn't turn on drift
  correction, contrary to the header.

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

## Not verified yet

- Rerouting an app to another device, rebuilding a tap when an app's processes change, and the
  "hearing nothing" path with System Audio Recording turned off. Test hooks:
  `-tapTestBundleID <id> -tapTestGain 0.25 [-tapTestOutputUID <uid>]` and
  `-recordTestBundleID <id> -recordTestSeconds 15 -recordTestFormat wav|m4a`; read the results
  with `/usr/bin/log show --last 2m --info --predicate 'subsystem == "local.patchbay.prototype"'`.
- A public aggregate across two output devices: which mode `stacked` really is, whether a mode
  change reaches the audio, and whether aggregates made through the API outlive Patchbay.
- Profiles switching at runtime, restoring defaults on quit, Open at login, and the property
  inspector on a device held exclusively.
