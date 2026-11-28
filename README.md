# Patchbay

A prototype of the routing layer of a macOS audio utility: which devices exist, which are the
defaults, who holds what exclusively, which processes are playing or recording where, and what
changed. Menu bar popover plus a window. No permissions needed: everything here is public
CoreAudio HAL properties.

```
swift test                      # logic tests on fixtures
swift run patchbay-dump         # print the live state
swift run patchbay-dump --watch 30 --processes
scripts/make_app.sh             # build/Patchbay.app, signed ad hoc
open build/Patchbay.app --args -initialView apps   # or history
```

## Layout

- `RoutingKit`: pure logic, Foundation only. The snapshot model, grouping processes into apps
  (helpers join their app, WebKit's GPU processes are one shared service), findings with
  one-click fixes, and events with attribution and a confidence level.
- `RoutingKitHAL`: reads the HAL into a snapshot, watches it with property listeners (coalesced
  over 20 ms on one serial queue), and makes the two changes the prototype allows: default
  devices and nominal sample rate.
- `Patchbay`: the SwiftUI app. `RoutingStore` holds the snapshot and derives everything else.
- `PatchbayDump`: the same state as text, for debugging without the UI.

## Learned on a real Mac

- With one app holding the only output exclusively, the default output and alert output read as
  none, while the device still reports it can be the default. Not documented in the headers.
- Setting that held device as the default output returns noErr and changes nothing (checked at
  50 ms, 300 ms and 1 s). So the app checks every change it makes against the next snapshot,
  and doesn't offer to make a device held by another app the default.
- An app that plays to the default output then fails at once (`afplay`: AudioQueueStart -66680)
  and never appears as a process object, so "blocked" apps can't be listed. The finding says
  what is knowable instead: apps that use the default have nowhere to play.
- A process becomes a HAL process object only once it does more than a one-shot read (for
  example, registers a listener).
- `CoreSpeech` runs input with an empty device list, so some recording isn't attributable to a
  public device.
- While a device is held exclusively, only its owner can change its format, so a rate change
  during exclusive use is credited to the owner with high confidence.

## Not built yet

Process taps (per-app volume and rerouting), aggregates, profiles, persistent history.
