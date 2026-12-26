// The configuration in force: the file read and saved as a document, and
// reloads (the panel's and SIGHUP's).

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import HTTPTypes
import Hummingbird
import Logging
import NIOConcurrencyHelpers
import NIOCore
@_spi(Wire) import UnladenCore

#if canImport(Glibc)
import Glibc
private let systemWrite = Glibc.write
#elseif canImport(Musl)
import Musl
private let systemWrite = Musl.write
#elseif canImport(Darwin)
import Darwin
private let systemWrite = Darwin.write
#endif

/// Loads, reloads and saves the configuration. Saves and reloads run one
/// at a time; a configuration that fails to load leaves the current one in
/// force.
final class ConfigManager: Sendable {
    /// The file reloads read and saves write; `nil`: flags and environment
    /// only, nothing to save.
    let path: String?
    let overrides: ConfigOverrides
    /// What the listener and the HTTP client were started with.
    let server: ServerSettings
    let gateway: Gateway
    let logger: Logger
    let environment: @Sendable (String) -> String?
    private let lock = NIOLock()

    init(
        path: String?, overrides: ConfigOverrides, server: ServerSettings, gateway: Gateway, logger: Logger,
        environment: @escaping @Sendable (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
    ) {
        self.path = path
        self.overrides = overrides
        self.server = server
        self.gateway = gateway
        self.logger = logger
        self.environment = environment
    }

    /// Reads the file again and serves it.
    @discardableResult
    func reload() -> Bool {
        lock.withLock { reloadLocked() }
    }

    private func reloadLocked() -> Bool {
        let loaded: LoadedConfiguration
        do {
            loaded = try ConfigLoader.load(path: path, overrides: overrides, environment: environment)
        } catch {
            logger.error("configuration not reloaded, the current one stays: \(error)")
            return false
        }
        gateway.replace(loaded.gateway)
        // A sign-in from the command line writes the file.
        gateway.signIns.load()
        logger.info("configuration reloaded from \(loaded.path ?? "flags and environment")")
        if loaded.server != server {
            logger.warning("listen and advanced.connect_timeout take effect after a restart")
        }
        for warning in loaded.warnings + exposure(loaded.gateway) { logger.warning("\(warning)") }
        for line in Summary.lines(loaded.gateway) { logger.info("\(line)") }
        return true
    }

    /// A configuration without clients, on an address others can reach;
    /// checked again on each reload, since the file can drop its clients.
    private func exposure(_ configuration: GatewayConfiguration) -> [String] {
        guard configuration.isOpen, !UnladenCommand.isLoopback(server.host) else { return [] }
        return ["clients: none is configured and the gateway listens on \(server.host): anyone who reaches it can use its accounts"]
    }

    /// The file as the panel edits it.
    func document() throws(ConfigError) -> ConfigDocument.Snapshot {
        try ConfigDocument.read(try readFile(), file: path ?? "config")
    }

    enum SaveOutcome: Sendable, Equatable {
        case saved(hash: String, warnings: [String])
        /// The file changed since the panel read it.
        case conflict(hash: String)
        case invalid(ConfigError)
    }

    /// Writes `document` over the file, when the file is still the one
    /// whose hash is `baseHash` (`nil`: whatever it holds now) and the
    /// result loads; then serves it.
    func save(_ document: JSONValue, baseHash: String?) -> SaveOutcome {
        lock.withLock {
            guard let path else {
                return .invalid(ConfigError(message: "the gateway runs without a configuration file; start it with --config to save"))
            }
            do throws(ConfigError) {
                let current = try ConfigDocument.read(try readFile(), file: path)
                if let baseHash, current.hash != baseHash { return .conflict(hash: current.hash) }
                let (text, loaded) = try prepare(document, secrets: current.secrets, path: path)
                try Self.write(text, to: path)
                logger.info("configuration saved from the control panel")
                _ = reloadLocked()
                return .saved(hash: ConfigDocument.hash(text), warnings: loaded.warnings + exposure(loaded.gateway))
            } catch {
                return .invalid(error)
            }
        }
    }

    /// What saving `document` would warn of, or why it would be refused;
    /// nothing is written.
    func check(_ document: JSONValue) throws(ConfigError) -> [String] {
        let current = try ConfigDocument.read(try readFile(), file: path ?? "config")
        let loaded = try prepare(document, secrets: current.secrets, path: path ?? "config").loaded
        return loaded.warnings + exposure(loaded.gateway)
    }

    /// The file's text for `document`, and the configuration it gives.
    private func prepare(
        _ document: JSONValue, secrets: [String: String], path: String,
    ) throws(ConfigError) -> (text: String, loaded: LoadedConfiguration) {
        let text = ConfigDocument.header + (try ConfigDocument.text(from: document, secrets: secrets))
        let loaded = try ConfigFile.parse(text, file: path, overrides: overrides, environment: environment)
        guard loaded.gateway.adminToken != nil else {
            throw ConfigError(message: "panel.token is needed: without it the panel would lock itself out")
        }
        return (text, loaded)
    }

    /// The configuration the file would give with `accounts` (as the
    /// panel edits them) in place of its own; nothing is written.
    func trying(accounts: JSONValue) throws(ConfigError) -> GatewayConfiguration {
        let current = try ConfigDocument.read(try readFile(), file: path ?? "config")
        var document = current.document.objectValue ?? JSONObject()
        document["accounts"] = accounts
        let text = try ConfigDocument.text(from: .object(document), secrets: current.secrets)
        return try ConfigFile.parse(text, file: path ?? "config", overrides: overrides, environment: environment).gateway
    }

    private func readFile() throws(ConfigError) -> String {
        guard let path, FileManager.default.fileExists(atPath: path) else { return "" }
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ConfigError(message: "cannot read the configuration file \(path)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Replaces the file in one step (a new file renamed over it, through
    /// a symlink to its target), keeping its permissions; 0600 for a new one.
    static func write(_ text: String, to path: String) throws(ConfigError) {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let permissions = FileManager.default.permissions(atPath: target.path).map { mode_t($0 & 0o777) } ?? 0o600
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(getpid()).saving").path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else {
            throw ConfigError(message: "cannot write \(temporary): \(String(cString: strerror(errno)))")
        }
        let bytes = Array(text.utf8)
        var written = 0
        while written < bytes.count {
            let count = bytes[written...].withUnsafeBytes { systemWrite(descriptor, $0.baseAddress, $0.count) }
            if count <= 0 { break }
            written += count
        }
        let complete = written == bytes.count && fchmod(descriptor, permissions) == 0 && fsync(descriptor) == 0
        close(descriptor)
        guard complete, rename(temporary, target.path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(temporary)
            throw ConfigError(message: "cannot write \(target.path): \(reason)")
        }
    }
}
