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
| `$duration` | Seconds from the first beat to the last. |
| `$heartbeats` | Number of beats. |
| `$flush_reason` | `timeout`, `stop`, `background`, `reset` or `recovered`. |
| `time`, `$insert_id` | The time of the last beat, and a stable id so retries are deduplicated. |

Your properties are combined across beats. By default numbers are summed, strings and booleans keep the latest value, arrays are appended (up to 100 items) and dictionaries are shallow-merged. Use a reducer to change this for any property.

## How it behaves

- **Session key.** A session is keyed by `heartbeatId` if you set one, otherwise by event name + `contentId`. Repeated calls with the same key update the same session.
- **When it's sent.** A session is sent after 30s without a beat, on `stopHeartbeat`, when the app enters the background (iOS and tvOS), and on `reset()`. A beat after that starts a new session.
- **Kill-safe.** Every beat is saved to the `Mixpanel` `UserDefaults` suite. A session cut short by a crash or kill is sent on the next launch with `$flush_reason` set to `recovered`.
- **Opt-out.** Calls return `nil` and open sessions are dropped.
- **Limits.** At most 50 open sessions per instance, and lists are capped at 100 items.

Code: `Sources/Heartbeat.swift`, with the public API in `MixpanelInstance.swift`. Tests: `MixpanelDemoTests/HeartbeatTests.swift`. Demo: **Utility → Heartbeat** in the iOS demo app.
