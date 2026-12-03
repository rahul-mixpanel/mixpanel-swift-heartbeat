//
//  Heartbeat.swift
//  Mixpanel
//
//  Aggregates repeated beats of an activity into one event per session.
//

import Foundation

/// Options for `heartbeat(event:contentId:properties:options:)` and
/// `startHeartbeat(event:contentId:properties:options:)`.
///
/// Options are read when a session starts; later calls for the same session only use
/// `heartbeatId` to find it.
///
/// ```swift
/// let options = HeartbeatOptions(
///     heartbeatId: playerSessionId,          // keep concurrent sessions apart
///     reducers: ["bitrate": .avg, "scroll_depth": .max])
/// ```
public struct HeartbeatOptions {
    /// How a property's values are combined across beats.
    public enum Reducer: String {
        case sum, min, max, avg, first, last, count
    }

    /// Your own id for the session, such as a player session id. Use it when two sessions can
    /// share an event name and content id, or pass the id of a running session (even an
    /// SDK-generated one) to add a beat to it. Defaults to an SDK-generated UUID.
    public var heartbeatId: String?
    /// Seconds without a beat before a `heartbeat()` session is sent.
    public var timeout: TimeInterval
    /// Seconds between the SDK's own beats in a `startHeartbeat()` session.
    public var interval: TimeInterval
    /// Per-property overrides. By default numbers are summed, strings and booleans keep the
    /// latest value, arrays are appended and dictionaries are shallow-merged.
    public var reducers: [String: Reducer]

    public init(
        heartbeatId: String? = nil,
        timeout: TimeInterval = 30,
        interval: TimeInterval = 10,
        reducers: [String: Reducer] = [:]
    ) {
        self.heartbeatId = heartbeatId?.isEmpty == true ? nil : heartbeatId
        self.timeout = timeout > 0 ? timeout : 30
        self.interval = interval > 0 ? interval : 10
        self.reducers = reducers
    }
}

/// Holds open heartbeat sessions and sends one event per session.
///
/// A session is keyed by its custom heartbeat id, or else by event name + content id. Every beat
/// saves the session, so a killed process loses at most the time since the last beat; leftovers
/// are sent on the next launch with `$flush_reason` "recovered".
///
/// Session state is guarded by `lock`. Timers and disk writes run on `queue`, and events are
/// tracked outside the lock.
final class HeartbeatManager {
    enum FlushReason: String {
        case timeout, stop, background, reset, recovered
    }

    typealias Tracker = (_ event: String, _ properties: Properties) -> Void

    static let maxSessions = 50
    static let maxListLength = 100

    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    let queue: DispatchQueue  // internal so tests can wait for writes
    private let tracker: Tracker
    private let clock: () -> TimeInterval
    private let defaults: UserDefaults?
    private let storageKey: String
    private var stored: [String: Data] = [:]  // queue-confined mirror of what is on disk

    init(
        instanceName: String,
        defaults: UserDefaults? = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName),
        clock: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        tracker: @escaping Tracker
    ) {
        self.queue = DispatchQueue(label: "com.mixpanel.heartbeat.\(instanceName)", qos: .utility)
        self.defaults = defaults
        self.storageKey = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-heartbeats"
        self.clock = clock
        self.tracker = tracker
    }

    /// Records a beat, creating the session on first use. `autoBeat` makes the SDK beat on its
    /// own until `stop`. Returns the session's heartbeat id, or nil if nothing was recorded.
    func beat(
        event: String, contentId: String?, properties: Properties?,
        options: HeartbeatOptions, autoBeat: Bool
    ) -> String? {
        guard !event.isEmpty else {
            MixpanelLogger.error(message: "heartbeat requires an event name")
            return nil
        }
        let key = options.heartbeatId.map { "id:\($0)" } ?? "\(event)\u{0}\(contentId ?? "")"

        var expired: (String, Properties)?
        defer { expired.map(send) }
        lock.lock()
        defer { lock.unlock() }
        let now = clock()
        // A custom id finds any open session with that id, including an SDK-generated one.
        var existing = options.heartbeatId.map(find) ?? sessions[key]
        if let stale = existing, stale.expired(at: now) {
            // Its timer was held up (e.g. the app was suspended); it ended at its last beat.
            expired = end(stale, reason: .timeout)
            existing = nil
        }
        let session: Session
        if let existing {
            session = existing
        } else {
            guard sessions.count < Self.maxSessions else {
                MixpanelLogger.warn(message: "Too many open heartbeat sessions; dropping \(event)")
                return nil
            }
            session = Session(key: key, event: event, contentId: contentId, options: options, now: now)
            sessions[key] = session
        }
        let startsAutoBeat = autoBeat && !session.autoBeat
        if startsAutoBeat {
            session.autoBeat = true
            session.interval = options.interval
        }
        session.skipGap(at: now)
        session.record(at: now, properties)
        // A manual beat into an auto-beat or paused session keeps that session's cadence.
        if existing == nil || startsAutoBeat || (!session.autoBeat && !session.paused) {
            schedule(session)
        }
        persist(session)
        return session.id
    }

    /// Ends the session with this heartbeat id and sends it now.
    func stop(heartbeatId: String, properties: Properties?) {
        lock.lock()
        guard let session = findOpen(heartbeatId) else {
            lock.unlock()
            return
        }
        session.record(at: clock(), properties)
        let event = end(session, reason: .stop)
        lock.unlock()
        send(event)
    }

    /// Stops the clock for a session: no timeout, no auto beats, no `$duration`.
    /// Until resumed or stopped it doesn't time out, and every interval its timer folds
    /// `properties` in (numbers incremented, strings replaced).
    func pause(heartbeatId: String, properties: Properties?) {
        lock.lock()
        defer { lock.unlock() }
        guard let session = findOpen(heartbeatId) else { return }
        session.pause(at: clock())
        session.pauseProps = properties
        schedule(session)
        persist(session)
    }

    /// Restarts the clock for a paused session.
    func resume(heartbeatId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let session = findOpen(heartbeatId), session.paused else { return }
        session.resume(at: clock())
        session.pauseProps = nil
        schedule(session)
        persist(session)
    }

    /// Ends and sends every open session, e.g. on background or reset.
    func flushAll(reason: FlushReason) {
        lock.lock()
        let now = clock()
        let events = sessions.values.map { session -> (String, Properties) in
            session.touchPaused(at: now)
            return end(session, reason: reason)
        }
        lock.unlock()
        events.forEach(send)
    }

    /// Drops every session without sending it (opt-out).
    func clear() {
        lock.lock()
        sessions.values.forEach { $0.timer?.cancel() }
        sessions.removeAll()
        lock.unlock()
        queue.async { self.write { $0.removeAll() } }
    }

    /// Sends sessions a previous process left on disk. Call once, at startup.
    func recover() {
        queue.async {
            guard let saved = self.defaults?.dictionary(forKey: self.storageKey) as? [String: Data],
                !saved.isEmpty
            else { return }
            self.write { $0.removeAll() }
            for data in saved.values {
                guard let json = JSONHandler.deserializeData(data) as? InternalProperties,
                    let session = Session(json: json)
                else {
                    MixpanelLogger.warn(message: "Dropping unreadable heartbeat session")
                    continue
                }
                self.send(session.event(reason: .recovered))
            }
        }
    }

    // MARK: - Private

    /// Must hold `lock`.
    private func find(_ heartbeatId: String) -> Session? {
        sessions.values.first { $0.id == heartbeatId }
    }

    /// Must hold `lock`.
    private func findOpen(_ heartbeatId: String) -> Session? {
        if let session = find(heartbeatId) { return session }
        MixpanelLogger.warn(message: "No open heartbeat session \(heartbeatId)")
        return nil
    }

    /// Must hold `lock`.
    private func end(_ session: Session, reason: FlushReason) -> (String, Properties) {
        sessions[session.key] = nil
        session.timer?.cancel()
        let id = session.id
        queue.async { self.write { $0[id] = nil } }
        return session.event(reason: reason)
    }

    /// Must hold `lock`. One pending timer per session.
    private func schedule(_ session: Session) {
        session.timer?.cancel()
        let timer = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session else { return }
            self.onTimer(session)
        }
        session.timer = timer
        queue.asyncAfter(
            deadline: .now() + (session.autoBeat || session.paused ? session.interval : session.timeout),
            execute: timer)
    }

    private func onTimer(_ session: Session) {
        lock.lock()
        guard sessions[session.key] === session else {
            lock.unlock()
            return
        }
        let now = clock()
        if session.paused {
            session.pauseTick(at: now)
            schedule(session)
            persist(session)
            lock.unlock()
        } else if session.autoBeat {
            session.skipGap(at: now)
            session.record(at: now, nil)
            schedule(session)
            persist(session)
            lock.unlock()
        } else {
            let event = end(session, reason: .timeout)
            lock.unlock()
            send(event)
        }
    }

    /// Must hold `lock`. Serialize now, write on `queue`.
    private func persist(_ session: Session) {
        guard let data = JSONHandler.serializeJSONObject(session.json) else { return }
        let id = session.id
        queue.async { self.write { $0[id] = data } }
    }

    /// Must run on `queue`.
    private func write(_ change: (inout [String: Data]) -> Void) {
        change(&stored)
        if stored.isEmpty {
            defaults?.removeObject(forKey: storageKey)
        } else {
            defaults?.set(stored, forKey: storageKey)
        }
    }

    private func send(_ event: (String, Properties)) {
        tracker(event.0, event.1)
    }
}

// MARK: - Session

extension HeartbeatManager {
    /// One aggregated session. Mutated only while holding the manager's lock.
    final class Session {
        let key: String
        let id: String
        let insertId: String
        let eventName: String
        let contentId: String?
        let timeout: TimeInterval
        let reducers: [String: HeartbeatOptions.Reducer]
        var interval: TimeInterval
        var autoBeat = false
        var props = InternalProperties()
        var counts: [String: Int] = [:]
        var start: TimeInterval  // start of the current unpaused stretch
        var active: TimeInterval = 0  // time counted before the current stretch
        var lastBeat: TimeInterval
        var paused = false
        var pauseProps: Properties?  // folded in on each tick while paused
        var pausedAt: TimeInterval = 0  // start of the current pause
        var pausedTotal: TimeInterval = 0  // finished pauses
        var beats = 0
        var timer: DispatchWorkItem?

        init(key: String, event: String, contentId: String?, options: HeartbeatOptions, now: TimeInterval) {
            self.key = key
            self.id = options.heartbeatId ?? UUID().uuidString
            self.insertId = UUID().uuidString
            self.eventName = event
            self.contentId = contentId
            self.timeout = options.timeout
            self.interval = options.interval
            self.reducers = options.reducers
            self.start = now
            self.lastBeat = now
        }

        func record(at now: TimeInterval, _ properties: Properties?) {
            beats += 1
            lastBeat = max(lastBeat, now)
            properties?.forEach { merge($0.key, $0.value) }
        }

        func pause(at now: TimeInterval) {
            guard !paused else { return }
            lastBeat = max(lastBeat, now)
            active += max(0, now - start)
            pausedAt = now
            paused = true
        }

        func resume(at now: TimeInterval) {
            guard paused else { return }
            paused = false
            pausedTotal += max(0, now - pausedAt)
            start = now
            lastBeat = max(lastBeat, now)
        }

        /// Pause tick: numbers in `pauseProps` are added, everything else replaced.
        func pauseTick(at now: TimeInterval) {
            touchPaused(at: now)
            pauseProps?.forEach { name, value in
                props[name] = Self.add(props[name], value) ?? Self.capped(value)
            }
        }

        /// A tick session whose timeout passed without its timer firing.
        func expired(at now: TimeInterval) -> Bool {
            !paused && !autoBeat && now - lastBeat >= timeout
        }

        /// An auto-beat session that missed beats was suspended with the app; leave that gap
        /// out of `$duration` instead of counting it as activity.
        func skipGap(at now: TimeInterval) {
            guard !paused, autoBeat, now - lastBeat > 2 * interval else { return }
            active += max(0, lastBeat - start)
            start = now
        }

        /// Active time: completed stretches plus the open one, up to the last beat.
        var duration: TimeInterval {
            active + (paused ? 0 : max(0, lastBeat - start))
        }

        /// Paused time: finished pauses plus an open one, up to the last time the session was seen.
        var pausedDuration: TimeInterval {
            pausedTotal + (paused ? max(0, lastBeat - pausedAt) : 0)
        }

        /// Marks a paused session as still open at `now`, so an open pause counts up to here.
        /// Doesn't touch `$duration`, which ignores `lastBeat` while paused.
        func touchPaused(at now: TimeInterval) {
            if paused { lastBeat = max(lastBeat, now) }
        }

        private func merge(_ name: String, _ value: Any) {
            let count = (counts[name] ?? 0) + 1
            counts[name] = count
            let current = props[name]

            guard let reducer = reducers[name] else {
                props[name] = Self.combine(current, value)
                return
            }
            switch reducer {
            case .sum, .avg:  // avg keeps the running sum; divided by count in event(reason:)
                props[name] = Self.add(current, value) ?? value
            case .min, .max:
                if let old = Number(current), let new = Number(value),
                    reducer == .min ? new.double >= old.double : new.double <= old.double
                {
                    return
                }
                props[name] = value
            case .first:
                if current == nil { props[name] = Self.capped(value) }
            case .last:
                props[name] = Self.capped(value)
            case .count:
                props[name] = count
            }
        }

        /// Default rules: numbers sum, arrays append (capped), dictionaries shallow-merge, rest last-wins.
        private static func combine(_ current: Any?, _ value: Any) -> Any {
            if let sum = add(current, value) { return sum }
            if let list = current as? [Any], let more = value as? [Any] {
                return Array((list + more).prefix(maxListLength))
            }
            if let dict = current as? InternalProperties, let more = value as? InternalProperties {
                return dict.merging(more) { $1 }
            }
            return capped(value)
        }

        private static func capped(_ value: Any) -> Any {
            guard let list = value as? [Any], list.count > maxListLength else { return value }
            return Array(list.prefix(maxListLength))
        }

        private static func add(_ a: Any?, _ b: Any) -> Any? {
            guard let x = Number(a), let y = Number(b) else { return nil }
            if case .int(let i) = x, case .int(let j) = y { return i &+ j }
            return x.double + y.double
        }

        /// The event to send: aggregated properties plus the heartbeat's own fields.
        func event(reason: FlushReason) -> (String, Properties) {
            var p = props
            for (name, reducer) in reducers where reducer == .avg {
                if let sum = Number(p[name]), let n = counts[name], n > 0 {
                    p[name] = sum.double / Double(n)
                }
            }
            p["$heartbeat_id"] = id
            if let contentId { p["$contentId"] = contentId }
            p["$duration"] = (duration * 1000).rounded() / 1000
            p["$paused_duration"] = (pausedDuration * 1000).rounded() / 1000
            p["$heartbeats"] = beats
            p["$flush_reason"] = reason.rawValue
            p["time"] = (lastBeat * 1000).rounded()
            p["$insert_id"] = insertId
            return (eventName, p.compactMapValues { $0 as? MixpanelType })
        }

        /// Optional fields are left out when nil; JSONHandler would turn NSNull into "<null>".
        var json: InternalProperties {
            var json: InternalProperties = [
                "key": key, "id": id, "insertId": insertId, "event": eventName,
                "timeout": timeout, "interval": interval, "autoBeat": autoBeat,
                "start": start, "active": active, "paused": paused, "last": lastBeat,
                "pausedAt": pausedAt, "pausedTotal": pausedTotal,
                "beats": beats, "reducers": reducers.mapValues(\.rawValue), "counts": counts,
                "props": props,
            ]
            json["contentId"] = contentId
            json["pauseProps"] = pauseProps
            return json
        }

        init?(json: InternalProperties) {
            guard let key = json["key"] as? String, let id = json["id"] as? String,
                let insertId = json["insertId"] as? String, let event = json["event"] as? String,
                let start = json["start"] as? TimeInterval, let last = json["last"] as? TimeInterval
            else { return nil }
            self.key = key
            self.id = id
            self.insertId = insertId
            self.eventName = event
            self.contentId = json["contentId"] as? String
            self.timeout = json["timeout"] as? TimeInterval ?? 30
            self.interval = json["interval"] as? TimeInterval ?? 10
            self.reducers = (json["reducers"] as? [String: String] ?? [:])
                .compactMapValues(HeartbeatOptions.Reducer.init(rawValue:))
            self.autoBeat = json["autoBeat"] as? Bool ?? false
            self.start = start
            self.active = json["active"] as? TimeInterval ?? 0
            self.paused = json["paused"] as? Bool ?? false
            self.pausedAt = json["pausedAt"] as? TimeInterval ?? last
            self.pausedTotal = json["pausedTotal"] as? TimeInterval ?? 0
            self.pauseProps = (json["pauseProps"] as? InternalProperties)?.compactMapValues { $0 as? MixpanelType }
            self.lastBeat = last
            self.beats = json["beats"] as? Int ?? 0
            self.counts = json["counts"] as? [String: Int] ?? [:]
            self.props = json["props"] as? InternalProperties ?? [:]
        }
    }

    /// A numeric property value. Booleans are not numbers here.
    enum Number {
        case int(Int)
        case double(Double)

        init?(_ value: Any?) {
            switch value {
            case is Bool: return nil
            case let v as Int: self = .int(v)
            case let v as UInt: self = .double(Double(v))
            case let v as Double: self = .double(v)
            case let v as Float: self = .double(Double(v))
            default: return nil
            }
        }

        var double: Double {
            switch self {
            case .int(let v): return Double(v)
            case .double(let v): return v
            }
        }
    }
}
