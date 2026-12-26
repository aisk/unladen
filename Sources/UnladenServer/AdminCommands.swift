// `unladen api` and `unladen config`: a running gateway asked and changed
// from the command line, by people, scripts and coding agents.

import ArgumentParser
import AsyncHTTPClient
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif
import HTTPTypes
import UnladenAsyncHTTPClient
@_spi(Wire) import UnladenCore

/// Which gateway a command talks to.
struct GatewayOptions: ParsableArguments {
    static let discussion = """
    The gateway's address and panel token are read from the configuration \
    file. UNLADEN_URL (http://host:port) and UNLADEN_ADMIN_TOKEN win over it, \
    for a gateway that listens elsewhere. The file's token is sent only to \
    this computer, and plain http to another one needs UNLADEN_ALLOW_HTTP=1. \
    The token is never printed.

    Exit status: 1 when the gateway refuses, 2 when it or its token is not \
    found, 64 when the command is used wrongly.
    """

    @Option(help: "The configuration file the gateway runs with. Default: $XDG_CONFIG_HOME/unladen/config.jsonc.")
    var config: String?

    /// Runs `body` with a client for the gateway, and ends the command with
    /// the failure's message and exit code.
    func withClient(_ body: (AdminClient) async throws(AdminFailure) -> Void) async throws {
        do throws(AdminFailure) {
            let target = try AdminTarget.resolve(config: config) { ProcessInfo.processInfo.environment[$0] }
            var configuration = HTTPClient.Configuration()
            configuration.timeout = .init(connect: .seconds(5), read: nil)
            configuration.redirectConfiguration = .disallow
            let http = HTTPClient(eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: configuration)
            let result: Result<Void, AdminFailure>
            do throws(AdminFailure) {
                result = .success(try await body(AdminClient(target: target, transport: AsyncHTTPClientTransport(client: http, timeout: .seconds(60)))))
            } catch {
                result = .failure(error)
            }
            try? await http.shutdown()
            try result.get()
        } catch {
            throw Self.exit(error)
        }
    }

    static func exit(_ failure: AdminFailure) -> ExitCode {
        UnladenCommand.printToStandardError("unladen: \(failure.message)\n")
        return ExitCode(failure.code)
    }
}

/// JSON given as an argument, or on standard input for `-`.
private func jsonArgument(_ text: String) throws(AdminFailure) -> JSONValue {
    var bytes = Array(text.utf8)
    if text == "-" {
        bytes = []
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(0, $0.baseAddress, $0.count) }
            if count <= 0 { break }
            bytes += buffer[..<count]
        }
    }
    guard let json = try? JSONValue(parsing: bytes) else {
        throw AdminFailure(message: "\(text == "-" ? "standard input" : "the argument") is not valid JSON", code: 64)
    }
    return json
}

struct API: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "api",
        abstract: "Ask a running gateway's panel API, and print its JSON answer.",
        discussion: """
        For example: unladen api status; unladen api 'usage?days=7'; \
        unladen api resolve '{"model":"fast"}'; unladen api -X POST reload.

        \(GatewayOptions.discussion)
        """,
    )

    enum Method: String, ExpressibleByArgument, CaseIterable {
        case get = "GET", post = "POST", put = "PUT"

        var http: HTTPRequest.Method {
            switch self {
            case .get: .get
            case .post: .post
            case .put: .put
            }
        }
    }

    @Option(name: .customShort("X"), help: "The method. Default: GET, or POST with a body.")
    var method: Method?

    @OptionGroup var gateway: GatewayOptions

    @Argument(help: "The path under /admin/api/, with its query.")
    var path: String

    @Argument(help: "A JSON body, or - to read it from standard input.")
    var body: String?

    func run() async throws {
        try await gateway.withClient { client throws(AdminFailure) in
            let path = try AdminClient.path(path)
            var json: JSONValue?
            if let body { json = try jsonArgument(body) }
            let answer = try await client.send(method?.http ?? (json == nil ? .get : .post), path, body: json)
            print(String(decoding: answer.body, as: UTF8.self))
            if let failure = client.failure(answer) { throw failure }
        }
    }
}

struct EditConfig: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show or change a running gateway's configuration, with its keys hidden.",
        subcommands: [Get.self, Patch.self],
    )

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the configuration, or one entry of it, with its keys hidden.",
            discussion: """
            For example: unladen config get; unladen config get models 'claude-*'.

            \(GatewayOptions.discussion)
            """,
        )

        @OptionGroup var gateway: GatewayOptions

        @Argument(help: "The way to one entry, each key an argument of its own.")
        var keys: [String] = []

        func run() async throws {
            try await gateway.withClient { client throws(AdminFailure) in
                var value = try await client.json(.get, "config")["document"] ?? .null
                for key in keys {
                    var next = value[key]
                    if let items = value.arrayValue, let index = Int(key), items.indices.contains(index) { next = items[index] }
                    guard let next else { throw AdminFailure(message: "no such entry: \(keys.joined(separator: "."))", code: 1) }
                    value = next
                }
                print(ConfigDocument.formatted(value))
            }
        }
    }

    struct Patch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change the configuration by a JSON merge patch, and serve it at once.",
            discussion: """
            Objects merge, null removes, anything else replaces. For example: \
            unladen config patch '{"models":{"fast":"deepseek/deepseek-chat","old":null}}'. \
            A change the gateway refuses leaves the file as it was.

            The key of an account or client may be written "\(ConfigPatch.marker)": \
            it is then read from standard input, without showing it on a \
            terminal. A dry run does not read it.

            \(GatewayOptions.discussion)
            """,
        )

        @OptionGroup var gateway: GatewayOptions

        @Flag(name: .customLong("dry-run"), help: "Have the gateway check the change and print it, without saving.")
        var dryRun = false

        @Flag(help: "Save even if the file was written by hand and its comments are lost.")
        var rewrite = false

        @Argument(help: "The patch, or - to read it from standard input.")
        var patch: String

        func run() async throws {
            try await gateway.withClient { client throws(AdminFailure) in
                var change = try ConfigPatch(try jsonArgument(patch))
                if let path = change.keyPath {
                    if dryRun {
                        try change.fill("not-read-in-a-dry-run")
                    } else {
                        guard patch != "-" else {
                            throw AdminFailure(message: "standard input cannot hold both the patch and a key: give the patch as an argument", code: 64)
                        }
                        try change.fill(readKey(for: path.joined(separator: ".")))
                    }
                }
                for line in try await change.apply(with: client, dryRun: dryRun, rewrite: rewrite) { print(line) }
            }
        }
    }
}

/// One line of standard input; a terminal is asked for it, and does not
/// show it.
private func readKey(for name: String) -> String {
    guard isatty(0) == 1 else { return (readLine() ?? "").trimmingBlanks() }
    UnladenCommand.printToStandardError("Key for \(name) (not shown): ")
    var shown = termios()
    guard tcgetattr(0, &shown) == 0 else { return "" }
    // Without signals, so that Ctrl-C cannot leave the terminal silent: it
    // arrives as a character, which no key holds.
    var hidden = shown
    hidden.c_lflag &= ~tcflag_t(ECHO | ISIG)
    guard tcsetattr(0, TCSAFLUSH, &hidden) == 0 else { return "" }
    defer {
        tcsetattr(0, TCSAFLUSH, &shown)
        UnladenCommand.printToStandardError("\n")
    }
    return (readLine() ?? "").trimmingBlanks()
}
