//
//  HeartbeatTests.swift
//  MixpanelDemoTests
//

import XCTest

@testable import Mixpanel

final class HeartbeatTests: XCTestCase {

    /// Collects sent events; thread-safe because timers fire on the manager's queue.
    private final class Recorder {
        private let lock = NSLock()
        private var events: [(name: String, props: Properties)] = []
        var onSend: (() -> Void)?

        func record(_ name: String, _ props: Properties) {
            lock.lock()
            events.append((name, props))
            lock.unlock()
            onSend?()
        }

        var all: [(name: String, props: Properties)] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    private final class Clock {
        var now: TimeInterval = 1_700_000_000
    }

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var recorder: Recorder!
    private var clock: Clock!
    private var manager: HeartbeatManager!

    override func setUp() {
        super.setUp()
        suiteName = "heartbeat-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        recorder = Recorder()
        clock = Clock()
        manager = makeManager()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeManager() -> HeartbeatManager {
        let clock = self.clock!
        let recorder = self.recorder!
        return HeartbeatManager(
            instanceName: "test", defaults: defaults, clock: { clock.now },
            tracker: { recorder.record($0, $1) })
    }

    @discardableResult
    private func beat(
        _ event: String = "E", _ contentId: String? = "c", _ props: Properties? = nil,
        options: HeartbeatOptions = HeartbeatOptions(), autoBeat: Bool = false
    ) -> String? {
        manager.beat(event: event, contentId: contentId, properties: props, options: options, autoBeat: autoBeat)
    }

    @discardableResult
    private func beat(_ props: Properties, options: HeartbeatOptions = HeartbeatOptions()) -> String? {
        beat("E", "c", props, options: options)
    }

    private func waitForSends(_ count: Int, timeout: TimeInterval = 2) {
        let sent = expectation(description: "\(count) events sent")
        sent.assertForOverFulfill = false
        recorder.onSend = { [recorder] in
            if recorder!.all.count >= count { sent.fulfill() }
        }
        if recorder.all.count >= count { sent.fulfill() }
        wait(for: [sent], timeout: timeout)
    }

    // MARK: - Aggregation

    func testBeatsAggregateAndFlushAfterTimeout() {
        let options = HeartbeatOptions(timeout: 0.2)
        let id = beat("Video Watched", "ep_1", ["rebuffer_ms": 400], options: options)
        clock.now += 10
        beat("Video Watched", "ep_1", ["rebuffer_ms": 250], options: options)
        clock.now += 10
        XCTAssertEqual(beat("Video Watched", "ep_1", options: options), id)

        waitForSends(1)
        let event = recorder.all[0]
        XCTAssertEqual(event.name, "Video Watched")
        XCTAssertEqual(event.props["$heartbeat_id"] as? String, id)
        XCTAssertEqual(event.props["$contentId"] as? String, "ep_1")
        XCTAssertEqual(event.props["$duration"] as? Double, 20)
        XCTAssertEqual(event.props["$heartbeats"] as? Int, 3)
        XCTAssertEqual(event.props["rebuffer_ms"] as? Int, 650)
        XCTAssertEqual(event.props["$flush_reason"] as? String, "timeout")
        XCTAssertEqual(event.props["time"] as? Double, (clock.now * 1000).rounded())
        XCTAssertNotNil(event.props["$insert_id"] as? String)
    }

    func testDefaultRulesPerType() {
        beat("E", nil, ["quality": "720p", "skips": [12], "meta": ["lang": "hi"], "live": true])
        beat("E", nil, ["quality": "1080p", "skips": [48], "meta": ["subs": true], "live": false])
        manager.flushAll(reason: .background)

        let props = recorder.all[0].props
        XCTAssertEqual(props["quality"] as? String, "1080p")
        XCTAssertEqual(props["skips"] as? [Int], [12, 48])
        let meta = props["meta"] as? [String: Any]
        XCTAssertEqual(meta?["lang"] as? String, "hi")
        XCTAssertEqual(meta?["subs"] as? Bool, true)
        XCTAssertEqual(props["live"] as? Bool, false)
        XCTAssertNil(props["$contentId"], "no content id sent when none given")
        XCTAssertEqual(props["$flush_reason"] as? String, "background")
    }

    func testCustomReducers() {
        let options = HeartbeatOptions(reducers: [
            "depth": .max, "low": .min, "bitrate": .avg, "screen": .first, "taps": .count,
        ])
        beat(["depth": 30, "low": 5, "bitrate": 1000, "screen": "a", "taps": 1], options: options)
        beat(["depth": 80, "low": 9, "bitrate": 2000, "screen": "b", "taps": 1])
        beat(["depth": 50, "low": 2, "bitrate": 3000, "taps": 1])
        manager.flushAll(reason: .background)

        let props = recorder.all[0].props
        XCTAssertEqual(props["depth"] as? Int, 80)
        XCTAssertEqual(props["low"] as? Int, 2)
        XCTAssertEqual(props["bitrate"] as? Double, 2000)
        XCTAssertEqual(props["screen"] as? String, "a")
        XCTAssertEqual(props["taps"] as? Int, 3)
    }

    func testMixedIntAndDoubleSumToDouble() {
        beat(["v": 1])
        beat(["v": 0.5])
        manager.flushAll(reason: .background)
        XCTAssertEqual(recorder.all[0].props["v"] as? Double, 1.5)
    }

    func testListsAreCapped() {
        for i in 0..<(HeartbeatManager.maxListLength + 20) {
            beat(["ids": [i]])
        }
        manager.flushAll(reason: .background)
        XCTAssertEqual((recorder.all[0].props["ids"] as? [Int])?.count, HeartbeatManager.maxListLength)
    }

    // MARK: - Sessions

    func testSessionsAreKeyedByEventAndContentOrCustomId() {
        let a = beat("Watch", "v1")
        let b = beat("Watch", "v2")
        let c = beat("Ad", "v1")
        let player2 = HeartbeatOptions(heartbeatId: "player-2")
        let d = beat("Watch", "v1", options: player2)

        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a, c)
        XCTAssertEqual(d, "player-2")
        XCTAssertEqual(beat("Watch", "v1", options: player2), d)

        manager.flushAll(reason: .background)
        XCTAssertEqual(recorder.all.count, 4)
    }

    func testStartBeatsOnItsOwnUntilStopped() {
        let options = HeartbeatOptions(timeout: 0.05, interval: 0.1)
        let id = beat("Read", "article_9", ["words": 100], options: options, autoBeat: true)!

        let autoBeats = expectation(description: "auto beats ran past the timeout")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.45) { autoBeats.fulfill() }
        wait(for: [autoBeats], timeout: 2)
        XCTAssertTrue(recorder.all.isEmpty, "auto-beat sessions never time out")

        clock.now += 65
        manager.stop(heartbeatId: id, properties: ["words": 50])
        let event = recorder.all[0]
        XCTAssertEqual(event.props["$flush_reason"] as? String, "stop")
        XCTAssertEqual(event.props["$duration"] as? Double, 65)
        XCTAssertGreaterThanOrEqual(event.props["$heartbeats"] as? Int ?? 0, 4)  // start + auto + stop
        XCTAssertEqual(event.props["words"] as? Int, 150)
    }

    func testStopIgnoresUnknownIdsAndCancelsTimeout() {
        let id = beat(options: HeartbeatOptions(timeout: 0.1))!
        manager.stop(heartbeatId: "unknown", properties: nil)
        XCTAssertTrue(recorder.all.isEmpty)
        manager.stop(heartbeatId: id, properties: nil)
        XCTAssertEqual(recorder.all.count, 1)

        let later = expectation(description: "timeout window passed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { later.fulfill() }
        wait(for: [later], timeout: 2)
        XCTAssertEqual(recorder.all.count, 1, "nothing more after stop")
    }

    // MARK: - Pause / resume

    func testPausedTickSessionNeverTimesOutAndSkipsPausedTime() {
        let options = HeartbeatOptions(timeout: 0.1)
        let id = beat("Video", "v", options: options)!
        clock.now += 10
        beat("Video", "v", options: options)
        clock.now += 2
        manager.pause(heartbeatId: id)  // 12s active
        clock.now += 300
        waitFor(0.3)
        XCTAssertTrue(recorder.all.isEmpty, "paused sessions don't time out")

        manager.resume(heartbeatId: id)
        clock.now += 5
        beat("Video", "v", options: options)
        clock.now += 3
        manager.pause(heartbeatId: id)  // +8s
        clock.now += 60
        XCTAssertEqual(beat("Video", "v", options: options), id, "a beat resumes a paused session")
        clock.now += 4
        manager.stop(heartbeatId: id, properties: nil)  // +4s

        let props = recorder.all[0].props
        XCTAssertEqual(props["$duration"] as? Double, 24)
        XCTAssertEqual(props["$heartbeats"] as? Int, 5)
        XCTAssertEqual(props["$flush_reason"] as? String, "stop")
    }

    func testResumedTickSessionTimesOutAgain() {
        let id = beat(options: HeartbeatOptions(timeout: 0.1))!
        manager.pause(heartbeatId: id)
        waitFor(0.3)
        XCTAssertTrue(recorder.all.isEmpty)
        manager.resume(heartbeatId: id)
        waitForSends(1)
        XCTAssertEqual(recorder.all[0].props["$flush_reason"] as? String, "timeout")
    }

    func testPausedAutoBeatSessionStopsBeating() {
        let id = beat("Read", "a", options: HeartbeatOptions(interval: 0.05), autoBeat: true)!
        manager.pause(heartbeatId: id)
        clock.now += 100
        waitFor(0.3)
        manager.resume(heartbeatId: id)
        clock.now += 10
        manager.stop(heartbeatId: id, properties: nil)

        let props = recorder.all[0].props
        XCTAssertEqual(props["$duration"] as? Double, 10)
        XCTAssertEqual(props["$heartbeats"] as? Int, 2, "no auto beats while paused")
    }

    func testPauseIgnoresUnknownIdsAndPausedSessionsFlushAndRecover() {
        manager.pause(heartbeatId: "unknown")
        manager.resume(heartbeatId: "unknown")
        let id = beat()!
        clock.now += 7
        manager.pause(heartbeatId: id)
        manager.pause(heartbeatId: id)  // no-op
        clock.now += 50
        waitForDisk()

        // Killed while paused: the next launch sends the active time only.
        let relaunched = makeManager()
        relaunched.recover()
        waitForSends(1)
        XCTAssertEqual(recorder.all[0].props["$flush_reason"] as? String, "recovered")
        XCTAssertEqual(recorder.all[0].props["$duration"] as? Double, 7)

        manager.flushAll(reason: .background)
        XCTAssertEqual(recorder.all[1].props["$duration"] as? Double, 7)
    }

    private func waitFor(_ seconds: TimeInterval) {
        let done = expectation(description: "waited \(seconds)s")
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 2)
    }

    func testNewSessionAfterFlush() {
        let first = beat()
        manager.flushAll(reason: .background)
        XCTAssertNotEqual(beat(), first)
    }

    func testRejectsEmptyEventNameAndCapsSessions() {
        XCTAssertNil(beat(""))
        for i in 0..<HeartbeatManager.maxSessions {
            XCTAssertNotNil(beat("E", "c\(i)"))
        }
        XCTAssertNil(beat("E", "one-too-many"))
    }

    // MARK: - Persistence

    func testKilledSessionsAreRecoveredOnNextLaunch() {
        let id = beat("Listen", "ep_7", ["ms": 10])
        clock.now += 5
        beat("Listen", "ep_7", ["ms": 5])
        waitForDisk()

        // A new process: same storage, fresh manager.
        manager = makeManager()
        manager.recover()
        waitForSends(1)

        let event = recorder.all[0]
        XCTAssertEqual(event.props["$heartbeat_id"] as? String, id)
        XCTAssertEqual(event.props["$flush_reason"] as? String, "recovered")
        XCTAssertEqual(event.props["ms"] as? Int, 15)
        XCTAssertEqual(event.props["$duration"] as? Double, 5)
        waitForDisk()
        XCTAssertNil(defaults.dictionary(forKey: "mixpanel-test-heartbeats"))
    }

    func testSentAndClearedSessionsLeaveNothingOnDisk() {
        beat("A")
        manager.flushAll(reason: .background)
        beat("B")
        manager.clear()
        waitForDisk()
        XCTAssertNil(defaults.dictionary(forKey: "mixpanel-test-heartbeats"))
        XCTAssertEqual(recorder.all.count, 1)
    }

    /// Writes are queued behind a short hop; a recover() on a throwaway manager would race, so
    /// just give the serial queue a moment to drain.
    private func waitForDisk() {
        let drained = expectation(description: "disk writes drained")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }

    // MARK: - MixpanelInstance

    func testInstanceRespectsOptOut() {
        let mixpanel = Mixpanel.initialize(token: UUID().uuidString, trackAutomaticEvents: false)
        XCTAssertNotNil(mixpanel.heartbeat(event: "Watch", contentId: "v1"))
        mixpanel.optOutTracking()
        mixpanel.trackingQueue.sync {}
        XCTAssertNil(mixpanel.heartbeat(event: "Watch", contentId: "v1"))
        XCTAssertNil(mixpanel.startHeartbeat(event: "Watch"))
        Mixpanel.removeInstance(name: mixpanel.name)
    }
}
