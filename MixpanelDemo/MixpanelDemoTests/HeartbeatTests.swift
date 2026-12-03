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
        // Clock steps stay under the timeout, or the beat would find the session expired.
        let options = HeartbeatOptions(timeout: 0.2)
        let id = beat("Video Watched", "ep_1", ["rebuffer_ms": 400], options: options)
        clock.now += 0.05
        beat("Video Watched", "ep_1", ["rebuffer_ms": 250], options: options)
        clock.now += 0.05
        XCTAssertEqual(beat("Video Watched", "ep_1", options: options), id)

        waitForSends(1)
        let event = recorder.all[0]
        XCTAssertEqual(event.name, "Video Watched")
        XCTAssertEqual(event.props["$heartbeat_id"] as? String, id)
        XCTAssertEqual(event.props["$contentId"] as? String, "ep_1")
        XCTAssertEqual(event.props["$duration"] as? Double, 0.1)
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
        // Real-time timeouts while paused are covered by testResumedTickSessionTimesOutAgain.
        let options = HeartbeatOptions(timeout: 30)
        let id = beat("Video", "v", options: options)!
        clock.now += 10
        beat("Video", "v", options: options)
        clock.now += 2
        manager.pause(heartbeatId: id, properties: nil)  // 12s active
        clock.now += 300

        XCTAssertEqual(beat("Video", "v", ["seeks": 1], options: options), id)
        clock.now += 10  // a beat while paused doesn't resume or add time
        manager.resume(heartbeatId: id)
        clock.now += 5
        beat("Video", "v", options: options)
        clock.now += 3
        manager.stop(heartbeatId: id, properties: nil)  // +8s

        let props = recorder.all[0].props
        XCTAssertEqual(props["$duration"] as? Double, 20)
        XCTAssertEqual(props["$paused_duration"] as? Double, 310)
        XCTAssertEqual(props["$heartbeats"] as? Int, 5)
        XCTAssertEqual(props["seeks"] as? Int, 1)
        XCTAssertEqual(props["$flush_reason"] as? String, "stop")
    }

    func testPauseTicksIncrementNumbersAndReplaceStrings() {
        let options = HeartbeatOptions(interval: 0.1)
        let id = beat(["state": "playing"], options: options)!
        clock.now += 4
        manager.pause(heartbeatId: id, properties: ["paused_s": 10, "state": "paused"])
        waitFor(0.35)  // 3 pause ticks
        manager.resume(heartbeatId: id)
        waitFor(0.3)   // none after resume
        clock.now += 20
        beat(["state": "playing"])
        manager.stop(heartbeatId: id, properties: nil)

        let props = recorder.all[0].props
        let pausedSeconds = props["paused_s"] as? Int ?? 0
        XCTAssertGreaterThanOrEqual(pausedSeconds, 20, "a pause tick every 0.1s for ~0.35s")
        XCTAssertEqual(pausedSeconds % 10, 0)
        XCTAssertEqual(props["state"] as? String, "playing")
        XCTAssertEqual(props["$duration"] as? Double, 24)
        XCTAssertEqual(props["$heartbeats"] as? Int, 3)
    }

    func testResumedTickSessionTimesOutAgain() {
        let id = beat(options: HeartbeatOptions(timeout: 0.1))!
        manager.pause(heartbeatId: id, properties: nil)
        waitFor(0.3)
        XCTAssertTrue(recorder.all.isEmpty)
        manager.resume(heartbeatId: id)
        waitForSends(1)
        XCTAssertEqual(recorder.all[0].props["$flush_reason"] as? String, "timeout")
    }

    func testPausedAutoBeatSessionStopsBeating() {
        let id = beat("Read", "a", options: HeartbeatOptions(interval: 0.05), autoBeat: true)!
        manager.pause(heartbeatId: id, properties: nil)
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
        manager.pause(heartbeatId: "unknown", properties: nil)
        manager.resume(heartbeatId: "unknown")
        let id = beat()!
        clock.now += 7
        manager.pause(heartbeatId: id, properties: nil)
        manager.pause(heartbeatId: id, properties: nil)  // no-op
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
        XCTAssertEqual(recorder.all[1].props["$paused_duration"] as? Double, 50, "open pause counts up to the flush")
    }

    func testPausedDurationAddsEveryPauseAndSurvivesAKill() {
        let options = HeartbeatOptions(interval: 0.05)
        let id = beat(options: options)!
        clock.now += 2
        manager.pause(heartbeatId: id, properties: nil)
        clock.now += 3
        manager.resume(heartbeatId: id)

        clock.now += 1
        manager.pause(heartbeatId: id, properties: nil)
        clock.now += 30
        waitFor(0.2)  // a pause tick saves the session as still paused at +30
        waitForDisk()

        let relaunched = makeManager()
        relaunched.recover()
        waitForSends(1)
        let props = recorder.all[0].props
        XCTAssertEqual(props["$paused_duration"] as? Double, 33)
        XCTAssertEqual(props["$duration"] as? Double, 3)
    }

    func testNeverPausedSessionHasZeroPausedDuration() {
        let id = beat()!
        clock.now += 4
        manager.stop(heartbeatId: id, properties: nil)
        XCTAssertEqual(recorder.all[0].props["$paused_duration"] as? Double, 0)
    }

    // MARK: - Manual beats by id

    func testManualBeatJoinsRunningSessionByGeneratedId() {
        let id = beat("Video Watched", "v1", ["seeks": 0], options: HeartbeatOptions(interval: 60), autoBeat: true)!
        clock.now += 5
        let byId = HeartbeatOptions(heartbeatId: id)
        XCTAssertEqual(beat("Player State", nil, ["seeks": 1, "state": "buffering"], options: byId), id)
        clock.now += 5
        beat("Player State", nil, ["seeks": 1], options: byId)
        manager.stop(heartbeatId: id, properties: nil)

        XCTAssertEqual(recorder.all.count, 1)
        let event = recorder.all[0]
        XCTAssertEqual(event.name, "Video Watched")
        XCTAssertEqual(event.props["$heartbeat_id"] as? String, id)
        XCTAssertEqual(event.props["seeks"] as? Int, 2)
        XCTAssertEqual(event.props["state"] as? String, "buffering")
        XCTAssertEqual(event.props["$heartbeats"] as? Int, 4)
        XCTAssertEqual(event.props["$duration"] as? Double, 10)
    }

    func testManualBeatDoesNotResetAutoBeatInterval() {
        let id = beat("Read", "a", options: HeartbeatOptions(interval: 0.2), autoBeat: true)!
        let byId = HeartbeatOptions(heartbeatId: id)
        for _ in 0..<4 {
            waitFor(0.06)
            beat("Read", nil, options: byId)
        }
        waitFor(0.05)  // ~0.29s in: the 0.2s auto beat happened despite manual beats
        manager.stop(heartbeatId: id, properties: nil)
        XCTAssertGreaterThanOrEqual(recorder.all[0].props["$heartbeats"] as? Int ?? 0, 7)
    }

    // MARK: - Suspension

    func testLateTickSessionEndsAtItsLastBeat() {
        beat()
        clock.now += 5
        beat()
        clock.now += 3600  // the timer was held up (app suspended) and hasn't fired
        let next = beat()

        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(recorder.all[0].props["$flush_reason"] as? String, "timeout")
        XCTAssertEqual(recorder.all[0].props["$duration"] as? Double, 5)
        XCTAssertNotEqual(recorder.all[0].props["$heartbeat_id"] as? String, next)
    }

    func testAutoBeatSessionSkipsSuspendedGap() {
        let id = beat("Read", "a", options: HeartbeatOptions(interval: 0.1), autoBeat: true)!
        clock.now += 0.1
        waitFor(0.15)  // an auto beat within 2 intervals counts as activity
        clock.now += 3600
        waitFor(0.15)  // the next auto beat sees the hour gap and leaves it out
        clock.now += 4
        manager.stop(heartbeatId: id, properties: nil)
        let duration = recorder.all[0].props["$duration"] as? Double ?? 0
        XCTAssertGreaterThanOrEqual(duration, 4)
        XCTAssertLessThan(duration, 5, "the suspended hour isn't counted")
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

    func testRecoveredSessionWithoutContentIdHasNoContentId() {
        beat("Listen", nil, ["ms": 1])
        waitForDisk()
        manager = makeManager()
        manager.recover()
        waitForSends(1)
        XCTAssertNil(recorder.all[0].props["$contentId"])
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

    /// Disk writes run on the manager's serial queue; wait for it to drain.
    private func waitForDisk() {
        manager.queue.sync {}
    }

    // MARK: - MixpanelInstance

    func testInstanceKeepsSessionsOnBackgroundUnlessConfigured() {
        let keep = Mixpanel.initialize(options: MixpanelOptions(token: UUID().uuidString))
        let flush = Mixpanel.initialize(
            options: MixpanelOptions(token: UUID().uuidString, heartbeatFlushOnBackground: true))
        let kept = keep.heartbeat(event: "Watch", contentId: "v1")
        let flushed = flush.heartbeat(event: "Watch", contentId: "v1")

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        // Same id: the session is still open. New id: it was sent and a new one started.
        XCTAssertEqual(keep.heartbeat(event: "Watch", contentId: "v1"), kept)
        XCTAssertNotEqual(flush.heartbeat(event: "Watch", contentId: "v1"), flushed)
        Mixpanel.removeInstance(name: keep.name)
        Mixpanel.removeInstance(name: flush.name)
    }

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
