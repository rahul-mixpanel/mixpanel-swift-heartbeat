//
//  HeartbeatDemoView.swift
//  MixpanelDemo
//
//  Two ways to use heartbeat:
//  - Tick: a fake player calls heartbeat() every 2s while playing. Pause calls pauseHeartbeat(),
//    so the session stays open and paused time isn't counted. Background the app or switch
//    episodes and one "Episode Listened" event is sent per episode.
//  - Start/stop: startHeartbeat() beats on its own until stopHeartbeat(), with pause/resume.
//

import Mixpanel
import SwiftUI

struct HeartbeatDemoView: View {
    private static let episodes = ["ep_812", "ep_813", "ep_814"]
    private static let options = HeartbeatOptions(reducers: ["position_s": .max, "bitrate_kbps": .avg])
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    @State private var playing = false
    @State private var episode = 0
    @State private var position = 0
    @State private var playerSession: String?
    @State private var readingSession: String?
    @State private var readingPaused = false

    private var mixpanel: MixpanelInstance { Mixpanel.mainInstance() }

    var body: some View {
        Form {
            Section("Player (tick)") {
                Text("\(Self.episodes[episode]) · \(position)s · \(playing ? "playing" : "paused")")
                HStack {
                    Button(playing ? "Pause" : "Play") {
                        playing.toggle()
                        if playing {
                            mixpanel.resumeHeartbeat(playerSession)
                        } else {
                            mixpanel.pauseHeartbeat(playerSession)
                        }
                    }
                        .buttonStyle(.borderedProminent)
                    Button("Next episode") {
                        mixpanel.stopHeartbeat(playerSession)
                        playerSession = nil
                        episode = (episode + 1) % Self.episodes.count
                        position = 0
                    }
                    .buttonStyle(.bordered)
                }
                Text("Session: \(playerSession ?? "none")").font(.caption).foregroundStyle(.secondary)
            }

            Section("Reading (start/stop)") {
                HStack {
                    Button(readingSession == nil ? "Start reading" : "Stop reading") {
                        if let id = readingSession {
                            mixpanel.stopHeartbeat(id, properties: ["finished": true])
                            readingSession = nil
                        } else {
                            readingSession = mixpanel.startHeartbeat(
                                event: "Article Read", contentId: "article_42", properties: ["section": "news"])
                        }
                        readingPaused = false
                    }
                    .buttonStyle(.borderedProminent)
                    Button(readingPaused ? "Resume" : "Pause") {
                        if readingPaused {
                            mixpanel.resumeHeartbeat(readingSession)
                        } else {
                            mixpanel.pauseHeartbeat(readingSession)
                        }
                        readingPaused.toggle()
                    }
                    .buttonStyle(.bordered)
                    .disabled(readingSession == nil)
                }
                Text("Session: \(readingSession ?? "none")").font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Button("Flush queue") { mixpanel.flush() }
            }
        }
        .navigationTitle("Heartbeat")
        .onReceive(tick) { _ in
            guard playing else { return }
            playerSession = mixpanel.heartbeat(
                event: "Episode Listened",
                contentId: Self.episodes[episode],
                properties: [
                    "position_s": position,
                    "bitrate_kbps": [64, 96, 128].randomElement()!,
                    "output": "speaker",
                ],
                options: Self.options)
            position += 2
        }
    }
}
