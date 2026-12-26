// What the control panel shows of the accounts, and of where a model name
// leads.

@_spi(Wire) import UnladenCore

enum AdminStatus {
    /// Accounts with their state, what else is cooling down, the menu and
    /// the clients in force, as the panel shows them; no secret is included.
    static func json(gateway: Gateway, path: String?, server: ServerSettings) -> JSONValue {
        let configuration = gateway.configuration
        let health = gateway.health.snapshot()
        func remaining(_ scope: HealthScope) -> JSONValue {
            guard let until = health.cooldowns[scope], until > health.now else { return .null }
            let seconds = (until - health.now).components.seconds + 1
            return .number(JSONNumber(seconds))
        }

        let builtIn = ProviderRegistry.builtIn
        var accounts: [JSONValue] = []
        var cooling: [JSONValue] = []
        for id in configuration.registry.providers.keys.sorted() {
            guard let provider = configuration.registry[id] else { continue }
            if let pool = configuration.keyPools[id] {
                for key in pool.keys {
                    let scope = HealthScope.key(provider: id, keyName: key.name)
                    let state = health.disabled.contains(scope) ? "disabled" : (health.isCooling(scope) ? "cooling" : "ready")
                    var account: JSONObject = [
                        "name": .string(key.name),
                        "provider": .string(id),
                        "source": pool.fromEnvironment ? "environment" : "file",
                        "pool": .string(pool.strategy.rawValue),
                        "state": .string(state),
                        "cooling_seconds": remaining(scope),
                    ]
                    if key.signIn != nil {
                        account["sign_in"] = signInJSON(gateway.signIns.credentials(provider: id, account: key.name))
                    }
                    accounts.append(.object(account))
                }
            }
            // An account that defines its own provider without a key has no
            // key in a pool; the provider bears the account's name. A
            // built-in provider that needs no key, as it is, is no account.
            if configuration.keyPools[id]?.keys.isEmpty ?? true, provider != builtIn[id],
               provider.endpoints.contains(where: { configuration.goesWithoutKey(id, at: $0) })
            {
                accounts.append([
                    "name": .string(id),
                    "provider": .string(id),
                    "source": "file",
                    "pool": .string(KeyPool.Strategy.order.rawValue),
                    "state": "ready",
                    "cooling_seconds": .null,
                ])
            }
            for endpoint in provider.endpoints {
                let scope = HealthScope.endpoint(Candidate.endpointID(provider: id, endpoint))
                guard health.isCooling(scope) else { continue }
                cooling.append([
                    "provider": .string(id),
                    "what": .string("\(endpoint.apiProtocol.rawValue) endpoint unreachable"),
                    "cooling_seconds": remaining(scope),
                ])
            }
            for (scope, _) in health.cooldowns {
                switch scope {
                case .model(let endpoint, let model) where endpoint.hasPrefix(id + " "):
                    cooling.append(["provider": .string(id), "what": .string("\(model) failing"), "cooling_seconds": remaining(scope)])
                case .keyModel(id, let keyName, let model):
                    cooling.append([
                        "provider": .string(id), "what": .string("\(model) rate limited for \(keyName)"), "cooling_seconds": remaining(scope),
                    ])
                default: continue
                }
            }
        }
        /// No token is included.
        func signInJSON(_ credentials: SignInCredentials?) -> JSONValue {
            guard let credentials else { return ["state": "signed out"] }
            return [
                "state": credentials.lapsed == nil ? "signed in" : "lapsed",
                "user": .string(credentials.user),
                "plan": credentials.plan.map(JSONValue.string) ?? .null,
                "problem": credentials.lapsed.map(JSONValue.string) ?? .null,
            ]
        }
        let models: [JSONValue] = configuration.routes.all.map { route in
            ["name": .string(route.name), "targets": .array(route.targets.map { .string($0.model) })]
        }
        let clients: [JSONValue] = configuration.clientKeys.map { key in
            ["name": .string(key.name), "models": key.models.map { .array($0.map(JSONValue.string)) } ?? .null]
        } + configuration.disabledClients.map { name in ["name": .string(name), "disabled": true] }
        // Names asked for that still nothing serves.
        let planner = CandidatePlanner(configuration: configuration)
        let unserved: [JSONValue] = gateway.activity.unserved().filter { (try? planner.plan(for: $0.name)) == nil }.map { entry in
            [
                "name": .string(entry.name),
                "requests": .number(JSONNumber(entry.requests)),
                "programs": .array(entry.programs.map(JSONValue.string)),
                "clients": .array(entry.clients.map(JSONValue.string)),
                "last": .number(JSONNumber(entry.last)),
            ]
        }
        return [
            "unserved": .array(unserved),
            "config_path": path.map(JSONValue.string) ?? .null,
            "listen": .string("\(server.host):\(server.port)"),
            "accounts": .array(accounts),
            "cooling": .array(cooling),
            "models": .array(models),
            "clients": .array(clients),
            "presets": .array(ProviderRegistry.builtIn.providers.keys.sorted().map(JSONValue.string)),
            "keyless_presets": .array(
                ProviderRegistry.builtIn.providers.values.filter(\.servesWithoutKey).map(\.id).sorted().map(JSONValue.string),
            ),
            "providers": .array(configuration.registry.providers.keys.sorted().map(JSONValue.string)),
        ]
    }
}

// MARK: - What a name resolves to

enum AdminResolve {
    /// What `model` leads to for a client: the route that takes it and
    /// why, then each model tried, in order, with its accounts and how
    /// they are doing; or why it is refused. `client`: one of `clients`
    /// by name; `nil`: a client that may ask for anything.
    static func json(model: String, client: String?, gateway: Gateway) -> JSONValue {
        let configuration = gateway.configuration
        var access = ClientAccess.open
        if let client {
            guard let key = configuration.clientKeys.first(where: { $0.name == client }) else {
                return ["status": 403, "message": .string("client `\(client)` is not in force")]
            }
            access = .key(key)
        }
        let planner = CandidatePlanner(configuration: configuration)
        let plan: CandidatePlanner.Plan
        do {
            plan = try planner.plan(for: model, access: access)
        } catch {
            return ["status": .number(JSONNumber(error.status)), "message": .string(error.message)]
        }
        let via = switch plan.route {
        case nil: "direct"
        case "*"?: "rest"
        case let name?: name.contains("*") ? "pattern" : "exact"
        }
        let health = gateway.health.snapshot()
        let targets: [JSONValue] = plan.references.map { reference in
            var target: JSONObject = ["model": .string(reference)]
            do throws(PlanningError) {
                let candidates = try planner.candidates(
                    for: CandidatePlanner.Plan(references: [reference]), clientModel: model, clientProtocol: .chatCompletions,
                )
                target["accounts"] = .array(candidates.map { candidate in
                    let state = health.isDisabled(candidate) ? "disabled" : health.isCooling(candidate) ? "cooling" : "ready"
                    return ["name": .string(candidate.keyName), "state": .string(state)]
                })
            } catch {
                target["problem"] = .string(error.detail ?? error.message)
            }
            return .object(target)
        }
        return [
            "status": 200,
            "via": .string(via),
            "route": plan.route.map(JSONValue.string) ?? .null,
            "targets": .array(targets),
        ]
    }
}
