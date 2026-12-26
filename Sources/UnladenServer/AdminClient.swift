// The panel's API from the other side, for `unladen api` and `unladen
// config`: finding the running gateway and its token, asking it, and
// changing its configuration by a merge patch.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import HTTPTypes
@_spi(Wire) import UnladenCore

/// Why a command ends, and its exit code.
struct AdminFailure: Error, Equatable {
    var message: String
    /// 1: the gateway refused. 2: it was not reached, or its token not
    /// found. 64: the command was used wrongly.
    var code: Int32
}

/// The running gateway: where it listens, and its panel token.
struct AdminTarget: Equatable {
    var scheme = "http"
    /// `host:port`, an IPv6 host in brackets.
    var authority: String
    var token: String
    /// Where the token came from, to tell the user; never the token.
    var tokenSource: String

    var url: String { "\(scheme)://\(authority)" }

    /// Reads only `listen` and `panel.token` from the file: the upstream
    /// keys' `${VAR}`s are often set for the gateway alone. A token found in
    /// the file goes nowhere but to this computer.
    static func resolve(config: String?, environment: (String) -> String?) throws(AdminFailure) -> AdminTarget {
        func variable(_ name: String) -> String? { environment(name).flatMap { $0.isEmpty ? nil : $0 } }
        let givenURL = variable("UNLADEN_URL"), givenToken = variable("UNLADEN_ADMIN_TOKEN")

        var scheme = "http", host = "127.0.0.1", port = 4141
        if let givenURL {
            (scheme, host, port) = try parse(url: givenURL)
            if scheme == "http", !UnladenCommand.isLoopback(host), variable("UNLADEN_ALLOW_HTTP") != "1" {
                throw AdminFailure(
                    message: "refusing to send the panel token over plain http to \(host); use https, or set UNLADEN_ALLOW_HTTP=1 on a network you trust",
                    code: 2,
                )
            }
        }
        let path = config ?? ConfigLoader.defaultPath(environment: environment)
        var file: JSONValue = .null
        var problem: String?
        if givenURL == nil || givenToken == nil {
            do throws(AdminFailure) { file = try read(path) } catch {
                // A file named on the command line is meant to be used.
                if config != nil { throw error }
                problem = error.message
            }
        }
        if givenURL == nil, let raw = file["listen"]?.stringValue {
            guard let listen = try? Interpolation.expand(raw, environment: environment), let parsed = ConfigFile.hostAndPort(listen) else {
                throw AdminFailure(message: "cannot tell the gateway's address from listen in \(path ?? "the configuration"); set UNLADEN_URL", code: 2)
            }
            (host, port) = parsed
            // Listening everywhere is no address to call.
            if host == "0.0.0.0" { host = "127.0.0.1" }
            if host == "::" { host = "::1" }
        }
        let authority = (host.contains(":") ? "[\(host)]" : host) + ":\(port)"

        if let givenToken {
            return AdminTarget(scheme: scheme, authority: authority, token: givenToken, tokenSource: "UNLADEN_ADMIN_TOKEN")
        }
        func missing(_ reason: String) -> AdminFailure {
            AdminFailure(message: "no panel token: \(reason). Set UNLADEN_ADMIN_TOKEN to the gateway's panel.token", code: 2)
        }
        if let problem { throw missing(problem) }
        let name = path ?? "the configuration"
        guard let raw = file["panel"]?["token"]?.stringValue, !raw.isEmpty else {
            throw missing("\(name) sets no panel.token, so the control panel is off")
        }
        guard givenURL == nil || UnladenCommand.isLoopback(host) else {
            throw missing("the token in \(name) is only sent to this computer, and UNLADEN_URL is \(host)")
        }
        let token: String
        do throws(Interpolation.Failure) { token = try Interpolation.expand(raw, environment: environment) } catch {
            // The failure may quote the value: name only a variable.
            throw missing("panel.token in \(name) is read from the environment, and " + (raw.hasPrefix("${") && raw.hasSuffix("}") ? "\(raw) is not set here" : "a variable is not set here"))
        }
        return AdminTarget(scheme: scheme, authority: authority, token: token, tokenSource: name)
    }

    private static func read(_ path: String?) throws(AdminFailure) -> JSONValue {
        guard let path else { throw AdminFailure(message: "neither HOME nor XDG_CONFIG_HOME is set to find the configuration file", code: 2) }
        guard FileManager.default.fileExists(atPath: path) else { throw AdminFailure(message: "no configuration file at \(path)", code: 2) }
        guard let data = FileManager.default.contents(atPath: path) else { throw AdminFailure(message: "cannot read \(path)", code: 2) }
        do throws(ConfigError) {
            return try ConfigFile.parseJSON(String(decoding: data, as: UTF8.self), file: path).value
        } catch {
            throw AdminFailure(message: error.description, code: 2)
        }
    }

    /// `http(s)://host[:port]` and nothing more.
    private static func parse(url: String) throws(AdminFailure) -> (String, String, Int) {
        let failure = AdminFailure(message: "UNLADEN_URL must be http://host:port or https://host[:port], without a path or user", code: 2)
        guard let mark = url.firstRange(of: "://") else { throw failure }
        let scheme = url[..<mark.lowerBound].lowercased()
        var rest = String(url[mark.upperBound...])
        if rest.hasSuffix("/") { rest.removeLast() }
        guard scheme == "http" || scheme == "https", !rest.isEmpty,
              rest.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), !rest.contains(where: { "/?#@\\".contains($0) })
        else { throw failure }
        let hasPort = rest.hasPrefix("[") ? !rest.hasSuffix("]") : rest.contains(":")
        guard let (host, port) = ConfigFile.hostAndPort(hasPort ? rest : rest + (scheme == "https" ? ":443" : ":80")),
              !host.isEmpty, rest.hasPrefix("[") || !host.contains(":")
        else { throw failure }
        return (scheme, host, port)
    }
}

/// Asks a gateway's panel API.
struct AdminClient {
    var target: AdminTarget
    var transport: any HTTPTransport

    struct Answer {
        var status: Int
        var body: [UInt8]
        var json: JSONValue? { try? JSONValue(parsing: body) }
    }

    /// `text` as a path under `/admin/api/`, with its query.
    static func path(_ text: String) throws(AdminFailure) -> String {
        var path = Substring(text)
        if path.hasPrefix("/admin/api/") { path = path.dropFirst("/admin/api/".count) } else if path.hasPrefix("/") { path = path.dropFirst() }
        let segments = path.prefix { $0 != "?" }.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, path.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), !path.contains("#"), !path.contains("\\"),
              !segments.contains(where: { ["", ".", ".."].contains($0) })
        else {
            throw AdminFailure(message: "`\(text)` is not a path of the panel's API, such as status or 'usage?days=7'", code: 64)
        }
        return "/admin/api/" + path
    }

    /// The gateway's answer, whatever its status, unless it is a redirect:
    /// the token is not sent on.
    func send(_ method: HTTPRequest.Method, _ path: String, body: JSONValue? = nil) async throws(AdminFailure) -> Answer {
        var request = HTTPRequest(method: method, scheme: target.scheme, authority: target.authority, path: try Self.path(path))
        request.headerFields[.authorization] = "Bearer \(target.token)"
        if body != nil { request.headerFields[.contentType] = "application/json" }
        let answer: Answer
        do {
            let response = try await transport.send(request, body: body?.encoded())
            if (300..<400).contains(response.status.code) {
                throw AdminFailure(message: "\(target.url) answered with a redirect; the token is not sent on. Set UNLADEN_URL to the final address", code: 2)
            }
            answer = Answer(status: response.status.code, body: try await response.body.collect(upTo: 16 << 20))
        } catch let failure as AdminFailure {
            throw failure
        } catch {
            throw AdminFailure(
                message: "cannot reach the gateway at \(target.url): \(error). If it listens elsewhere (--host or --port given to serve, a container's port, another computer), set UNLADEN_URL",
                code: 2,
            )
        }
        return answer
    }

    /// Why an answer is no success; `nil` when it is one.
    func failure(_ answer: Answer) -> AdminFailure? {
        guard !(200..<300).contains(answer.status) else { return nil }
        let error = answer.json?["error"]
        let said = error?.stringValue ?? error?["message"]?.stringValue ?? String(String(decoding: answer.body, as: UTF8.self).prefix(300))
        let message = switch answer.status {
        case 401:
            "the gateway at \(target.url) refused the panel token from \(target.tokenSource): the token changed since the gateway loaded it, or belongs to another gateway"
        case 404 where error?.stringValue == "not found":
            "the control panel of the gateway at \(target.url) is off: no panel.token is in force"
        case 404:
            "the gateway at \(target.url) has no such path; if this command is newer than the running gateway, restart it"
        default: "\(answer.status): \(said)"
        }
        return AdminFailure(message: message, code: 1)
    }

    /// The JSON of a successful answer.
    func json(_ method: HTTPRequest.Method, _ path: String, body: JSONValue? = nil) async throws(AdminFailure) -> JSONValue {
        let answer = try await send(method, path, body: body)
        if let failure = failure(answer) { throw failure }
        guard let json = answer.json else { throw AdminFailure(message: "\(target.url) did not answer with JSON; is it an unladen gateway?", code: 1) }
        return json
    }
}

/// A change to the configuration: a JSON merge patch (RFC 7396).
struct ConfigPatch {
    /// Stands in a patch for a key read from standard input.
    static let marker = "<stdin>"

    var patch: JSONValue
    /// Where ``marker`` stands.
    private(set) var keyPath: [String]?

    init(_ patch: JSONValue) throws(AdminFailure) {
        func refuse(_ message: String) -> AdminFailure { AdminFailure(message: message, code: 64) }
        guard let object = patch.objectValue else { throw refuse("the patch must be a JSON object, such as '{\"models\":{\"fast\":\"deepseek\"}}'") }
        for name in ["listen", "panel"] where object.contains(key: name) {
            throw refuse("\(name) is not changed by a patch: edit it in the file, then restart or reload the gateway")
        }
        let marked = Self.leaves(patch).filter { Self.mentionsMarker($0.value) }
        guard marked.count <= 1 else { throw refuse("only one key can be read from standard input at a time") }
        if let (path, value) = marked.first {
            guard value.stringValue != nil, ConfigDocument.isSecretPath(path) else {
                throw refuse("\(path.joined(separator: ".")): \(Self.marker) stands only for an account's or client's key")
            }
            keyPath = path
        }
        self.patch = patch
    }

    private static func mentionsMarker(_ value: JSONValue) -> Bool {
        value.stringValue == marker || value.arrayValue?.contains(where: mentionsMarker) == true
    }

    /// Puts `key` where ``marker`` stands.
    mutating func fill(_ key: String) throws(AdminFailure) {
        guard let keyPath else { return }
        guard !key.isEmpty, key.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), !key.contains("${") else {
            throw AdminFailure(message: "no usable key on standard input: expected one line without spaces", code: 64)
        }
        var filled = JSONValue.string(key)
        for name in keyPath.reversed() { filled = .object([name: filled]) }
        patch = Self.merge(patch, filled)
    }

    /// `patch` applied to `value`: objects merge, `null` removes, anything
    /// else replaces.
    static func merge(_ value: JSONValue, _ patch: JSONValue) -> JSONValue {
        guard let changes = patch.objectValue else { return patch }
        var object = value.objectValue ?? JSONObject()
        for (key, change) in changes {
            if change.isNull { _ = object.removeValue(forKey: key) } else { object[key] = merge(object[key] ?? .null, change) }
        }
        return .object(object)
    }

    /// What is not an object with entries, by path.
    private static func leaves(_ value: JSONValue, at path: [String] = []) -> [(path: [String], value: JSONValue)] {
        guard let object = value.objectValue, !object.isEmpty else { return [(path, value)] }
        return object.flatMap { leaves($0.value, at: path + [$0.key]) }
    }

    /// Each difference between two documents, a line each, without keys.
    static func changes(from old: JSONValue, to new: JSONValue) -> [String] {
        func shown(_ value: JSONValue, at path: [String]) -> String? {
            if value.stringValue != nil, ConfigDocument.isSecretPath(path) { return nil }
            let text = String(decoding: value.encoded(), as: UTF8.self)
            return text.count > 200 ? text.prefix(200) + "…" : text
        }
        let before = leaves(old), after = leaves(new)
        let was = Dictionary(before.map { ($0.path, $0.value) }) { a, _ in a }
        let now = Dictionary(after.map { ($0.path, $0.value) }) { a, _ in a }
        var lines: [String] = []
        for (path, value) in before where !path.isEmpty && now[path] == nil {
            lines.append(path.joined(separator: ".") + ": removed" + (shown(value, at: path).map { " (was \($0))" } ?? ""))
        }
        for (path, value) in after where !path.isEmpty && was[path] != value {
            let name = path.joined(separator: ".")
            guard let text = shown(value, at: path) else { lines.append("\(name): set (not shown)"); continue }
            if let previous = was[path] {
                lines.append("\(name): \(shown(previous, at: path) ?? "(not shown)") → \(text)")
            } else {
                lines.append("\(name): added \(text)")
            }
        }
        return lines
    }

    /// Saves the patched configuration (or, for a dry run, has the gateway
    /// check it), and says what changed. A file changed meanwhile is read
    /// again, so that no one's edit is lost.
    func apply(with client: AdminClient, dryRun: Bool, rewrite: Bool) async throws(AdminFailure) -> [String] {
        for _ in 0..<3 {
            let read = try await client.json(.get, "config")
            guard let document = read["document"], let hash = read["hash"] else {
                throw AdminFailure(message: "the gateway did not answer with its configuration", code: 1)
            }
            let new = Self.merge(document, patch)
            guard new != document else { return ["nothing to change"] }
            let changes = Self.changes(from: document, to: new)
            let path = read["path"]?.stringValue ?? "its configuration file"
            let losesComments = read["rewritten"]?.boolValue != true

            if dryRun {
                let checked = try await client.send(.post, "config/check", body: ["document": new])
                if let failure = client.failure(checked) { throw failure }
                var lines = changes + ["valid; nothing was saved"] + Self.warnings(checked.json)
                if losesComments {
                    lines.append("note: the first save rewrites \(path) in the gateway's layout; comments in it are not kept (needs --rewrite)")
                }
                return lines
            }
            guard rewrite || !losesComments else {
                throw AdminFailure(
                    message: "\(path) was not written by the gateway: saving rewrites it, and comments in it are not kept. Ask the user, then repeat with --rewrite",
                    code: 1,
                )
            }
            let saved = try await client.send(.put, "config", body: ["document": new, "hash": hash])
            if saved.status == 409 { continue }
            if var failure = client.failure(saved) {
                failure.message = "not saved: " + failure.message
                throw failure
            }
            return changes + ["saved to \(path) by the gateway at \(client.target.url); in force now"] + Self.warnings(saved.json)
        }
        throw AdminFailure(message: "the file keeps changing; nothing was saved", code: 1)
    }

    private static func warnings(_ json: JSONValue?) -> [String] {
        (json?["warnings"]?.arrayValue ?? []).compactMap(\.stringValue).map { "warning: \($0)" }
    }
}
