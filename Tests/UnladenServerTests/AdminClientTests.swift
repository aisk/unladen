import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOConcurrencyHelpers
import NIOCore
import Testing
@_spi(Wire) import UnladenCore
@testable import UnladenServer

private let token = "admin-token-0123456789"

private let sample = """
// Hand-written.
{
  "listen": "0.0.0.0:5000",
  "panel": { "token": "\(token)" },
  "accounts": { "deepseek": "sk-literal-one", "env": { "provider": "deepseek", "key": "${DEEPSEEK_KEY}" } },
  "models": { "*": "deepseek/deepseek-chat" },
  "clients": { "me": { "key": "client-secret" } },
}
"""

private func temporaryFile(_ text: String) throws -> String {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("unladen-\(UUID().uuidString).jsonc").path
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    return path
}

@Suite struct AdminTargetTests {
    private func resolve(_ text: String? = sample, _ variables: [String: String] = [:]) throws -> AdminTarget {
        try AdminTarget.resolve(config: try text.map(temporaryFile)) { variables[$0] }
    }

    private func failure(_ text: String? = sample, _ variables: [String: String] = [:]) -> String {
        do {
            let target = try resolve(text, variables)
            Issue.record("resolved to \(target.url)")
            return ""
        } catch {
            return (error as? AdminFailure)?.message ?? "\(error)"
        }
    }

    private func listening(_ address: String) -> String { sample.replacing("0.0.0.0:5000", with: address) }

    @Test func theFileGivesAddressAndToken() throws {
        // ${DEEPSEEK_KEY} is not set here, and does not matter.
        let target = try resolve()
        #expect(target.url == "http://127.0.0.1:5000")
        #expect(target.token == token)
        #expect(try resolve(listening("[::]:5000")).authority == "[::1]:5000")
        #expect(try resolve(listening("[fd00::1]:5000")).authority == "[fd00::1]:5000")
        #expect(try resolve(listening("192.168.1.5:80")).authority == "192.168.1.5:80")
        #expect(try resolve(#"{ "panel": { "token": "0123456789abcdef" } }"#).url == "http://127.0.0.1:4141")
    }

    @Test func aTokenKeptInTheEnvironment() throws {
        let text = #"{ "panel": { "token": "${PANEL}" } }"#
        #expect(try resolve(text, ["PANEL": "t"]).token == "t")
        #expect(failure(text).contains("${PANEL} is not set here"))
        #expect(try resolve(sample, ["UNLADEN_ADMIN_TOKEN": "other"]).token == "other")
        #expect(try resolve(nil, ["UNLADEN_ADMIN_TOKEN": "other"]).url == "http://127.0.0.1:4141")
    }

    @Test func whyThereIsNoToken() {
        #expect(failure("{}").contains("panel is off"))
        #expect(failure("{ nope").contains("not valid JSON"))
        #expect(failure(nil, ["HOME": "/nowhere"]).contains("no configuration file at /nowhere/"))
    }

    @Test func theFilesTokenStaysOnThisComputer() throws {
        #expect(try resolve(sample, ["UNLADEN_URL": "http://localhost:9"]).url == "http://localhost:9")
        let refused = failure(sample, ["UNLADEN_URL": "https://gateway.example"])
        #expect(refused.contains("only sent to this computer") && !refused.contains(token))
        #expect(try resolve(sample, ["UNLADEN_URL": "https://gateway.example/", "UNLADEN_ADMIN_TOKEN": "t"]).url == "https://gateway.example:443")
    }

    @Test func plainHTTPToAnotherComputerIsAskedFor() throws {
        var variables = ["UNLADEN_URL": "http://10.0.0.2:4141", "UNLADEN_ADMIN_TOKEN": "t"]
        #expect(failure(nil, variables).contains("plain http"))
        variables["UNLADEN_ALLOW_HTTP"] = "1"
        #expect(try resolve(nil, variables).url == "http://10.0.0.2:4141")
    }

    @Test(arguments: [
        "gateway:4141", "ftp://h", "http://h/path", "http://127.0.0.1@evil.example", "http://127.0.0.1:1#@evil.example", "http://::1:80", "http://:80", "http://h:x",
    ])
    func addressesThatAreRefused(_ url: String) {
        #expect(failure(sample, ["UNLADEN_URL": url]).contains("UNLADEN_URL must be"))
    }
}

@Suite struct AdminPathTests {
    @Test func pathsUnderTheAPI() throws {
        #expect(try AdminClient.path("status") == "/admin/api/status")
        #expect(try AdminClient.path("/admin/api/usage?days=7") == "/admin/api/usage?days=7")
        for path in ["", "/", "http://x/y", "../../v1/models", "sessions/./x", "a#b", "a b", "a\\b", "a\r\nb"] {
            #expect(throws: AdminFailure.self) { try AdminClient.path(path) }
        }
    }

    @Test func argumentsOfTheCommands() throws {
        let post = try API.parse(["-X", "POST", "reload"])
        #expect(post.method == .post && post.path == "reload" && post.body == nil)
        #expect(try API.parse(["resolve", "-"]).body == "-")
        #expect(try EditConfig.Patch.parse(["--dry-run", "-"]).patch == "-")
        #expect(try EditConfig.Get.parse(["models", "claude-*"]).keys == ["models", "claude-*"])
    }
}

@Suite struct ConfigPatchTests {
    @Test func mergesAsRFC7396Says() {
        let cases: [(JSONValue, JSONValue, JSONValue)] = [
            (["a": "b"], ["a": "c"], ["a": "c"]),
            (["a": "b", "b": "c"], ["a": nil], ["b": "c"]),
            (["a": "b"], ["b": nil], ["a": "b"]),
            (["a": ["b"]], ["a": "c"], ["a": "c"]),
            (["a": "c"], ["a": ["b"]], ["a": ["b"]]),
            (["a": ["b": "c"]], ["a": ["b": "d", "c": nil]], ["a": ["b": "d"]]),
            ([:], ["a": ["bb": ["ccc": nil]]], ["a": ["bb": [:]]]),
        ]
        for (value, patch, result) in cases { #expect(ConfigPatch.merge(value, patch) == result) }
    }

    @Test func changesNeverShowAKey() throws {
        let old: JSONValue = [
            "accounts": ["a": "<hidden key-1>", "gone": "<hidden key-2>"], "models": ["fast": "x", "old": "@fast"],
        ]
        let new: JSONValue = [
            "accounts": ["a": ["key": "sk-new", "headers": ["X-Api-Key": "hk", "x-team": "infra"]]], "models": ["fast": "y", "l": ["x", "y"]],
        ]
        #expect(ConfigPatch.changes(from: old, to: new) == [
            "accounts.a: removed", "accounts.gone: removed", "models.old: removed (was \"@fast\")",
            "accounts.a.key: set (not shown)", "accounts.a.headers.X-Api-Key: set (not shown)", "accounts.a.headers.x-team: added \"infra\"",
            "models.fast: \"x\" → \"y\"", "models.l: added [\"x\",\"y\"]",
        ])
    }

    @Test func aKeyFromStandardInput() throws {
        for (patch, path) in [
            (["accounts": ["x": "<stdin>"]], ["accounts", "x"]),
            (["accounts": ["x": ["key": "<stdin>", "enabled": false]]], ["accounts", "x", "key"]),
            (["clients": ["x.y": ["key": "<stdin>"]]], ["clients", "x.y", "key"]),
        ] as [(JSONValue, [String])] {
            var change = try ConfigPatch(patch)
            #expect(change.keyPath == path)
            try change.fill("sk-new")
            #expect(path.reduce(change.patch) { $0[$1] ?? .null } == "sk-new")
            #expect(throws: AdminFailure.self) { try change.fill("") }
            #expect(throws: AdminFailure.self) { try change.fill("two words") }
        }
        for patch in [
            ["models": ["x": "<stdin>"]], ["clients": ["x": ["models": ["<stdin>"]]]],
            ["accounts": ["x": "<stdin>", "y": "<stdin>"]], ["listen": "0.0.0.0:1"], ["panel": nil], "text",
        ] as [JSONValue] {
            #expect(throws: AdminFailure.self) { try ConfigPatch(patch) }
        }
    }
}

/// The client against a gateway's real routes.
@Suite struct AdminClientTests {
    private struct Setup {
        var manager: ConfigManager
        var path: String
        var file: String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
    }

    private func setUp(_ text: String = sample) throws -> Setup {
        let path = try temporaryFile(text)
        let environment: @Sendable (String) -> String? = { $0 == "DEEPSEEK_KEY" ? "sk-from-env" : nil }
        let loaded = try ConfigFile.parse(text, environment: environment)
        let gateway = Gateway(configuration: loaded.gateway, transport: MockUpstream { _ in reply("{}") }.transport)
        return Setup(manager: ConfigManager(
            path: path, overrides: ConfigOverrides(), server: loaded.server, gateway: gateway,
            logger: Logger(label: "test"), environment: environment,
        ), path: path)
    }

    /// Runs `body` with a client of the gateway; `before` sees each request
    /// on its way.
    private func withClient(
        _ setup: Setup, token: String = token, before: @escaping @Sendable (HTTPRequest) throws -> Void = { _ in },
        _ body: @escaping @Sendable (AdminClient) async throws -> Void,
    ) async throws {
        let app = Application(router: buildRouter(gateway: setup.manager.gateway, manager: setup.manager))
        try await app.test(.router) { client in
            let transport = MockTransport { request, bytes in
                try before(request)
                let response = try await client.execute(
                    uri: request.path ?? "/", method: request.method, headers: request.headerFields, body: bytes.map { ByteBuffer(bytes: $0) },
                )
                return HTTPTransportResponse(
                    response: HTTPResponse(status: response.status, headerFields: response.headers),
                    body: HTTPResponseBody(bytes: Array(response.body.readableBytesView)),
                )
            }
            try await body(AdminClient(target: AdminTarget(authority: "127.0.0.1:1", token: token, tokenSource: "the file"), transport: transport))
        }
    }

    private func failure(_ body: () async throws -> Void) async -> AdminFailure? {
        do { try await body() } catch { return error as? AdminFailure }
        return nil
    }

    @Test func aPatchIsSavedAndInForce() async throws {
        let setup = try setUp()
        try await withClient(setup) { client in
            let patch = try ConfigPatch(["models": ["fast": "deepseek/deepseek-reasoner"]])
            // The comments of a file written by hand are not dropped unasked.
            let refused = await failure { _ = try await patch.apply(with: client, dryRun: false, rewrite: false) }
            #expect(refused?.code == 1 && refused?.message.contains("--rewrite") == true)
            #expect(setup.file == sample)

            let lines = try await patch.apply(with: client, dryRun: false, rewrite: true)
            #expect(lines.first == #"models.fast: added "deepseek/deepseek-reasoner""#)
            #expect(setup.manager.gateway.configuration.routes.named("fast") != nil)
            #expect(setup.file.contains("sk-literal-one") && setup.file.contains("${DEEPSEEK_KEY}"))

            // Written by the gateway now.
            let removal = try ConfigPatch(["models": ["fast": nil]])
            _ = try await removal.apply(with: client, dryRun: false, rewrite: false)
            #expect(setup.manager.gateway.configuration.routes.named("fast") == nil)
        }
    }

    @Test func aNewKeyReachesTheFileAndNotTheOutput() async throws {
        let setup = try setUp()
        try await withClient(setup) { client in
            var patch = try ConfigPatch(["accounts": ["second": ["provider": "deepseek", "key": "<stdin>"]]])
            try patch.fill("sk-second")
            let lines = try await patch.apply(with: client, dryRun: false, rewrite: true)
            #expect(setup.file.contains("sk-second"))
            #expect(!lines.joined().contains("sk-second"))
        }
    }

    @Test func aDryRunSavesNothing() async throws {
        let setup = try setUp()
        try await withClient(setup) { client in
            let lines = try await ConfigPatch(["clients": nil]).apply(with: client, dryRun: true, rewrite: false)
            #expect(lines.contains("valid; nothing was saved"))
            #expect(lines.contains { $0.hasPrefix("warning: ") && $0.contains("anyone who reaches it") })
            #expect(lines.contains { $0.contains("--rewrite") })
            let refused = await failure {
                _ = try await ConfigPatch(["models": ["x": "nowhere/m"]]).apply(with: client, dryRun: true, rewrite: false)
            }
            #expect(refused?.code == 1)
        }
        #expect(setup.file == sample)
    }

    @Test func aRefusedPatchLeavesTheFile() async throws {
        let setup = try setUp()
        try await withClient(setup) { client in
            let refused = await failure {
                _ = try await ConfigPatch(["models": ["x": "nowhere/m"]]).apply(with: client, dryRun: false, rewrite: true)
            }
            #expect(refused?.message.hasPrefix("not saved: 422: models.x") == true, "\(refused?.message ?? "")")
        }
        #expect(setup.file == sample)
    }

    @Test func anEditMadeMeanwhileIsKept() async throws {
        let setup = try setUp()
        let edited = NIOLockedValueBox(false)
        let path = setup.path
        try await withClient(setup, before: { request in
            guard request.method == .put, edited.withLockedValue({ done in defer { done = true }; return !done }) else { return }
            try sample.replacing(#""models": {"#, with: #""models": { "theirs": "deepseek","#).write(toFile: path, atomically: true, encoding: .utf8)
        }) { client in
            _ = try await ConfigPatch(["models": ["mine": "deepseek"]]).apply(with: client, dryRun: false, rewrite: true)
        }
        #expect(setup.file.contains("theirs") && setup.file.contains("mine"))
    }

    @Test func nothingToChangeSavesNothing() async throws {
        let setup = try setUp()
        try await withClient(setup, before: { #expect($0.method == .get) }) { client in
            let lines = try await ConfigPatch(["models": ["absent": nil]]).apply(with: client, dryRun: false, rewrite: false)
            #expect(lines == ["nothing to change"])
        }
    }

    @Test func refusalsAreExplained() async throws {
        let setup = try setUp()
        try await withClient(setup, token: "wrong-token") { client in
            let refused = await failure { _ = try await client.json(.get, "status") }
            #expect(refused?.code == 1 && refused?.message.contains("refused the panel token from the file") == true)
            #expect(refused?.message.contains("wrong-token") == false)
        }
        try await withClient(setup) { client in
            let missing = await failure { _ = try await client.json(.get, "no-such-path") }
            #expect(missing?.message.contains("no such path") == true, "\(missing?.message ?? "")")
        }
        let off = try setUp(#"{ "models": { "*": "deepseek/deepseek-chat" } }"#)
        try await withClient(off) { client in
            let refused = await failure { _ = try await client.json(.get, "status") }
            #expect(refused?.message.contains("is off") == true)
        }
    }

    @Test func aRedirectIsNotFollowed() async throws {
        let upstream = MockUpstream { _ in reply(status: .found, "") }
        let client = AdminClient(target: AdminTarget(authority: "127.0.0.1:1", token: token, tokenSource: "the file"), transport: upstream.transport)
        let refused = await failure { _ = try await client.send(.get, "status") }
        #expect(refused?.code == 2 && refused?.message.contains("redirect") == true)
        #expect(upstream.requests.map { $0.header("authorization") } == ["Bearer \(token)"])
    }

    @Test func checkingAConfigurationNeedsTheTokenAndADocument() async throws {
        let setup = try setUp()
        try await withClient(setup, token: "wrong-token") { client in
            let answer1 = try await client.send(.post, "config/check", body: ["document": [:]])
            #expect(answer1.status == 401)
        }
        try await withClient(setup) { client in
            let answer2 = try await client.send(.post, "config/check", body: ["document": "x"])
            #expect(answer2.status == 400)
            // A configuration without the panel's token would lock it out.
            let answer3 = try await client.send(.post, "config/check", body: ["document": [:]])
            #expect(answer3.status == 422)
        }
    }
}

/// The skill's examples are what the commands and the configuration take.
@Suite struct SkillTests {
    private func text() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOfFile: root.appendingPathComponent("skills/unladen/SKILL.md").path, encoding: .utf8)
    }

    @Test func frontmatter() throws {
        let lines = try text().split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines[0] == "---" && lines[1] == "name: unladen" && lines[2].hasPrefix("description: ") && lines[3] == "---")
        #expect(lines[2].count <= 1024 + "description: ".count)
    }

    @Test func itsPatchesAreAccepted() throws {
        let patches = try text().split(separator: "\n").filter { $0.contains("unladen config patch") }.compactMap { line -> String? in
            guard let start = line.firstIndex(of: "'"), let end = line.lastIndex(of: "'"), start < end else { return nil }
            return String(line[line.index(after: start)..<end])
        }
        #expect(patches.count >= 5)
        let base = try ConfigDocument.read(sample)
        for json in patches {
            var patch = try ConfigPatch(try JSONValue(parsing: Array(json.utf8)))
            try patch.fill("sk-example")
            let text = try ConfigDocument.text(from: ConfigPatch.merge(base.document, patch.patch), secrets: base.secrets)
            #expect(throws: Never.self, "\(json)") {
                try ConfigFile.parse(text) { $0 == "DEEPSEEK_KEY" ? "k" : nil }
            }
        }
    }
}
