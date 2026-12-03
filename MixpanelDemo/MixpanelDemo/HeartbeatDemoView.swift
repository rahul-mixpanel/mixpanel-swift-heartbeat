//
//  HeartbeatDemoView.swift
//  MixpanelDemo
//
//  Hackathon demo: a mock video player that tracks one "Video Watched" event per viewing.
//  - Play starts a session the SDK beats for (startHeartbeat, every 5s).
//  - Pause/Resume stop and restart the watch-time clock; while paused the SDK adds 5 to
//    paused_s on every tick.
//  - Seek and Quality send a manual beat into the running session by its id.
//  - Stop or Next video ends the session. The event the SDK sent shows up below.
//

import Mixpanel
import MixpanelSwiftCommon
import SwiftUI

struct HeartbeatDemoView: View {
    private enum PlayerState: String {
        case idle = "Stopped", playing = "Playing", paused = "Paused"
    }

    private struct Video {
        let id: String
        let title: String
        let length: Int
    }

    private struct LogLine: Identifiable {
        let id = UUID()
        let time: String
        let text: String
    }

    private static let videos = [
        Video(id: "vid_101", title: "Intro to Heartbeats", length: 180),
        Video(id: "vid_102", title: "Funnels Deep Dive", length: 240),
        Video(id: "vid_103", title: "Session Replay 101", length: 150),
    ]
    private static let event = "Video Watched"
    private static let options = HeartbeatOptions(interval: 5, reducers: ["max_position_s": .max])
    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private let second = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    @State private var state = PlayerState.idle
    @State private var videoIndex = 0
    @State private var position = 0
    @State private var watched = 0
    @State private var paused = 0
    @State private var quality = "720p"
    @State private var sessionId: String?
    @State private var lastEvent: MixpanelEvent?
    @State private var log: [LogLine] = []

    private var mixpanel: MixpanelInstance { Mixpanel.mainInstance() }
    private var video: Video { Self.videos[videoIndex] }

    var body: some View {
        List {
            Section { player }
            Section { controls }
            Section("Session") { stats }
            Section("Last event sent by the SDK") { eventView }
            Section("Calls") {
                if log.isEmpty {
                    Text("Tap Play to start").foregroundStyle(.secondary)
                }
                ForEach(log) { line in
                    HStack(alignment: .firstTextBaseline) {
                        Text(line.time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(line.text).font(.caption.monospaced())
                    }
                }
            }
        }
        .navigationTitle("Heartbeat demo")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(second) { _ in tick() }
        .task { await watchEvents() }
    }

    // MARK: - Sections

    private var player: some View {
        VStack(spacing: 12) {
            Text(video.title).font(.headline).foregroundStyle(.white)
            Text("\(clock(position)) / \(clock(video.length))")
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            ProgressView(value: Double(position), total: Double(video.length))
                .tint(.red)
            HStack {
                Label(state.rawValue, systemImage: stateIcon)
                Spacer()
                Text(quality)
            }
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.8))
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 12))
        .listRowInsets(EdgeInsets())
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                switch state {
                case .idle:
                    button("Play", "play.fill", prominent: true, action: play)
                case .playing:
                    button("Pause", "pause.fill", prominent: true, action: pause)
                case .paused:
                    button("Resume", "play.fill", prominent: true, action: resume)
                }
                button("Stop", "stop.fill", action: stop).disabled(state == .idle)
            }
            HStack(spacing: 10) {
                button("+10s", "goforward.10", action: seek).disabled(state == .idle)
                button(quality == "720p" ? "1080p" : "720p", "sparkles.tv", action: toggleQuality)
                    .disabled(state == .idle)
                button("Next", "forward.end.fill", action: next)
            }
            button("Flush to Mixpanel", "paperplane", action: flush)
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }

    private var stats: some View {
        Group {
            row("Heartbeat id", sessionId.map { String($0.prefix(8)) + "…" } ?? "none")
            row("Watch time", "\(watched)s")
            row("Paused time", "\(paused)s")
        }
    }

    @ViewBuilder
    private var eventView: some View {
        if let lastEvent {
            Text(lastEvent.eventName).font(.headline)
            ForEach(lastEvent.properties.keys.filter(Self.isShown).sorted(), id: \.self) { key in
                row(key, "\(lastEvent.properties[key] ?? "")")
            }
        } else {
            Text("Stop the video or tap Next to send one").foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func play() {
        position = 0
        watched = 0
        paused = 0
        sessionId = mixpanel.startHeartbeat(
            event: Self.event, contentId: video.id,
            properties: ["title": video.title, "quality": quality],
            options: Self.options)
        state = .playing
        record("startHeartbeat(\(video.id)) → \(short(sessionId))")
    }

    private func pause() {
        mixpanel.pauseHeartbeat(sessionId, properties: ["paused_s": 5, "player_state": "paused"])
        state = .paused
        record("pauseHeartbeat(\(short(sessionId)), paused_s +5 per tick)")
    }

    private func resume() {
        mixpanel.resumeHeartbeat(sessionId)
        beat(["player_state": "playing"])
        state = .playing
        record("resumeHeartbeat(\(short(sessionId)))")
    }

    private func seek() {
        position = min(position + 10, video.length)
        beat(["seeks": 1, "max_position_s": position])
        record("heartbeat(id: \(short(sessionId)), seeks +1)")
    }

    private func toggleQuality() {
        quality = quality == "720p" ? "1080p" : "720p"
        beat(["quality": quality, "quality_changes": 1])
        record("heartbeat(id: \(short(sessionId)), quality \(quality))")
    }

    private func stop() {
        guard state != .idle else { return }
        mixpanel.stopHeartbeat(
            sessionId,
            properties: ["max_position_s": position, "completed": position >= video.length])
        record("stopHeartbeat(\(short(sessionId)))")
        state = .idle
        sessionId = nil
    }

    private func next() {
        stop()
        videoIndex = (videoIndex + 1) % Self.videos.count
        position = 0
        watched = 0
        paused = 0
    }

    private func flush() {
        mixpanel.flush()
        record("flush()")
    }

    /// A manual beat into the running session, found by its id.
    private func beat(_ properties: Properties) {
        guard let sessionId else { return }
        mixpanel.heartbeat(
            event: Self.event, properties: properties,
            options: HeartbeatOptions(heartbeatId: sessionId))
    }

    private func tick() {
        switch state {
        case .playing:
            watched += 1
            position += 1
            if position >= video.length { stop() }
        case .paused:
            paused += 1
        case .idle:
            break
        }
    }

    /// Shows heartbeat events as the SDK tracks them.
    private func watchEvents() async {
        for await event in MixpanelEventBridge.shared.eventStream()
        where event.properties["$heartbeat_id"] != nil {
            lastEvent = event
        }
    }

    // MARK: - Helpers

    /// Heartbeat fields and the demo's own properties; hides the SDK's device properties.
    private static func isShown(_ key: String) -> Bool {
        [
            "$heartbeat_id", "$contentId", "$duration", "$paused_duration", "$heartbeats", "$flush_reason", "title",
            "quality", "quality_changes", "seeks", "max_position_s", "paused_s", "player_state",
            "completed",
        ].contains(key)
    }

    private var stateIcon: String {
        switch state {
        case .idle: return "stop.circle"
        case .playing: return "play.circle"
        case .paused: return "pause.circle"
        }
    }

    private func button(
        _ title: String, _ icon: String, prominent: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.subheadline).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(BorderedButtonStyle())
        .tint(prominent ? .accentColor : .secondary)
        .controlSize(.large)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.body.monospaced()).lineLimit(1)
        }
    }

    private func record(_ text: String) {
        log.insert(LogLine(time: Self.timeFormat.string(from: Date()), text: text), at: 0)
    }

    private func short(_ id: String?) -> String {
        id.map { String($0.prefix(8)) } ?? "nil"
    }

    private func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
