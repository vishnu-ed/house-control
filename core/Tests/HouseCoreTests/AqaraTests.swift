import XCTest
@testable import HouseCore

/// Aqara: the Open API's resources in the panel's terms, and the whole sign-in → list →
/// read → control → renew cycle against a pretend Aqara server.
@MainActor
final class AqaraTests: XCTestCase {
    // MARK: - Signature

    func testSignatureMatchesAqarasAlgorithm() {
        // Reference values from Aqara's own Python client (gen_sign in its Home Assistant integration).
        XCTAssertEqual(AqaraService.sign(accessToken: "", appId: "App1", keyId: "K.Key9", nonce: "ABC123",
                                         time: "1700000000000", appKey: "SecretKEY"), "1434ffa518c363bb434ad5e1c3e3aae6")
        XCTAssertEqual(AqaraService.sign(accessToken: "Tok42", appId: "App1", keyId: "K.Key9", nonce: "ABC123",
                                         time: "1700000000000", appKey: "SecretKEY"), "f5c5589a129bb719ad5ac38eaa49c72a")
    }

    // MARK: - Models

    func testBulbsSwitchesAndThermometers() throws {
        let bulb = AqaraMapper.targets(model: "lumi.light.acn014", name: "Bulb", values: [:])
        XCTAssertEqual(bulb.count, 1)
        guard case .light(let light) = bulb[0].profile else { return XCTFail("not a lamp") }
        XCTAssertEqual(light, .init(on: "4.1.85", brightness: "1.7.85", temp: "1.9.85"))
        XCTAssertEqual(light.capabilities, ["brightness", "temp"])

        // An unknown lamp: whatever it reports decides.
        let strip = AqaraMapper.targets(model: "lumi.light.xyz99", name: "Strip",
                                        values: ["4.1.85": "1", "14.1.85": "40", "14.8.85": "0"])
        guard case .light(let colour) = strip[0].profile else { return XCTFail("not a lamp") }
        XCTAssertEqual(colour.capabilities, ["brightness", "color"])

        // A three-gang switch: one lamp per channel, named as in the Aqara app where it has names.
        let gangs = AqaraMapper.targets(model: "lumi.switch.n3acn3", name: "Hall switch",
                                        values: ["4.1.85": "0", "4.2.85": "1", "4.3.85": "0", "0.12.85": "3"],
                                        names: ["4.2.85": "Fan"])
        XCTAssertEqual(gangs.map(\.suffix), ["4.1.85", "4.2.85", "4.3.85"])
        XCTAssertEqual(gangs.map(\.name), ["Hall switch 1", "Fan", "Hall switch 3"])
        XCTAssertEqual(gangs.map(\.profile.kind), [.light, .light, .light])

        let plug = AqaraMapper.targets(model: "lumi.plug.maeu01", name: "Kettle", values: ["4.1.85": "1"])
        XCTAssertEqual(plug.map(\.suffix), [nil])

        let thermometer = AqaraMapper.targets(model: "lumi.weather.v1", name: "Bedroom", values: ["0.1.85": "2651", "0.2.85": "5400"])
        XCTAssertEqual(thermometer.first?.profile, .sensor)
        XCTAssertEqual(AqaraMapper.celsius("2651"), 26.5)

        // Hubs and other things House Control has no use for are left out.
        XCTAssertTrue(AqaraMapper.targets(model: "lumi.gateway.acn012", name: "Hub M3", values: ["8.0.2045": "1"]).isEmpty)
        XCTAssertTrue(AqaraMapper.targets(model: "lumi.sensor_magnet.aq2", name: "Door", values: ["3.1.85": "0"]).isEmpty)
    }

    func testIdsCarryTheChannel() {
        XCTAssertEqual(AqaraMapper.id(did: "lumi.158d00", suffix: "4.2.85"), "lumi.158d00/4.2.85")
        XCTAssertEqual(AqaraMapper.split(id: "lumi.158d00/4.2.85").did, "lumi.158d00")
        XCTAssertEqual(AqaraMapper.split(id: "lumi.158d00/4.2.85").suffix, "4.2.85")
        XCTAssertNil(AqaraMapper.split(id: "lumi.158d00").suffix)
    }

    // MARK: - Lamps

    func testLampValuesBothWays() throws {
        let light = AqaraMapper.Light(on: "4.1.85", brightness: "14.1.85", temp: "14.2.85", color: "14.8.85")
        let white = AqaraMapper.lightState(light, values: ["4.1.85": "1", "14.1.85": "40", "14.2.85": "370", "14.8.85": "0"], whiteMode: nil)
        XCTAssertEqual(white["on"] as? Bool, true)
        XCTAssertEqual(white["brightness"] as? Double, 0.4)
        XCTAssertEqual(white["temp"] as? Double, 2703)
        XCTAssertTrue(white["color"] is NSNull)

        let writes = AqaraMapper.lightWrites(light, patch: ["on": true, "brightness": 0.75, "temp": 4000.0, "color": "#ff0000"])
        XCTAssertEqual(writes.map(\.0), ["4.1.85", "14.1.85", "14.2.85", "14.8.85"])
        XCTAssertEqual(writes[1].1, "75")
        XCTAssertEqual(writes[2].1, "250")
        // Red as xy, packed into one number; read back it is red again.
        let packed = try XCTUnwrap(UInt64(writes[3].1))
        let red = AqaraMapper.lightState(light, values: ["4.1.85": "1", "14.8.85": String(packed)], whiteMode: false)
        let rgb = try XCTUnwrap(ColorMath.rgb(red["color"] as? String ?? ""))
        XCTAssertGreaterThan(rgb.r, 0.9)
        XCTAssertLessThan(rgb.g, 0.2)

        // Out-of-range values are clamped to what the lamps take.
        let edge = AqaraMapper.lightWrites(light, patch: ["brightness": 0.0, "temp": 9000.0])
        XCTAssertEqual(edge.map(\.1), ["1", "153"])
    }

    // MARK: - Air conditioners

    func testAcStateBits() {
        // Aqara's own example: on, cool, low fan, horizontal, swinging, 25 °C.
        let reading = AqaraMapper.acStateReading("285219073")
        XCTAssertEqual(reading["on"] as? Bool, true)
        XCTAssertEqual(reading["mode"] as? String, "cool")
        XCTAssertEqual(reading["fan"] as? String, "low")
        XCTAssertEqual(reading["swing"] as? String, "swing")
        XCTAssertEqual(reading["target"] as? Double, 25)

        // Changing the target keeps every other bit.
        let warmer = AqaraMapper.acStateValue(state: ["on": true, "mode": "cool", "fan": "low", "swing": "swing", "target": 27.0],
                                              current: "285219073")
        XCTAssertEqual(UInt32(warmer), 0x1100_1B01)
        let off = AqaraMapper.acStateReading(AqaraMapper.acStateValue(state: ["on": false, "mode": "heat", "fan": "auto", "target": 22.0],
                                                                      current: "285219073"))
        XCTAssertEqual(off["on"] as? Bool, false)
        XCTAssertEqual(off["mode"] as? String, "heat")
        XCTAssertEqual(off["fan"] as? String, "auto")
        XCTAssertEqual(off["target"] as? Double, 22)
    }

    func testPartnerP3AndInfraredKeys() {
        let p3 = AqaraMapper.remoteState("P0_M1_T24_S2_D0", fanLetter: "S")
        XCTAssertEqual(p3["on"] as? Bool, true)
        XCTAssertEqual(p3["mode"] as? String, "heat")
        XCTAssertEqual(p3["target"] as? Double, 24)
        XCTAssertEqual(p3["fan"] as? String, "medium")
        XCTAssertEqual(p3["swing"] as? String, "swing")
        XCTAssertEqual(AqaraMapper.remoteKey(state: ["on": true, "mode": "dry", "target": 23.0, "fan": "high", "swing": "off"], fanLetter: "S"),
                       "P0_M4_T23_S3_D1")
        XCTAssertEqual(AqaraMapper.remoteKey(state: ["on": false, "mode": "cool", "target": 23.0], fanLetter: "S"), "P1_M0_T23_S0_D1")

        let ir = AqaraMapper.remoteState("P0_M4_T20_D0_L1", fanLetter: "L")
        XCTAssertEqual(ir["mode"] as? String, "dry")
        XCTAssertEqual(ir["fan"] as? String, "low")
        XCTAssertEqual(AqaraMapper.remoteKey(state: ["on": true, "mode": "cool", "target": 40.0, "fan": "auto", "swing": "swing"], fanLetter: "L"),
                       "P0_M0_T30_D0_L0")
        XCTAssertEqual(AqaraMapper.remoteKey(state: ["on": false], fanLetter: "L"), "P1")
    }

    func testVrfControllerGivesOneAcPerIndoorUnit() throws {
        let units = AqaraMapper.targets(model: "lumi.airrtc.vrfegl01", name: "VRF",
                                        values: ["13.1.85": "3", "14.1.85": "285219073", "14.2.85": "0", "14.3.85": "0"],
                                        names: ["14.2.85": "Master bedroom"])
        XCTAssertEqual(units.map(\.suffix), ["14.1.85", "14.2.85", "14.3.85"])
        XCTAssertEqual(units.map(\.name), ["VRF 1", "Master bedroom", "VRF 3"])
        XCTAssertEqual(units.map(\.profile.kind), [.ac, .ac, .ac])
        XCTAssertEqual(units[1].profile, .acState(resource: "14.2.85", room: nil))
        // Without a unit count, the units it reports decide.
        let reported = AqaraMapper.targets(model: "lumi.airrtc.vrfegl01", name: "VRF", values: ["14.1.85": "0", "14.4.85": "0"])
        XCTAssertEqual(reported.count, 4)
    }

    func testThermostatPartnerWrites() throws {
        let targets = AqaraMapper.targets(model: "aqara.airrtc.acn02", name: "Thermostat", values: [:])
        guard case .split(let t1) = targets.first?.profile else { return XCTFail("not a thermostat") }
        let reading = AqaraMapper.splitReading(t1, values: ["4.1.85": "1", "14.140.85": "1", "1.1.85": "2400", "14.1.85": "3"])
        XCTAssertEqual(reading["mode"] as? String, "cool")
        XCTAssertEqual(reading["target"] as? Double, 24)
        XCTAssertEqual(reading["fan"] as? String, "high")
        XCTAssertEqual(AqaraMapper.splitWrites(t1, patch: ["on": true, "mode": "heat", "target": 21.0]).map { "\($0.0)=\($0.1)" },
                       ["14.140.85=4", "1.1.85=2100", "4.1.85=1"])
        XCTAssertEqual(AqaraMapper.splitWrites(t1, patch: ["on": false, "target": 21.0]).map(\.0), ["4.1.85"])
        XCTAssertEqual(AqaraMapper.features(.split(t1))["modes"] as? [String], ["cool", "heat", "dry", "fan", "auto"])
    }

    // MARK: - Against a pretend Aqara

    override func setUp() {
        super.setUp()
        FakeAqara.reset()
    }

    private func credentials(_ region: String = "sg") -> AqaraService.Credentials {
        .init(region: region, appId: " App1 ", keyId: "K.Key9", appKey: "SecretKEY", account: "me@example.com")
    }

    func testSignInListReadAndControl() async throws {
        let vault = MemorySecretStore()
        let aqara = AqaraService(vault: vault, protocols: [FakeAqara.self])
        XCTAssertFalse(aqara.isConnected)

        try await aqara.requestCode(credentials())
        XCTAssertEqual(FakeAqara.last(intent: "config.auth.getAuthCode")?["accessTokenValidity"] as? String, "30d")
        do {
            try await aqara.signIn(credentials(), code: "000000")
            XCTFail("a wrong code was taken")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("code did not work"), error.localizedDescription)
        }
        try await aqara.signIn(credentials(), code: "123456")
        XCTAssertTrue(aqara.isConnected)
        XCTAssertEqual(aqara.info["account"] as? String, "me@example.com")
        XCTAssertNotNil(vault.read(), "the tokens are kept")

        let devices = try await aqara.devices()
        let byId = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        XCTAssertEqual(Set(byId.keys), ["lumi.bulb", "lumi.gang/4.1.85", "lumi.gang/4.2.85", "lumi.weather", "lumi.p3", "virtual.ir1"])
        XCTAssertEqual(byId["lumi.bulb"]?.room, "Bedroom")
        XCTAssertEqual(byId["lumi.bulb"]?.capabilities, ["brightness", "temp"])
        XCTAssertEqual(byId["lumi.gang/4.2.85"]?.name, "Fan")
        XCTAssertEqual(byId["lumi.weather"]?.kind, .sensor)
        XCTAssertEqual(byId["lumi.p3"]?.kind, .ac)
        XCTAssertEqual(byId["virtual.ir1"]?.range?.max, 30)
        XCTAssertEqual(byId["lumi.gang/4.1.85"]?.online, false)

        let readings = try await aqara.read(["lumi.bulb", "lumi.gang/4.2.85", "lumi.weather", "lumi.p3", "virtual.ir1"])
        XCTAssertEqual(readings["lumi.bulb"]?.light?["brightness"] as? Double, 0.6)
        XCTAssertEqual(readings["lumi.gang/4.2.85"]?.light?["on"] as? Bool, true)
        XCTAssertEqual(readings["lumi.weather"]?.temperature, 23.4)
        XCTAssertEqual(readings["lumi.p3"]?.ac?["target"] as? Double, 25)
        XCTAssertEqual(readings["lumi.p3"]?.ac?["roomTemp"] as? Double, 27.1)
        XCTAssertEqual(readings["virtual.ir1"]?.ac?["mode"] as? String, "dry")
        XCTAssertEqual(readings["virtual.ir1"]?.features?["swing"] as? Bool, true)

        try await aqara.send(kind: .light, id: "lumi.bulb", patch: ["brightness": 0.3], state: ["on": true, "brightness": 0.3])
        let write = try XCTUnwrap(FakeAqara.last(intent: "write.resource.device", list: true))
        XCTAssertEqual(write["subjectId"] as? String, "lumi.bulb")
        let pairs = (write["resources"] as? [[String: String]] ?? []).map { "\($0["resourceId"]!)=\($0["value"]!)" }
        XCTAssertEqual(pairs, ["4.1.85=1", "1.7.85=30"], "a lamp shown as on is switched on with its brightness")

        try await aqara.send(kind: .light, id: "lumi.gang/4.2.85", patch: ["on": false], state: ["on": false])
        XCTAssertEqual(FakeAqara.value("lumi.gang", "4.2.85"), "0")

        try await aqara.send(kind: .ac, id: "lumi.p3", patch: ["target": 22.0],
                             state: ["on": true, "mode": "cool", "target": 22.0, "fan": "auto", "swing": "off"])
        XCTAssertEqual(FakeAqara.value("lumi.p3", "8.0.2116"), "P0_M0_T22_S0_D1")

        try await aqara.send(kind: .ac, id: "virtual.ir1", patch: ["on": false], state: ["on": false, "mode": "cool"])
        XCTAssertEqual(FakeAqara.last(intent: "write.ir.click")?["acKey"] as? String, "P1")
    }

    func testRenewsAnExpiredTokenOnceAndSharesIt() async throws {
        let vault = MemorySecretStore()
        let aqara = AqaraService(vault: vault, protocols: [FakeAqara.self])
        try await aqara.signIn(credentials(), code: "123456")
        var renewed = 0
        aqara.onRenewed = { renewed += 1 }

        FakeAqara.expire()
        async let one = aqara.devices()
        async let two = aqara.read(["lumi.weather"])
        let (list, readings) = try await (one, two)
        XCTAssertFalse(list.isEmpty)
        XCTAssertEqual(readings["lumi.weather"]?.temperature, 23.4)
        XCTAssertEqual(FakeAqara.count(intent: "config.auth.refreshToken"), 1, "renewed once for both requests")
        XCTAssertEqual(renewed, 1)
        XCTAssertEqual(aqara.shareable?["accessToken"] as? String, "access-2")

        // A paired device takes the renewed tokens; a sign-in the server forgot asks for a new one.
        let phone = AqaraService(vault: MemorySecretStore(), protocols: [FakeAqara.self])
        phone.adopt(aqara.shareable)
        XCTAssertTrue(phone.isConnected)
        FakeAqara.forgetEverything()
        do {
            _ = try await phone.devices()
            XCTFail("a forgotten sign-in worked")
        } catch {
            XCTAssertTrue(error is AqaraService.SignInNeeded, "\(error)")
        }
        XCTAssertEqual(phone.info["expired"] as? Bool, true)
        phone.adopt(nil)
        XCTAssertFalse(phone.isConnected)
    }

    func testExplainsCommonRefusals() async throws {
        let aqara = AqaraService(vault: MemorySecretStore(), protocols: [FakeAqara.self])
        do {
            try await aqara.requestCode(.init(region: "sg", appId: "App1", keyId: "K.Key9", appKey: "wrong", account: "me@example.com"))
            XCTFail("a wrong App Key was taken")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("App ID, Key ID and App Key"), error.localizedDescription)
        }
        do {
            try await aqara.requestCode(credentials("ger"))
            XCTFail("an account in another region was found")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Europe"), error.localizedDescription)
        }
        let sent = FakeAqara.count(intent: "config.auth.getAuthCode")
        do {
            try await aqara.requestCode(.init(region: "sg", appId: "", keyId: "", appKey: "", account: "x"))
            XCTFail("empty keys were sent")
        } catch {
            XCTAssertEqual(FakeAqara.count(intent: "config.auth.getAuthCode"), sent, "nothing is sent without the keys")
        }
    }

    func testHubKnowsAqara() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hub = DeviceHub(directory: directory, secret: { _ in MemorySecretStore() })
        XCTAssertTrue(hub.services.contains { $0.id == "aqara" })
        XCTAssertTrue(DeviceHub.shareablePlatforms.contains("aqara"))
        XCTAssertEqual((hub.servicesInfo["aqara"] as? [String: Any])?["connected"] as? Bool, false)
    }
}

/// A pretend Aqara Open API: checks each request's signature like the real one, and keeps
/// a small home — a T1 bulb, a two-gang switch, a thermometer, an AC Partner P3, an infrared
/// AC learned by a hub, and the hub.
final class FakeAqara: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var values: [String: [String: String]] = [:]
    nonisolated(unsafe) private static var requests: [(intent: String, data: Any)] = []
    nonisolated(unsafe) private static var access = "access-1"
    nonisolated(unsafe) private static var refresh = "refresh-1"
    nonisolated(unsafe) private static var irKey = "P0_M4_T20_D0_L1"

    static func reset() {
        lock.withLock {
            values = [
                "lumi.bulb": ["4.1.85": "1", "1.7.85": "60", "1.9.85": "300", "8.0.2007": "200"],
                "lumi.gang": ["4.1.85": "0", "4.2.85": "1", "0.12.85": "0"],
                "lumi.weather": ["0.1.85": "2340", "0.2.85": "5512"],
                "lumi.p3": ["8.0.2116": "P0_M0_T25_S0_D1", "4.1.85": "1", "0.1.85": "2710"],
                "lumi.hub": ["8.0.2045": "1"],
            ]
            requests = []
            access = "access-1"
            refresh = "refresh-1"
            irKey = "P0_M4_T20_D0_L1"
        }
    }

    static func expire() { lock.withLock { access = "access-2" } }
    static func forgetEverything() { lock.withLock { access = "gone"; refresh = "gone" } }
    static func value(_ did: String, _ resource: String) -> String? { lock.withLock { values[did]?[resource] } }
    static func count(intent: String) -> Int { lock.withLock { requests.filter { $0.intent == intent }.count } }
    static func last(intent: String, list: Bool = false) -> [String: Any]? {
        lock.withLock {
            let data = requests.last { $0.intent == intent }?.data
            return list ? (data as? [[String: Any]])?.first : data as? [String: Any]
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix("aqara.com") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
            stream.close()
        }
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let answer = Self.answer(request, intent: json["intent"] as? String ?? "", data: json["data"] ?? [:])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func answer(_ request: URLRequest, intent: String, data: Any) -> [String: Any] {
        func fail(_ code: Int, _ message: String) -> [String: Any] { ["code": code, "message": message, "requestId": "r"] }
        func ok(_ result: Any) -> [String: Any] { ["code": 0, "message": "Success", "requestId": "r", "result": result] }
        let header = { (name: String) in request.value(forHTTPHeaderField: name) ?? "" }
        let token = header("Accesstoken")
        let expected = AqaraService.sign(accessToken: token, appId: "App1", keyId: "K.Key9", nonce: header("Nonce"),
                                         time: header("Time"), appKey: "SecretKEY")
        guard header("Appid") == "App1", header("Sign") == expected else { return fail(106, "Invalid sign") }
        let d = data as? [String: Any] ?? [:]
        return lock.withLock {
            requests.append((intent, data))
            if intent.hasPrefix("config.auth.") {
                guard request.url?.host == "open-sg.aqara.com" else { return fail(801, "Account not register") }
                switch intent {
                case "config.auth.getAuthCode": return ok(["authCode": ""])
                case "config.auth.getToken":
                    guard d["authCode"] as? String == "123456" else { return fail(2003, "AuthCode incorrect") }
                    return ok(["accessToken": access, "refreshToken": refresh, "expiresIn": "2592000", "openId": "o1"])
                default:
                    guard d["refreshToken"] as? String == refresh, refresh != "gone" else { return fail(2006, "RefreshToken incorrect") }
                    refresh = "refresh-2"
                    return ok(["accessToken": access, "refreshToken": refresh, "expiresIn": "2592000", "openId": "o1"])
                }
            }
            guard token == access else { return fail(108, "Token has expired") }
            switch intent {
            case "query.device.info":
                let device = { (did: String, model: String, name: String, state: Int, type: Int) -> [String: Any] in
                    ["did": did, "model": model, "deviceName": name, "positionId": "p1", "state": state, "modelType": type]
                }
                return ok(["totalCount": 6, "data": [
                    device("lumi.bulb", "lumi.light.acn014", "Bulb", 1, 3),
                    device("lumi.gang", "lumi.switch.b2nacn02", "Hall switch", 0, 3),
                    device("lumi.weather", "lumi.weather.v1", "Bedroom thermometer", 1, 3),
                    device("lumi.p3", "lumi.aircondition.acn05", "AC Partner", 1, 2),
                    device("virtual.ir1", "virtual.ir_local.ac", "Living room AC", 1, 3),
                    device("lumi.hub", "lumi.gateway.acn012", "Hub M3", 1, 1),
                ]])
            case "query.position.detail":
                return ok([["positionId": "p1", "positionName": "Bedroom"]])
            case "query.resource.name":
                return ok([["subjectId": "lumi.gang", "resourceId": "4.2.85", "name": "Fan"]])
            case "query.resource.value":
                var rows: [[String: Any]] = []
                for item in d["resources"] as? [[String: Any]] ?? [] {
                    let did = item["subjectId"] as? String ?? ""
                    let wanted = item["resourceIds"] as? [String] ?? []
                    for (id, value) in values[did] ?? [:] where wanted.isEmpty || wanted.contains(id) {
                        rows.append(["subjectId": did, "resourceId": id, "value": value, "timeStamp": 1])
                    }
                }
                return ok(rows)
            case "write.resource.device":
                for item in data as? [[String: Any]] ?? [] {
                    let did = item["subjectId"] as? String ?? ""
                    for r in item["resources"] as? [[String: Any]] ?? [] {
                        values[did, default: [:]][r["resourceId"] as? String ?? ""] = r["value"] as? String
                    }
                }
                return ok("")
            case "query.ir.acState": return ok(["acState": irKey])
            case "write.ir.click": irKey = d["acKey"] as? String ?? irKey; return ok("")
            default: return fail(306, "Request path not open")
            }
        }
    }
}
