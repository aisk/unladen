// What a refused request is asked again without.

import NIOConcurrencyHelpers
@_spi(Wire) import UnladenCore

/// A change to a request that an upstream's refusal (a 400 or 422) asks
/// for: the request is sent once more with it, to the same candidate.
enum Refit: Hashable, Sendable {
    case withoutTemperature
    case withoutTopP
    /// The one value the model takes: sent whatever the request asked, as
    /// some refuse a request that names none too.
    case onlyTemperature(JSONNumber)
    case onlyTopP(JSONNumber)
    /// The model cannot stop thinking: the switch is left out.
    case thinkingLeftOn
    /// The model takes no thinking budget: adaptive thinking instead.
    case adaptiveThinking
    /// The effort level to send in place of the one refused; `nil` for none.
    case effort(String?)
    case outputLimit(Int)
    /// Reasoning another upstream signed or encrypted, which this one
    /// cannot verify: its text is kept.
    case withoutSignedReasoning

    /// Whether the refusal is about the model, so that later requests to
    /// it start with the change. Signed reasoning depends on the
    /// conversation.
    var isRemembered: Bool { self != .withoutSignedReasoning }

    /// Refits of one kind replace each other.
    var kind: Int {
        switch self {
        case .withoutTemperature, .onlyTemperature: 0
        case .withoutTopP, .onlyTopP: 1
        case .thinkingLeftOn: 2
        case .adaptiveThinking: 3
        case .effort: 4
        case .outputLimit: 5
        case .withoutSignedReasoning: 6
        }
    }

    var note: String {
        switch self {
        case .withoutTemperature: "without temperature"
        case .withoutTopP: "without top_p"
        case .onlyTemperature(let value): "at temperature \(value)"
        case .onlyTopP(let value): "at top_p \(value)"
        case .thinkingLeftOn: "with thinking left on"
        case .adaptiveThinking: "with adaptive thinking"
        case .effort(let level): level.map { "at effort \($0)" } ?? "without an effort"
        case .outputLimit(let limit): "with at most \(limit) output tokens"
        case .withoutSignedReasoning: "without other upstreams' signed reasoning"
        }
    }

    func apply(to request: inout WireRequest) {
        switch self {
        case .withoutTemperature:
            request.temperature = nil
        case .withoutTopP:
            request.topP = nil
        case .onlyTemperature(let value):
            request.temperature = value
        case .onlyTopP(let value):
            request.topP = value
        case .thinkingLeftOn:
            if request.reasoning?.enabled == false { request.reasoning?.enabled = nil }
            if request.reasoning?.budgetTokens == 0 { request.reasoning?.budgetTokens = nil }
            if request.reasoning?.effort == "none" { request.reasoning?.effort = nil }
        case .adaptiveThinking:
            guard request.reasoning?.budgetTokens != nil else { return }
            request.reasoning?.budgetTokens = nil
            request.reasoning?.enabled = true
        case .effort(let level):
            // Only a request that asks more than the level taken is lowered.
            guard let asked = request.reasoning?.effort else { return }
            guard let level else {
                request.reasoning?.effort = nil
                return
            }
            let order = Profile.effortOrder
            if let a = order.firstIndex(of: asked), let b = order.firstIndex(of: level), a <= b { return }
            request.reasoning?.effort = level
        case .outputLimit(let limit):
            if let asked = request.maxOutputTokens, asked > limit { request.maxOutputTokens = limit }
        case .withoutSignedReasoning:
            for i in request.messages.indices where request.messages[i].role == .assistant {
                request.messages[i].parts = request.messages[i].parts.compactMap { part in
                    guard case .reasoning(var reasoning) = part, reasoning.hasSignedData else { return part }
                    reasoning.signature = nil
                    reasoning.encrypted = nil
                    reasoning.itemID = nil
                    reasoning.summaryIndex = nil
                    reasoning.origin = nil
                    return reasoning.text.isEmpty ? nil : .reasoning(reasoning)
                }
            }
        }
    }

    /// What the refusal `body` of `status` asks of `sent`, the request as
    /// it went: nothing unless it names something the request holds.
    static func read(status: Int, body: [UInt8], sent: WireRequest) -> [Refit] {
        guard status == 400 || status == 422 else { return [] }
        let text = String(decoding: body.prefix(16384), as: UTF8.self).lowercased()
        func says(_ phrases: [String]) -> Bool { phrases.contains { text.firstRange(of: $0) != nil } }
        let unsupported = ["unsupported", "not supported", "does not support", "not allowed", "only the default", "不支持", "deprecated"]
        var refits: [Refit] = []

        let signed = sent.messages.contains { message in
            message.parts.contains { if case .reasoning(let reasoning) = $0 { reasoning.hasSignedData } else { false } }
        }
        if signed, says([
            "could not be verified", "invalid encrypted reasoning", "invalid signature", "invalid `signature`", "signature in `thinking`",
            "encrypted content", "encrypted_content", "thought_signature", "thought signature",
        ]) {
            refits.append(.withoutSignedReasoning)
        }
        if let only = onlyValue(of: "temperature", in: text) {
            if sent.temperature != only { refits.append(.onlyTemperature(only)) }
        } else if sent.temperature != nil, says(["temperature"]), says(unsupported) {
            refits.append(.withoutTemperature)
        }
        if let only = onlyValue(of: "top_p", in: text) {
            if sent.topP != only { refits.append(.onlyTopP(only)) }
        } else if sent.topP != nil, says(["top_p", "topp"]), says(unsupported) {
            refits.append(.withoutTopP)
        }

        if let reasoning = sent.reasoning {
            let off = reasoning.enabled == false || reasoning.budgetTokens == 0 || reasoning.effort == "none"
            if off, says(["cannot be disabled", "reasoning is mandatory", "requires adaptive thinking", "thinking is required", "must be enabled"]) {
                refits.append(.thinkingLeftOn)
            } else if reasoning.budgetTokens ?? 0 > 0, says(["adaptive"]), says(["requires", "not supported", "must be", "use "]) {
                refits.append(.adaptiveThinking)
            } else if let effort = reasoning.effort, says(["effort"]),
                      says(unsupported + ["invalid", "must be one of", "expected one of", "可选"])
            {
                refits.append(.effort(nearestEffort(to: effort, in: text)))
            }
        }

        let limitNames = ["max_tokens", "max_output_tokens", "max_completion_tokens", "maxoutputtokens", "max tokens", "output tokens"]
        if let asked = sent.maxOutputTokens, says(limitNames), !says(["context"]) {
            // The limit the refusal states: a figure a reply could hold
            // and that the request asks more than.
            let figures = text.split { !$0.isASCII || !$0.isNumber }.compactMap { Int($0) }.filter { $0 >= 256 && $0 < asked }
            if let limit = figures.max() { refits.append(.outputLimit(limit)) }
        }
        return refits
    }

    /// The one value `text` says `field` may have ("invalid temperature:
    /// only 1 is allowed for this model", "`temperature` only 0.6 is
    /// allowed for this model"); `nil` when it names none, or several.
    static func onlyValue(of field: String, in text: String) -> JSONNumber? {
        var values: Set<JSONNumber> = []
        for found in text.ranges(of: field) {
            let rest = text[found.upperBound...].drop { !$0.isLetter && !$0.isNumber }
            guard rest.hasPrefix("only ") else { continue }
            let number = rest.dropFirst(5).prefix { ("0"..."9").contains($0) || $0 == "." }
            guard rest[number.endIndex...].hasPrefix(" is allowed"), let value = JSONNumber(literal: String(number)) else { continue }
            values.insert(value)
        }
        return values.count == 1 ? values.first : nil
    }

    /// The level nearest `effort` among those `text` lists beside it;
    /// without a list, `high` for a level above it, else none at all.
    static func nearestEffort(to effort: String, in text: String) -> String? {
        let words = Set(text.split { !$0.isLetter }.map(String.init))
        let listed = Profile.effortOrder.filter { $0 != effort && $0 != "none" && words.contains($0) }
        if listed.count >= 2 { return WireTransforms.clampEffort(effort, to: listed) }
        return ["xhigh", "max"].contains(effort) ? "high" : nil
    }
}

/// What upstreams' refusals have taught about their models, until a
/// restart: a request to such a model starts with the changes.
final class LearnedRefits: Sendable {
    private let state = NIOLockedValueBox([String: [Refit]]())

    init() {}

    static func key(_ candidate: Candidate) -> String { "\(candidate.endpointID) \(candidate.target.model)" }

    func refits(for candidate: Candidate) -> [Refit] {
        state.withLockedValue { $0[Self.key(candidate)] ?? [] }
    }

    func learn(_ refits: [Refit], for candidate: Candidate) {
        let kept = refits.filter(\.isRemembered)
        guard !kept.isEmpty else { return }
        state.withLockedValue { state in
            var known = state[Self.key(candidate), default: []]
            for refit in kept {
                // The lower of two limits stands.
                if case .outputLimit(let limit) = refit, let old = known.first(where: { $0.kind == refit.kind }),
                   case .outputLimit(let before) = old, before <= limit { continue }
                known.removeAll { $0.kind == refit.kind }
                known.append(refit)
            }
            state[Self.key(candidate)] = known
        }
    }
}
