import CryptoKit
import Foundation

/// Aqara's cloud, through the Aqara Open API (developer.aqara.com). Aqara has no local API for
/// its hubs, so this is the one way to switch Aqara lamps and wall switches and to run the
/// AC controllers (AC Partner P3, the thermostats, and air conditioners learned by an M2 or M3
/// hub's infrared blaster) from the Mac as well as the iPhone.
///
/// The owner registers a free project on Aqara's developer site, which gives an App ID, a
/// Key ID and an App Key, then signs in with their Aqara account: Aqara mails or texts a code,
/// and the code buys an access token (valid 30 days) and a refresh token (30 days more).
/// There is no push to an app, so the hub polls, as it does for Smart Life.
@MainActor
public final class AqaraService: DeviceService {
    public let id = "aqara"
    public let title = "Aqara"
    public var onChange: (() -> Void)?
    /// Called after the tokens were renewed, so the owner can share the new ones with its
    /// paired devices (renewing may retire the previous refresh token).
    public var onRenewed: (() -> Void)?

    public struct Region: Sendable {
        public let id: String
        public let name: String
        public let host: String
    }

    /// Aqara's data centres. An Aqara account lives in the one its app's region chose.
    nonisolated public static let regions: [Region] = [
        Region(id: "sg", name: "Singapore (Asia, India, Oceania)", host: "open-sg.aqara.com"),
        Region(id: "usa", name: "United States (the Americas)", host: "open-usa.aqara.com"),
        Region(id: "ger", name: "Europe", host: "open-ger.aqara.com"),
        Region(id: "cn", name: "China mainland", host: "open-cn.aqara.com"),
        Region(id: "kr", name: "Korea", host: "open-kr.aqara.com"),
        Region(id: "ru", name: "Russia", host: "open-ru.aqara.com"),
    ]

    struct Config: Codable, Equatable {
        var region: String
        var appId: String
        var keyId: String
        var appKey: String
        var account: String
        var accessToken: String
        var refreshToken: String
        /// When the access token runs out, seconds since 1970.
        var expiresAt: Double
        var openId: String?
    }

    /// Aqara turned the sign-in down for good: the owner has to sign in again.
    public struct SignInNeeded: LocalizedError {
        public var errorDescription: String? { "Aqara ended the sign-in. Sign in again under Connections → Aqara." }
    }

    struct Failure: LocalizedError {
        var code: Int
        var message: String
        var errorDescription: String? { message }
    }

    private let vault: SecretStore
    private var config: Config?
    private var configStamp: Date?
    private let session: URLSession
    /// Last listing, by Aqara device id: model, name, room and what the device offers.
    private var catalog: [String: Entry] = [:]
    private var onlineAt = Date.distantPast
    private var online: [String: Bool] = [:]
    /// Lamps last set to a white temperature (true) or a colour (false) from this app.
    private var whiteMode: [String: Bool] = [:]
    private var renewing: Task<Void, Error>?
    /// Set when the tokens ran out and could not be renewed.
    public private(set) var needsSignIn = false

    struct Entry {
        var did: String
        var model: String
        var name: String
        var room: String?
        var online: Bool
        var targets: [AqaraMapper.Target]
    }

    /// `protocols`: URL protocols that answer instead of Aqara's servers (tests).
    public init(vault: SecretStore, protocols: [AnyClass]? = nil) {
        self.vault = vault
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        if let protocols { configuration.protocolClasses = protocols }
        session = URLSession(configuration: configuration)
        reload(force: true)
    }

    public var isConnected: Bool { reload(); return config != nil }

    public var info: [String: Any] {
        reload()
        guard let config else { return ["connected": false] }
        var out: [String: Any] = ["connected": true, "account": config.account, "region": config.region,
                                  "regionName": Self.region(config.region)?.name ?? config.region, "name": "Aqara"]
        if needsSignIn { out["expired"] = true }
        return out
    }

    /// For the paired devices: the project's keys and the tokens.
    public var shareable: [String: Any]? {
        reload()
        guard let config, let data = try? JSONEncoder().encode(config) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    public func adopt(_ shared: [String: Any]?) {
        guard let shared, let data = try? JSONSerialization.data(withJSONObject: shared),
              let incoming = try? JSONDecoder().decode(Config.self, from: data) else {
            if config != nil { disconnect() }
            return
        }
        guard incoming != config else { return }
        store(incoming)
        needsSignIn = false
        catalog = [:]
    }

    public func disconnect() {
        store(nil)
        catalog = [:]
        online = [:]
        needsSignIn = false
    }

    nonisolated static func region(_ id: String) -> Region? { regions.first { $0.id == id } }

    /// A widget or another process may have renewed the tokens since this one read them.
    private func reload(force: Bool = false) {
        let stamp = vault.stamp
        guard force || stamp == nil || stamp != configStamp else { return }
        configStamp = stamp
        config = vault.read().flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
    }

    private func store(_ new: Config?) {
        config = new
        vault.write(new.flatMap { try? JSONEncoder().encode($0) })
        configStamp = vault.stamp
    }

    // MARK: - Signing in

    /// The project's keys and the account, checked before anything is sent.
    public struct Credentials {
        public var region: String
        public var appId: String
        public var keyId: String
        public var appKey: String
        public var account: String

        public init(region: String, appId: String, keyId: String, appKey: String, account: String) {
            let trim = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
            self.region = trim(region)
            self.appId = trim(appId)
            self.keyId = trim(keyId)
            self.appKey = trim(appKey)
            self.account = trim(account)
        }

        func check() throws {
            guard AqaraService.region(region) != nil else { throw ServiceFailure("Choose the region of your Aqara account") }
            guard !appId.isEmpty, !keyId.isEmpty, !appKey.isEmpty else {
                throw ServiceFailure("Enter the App ID, Key ID and App Key of your project on developer.aqara.com")
            }
            guard !account.isEmpty else { throw ServiceFailure("Enter the email address or phone number of your Aqara account") }
        }
    }

    /// Asks Aqara to send a sign-in code to the account's email address or phone.
    public func requestCode(_ c: Credentials) async throws {
        try c.check()
        let draft = Config(region: c.region, appId: c.appId, keyId: c.keyId, appKey: c.appKey, account: c.account,
                           accessToken: "", refreshToken: "", expiresAt: 0)
        _ = try await call("config.auth.getAuthCode",
                           ["account": c.account, "accountType": 0, "accessTokenValidity": "30d"], config: draft, renew: false)
    }

    /// Trades the code Aqara sent for tokens and keeps them, then lists the devices once to
    /// make sure they can be reached.
    public func signIn(_ c: Credentials, code: String) async throws {
        try c.check()
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { throw ServiceFailure("Enter the code Aqara sent you") }
        var draft = Config(region: c.region, appId: c.appId, keyId: c.keyId, appKey: c.appKey, account: c.account,
                           accessToken: "", refreshToken: "", expiresAt: 0)
        let result = try await call("config.auth.getToken", ["authCode": code, "account": c.account, "accountType": 0],
                                    config: draft, renew: false)
        try Self.apply(result, to: &draft)
        store(draft)
        needsSignIn = false
        catalog = [:]
        _ = try? await devices()
    }

    /// Takes a getToken / refreshToken answer.
    static func apply(_ result: Any?, to config: inout Config, now: Date = Date()) throws {
        guard let r = result as? [String: Any], let access = r["accessToken"] as? String, !access.isEmpty,
              let refresh = r["refreshToken"] as? String else {
            throw ServiceFailure("Aqara did not hand out a sign-in")
        }
        config.accessToken = access
        config.refreshToken = refresh
        let seconds = (r["expiresIn"] as? String).flatMap(Double.init) ?? r.double("expiresIn") ?? 7 * 86400
        config.expiresAt = now.timeIntervalSince1970 + seconds
        if let openId = r["openId"] as? String { config.openId = openId }
    }

    /// Renews the tokens once for every request that found them expired, under the lock a
    /// widget shares, and takes what another process stored meanwhile instead of renewing twice.
    private func renew(from used: String) async throws {
        if let renewing { return try await renewing.value }
        let task = Task { @MainActor () throws -> Void in
            let lock: FileLock?
            if let url = vault.lockURL { lock = await FileLock.acquire(url) } else { lock = nil }
            defer { lock?.release() }
            reload(force: true)
            guard var current = config else { throw SignInNeeded() }
            if current.accessToken != used, current.expiresAt > Date().timeIntervalSince1970 { return }
            do {
                let result = try await call("config.auth.refreshToken", ["refreshToken": current.refreshToken],
                                            config: current, renew: false)
                try Self.apply(result, to: &current)
            } catch let failure as Failure where Self.signInCodes.contains(failure.code) {
                needsSignIn = true
                throw SignInNeeded()
            }
            store(current)
            needsSignIn = false
            onRenewed?()
        }
        renewing = task
        defer { renewing = nil }
        try await task.value
    }

    /// The refresh token was refused: only a new sign-in helps.
    static let signInCodes: Set<Int> = [2006, 2007, 2009, 804]
    /// The access token was refused: renew it and try again.
    static let tokenCodes: Set<Int> = [108, 109, 2004, 2005]

    // MARK: - Devices

    public func devices() async throws -> [ServiceDevice] {
        try await refreshCatalog()
        var out: [ServiceDevice] = []
        for entry in catalog.values {
            for target in entry.targets {
                var device = ServiceDevice(id: AqaraMapper.id(did: entry.did, suffix: target.suffix), name: target.name,
                                           kind: target.profile.kind, room: entry.room)
                device.online = entry.online
                if case .light(let light) = target.profile { device.capabilities = light.capabilities }
                if target.profile.kind == .ac { device.range = AqaraMapper.range }
                device.detail = "Aqara · \(entry.model)"
                out.append(device)
            }
        }
        return out.sorted { ($0.kind.rawValue, $0.room ?? "", $0.name) < ($1.kind.rawValue, $1.room ?? "", $1.name) }
    }

    private func refreshCatalog() async throws {
        var list: [[String: Any]] = []
        for page in 1...40 {
            let result = try await call("query.device.info", ["pageNum": page, "pageSize": 50]) as? [String: Any] ?? [:]
            let data = result["data"] as? [[String: Any]] ?? []
            list += data
            let total = result.double("totalCount").map(Int.init) ?? 0
            if data.count < 50 || list.count >= total { break }
        }
        // Rooms by position, values by device (what each reports tells its channels apart).
        let positions = Set(list.compactMap { $0["positionId"] as? String }.filter { !$0.isEmpty })
        let rooms = (try? await positionNames(Array(positions))) ?? [:]
        let dids = list.compactMap { device -> String? in
            guard let did = device["did"] as? String, let model = device["model"] as? String else { return nil }
            return (device.double("modelType") ?? 3) == 3 || AqaraMapper.isInfraredAC(model) || AqaraMapper.isLightModel(model)
                || AqaraMapper.isSwitchModel(model) || model.contains("airrtc") || model.contains("acpartner")
                || model.contains("aircondition") ? did : nil
        }
        let values = (try? await resourceValues(dids.map { ($0, []) })) ?? [:]
        let names = (try? await resourceNames(dids)) ?? [:]
        var fresh: [String: Entry] = [:]
        for device in list {
            guard let did = device["did"] as? String, let model = device["model"] as? String else { continue }
            let name = (device["deviceName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? model
            let targets = AqaraMapper.targets(model: model, name: name, values: values[did] ?? [:], names: names[did] ?? [:])
            guard !targets.isEmpty else { continue }
            let isOnline = (device.double("state") ?? 1) != 0
            online[did] = isOnline
            fresh[did] = Entry(did: did, model: model, name: name, room: (device["positionId"] as? String).flatMap { rooms[$0] },
                               online: isOnline, targets: targets)
        }
        catalog = fresh
        onlineAt = Date()
    }

    /// What Aqara lists for the account, for `HouseControl --diagnose-aqara`: every device with
    /// its model, what House Control makes of it and the resources it reported. Reads only and
    /// leaves out the tokens and keys.
    /// `region`: ask another of Aqara's servers with the same sign-in (nothing is stored).
    public func diagnose(region: String? = nil) async -> [String: Any] {
        reload()
        var probe = config
        if let region { probe?.region = region }
        var out: [String: Any] = ["region": probe?.region ?? "", "account": probe?.account ?? ""]
        var list: [[String: Any]] = []
        do {
            for page in 1...40 {
                let result = try await call("query.device.info", ["pageNum": page, "pageSize": 50], config: region == nil ? nil : probe,
                                            renew: region == nil) as? [String: Any] ?? [:]
                let data = result["data"] as? [[String: Any]] ?? []
                list += data
                out["totalCount"] = result["totalCount"]
                if data.count < 50 { break }
            }
        } catch {
            out["error"] = "query.device.info: \(error.localizedDescription)"
            return out
        }
        // The homes and rooms the account has, two levels deep.
        var positions: [[String: Any]] = []
        if let top = try? await call("query.position.info", ["pageNum": 1, "pageSize": 50], config: region == nil ? nil : probe,
                                     renew: false) as? [String: Any] {
            for home in top["data"] as? [[String: Any]] ?? [] {
                var entry: [String: Any] = ["name": home["positionName"] ?? "", "id": home["positionId"] ?? ""]
                if let id = home["positionId"] as? String,
                   let rooms = try? await call("query.position.info", ["parentPositionId": id, "pageNum": 1, "pageSize": 50],
                                               config: region == nil ? nil : probe, renew: false) as? [String: Any] {
                    entry["rooms"] = (rooms["data"] as? [[String: Any]] ?? []).map { $0["positionName"] ?? "" }
                    // Devices asked for by position, in case the account-wide list leaves some out.
                    var counts: [String: Any] = [:]
                    for place in [home] + (rooms["data"] as? [[String: Any]] ?? []) {
                        guard let pid = place["positionId"] as? String else { continue }
                        let r = try? await call("query.device.info", ["positionId": pid, "pageNum": 1, "pageSize": 50],
                                                config: region == nil ? nil : probe, renew: false) as? [String: Any]
                        let models = (r?["data"] as? [[String: Any]] ?? []).map { "\($0["model"] ?? "") \($0["deviceName"] ?? "")" }
                        counts[place["positionName"] as? String ?? pid] = models
                    }
                    entry["devicesByPosition"] = counts
                }
                positions.append(entry)
            }
        }
        out["positions"] = positions
        let dids = list.compactMap { $0["did"] as? String }
        var values: [String: [String: String]] = [:]
        do { values = try await resourceValues(dids.map { ($0, []) }) } catch { out["valuesError"] = error.localizedDescription }
        out["devices"] = list.map { device -> [String: Any] in
            let did = device["did"] as? String ?? ""
            let model = device["model"] as? String ?? ""
            let targets = AqaraMapper.targets(model: model, name: device["deviceName"] as? String ?? "", values: values[did] ?? [:])
            return ["did": did, "model": model, "name": device["deviceName"] ?? "", "modelType": device["modelType"] ?? "",
                    "state": device["state"] ?? "", "parentDid": device["parentDid"] ?? "",
                    "houseControl": targets.map { "\($0.profile.kind.rawValue)\($0.suffix.map { " " + $0 } ?? "")" },
                    "resources": values[did] ?? [:]]
        }
        return out
    }

    private func positionNames(_ ids: [String]) async throws -> [String: String] {
        var out: [String: String] = [:]
        for chunk in stride(from: 0, to: ids.count, by: 50).map({ Array(ids[$0..<min($0 + 50, ids.count)]) }) {
            let result = try await call("query.position.detail", ["positionIds": chunk])
            let rows = result as? [[String: Any]] ?? (result as? [String: Any])?["data"] as? [[String: Any]] ?? []
            for row in rows {
                if let id = row["positionId"] as? String, let name = row["positionName"] as? String, !name.isEmpty { out[id] = name }
            }
        }
        return out
    }

    /// Current values: Aqara device id → resource id → value. An empty resource list asks for
    /// every resource the device has.
    private func resourceValues(_ wanted: [(did: String, resources: [String])]) async throws -> [String: [String: String]] {
        var out: [String: [String: String]] = [:]
        for start in stride(from: 0, to: wanted.count, by: 20) {
            let chunk = wanted[start..<min(start + 20, wanted.count)]
            let result = try await call("query.resource.value",
                                        ["resources": chunk.map { ["subjectId": $0.did, "resourceIds": $0.resources] as [String: Any] }])
            for row in result as? [[String: Any]] ?? [] {
                guard let did = row["subjectId"] as? String, let id = row["resourceId"] as? String else { continue }
                let value = row["value"] as? String ?? (row["value"] as? NSNumber)?.stringValue
                if let value { out[did, default: [:]][id] = value }
            }
        }
        return out
    }

    /// The names given to a device's channels in the Aqara app ("Bedside", "Ceiling").
    private func resourceNames(_ dids: [String]) async throws -> [String: [String: String]] {
        var out: [String: [String: String]] = [:]
        for start in stride(from: 0, to: dids.count, by: 50) {
            let chunk = Array(dids[start..<min(start + 50, dids.count)])
            let result = try await call("query.resource.name", ["subjectIds": chunk])
            for row in result as? [[String: Any]] ?? [] {
                guard let did = row["subjectId"] as? String, let id = row["resourceId"] as? String,
                      let name = row["name"] as? String, !name.isEmpty else { continue }
                out[did, default: [:]][id] = name
            }
        }
        return out
    }

    private func lookup(_ id: String) -> (entry: Entry, target: AqaraMapper.Target)? {
        let (did, suffix) = AqaraMapper.split(id: id)
        guard let entry = catalog[did] ?? catalog[id] else { return nil }
        let key = catalog[did] != nil ? suffix : nil
        guard let target = entry.targets.first(where: { $0.suffix == key }) ?? (key == nil ? entry.targets.first : nil) else { return nil }
        return (entry, target)
    }

    public func read(_ ids: Set<String>) async throws -> [String: DeviceReading] {
        guard !ids.isEmpty else { return [:] }
        if ids.contains(where: { lookup($0) == nil }) || Date().timeIntervalSince(onlineAt) > 300 { try await refreshCatalog() }
        var wanted: [String: Set<String>] = [:]
        var infrared: Set<String> = []
        for id in ids {
            guard let (entry, target) = lookup(id) else { continue }
            if target.profile == .infrared { infrared.insert(entry.did) } else {
                wanted[entry.did, default: []].formUnion(AqaraMapper.resources(target.profile))
            }
        }
        let values = try await resourceValues(wanted.map { ($0.key, $0.value.sorted()) })
        var keys: [String: String] = [:]
        for did in infrared {
            if let state = (try? await call("query.ir.acState", ["did": did]) as? [String: Any])?["acState"] as? String { keys[did] = state }
        }
        var out: [String: DeviceReading] = [:]
        for id in ids {
            guard let (entry, target) = lookup(id) else { continue }
            let v = values[entry.did] ?? [:]
            var reading = DeviceReading(online: online[entry.did] ?? true)
            switch target.profile {
            case .light(let light):
                let state = AqaraMapper.lightState(light, values: v, whiteMode: whiteMode[id])
                if !state.isEmpty { reading.light = state }
            case .sensor:
                reading.temperature = AqaraMapper.celsius(v["0.1.85"])
            case .partnerP3:
                var ac = AqaraMapper.remoteState(v["8.0.2116"], fanLetter: "S")
                if let room = AqaraMapper.celsius(v["0.1.85"]) { ac["roomTemp"] = room }
                reading.ac = ac
            case .acState(let resource, let room):
                var ac = AqaraMapper.acStateReading(v[resource])
                if let room, let t = v[room].flatMap(Double.init) { ac["roomTemp"] = t > 100 ? (t / 10).rounded() / 10 : t }
                reading.ac = ac
            case .split(let split):
                var ac = AqaraMapper.splitReading(split, values: v)
                if let room = split.room, let t = AqaraMapper.celsius(v[room]) { ac["roomTemp"] = t }
                reading.ac = ac
            case .infrared:
                reading.ac = AqaraMapper.remoteState(keys[entry.did], fanLetter: "L")
            }
            if target.profile.kind == .ac { reading.features = AqaraMapper.features(target.profile) }
            out[id] = reading
        }
        return out
    }

    public func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws {
        if lookup(id) == nil { try await refreshCatalog() }
        guard let (entry, target) = lookup(id) else { throw ServiceFailure("This device is no longer in your Aqara home") }
        var writes: [(String, String)] = []
        switch target.profile {
        case .light(let light):
            writes = AqaraMapper.lightWrites(light, patch: DeviceKind.withPower(patch, state: state))
            if patch["temp"] != nil { whiteMode[id] = true }
            if patch["color"] is String { whiteMode[id] = false }
        case .sensor:
            return
        case .partnerP3:
            writes = [("8.0.2116", AqaraMapper.remoteKey(state: state, fanLetter: "S"))]
        case .acState(let resource, _):
            let current = try await resourceValues([(entry.did, [resource])])[entry.did]?[resource]
            writes = [(resource, AqaraMapper.acStateValue(state: state, current: current))]
        case .split(let split):
            writes = AqaraMapper.splitWrites(split, patch: patch)
        case .infrared:
            _ = try await call("write.ir.click", ["did": entry.did, "acKey": AqaraMapper.remoteKey(state: state, fanLetter: "L")])
            return
        }
        guard !writes.isEmpty else { return }
        _ = try await call("write.resource.device",
                           [["subjectId": entry.did, "resources": writes.map { ["resourceId": $0.0, "value": $0.1] }]])
    }

    // MARK: - HTTP

    /// The request headers' signature: MD5 of "Accesstoken=…&Appid=…&Keyid=…&Nonce=…&Time=…"
    /// (without Accesstoken while there is none) followed by the App Key, all lowercased.
    nonisolated static func sign(accessToken: String, appId: String, keyId: String, nonce: String, time: String, appKey: String) -> String {
        var parts: [String] = []
        if !accessToken.isEmpty { parts.append("Accesstoken=\(accessToken)") }
        parts += ["Appid=\(appId)", "Keyid=\(keyId)", "Nonce=\(nonce)", "Time=\(time)"]
        let text = (parts.joined(separator: "&") + appKey).lowercased()
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// One call to the Open API. `renew`: on an expired access token, renew it and repeat once.
    private func call(_ intent: String, _ data: Any, config given: Config? = nil, renew: Bool = true) async throws -> Any? {
        if given == nil { reload() }
        guard let config = given ?? self.config, let region = Self.region(config.region),
              let url = URL(string: "https://\(region.host)/v3.0/open/api") else {
            throw ServiceFailure("Connect Aqara first")
        }
        if given == nil, renew, !config.accessToken.isEmpty, config.expiresAt < Date().timeIntervalSince1970 {
            try await self.renew(from: config.accessToken)
            return try await call(intent, data, renew: false)
        }
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).description
        let time = String(Int64(Date().timeIntervalSince1970 * 1000))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.appId, forHTTPHeaderField: "Appid")
        request.setValue(config.keyId, forHTTPHeaderField: "Keyid")
        request.setValue(nonce, forHTTPHeaderField: "Nonce")
        request.setValue(time, forHTTPHeaderField: "Time")
        request.setValue("en", forHTTPHeaderField: "Lang")
        if !config.accessToken.isEmpty { request.setValue(config.accessToken, forHTTPHeaderField: "Accesstoken") }
        request.setValue(Self.sign(accessToken: config.accessToken, appId: config.appId, keyId: config.keyId,
                                   nonce: nonce, time: time, appKey: config.appKey), forHTTPHeaderField: "Sign")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["intent": intent, "data": data])
        let body: Data, response: URLResponse
        do {
            (body, response) = try await session.data(for: request)
        } catch {
            throw ServiceFailure("Aqara’s servers did not answer: \(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw ServiceFailure("Aqara answered \(status) without a result")
        }
        let code = json.double("code").map(Int.init) ?? -1
        if code == 0 { return json["result"] }
        if given == nil, renew, Self.tokenCodes.contains(code) {
            try await self.renew(from: config.accessToken)
            return try await call(intent, data, renew: false)
        }
        if given == nil, Self.tokenCodes.contains(code) || Self.signInCodes.contains(code) {
            needsSignIn = true
            throw SignInNeeded()
        }
        // The docs say "msgDetails"; the servers answer with "messageDetail".
        let detail = ["messageDetail", "msgDetails", "message"].lazy
            .compactMap { json[$0] as? String }.first { !$0.isEmpty } ?? ""
        throw Failure(code: code, message: Self.explain(code, detail: detail, region: region.name))
    }

    /// What an error code means for the owner.
    static func explain(_ code: Int, detail: String, region: String) -> String {
        switch code {
        case 106, 107, 305, 2002:
            return "Aqara did not accept the App ID, Key ID and App Key. Copy them again from your project on developer.aqara.com."
        case 2022:
            return "Your Aqara developer project is not activated yet. Finish setting it up on developer.aqara.com."
        case 801, 812:
            return "There is no Aqara account with that email address or phone number in \(region). Choose the region your Aqara app uses."
        case 807:
            return "That is not an email address or phone number Aqara accepts. Phone numbers need their country code."
        case 811, 816, 820, 2003:
            return "That code did not work. Ask for a new one and enter it within ten minutes."
        case 817:
            return "Aqara sent codes too often to this account. Wait a few minutes and ask again."
        case 429, 2017, 2018:
            return "Aqara is limiting requests from this project for a while. Try again in a minute."
        case 602:
            return "The device is offline. Check its hub in the Aqara app."
        case 601, 603:
            return "This device is not in your Aqara home any more."
        case 664, 1003, 1004, 1007, 1008:
            return "The device does not take that setting (\(detail.isEmpty ? "code \(code)" : detail))."
        default:
            return "Aqara answered \(code)\(detail.isEmpty ? "" : ": \(detail)")"
        }
    }
}
