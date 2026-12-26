// What the control panel shows of requests, sessions and usage.

@_spi(Wire) import UnladenCore

enum AdminActivity {
    static func json(_ activity: Activity) -> JSONValue {
        let snapshot = activity.snapshot()
        return [
            "now": .number(JSONNumber(LocalDay.nowMilliseconds())),
            "in_flight": .array(snapshot.inFlight.map(json)),
            "recent": .array(snapshot.recent.map(json)),
            "sessions": .array(snapshot.sessions.map(json)),
        ]
    }

    static func json(_ record: RequestRecord) -> JSONValue {
        var object = record.logged.objectValue ?? JSONObject()
        object["id"] = .number(JSONNumber(record.id))
        object["phase"] = .string(record.phase.rawValue)
        object["attempt_list"] = .array(record.attempts.map { attempt in
            [
                "provider": .string(attempt.provider), "account": .string(attempt.account), "model": .string(attempt.model),
                "outcome": .string(attempt.outcome), "ms": .number(JSONNumber(attempt.milliseconds)),
            ]
        })
        if !record.targets.isEmpty { object["targets"] = .array(record.targets.map(JSONValue.string)) }
        if let kept = record.kept {
            var value: JSONObject = [
                "reference": .string(kept.reference), "context": .number(JSONNumber(kept.context)),
                "limit": .number(JSONNumber(kept.limit)),
            ]
            if let reported = kept.reported { value["reported"] = .number(JSONNumber(reported)) }
            if kept.storedReply { value["stored_reply"] = true }
            object["kept"] = .object(value)
        }
        if !record.passedOver.isEmpty {
            object["passed_over"] = .array(record.passedOver.map { passed in
                var value: JSONObject = [
                    "reference": .string(passed.reference), "account": .string(passed.account), "why": .string(passed.why),
                ]
                if let seconds = passed.seconds { value["seconds"] = .number(JSONNumber(seconds)) }
                if let last = passed.last { value["last"] = .string(last) }
                return .object(value)
            })
        }
        if record.heldHeaders { object["held_headers"] = true }
        if !record.changes.isEmpty {
            object["changes"] = .array(record.changes.map { change in
                [
                    "code": .string(change.code), "path": .string(change.path), "side": .string(change.side),
                    "count": .number(JSONNumber(change.count)), "message": .string(change.message),
                ]
            })
        }
        return .object(object)
    }

    static func json(_ session: SessionSummary) -> JSONValue {
        [
            "id": .string(session.id),
            "program": .string(session.program),
            "client": session.client.map(JSONValue.string) ?? .null,
            "first": .number(JSONNumber(session.first)),
            "last": .number(JSONNumber(session.last)),
            "requests": .number(JSONNumber(session.requests)),
            "failures": .number(JSONNumber(session.failures)),
            "tokens": session.tokens.json,
            "accounts": .array(session.accounts.map(JSONValue.string)),
            "switches": .number(JSONNumber(session.switches)),
            "models": .array(session.models.map(JSONValue.string)),
            "last_model": .string(session.lastModel),
        ]
    }

    /// A session: its summary, its turns, where each of its conversations
    /// was last answered, and its requests still kept in memory.
    static func session(_ id: String, gateway: Gateway) -> JSONValue {
        var object: JSONObject = [
            "requests": .array(gateway.activity.requests(ofSession: id).map(json)),
        ]
        if let session = gateway.activity.session(id) {
            object["session"] = json(session)
            object["turns"] = .array(session.turns.map { turn in
                var value: JSONObject = ["t": .number(JSONNumber(turn.t)), "model": .string(turn.model)]
                if let subagent = turn.subagent { value["subagent"] = .string(subagent) }
                if let served = turn.served { value["served"] = .string(served) }
                if let account = turn.account { value["account"] = .string(account) }
                if let target = turn.target { value["target"] = .number(JSONNumber(target)) }
                if let tokens = turn.tokens { value["tokens"] = tokens.json }
                if turn.failed { value["failed"] = true }
                if turn.kept { value["kept"] = true }
                return .object(value)
            })
        }
        let now = ContinuousClock.now
        let wall = LocalDay.nowMilliseconds()
        func milliseconds(_ duration: Duration) -> Int64 {
            duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
        }
        object["placements"] = .array(gateway.placements.placements(ofSession: id).map { subagent, model, placement in
            let at = wall - milliseconds(now - placement.at)
            var value: JSONObject = [
                "model": .string(model), "reference": .string(placement.reference),
                "at": .number(JSONNumber(at)), "cache_until": .number(JSONNumber(at + milliseconds(placement.lifetime))),
            ]
            if let subagent { value["subagent"] = .string(subagent) }
            if let input = placement.reportedInput { value["reported_input"] = .number(JSONNumber(input)) }
            return .object(value)
        })
        return .object(object)
    }

    /// Usage summed by account, client, program, model and route, and in
    /// all; and each grouping's tokens and requests over time: by hour for
    /// one day, else by day.
    static func usage(
        _ buckets: [UsageBucket.Key: UsageBucket], days: Int, now: Int64 = LocalDay.nowMilliseconds(),
    ) -> JSONValue {
        let groupings: [(String, (UsageBucket.Key) -> String)] = [
            ("accounts", { $0.provider.isEmpty ? "(none)" : $0.provider + "/" + ($0.account.isEmpty ? "-" : $0.account) }),
            ("clients", { $0.client.isEmpty ? "(no key)" : $0.client }),
            ("programs", \.program),
            ("models", \.model),
            ("routes", { $0.route.isEmpty ? "(none)" : $0.route }),
        ]
        // The time slots: hours of the day, or days oldest first.
        let slots: [Int] = days == 1
            ? Array(0..<24)
            : (0..<days).reversed().map { LocalDay(milliseconds: now - Int64($0) * 86_400_000).key }
        let slotIndex = Dictionary(slots.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        func slot(_ key: UsageBucket.Key) -> Int? { slotIndex[days == 1 ? key.hour : key.day] }

        func sum(_ bucket: UsageBucket, into total: inout UsageBucket) {
            total.requests += bucket.requests
            total.failures += bucket.failures
            total.tokens += bucket.tokens
        }
        func row(_ name: String, _ sum: UsageBucket) -> JSONObject {
            ["name": .string(name), "requests": .number(JSONNumber(sum.requests)), "failures": .number(JSONNumber(sum.failures)),
             "tokens": sum.tokens.json]
        }
        func ordered(_ sums: [String: UsageBucket]) -> [(key: String, value: UsageBucket)] {
            sums.sorted { a, b in
                let (ta, tb) = (a.value.tokens.input + a.value.tokens.output, b.value.tokens.input + b.value.tokens.output)
                return ta != tb ? ta > tb : a.key < b.key
            }
        }

        var object: JSONObject = ["days": .number(JSONNumber(days))]
        var trend: JSONObject = ["slots": .array(slots.map { .number(JSONNumber($0)) })]
        for (grouping, name) in groupings {
            var sums: [String: UsageBucket] = [:]
            var series: [String: (tokens: [Int], requests: [Int])] = [:]
            for (key, bucket) in buckets {
                sum(bucket, into: &sums[name(key), default: UsageBucket()])
                guard let at = slot(key) else { continue }
                var line = series[name(key)] ?? (Array(repeating: 0, count: slots.count), Array(repeating: 0, count: slots.count))
                line.tokens[at] += bucket.tokens.input + bucket.tokens.output
                line.requests[at] += bucket.requests
                series[name(key)] = line
            }
            let rows = ordered(sums)
            object[grouping] = .array(rows.map { name, sum in
                var value = row(name, sum)
                if grouping == "routes" { for (key, detail) in routeDetail(name, buckets: buckets) { value[key] = detail } }
                return .object(value)
            })
            trend[grouping] = .array(rows.compactMap { name, _ in
                series[name].map { line in
                    ["name": .string(name), "tokens": .array(line.tokens.map { .number(JSONNumber($0)) }),
                     "requests": .array(line.requests.map { .number(JSONNumber($0)) })]
                }
            })
        }
        var total = UsageBucket()
        for bucket in buckets.values { sum(bucket, into: &total) }
        var totalRow = row("", total)
        totalRow["name"] = nil
        object["total"] = .object(totalRow)
        object["trend"] = .object(trend)
        return .object(object)
    }

    /// A route's targets, by their place, and how many requests fell back.
    private static func routeDetail(_ route: String, buckets: [UsageBucket.Key: UsageBucket]) -> JSONObject {
        let routeName = route == "(none)" ? "" : route
        // By place and model: a place may have held another model before
        // the route was changed.
        struct Place: Hashable { var position: Int; var model: String }
        var targets: [Place: UsageBucket] = [:]
        var fallbacks = 0
        var unknown = 0
        for (key, bucket) in buckets where key.route == routeName {
            if key.target > 1 { fallbacks += bucket.requests }
            if key.target == 0 { unknown += bucket.requests; continue }
            var sum = targets[Place(position: key.target, model: key.model)] ?? UsageBucket()
            sum.requests += bucket.requests
            sum.failures += bucket.failures
            sum.tokens += bucket.tokens
            targets[Place(position: key.target, model: key.model)] = sum
        }
        return [
            "fallbacks": .number(JSONNumber(fallbacks)),
            "unplaced": .number(JSONNumber(unknown)),
            "targets": .array(targets.sorted {
                $0.key.position != $1.key.position ? $0.key.position < $1.key.position : $0.value.requests > $1.value.requests
            }.map { place, sum in
                ["position": .number(JSONNumber(place.position)), "model": .string(place.model),
                 "requests": .number(JSONNumber(sum.requests)), "failures": .number(JSONNumber(sum.failures)),
                 "tokens": sum.tokens.json]
            }),
        ]
    }
}
