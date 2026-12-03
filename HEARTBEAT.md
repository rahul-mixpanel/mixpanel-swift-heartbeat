# Heartbeat (hackathon prototype)

Measure how long something lasts (watching, listening, reading, waiting, playing) and send it as **one** Mixpanel event instead of hundreds of pings. It works the same for any vertical: you choose the event name, what is being measured (`contentId`) and the properties.

## Use it

Let the SDK beat for you while something is playing:

```swift
let id = mixpanel.startHeartbeat(event: "Video Watched", contentId: videoId,
                                 properties: ["quality": "720p"])
// ...
mixpanel.stopHeartbeat(id, properties: ["completed": true])
```

Or beat on every tick of your own player or timer:

```swift
mixpanel.heartbeat(event: "Video Watched", contentId: videoId,
                   properties: ["rebuffer_ms": rebufferMs])
```

Send a beat into a running session from anywhere, using its id, e.g. on a player state change:

```swift
mixpanel.heartbeat(event: "Video Watched", properties: ["seeks": 1],
                   options: HeartbeatOptions(heartbeatId: id))
```

Pause and resume. Paused time isn't counted in `$duration` and is sent as `$paused_duration`. While paused the timer keeps ticking and adds the properties you pass on every tick (numbers incremented, strings replaced):

```swift
mixpanel.pauseHeartbeat(id, properties: ["paused_s": 10, "player_state": "paused"])
mixpanel.resumeHeartbeat(id)
```

Options (all optional):

```swift
let options = HeartbeatOptions(
    heartbeatId: playerSessionId,   // your own id, or a running session's id
    timeout: 30,                    // heartbeat(): silence before sending
    interval: 10,                   // auto beats and pause ticks
    reducers: ["bitrate": .avg])    // sum min max avg first last count
```

Send sessions when the app goes to the background (off by default, so picture-in-picture and background audio stay one session):

```swift
Mixpanel.initialize(options: MixpanelOptions(token: token, heartbeatFlushOnBackground: true))
```

## What gets sent

| Property | Meaning |
|---|---|
| `$heartbeat_id` | The session id: yours if you passed one, otherwise a UUID. Returned by every call. |
| `$contentId` | The content id you passed, if any. |
| `$duration` | Active seconds from the first beat to the last, not counting paused time. |
| `$paused_duration` | Seconds spent paused, exact (not rounded to pause ticks). An open pause counts up to the stop or flush, or to the last pause tick saved before a kill. `0` if never paused. |
| `$heartbeats` | Number of beats. Pause ticks aren't beats. |
| `$flush_reason` | `timeout`, `stop`, `background`, `reset` or `recovered`. |
| `time`, `$insert_id` | The time of the last beat, and a stable id so retries are deduplicated. |

Your properties are combined across beats. By default numbers are summed, strings and booleans keep the latest value, arrays are appended (up to 100 items) and dictionaries are shallow-merged. Use a reducer to change this for any property.

## How it behaves

- **Session key.** A session is keyed by event name + `contentId`, or found by `heartbeatId` if you pass one. That can be your own id or the id the SDK returned. Repeated calls update the same session.
- **Manual beats.** A beat into a `startHeartbeat()` session doesn't move its next auto beat, and a beat into a paused session is recorded but doesn't resume it.
- **When it's sent.** On `stopHeartbeat`, after 30s without a beat (`heartbeat()` sessions), on `reset()`, and on background only if `heartbeatFlushOnBackground` is set. A beat after that starts a new session.
- **Pause.** No timeout, no auto beats and no `$duration` until `resumeHeartbeat` or `stopHeartbeat`. A pause tick runs every `interval` and folds in the pause properties.
- **Background and suspension.** Sessions stay open in the background, so PiP or background audio that keeps beating stays one session. If iOS suspends the app, timers stop. When it comes back, a `heartbeat()` session that missed its timeout is sent as `timeout` at its last beat, and a `startHeartbeat()` session leaves the suspended gap out of `$duration`.
- **Kill-safe.** Every beat is saved to the `Mixpanel` `UserDefaults` suite. A session cut short by a crash or kill is sent on the next launch with `$flush_reason` set to `recovered`.
- **Opt-out.** Calls return `nil` and open sessions are dropped.
- **Limits.** At most 50 open sessions per instance, and lists are capped at 100 items.

## Known limitations

- Pause ticks only run while the app is running, so `paused_s`-style counters stop while iOS has the app suspended.
- A session recovered at the next launch can be days old. Mixpanel's `/track` accepts events up to 5 days old.
- `$duration` for a `heartbeat()` session runs from the first beat to the last, so it undercounts by up to one tick.

## Example event

From the demo on an iPhone 16 simulator: about 31s of playback with a 53s pause, one seek and one quality change, ended with Stop:

```
event:            Video Watched
$contentId:       vid_101
$duration:        30.876      (pause not counted)
$heartbeats:      10
$flush_reason:    stop
paused_s:         45          (9 pause ticks x 5)
seeks:            1           (manual beat by id)
quality:          1080p
quality_changes:  1
max_position_s:   41          (max reducer)
player_state:     playing
completed:        false
```

## Run the demo

1. In `MixpanelDemo/MixpanelDemo/AppDelegate.swift`, replace `"YOUR_MIXPANEL_TOKEN"` with your project token. **Don't commit it.** Put the placeholder back after building, or add a local pre-commit hook that rejects the token.
2. Build and run the `MixpanelDemo` scheme on a simulator, then go to **Start → Utility → Heartbeat**.
3. The screen is a mock video player with a running timer:
   - **Play** calls `startHeartbeat` (SDK beats every 5s).
   - **Pause** / **Resume** call `pauseHeartbeat` (adds 5 to `paused_s` per tick) and `resumeHeartbeat`.
   - **+10s** and **720p/1080p** send a manual beat into the session by its id.
   - **Stop** or **Next** ends the session. The event the SDK sent appears under "Last event sent by the SDK", read live from `MixpanelEventBridge`.
   - **Flush to Mixpanel** sends it now. To show recovery, kill the app while playing and relaunch: the session arrives with `$flush_reason` `recovered`.

## Status

- `HeartbeatTests`: 26 tests pass. They cover pause ticks, manual beats by id, catching up after suspension, the background option and recovery.
- The full `MixpanelDemoTests` suite passes on the iPhone 16 (iOS 18.4) simulator, except for 4 tests that also fail on unmodified upstream code there: `AutocaptureSwiftUIInstrumentedTests.testSwiftUIButtonWithLabel_LabelIsCaptured`, and 3 tests (`testValidPropertiesTrack`, `testValidSuperProperties`, `testPeopleTrackChargeWithTime`) that crash because the test helper can't parse a "PDT" date on that simulator.
- The demo screen was run end to end on a simulator (see the example event above).

Code: `Sources/Heartbeat.swift`, with the public API in `MixpanelInstance.swift` and the option in `MixpanelOptions.swift`. Tests: `MixpanelDemoTests/HeartbeatTests.swift`. Demo: `MixpanelDemo/MixpanelDemo/HeartbeatDemoView.swift`.
