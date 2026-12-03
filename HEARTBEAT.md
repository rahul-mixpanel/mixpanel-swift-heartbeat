# Heartbeat (hackathon prototype)

Measure how long something lasts (watching, listening, reading, waiting, playing) and send it as **one** Mixpanel event instead of hundreds of pings. It works the same for any vertical: you choose the event name, what is being measured (`contentId`) and the properties.

## Use it

On every tick of your player or timer:

```swift
mixpanel.heartbeat(event: "Video Watched", contentId: videoId,
                   properties: ["rebuffer_ms": rebufferMs, "quality": "1080p"])
```

When there's no natural tick, let the SDK beat for you:

```swift
let id = mixpanel.startHeartbeat(event: "Article Read", contentId: articleId)
// ...
mixpanel.stopHeartbeat(id)
```

Pause and resume either kind of session. Paused time isn't counted and a paused session doesn't time out:

```swift
mixpanel.pauseHeartbeat(id)    // e.g. the user paused the video
mixpanel.resumeHeartbeat(id)
```

Options (all optional):

```swift
let options = HeartbeatOptions(
    heartbeatId: playerSessionId,   // keep concurrent sessions apart
    timeout: 30,                    // heartbeat(): silence before sending
    interval: 10,                   // startHeartbeat(): SDK beat interval
    reducers: ["bitrate": .avg])    // sum min max avg first last count
```

## What gets sent

| Property | Meaning |
|---|---|
| `$heartbeat_id` | The session id: yours if you passed one, otherwise a UUID. Returned by every call. |
| `$contentId` | The content id you passed, if any. |
| `$duration` | Active seconds from the first beat to the last, not counting paused time. |
| `$heartbeats` | Number of beats. |
| `$flush_reason` | `timeout`, `stop`, `background`, `reset` or `recovered`. |
| `time`, `$insert_id` | The time of the last beat, and a stable id so retries are deduplicated. |

Your properties are combined across beats. By default numbers are summed, strings and booleans keep the latest value, arrays are appended (up to 100 items) and dictionaries are shallow-merged. Use a reducer to change this for any property.

## How it behaves

- **Session key.** A session is keyed by `heartbeatId` if you set one, otherwise by event name + `contentId`. Repeated calls with the same key update the same session.
- **When it's sent.** A session is sent after 30s without a beat, on `stopHeartbeat`, when the app enters the background (iOS and tvOS), and on `reset()`. A beat after that starts a new session.
- **Pause and resume.** While paused, a `heartbeat()` session doesn't time out and a `startHeartbeat()` session stops beating. A `heartbeat()` call for a paused session resumes it. A paused session is still sent on `stopHeartbeat`, background and `reset()`. Pausing doesn't count as a beat.
- **Kill-safe.** Every beat is saved to the `Mixpanel` `UserDefaults` suite. A session cut short by a crash or kill is sent on the next launch with `$flush_reason` set to `recovered`.
- **Opt-out.** Calls return `nil` and open sessions are dropped.
- **Limits.** At most 50 open sessions per instance, and lists are capped at 100 items.

## Known limitations

- Sessions end when the app goes to the background. Audio that keeps playing in the background starts a new session on its next beat. That session is still saved, and recovered if the app is killed.
- Only iOS and tvOS have a background hook. On macOS and watchOS, a session ends on timeout, stop, reset or recovery.
- `$duration` runs from the first beat to the last, so a `heartbeat()` session undercounts by up to one tick.

## Example event

From a run of the demo (iPhone 16 simulator, iOS 18.4). The player ticked every 2s, and the session ended when Next episode was tapped:

```
event:          Episode Listened
$contentId:     ep_812
$duration:      16.686
$heartbeats:    10
$flush_reason:  stop
position_s:     16          (max reducer)
bitrate_kbps:   103.11      (avg reducer)
output:         speaker
```

## Run the demo

1. In `MixpanelDemo/MixpanelDemo/AppDelegate.swift`, replace `"YOUR_MIXPANEL_TOKEN"` with your project token. **Don't commit it.** Put the placeholder back after building, or add a local pre-commit hook that rejects the token.
2. Build and run the `MixpanelDemo` scheme on a simulator, then go to **Start → Utility → Heartbeat**.
3. Tap **Play** and/or **Start reading**, and try **Pause**/**Resume**. End the sessions with **Next episode** and **Stop reading**, or by backgrounding the app, then tap **Flush queue**.

## Status

- `HeartbeatTests`: 17 tests pass, including pause and resume.
- The full `MixpanelDemoTests` suite passes, except `AutocaptureSwiftUIInstrumentedTests.testSwiftUIButtonWithLabel_LabelIsCaptured`. That test also fails on unmodified upstream code on the iOS 27.2 simulator.
- The demo was run end to end on a simulator before pause/resume was added. Both heartbeat events were accepted by the Mixpanel API.

Code: `Sources/Heartbeat.swift`, with the public API in `MixpanelInstance.swift`. Tests: `MixpanelDemoTests/HeartbeatTests.swift`. Demo: `MixpanelDemo/MixpanelDemo/HeartbeatDemoView.swift`.
