// The control panel's page and its API.

import HTTPTypes
import Hummingbird
import NIOCore
@_spi(Wire) import UnladenCore

/// `/` (sent on to `/admin`), `/admin` (the panel) and `/admin/api/*`,
/// open only with `panel.token` set; otherwise `/admin` says how to turn
/// the panel on, and the API answers 404.
func addAdminRoutes(to router: Router<GatewayRequestContext>, manager: ConfigManager) {
    let gateway = manager.gateway

    router.get("/") { _, _ in
        Response(status: .found, headers: [.location: "/admin", .cacheControl: "no-store"])
    }

    @Sendable func page(_ request: Request) -> Response {
        guard gateway.configuration.adminToken != nil else {
            let file = manager.path ?? "the configuration file (--config, or $XDG_CONFIG_HOME/unladen/config.jsonc)"
            let text = "The control panel is off. Set panel.token (16 characters or more) in \(file), then reload the gateway (SIGHUP) or restart it.\n"
            return Response(
                status: .notFound, headers: [.contentType: "text/plain; charset=utf-8", .cacheControl: "no-store"],
                body: ResponseBody(byteBuffer: ByteBuffer(string: text)),
            )
        }
        var headers: HTTPFields = [.contentType: "text/html; charset=utf-8", .cacheControl: "no-store"]
        headers[HTTPField.Name("x-frame-options")!] = "DENY"
        headers[HTTPField.Name("referrer-policy")!] = "no-referrer"
        headers[HTTPField.Name("content-security-policy")!] = AdminPage.contentSecurityPolicy
        return Response(status: .ok, headers: headers, body: ResponseBody(byteBuffer: ByteBuffer(string: AdminPage.html)))
    }
    router.get("/admin") { request, _ in page(request) }

    let router = router.group("/admin/api").add(middleware: AdminAuthentication(gateway: gateway))

    router.get("/status") { request, _ in
        return adminJSON(200, AdminStatus.json(gateway: gateway, path: manager.path, server: manager.server))
    }

    router.get("/config") { request, _ in
        do throws(ConfigError) {
            let snapshot = try manager.document()
            return adminJSON(200, [
                "path": manager.path.map(JSONValue.string) ?? .null,
                "hash": .string(snapshot.hash),
                "rewritten": .bool(snapshot.rewritten),
                "document": snapshot.document,
            ])
        } catch {
            return adminError(500, error.description)
        }
    }

    router.put("/config") { request, _ in
        var request = request
        let body: ByteBuffer
        do {
            body = try await request.collectBody(upTo: largestAdminBody)
        } catch is NIOTooManyBytesError {
            return adminError(413, "the configuration is larger than 4 MiB")
        }
        // `overwrite` writes over whatever the file holds now: the panel's
        // answer to a conflict.
        let json = try? JSONValue(parsing: Array(body.readableBytesView))
        let overwrite = json?["overwrite"]?.boolValue == true
        let hash = json?["hash"]?.stringValue
        guard let document = json?["document"], document.objectValue != nil, overwrite || hash != nil else {
            return adminError(400, "expected {\"document\": {…}, \"hash\": \"…\"} or {\"document\": {…}, \"overwrite\": true}")
        }
        switch manager.save(document, baseHash: overwrite ? nil : hash) {
        case .saved(let hash, let warnings):
            return adminJSON(200, ["hash": .string(hash), "warnings": .array(warnings.map(JSONValue.string))])
        case .conflict(let hash):
            return adminJSON(409, ["error": "the file changed since it was loaded", "hash": .string(hash)])
        case .invalid(let error):
            return adminJSON(422, ["error": .string(error.message), "location": error.location.map(JSONValue.string) ?? .null])
        }
    }

    /// Whether a document would be saved, without saving it:
    /// `{"document": {…}}`.
    router.post("/config/check") { request, _ in
        let json = await adminBody(request)
        guard let document = json?["document"], document.objectValue != nil else {
            return adminError(400, "expected {\"document\": {…}}")
        }
        do throws(ConfigError) {
            return adminJSON(200, ["warnings": .array(try manager.check(document).map(JSONValue.string))])
        } catch {
            return adminJSON(422, ["error": .string(error.message), "location": error.location.map(JSONValue.string) ?? .null])
        }
    }

    router.get("/activity") { request, _ in
        return adminJSON(200, AdminActivity.json(gateway.activity))
    }

    router.get("/sessions/:id") { request, context in
        let id = context.parameters.get("id") ?? ""
        return adminJSON(200, AdminActivity.session(id, gateway: gateway))
    }

    router.get("/usage") { request, _ in
        let days = request.uri.queryParameters.get("days").flatMap { Int($0) }.map { min(max($0, 1), Activity.usageDays) } ?? 1
        return adminJSON(200, AdminActivity.usage(gateway.activity.usage(days: days), days: days))
    }

    /// Accounts' plan allowances; `?refresh=1` reads them again.
    router.get("/quotas") { request, _ in
        let refresh = request.uri.queryParameters.get("refresh") == "1"
        let quotas = await gateway.quotas.read(gateway: gateway, refresh: refresh)
        return adminJSON(200, ["accounts": .array(quotas.map(\.json))])
    }

    /// The models a provider lists, for the panel to offer:
    /// `{"provider": …}`, with the accounts in force, or with
    /// `"accounts": {…}` in place of them, such as one being added. Kept
    /// by ``ModelCatalog``, so asking again does not ask the provider.
    router.post("/models") { request, _ in
        let json = await adminBody(request)
        guard let provider = json?["provider"]?.stringValue, !provider.isEmpty else {
            return adminError(400, "expected {\"provider\": \"…\"}, and optionally \"accounts\": {…}")
        }
        var configuration = gateway.configuration
        if let accounts = json?["accounts"] {
            do throws(ConfigError) {
                configuration = try manager.trying(accounts: accounts)
            } catch {
                return adminError(422, error.message)
            }
        }
        let names = await gateway.models.names(of: provider, gateway: gateway, configuration: configuration)
        return adminJSON(200, ["models": .array(names.map(JSONValue.string))])
    }

    /// What a model name leads to: `{"model": …}`, and optionally
    /// `"client": …` to ask as one of the clients.
    router.post("/resolve") { request, _ in
        let json = await adminBody(request)
        guard let model = json?["model"]?.stringValue?.trimmingBlanks(), !model.isEmpty else {
            return adminError(400, "expected {\"model\": \"…\"}, and optionally \"client\": \"…\"")
        }
        return adminJSON(200, AdminResolve.json(model: model, client: json?["client"]?.stringValue, gateway: gateway))
    }

    /// Drops a name from those asked for that nothing serves: `{"name": …}`.
    router.post("/unserved/forget") { request, _ in
        let json = await adminBody(request)
        guard let name = json?["name"]?.stringValue else { return adminError(400, "expected {\"name\": \"…\"}") }
        gateway.activity.forgetUnserved(name)
        return adminJSON(200, ["forgotten": true])
    }

    router.post("/reload") { request, _ in
        return manager.reload() ? adminJSON(200, ["reloaded": true]) : adminError(422, "the file does not load; see the log")
    }

    /// Clears what is recorded against one key: its cooldowns (its own and
    /// its models'), its 401 count, and its being disabled.
    router.post("/keys/reset") { request, _ in
        let json = await adminBody(request)
        guard let provider = json?["provider"]?.stringValue, let key = json?["key"]?.stringValue
        else { return adminError(400, "expected {\"provider\": \"…\", \"key\": \"…\"}") }
        gateway.health.forget { $0.concerns(provider: provider, keyName: key) }
        return adminJSON(200, ["reset": true])
    }

    addSignInRoutes(to: router, gateway: gateway)
}

/// Signing accounts in (``SignIns``): start gives the address to open,
/// finish takes the address the browser ended on.
private func addSignInRoutes(to router: RouterGroup<GatewayRequestContext>, gateway: Gateway) {
    /// The account named in `json`, of a provider whose accounts sign
    /// in. It need not be in the configuration yet: the panel signs an
    /// account in while adding it, before it is saved.
    @Sendable func account(_ json: JSONValue?) -> (provider: String, account: String)? {
        guard let provider = json?["provider"]?.stringValue, let account = json?["account"]?.stringValue,
              SignInKind.of(provider: provider) != nil,
              !account.isEmpty, !account.hasPrefix("@"), !account.contains("/"), !account.contains("*")
        else { return nil }
        return (provider, account)
    }

    router.post("/sign-in/start") { request, _ in
        guard let (provider, name) = account(await adminBody(request)) else {
            return adminError(400, "expected {\"provider\": \"…\", \"account\": \"…\"} naming an account of a provider that signs in")
        }
        do throws(SignInError) {
            let started = try gateway.signIns.start(provider: provider, account: name)
            return adminJSON(200, ["id": .string(started.id), "url": .string(started.url), "redirect": .string(started.redirect)])
        } catch {
            return adminError(422, error.message)
        }
    }

    router.post("/sign-in/finish") { request, _ in
        let json = await adminBody(request)
        guard let id = json?["id"]?.stringValue, let callback = json?["callback"]?.stringValue else {
            return adminError(400, "expected {\"id\": \"…\", \"callback\": \"…\"}")
        }
        do throws(SignInError) {
            let (provider, name, credentials) = try await gateway.signIns.finish(id: id, callback: callback, transport: gateway.transport)
            gateway.health.forget { $0.concerns(provider: provider, keyName: name) }
            return adminJSON(200, ["user": .string(credentials.user), "plan": credentials.plan.map(JSONValue.string) ?? .null])
        } catch {
            return adminError(422, error.message)
        }
    }

    router.post("/sign-in/forget") { request, _ in
        guard let (provider, name) = account(await adminBody(request)) else {
            return adminError(400, "expected {\"provider\": \"…\", \"account\": \"…\"} naming an account that signs in")
        }
        do throws(SignInError) {
            try gateway.signIns.forget(provider: provider, account: name)
            return adminJSON(200, ["forgotten": true])
        } catch {
            return adminError(422, error.message)
        }
    }
}

/// Lets through to `/admin/api/*` only requests that carry the panel's
/// token.
private struct AdminAuthentication: RouterMiddleware {
    var gateway: Gateway

    func handle(
        _ request: Request, context: GatewayRequestContext, next: @concurrent (Request, GatewayRequestContext) async throws -> Response,
    ) async throws -> Response {
        guard let token = gateway.configuration.adminToken else { return adminError(404, "not found") }
        var presented: String?
        if let authorization = request.headers[.authorization] {
            let parts = authorization.split(separator: " ", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "bearer" { presented = parts[1].trimmingBlanks() }
        }
        guard let presented, constantTimeEqual(presented, token) else { return adminError(401, "invalid or missing admin token") }
        return try await next(request, context)
    }
}

/// A configuration at its largest.
private let largestAdminBody = 4 << 20

/// The request's JSON; `nil` when it holds none, or too much.
private func adminBody(_ request: Request) async -> JSONValue? {
    var request = request
    guard let body = try? await request.collectBody(upTo: largestAdminBody) else { return nil }
    return try? JSONValue(parsing: Array(body.readableBytesView))
}

private func adminJSON(_ status: Int, _ json: JSONValue) -> Response {
    Response(
        status: HTTPResponse.Status(code: status),
        headers: [.contentType: "application/json", .cacheControl: "no-store"],
        body: ResponseBody(byteBuffer: ByteBuffer(bytes: json.encoded())),
    )
}

private func adminError(_ status: Int, _ message: String) -> Response {
    adminJSON(status, ["error": .string(message)])
}
