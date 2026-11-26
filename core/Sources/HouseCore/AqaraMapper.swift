import Foundation

/// Aqara's devices in the panel's terms. The Aqara Open API names every value a device has by
/// a "resource id" (`4.1.85` is a switch channel, `0.1.85` a temperature in hundredths of a
/// degree) and sends all of them as strings. Which ids a device uses depends on its model, so
/// a model is matched by its family first and by the resources it actually reports after that.
///
/// The ids and encodings follow Aqara's own Home Assistant integration and its community
/// fork, which cover the lamps, switches, thermometers and AC controllers used here.
enum AqaraMapper {
    /// What one plan device is on an Aqara device: a lamp (or one channel of a switch),
    /// a thermometer, or an air conditioner behind one of Aqara's AC controllers.
    enum Profile: Equatable {
        case light(Light)
        case sensor
        /// AC Partner P3: one string resource, "P0_M1_T24_S0_D1".
        case partnerP3
        /// AC controllers and older AC Partners: one 32-bit "ac_state" in `resource`.
        case acState(resource: String, room: String?)
        /// Thermostats with one resource per setting (Thermostat Partner T1, Thermostat S3).
        case split(Split)
        /// An air conditioner learned by a hub's infrared blaster (M2, M3): `query.ir.acState`
        /// and `write.ir.click` instead of resources.
        case infrared

        var kind: DeviceKind {
            switch self {
            case .light: .light
            case .sensor: .sensor
            case .partnerP3, .acState, .split, .infrared: .ac
            }
        }
    }

    struct Light: Equatable {
        var on: String
        var brightness: String?
        /// White temperature in mired.
        var temp: String?
        /// Colour as CIE xy, x and y each 0…65535 in the high and low half of a 32-bit number.
        var color: String?

        var capabilities: [String] {
            [brightness.map { _ in "brightness" }, temp.map { _ in "temp" }, color.map { _ in "color" }].compactMap { $0 }
        }
        var resources: [String] { [on, brightness, temp, color].compactMap { $0 } }
    }

    struct Split: Equatable {
        var on: String
        var target: String
        var mode: String
        var fan: String?
        var room: String?
        /// Panel mode → the device's value.
        var modes: [String: String]
        /// Panel fan speed → the device's value.
        var fans: [String: String]

        var resources: [String] { [on, target, mode, fan, room].compactMap { $0 } }
    }

    /// One device the editor can link, on an Aqara device: `suffix` is the resource that tells
    /// a channel apart (a three-gang switch gives three), nil for the device as a whole.
    struct Target {
        var suffix: String?
        var name: String
        var profile: Profile
    }

    /// The device id the editor and the plan use: the Aqara device id, plus the channel's
    /// resource for a device that gives several ("lumi.158d00…/4.2.85").
    static func id(did: String, suffix: String?) -> String {
        suffix.map { "\(did)/\($0)" } ?? did
    }

    static func split(id: String) -> (did: String, suffix: String?) {
        guard let slash = id.lastIndex(of: "/") else { return (id, nil) }
        return (String(id[..<slash]), String(id[id.index(after: slash)...]))
    }

    // MARK: - Models

    /// Lamps whose resources differ from the usual `4.1.85` / `14.1.85` / `14.2.85` / `14.8.85`.
    private static let lightTables: [String: [Light]] = {
        let t1 = Light(on: "4.1.85", brightness: "1.7.85", temp: "1.9.85")
        var out: [String: [Light]] = [:]
        for m in ["lumi.light.cwac02", "lumi.light.acn014", "lumi.light.acn003", "lumi.light.acn015",
                  "lumi.dimmer.acn003", "lumi.dimmer.acn004", "lumi.dimmer.acn005"] { out[m] = [t1] }
        out["lumi.light.acn132"] = [Light(on: "4.1.85", brightness: "1.7.85", color: "14.8.85")]
        out["lumi.light.acn032"] = [t1, Light(on: "4.2.85", brightness: "1.8.85", temp: "1.10.85")]
        let rgb = Light(on: "4.1.85", brightness: "14.1.85", temp: "14.2.85", color: "14.8.85")
        out["lumi.light.rgbac1"] = [rgb]
        out["lumi.dimmer.rcbac1"] = [rgb]
        let dimOnly = Light(on: "4.1.85", brightness: "14.1.85")
        for m in ["lumi.light.cbacn1"] + (7...13).map({ String(format: "lumi.light.acn%03d", $0) }) { out[m] = [dimOnly] }
        return out
    }()

    private static let acStateModels: [String: (resource: String, room: String?)] = [
        "lumi.airrtc.tcpecn01": ("14.2.85", "3.2.85"),
        "lumi.airrtc.tcpecn02": ("14.2.85", "3.2.85"),
        "lumi.airrtc.tcpco2ecn01": ("14.2.85", "3.2.85"),
        "lumi.ctrl_hvac.es1": ("14.2.85", nil),
        "lumi.acpartner.v3": ("14.10.85", nil),
        "lumi.acpartner.aq1": ("14.10.85", nil),
        "lumi.acpartner.es1": ("14.10.85", nil),
    ]

    private static let fansAutoFirst = ["auto": "0", "low": "1", "medium": "2", "high": "3"]

    private static let splitModels: [String: Split] = [
        // Thermostat Partner T1
        "aqara.airrtc.acn02": Split(on: "4.1.85", target: "1.1.85", mode: "14.140.85", fan: "14.1.85", room: "0.1.85",
                                    modes: ["auto": "0", "cool": "1", "dry": "2", "fan": "3", "heat": "4"], fans: fansAutoFirst),
        // Thermostat S3
        "lumi.airrtc.pcacn2": Split(on: "4.21.85", target: "1.8.85", mode: "14.51.85", fan: "14.35.85", room: "0.1.85",
                                    modes: ["heat": "0", "cool": "1", "fan": "4"],
                                    fans: ["low": "0", "medium": "1", "high": "2", "auto": "3"]),
    ]

    static func isLightModel(_ model: String) -> Bool {
        model.contains(".light.") || model.contains(".dimmer.") || model.hasPrefix("lumi.light") || model.hasPrefix("lumi.dimmer")
    }

    static func isSwitchModel(_ model: String) -> Bool {
        [".switch.", ".plug", ".relay.", ".ctrl_ln", ".ctrl_neutral", ".ctrl_86plug", ".outlet."].contains(where: model.contains)
    }

    static func isInfraredAC(_ model: String) -> Bool {
        model.hasPrefix("virtual.") && model.hasSuffix(".ac")
    }

    /// What a device offers, from its model and the resources it reported (`values`,
    /// resource id → value). `names` are the names given to its channels in the Aqara app.
    static func targets(model: String, name: String, values: [String: String], names: [String: String] = [:]) -> [Target] {
        if model == "lumi.aircondition.acn05" { return [Target(name: name, profile: .partnerP3)] }
        if let ac = acStateModels[model] { return [Target(name: name, profile: .acState(resource: ac.resource, room: ac.room))] }
        if let split = splitModels[model] { return [Target(name: name, profile: .split(split))] }
        if model == "lumi.airrtc.vrfegl01" { return vrfUnits(name: name, values: values, names: names) }
        if isInfraredAC(model) { return [Target(name: name, profile: .infrared)] }

        if isLightModel(model) {
            let lights = lightTables[model] ?? [Light(
                on: "4.1.85",
                brightness: ["1.7.85", "14.1.85"].first { values[$0] != nil } ?? "14.1.85",
                temp: ["1.9.85", "14.2.85"].first { values[$0] != nil },
                color: values["14.8.85"] != nil ? "14.8.85" : nil)]
            if lights.count == 1 { return [Target(name: name, profile: .light(lights[0]))] }
            return lights.enumerated().map { i, light in
                Target(suffix: light.on, name: names[light.on] ?? "\(name) \(i + 1)", profile: .light(light))
            }
        }

        if isSwitchModel(model) {
            var channels = (1...4).map { "4.\($0).85" }.filter { values[$0] != nil }
            if channels.isEmpty { channels = ["4.1.85"] }
            if channels.count == 1 { return [Target(name: name, profile: .light(Light(on: channels[0])))] }
            return channels.enumerated().map { i, resource in
                Target(suffix: resource, name: names[resource] ?? "\(name) \(i + 1)", profile: .light(Light(on: resource)))
            }
        }

        if values["0.1.85"] != nil { return [Target(name: name, profile: .sensor)] }
        return []
    }

    /// The VRF AC controller runs a whole VRF system's indoor units: `13.1.85` says how many,
    /// and unit n has its own 32-bit ac_state in `14.n.85`. Each unit is an AC of its own.
    static func vrfUnits(name: String, values: [String: String], names: [String: String]) -> [Target] {
        var count = values["13.1.85"].flatMap(Int.init) ?? 0
        if count <= 0 { count = (1...64).filter { values["14.\($0).85"] != nil }.max() ?? 0 }
        return (1...max(1, min(count, 64))).map { n in
            let resource = "14.\(n).85"
            return Target(suffix: resource, name: names[resource] ?? "\(name) \(n)", profile: .acState(resource: resource, room: nil))
        }
    }

    /// The resources to read for a profile.
    static func resources(_ profile: Profile) -> [String] {
        switch profile {
        case .light(let light): light.resources
        case .sensor: ["0.1.85"]
        case .partnerP3: ["8.0.2116", "0.1.85"]
        case .acState(let resource, let room): [resource, room].compactMap { $0 }
        case .split(let split): split.resources
        case .infrared: []
        }
    }

    // MARK: - Lamps

    static func lightState(_ light: Light, values v: [String: String], whiteMode: Bool?) -> [String: Any] {
        var out: [String: Any] = [:]
        if let on = v[light.on].flatMap(Int.init) { out["on"] = on != 0 }
        if let id = light.brightness, let b = v[id].flatMap(Double.init) { out["brightness"] = max(0.05, min(1, b / 100)) }
        let mired = light.temp.flatMap { v[$0] }.flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil }
        let xy = light.color.flatMap { v[$0] }.flatMap(UInt64.init).flatMap { $0 > 0 ? $0 : nil }
        let white = whiteMode ?? (mired != nil || xy == nil)
        if white, let mired {
            out["temp"] = max(2200, min(6500, ColorMath.kelvin(mired: mired).rounded()))
            out["color"] = NSNull()
        } else if let xy {
            out["color"] = ColorMath.hex(x: Double((xy >> 16) & 0xFFFF) / 65535, y: Double(xy & 0xFFFF) / 65535)
        }
        return out
    }

    /// The resource writes for a change to a lamp, in order.
    static func lightWrites(_ light: Light, patch: [String: Any]) -> [(String, String)] {
        var out: [(String, String)] = []
        if let on = patch["on"] as? Bool { out.append((light.on, on ? "1" : "0")) }
        if let id = light.brightness, let b = patch["brightness"] as? Double {
            out.append((id, String(Int(max(1, min(100, (b * 100).rounded()))))))
        }
        if let id = light.temp, let k = patch["temp"] as? Double {
            out.append((id, String(Int(max(153, min(370, ColorMath.mired(kelvin: k).rounded()))))))
        }
        if let id = light.color, let hex = patch["color"] as? String, let (x, y) = ColorMath.xy(hex) {
            let packed = (UInt64((x * 65535).rounded()) & 0xFFFF) << 16 | (UInt64((y * 65535).rounded()) & 0xFFFF)
            out.append((id, String(packed)))
        }
        return out
    }

    // MARK: - Thermometers

    /// Aqara reports temperatures in hundredths of a degree Celsius.
    static func celsius(_ value: String?) -> Double? {
        guard let raw = value.flatMap(Double.init) else { return nil }
        return (raw / 10).rounded() / 10
    }

    // MARK: - Air conditioners

    /// The modes, fan speeds and swing of an AC that names them like the P3 and infrared
    /// remotes do: mode 0 cool, 1 heat, 2 auto, 3 fan, 4 dry; fan 0 auto … 3 high.
    static let remoteModes = ["cool": "0", "heat": "1", "auto": "2", "fan": "3", "dry": "4"]
    static let remoteFans = fansAutoFirst
    /// The 32-bit ac_state: mode 0 heat, 1 cool, 2 auto, 3 dry, 4 fan; fan 0 low … 3 auto.
    static let stateModes = ["heat": 0, "cool": 1, "auto": 2, "dry": 3, "fan": 4]
    static let stateFans = ["low": 0, "medium": 1, "high": 2, "auto": 3]

    static let range = (min: 16.0, max: 30.0)

    static func features(_ profile: Profile) -> [String: Any] {
        let order = ["cool", "heat", "dry", "fan", "auto"]
        switch profile {
        case .partnerP3, .infrared:
            return ["modes": order.filter { remoteModes[$0] != nil }, "fans": FanNames.order.filter { remoteFans[$0] != nil },
                    "swing": true, "sleep": false, "eco": false]
        case .acState:
            return ["modes": order.filter { stateModes[$0] != nil }, "fans": FanNames.order.filter { stateFans[$0] != nil },
                    "swing": true, "sleep": false, "eco": false]
        case .split(let split):
            return ["modes": order.filter { split.modes[$0] != nil },
                    "fans": split.fan == nil ? [] : FanNames.order.filter { split.fans[$0] != nil },
                    "swing": false, "sleep": false, "eco": false]
        default:
            return [:]
        }
    }

    /// "P0_M1_T24_S0_D1" (P3) or "P0_M1_T24_D1_L0" (infrared) → letter → number.
    static func parseKey(_ value: String) -> [Character: Int] {
        var out: [Character: Int] = [:]
        for part in value.split(separator: "_") {
            guard let letter = part.first, letter.isLetter, let n = Int(part.dropFirst()) else { continue }
            out[letter] = n
        }
        return out
    }

    /// A P3 or infrared AC's key. `fanLetter` is "S" on the P3 and "L" for infrared;
    /// for both, P is 0 when on and D is 0 while swinging.
    static func remoteState(_ value: String?, fanLetter: Character) -> [String: Any] {
        guard let value, !value.isEmpty else { return [:] }
        let key = parseKey(value)
        var out: [String: Any] = [:]
        if let p = key["P"] { out["on"] = p == 0 }
        if let m = key["M"], let mode = remoteModes.first(where: { $0.value == String(m) })?.key { out["mode"] = mode }
        if let t = key["T"], t > 0 { out["target"] = Double(t) }
        if let f = key[fanLetter], let fan = remoteFans.first(where: { $0.value == String(f) })?.key { out["fan"] = fan }
        if let d = key["D"] { out["swing"] = d == 0 ? "swing" : "off" }
        return out
    }

    /// The key that sets a P3 or infrared AC to the panel's whole new state.
    static func remoteKey(state: [String: Any], fanLetter: Character) -> String {
        let on = state["on"] as? Bool ?? true
        if !on, fanLetter == "L" { return "P1" } // an infrared remote's power-off key
        let mode = remoteModes[state["mode"] as? String ?? "cool"] ?? "0"
        let target = Int((state["target"] as? Double ?? 24).rounded().clamped(range.min, range.max))
        let fan = remoteFans[state["fan"] as? String ?? "auto"] ?? "0"
        let swing = state["swing"] as? String == "swing" ? 0 : 1
        if fanLetter == "L" { return "P0_M\(mode)_T\(target)_D\(swing)_L\(fan)" }
        return "P\(on ? 0 : 1)_M\(mode)_T\(target)_S\(fan)_D\(swing)"
    }

    struct ACState: Equatable {
        var power: UInt32, mode: UInt32, fan: UInt32, direction: UInt32, swing: UInt32, temp: UInt32, rest: UInt32

        /// Most significant first: power 4 bits, mode 4, fan 4, wind direction 2, swing 2, temperature 8, the rest 8.
        init(_ value: UInt32) {
            power = value >> 28 & 0xF
            mode = value >> 24 & 0xF
            fan = value >> 20 & 0xF
            direction = value >> 18 & 0x3
            swing = value >> 16 & 0x3
            temp = value >> 8 & 0xFF
            rest = value & 0xFF
        }

        var value: UInt32 {
            power << 28 | mode << 24 | fan << 20 | direction << 18 | swing << 16 | temp << 8 | rest
        }
    }

    static func acStateReading(_ raw: String?) -> [String: Any] {
        guard let raw, let value = UInt32(raw) else { return [:] }
        let s = ACState(value)
        var out: [String: Any] = ["on": s.power == 1]
        if let mode = stateModes.first(where: { UInt32($0.value) == s.mode })?.key { out["mode"] = mode }
        if let fan = stateFans.first(where: { UInt32($0.value) == s.fan })?.key { out["fan"] = fan }
        if s.swing <= 1 { out["swing"] = s.swing == 0 ? "swing" : "off" }
        if s.temp > 0, s.temp < 0xF0 { out["target"] = Double(s.temp) }
        return out
    }

    /// The new ac_state for the panel's whole new state, keeping the wind direction and the
    /// trailing bits the controller reported (`current`).
    static func acStateValue(state: [String: Any], current: String?) -> String {
        var s = ACState(current.flatMap(UInt32.init) ?? 0x0100_1801) // on, cool, low, swing off, 24 °C
        s.power = (state["on"] as? Bool ?? true) ? 1 : 0
        if let mode = stateModes[state["mode"] as? String ?? ""] { s.mode = UInt32(mode) }
        if let fan = stateFans[state["fan"] as? String ?? ""] { s.fan = UInt32(fan) }
        if let swing = state["swing"] as? String { s.swing = swing == "swing" ? 0 : 1 }
        if let t = state["target"] as? Double { s.temp = UInt32(t.rounded().clamped(range.min, range.max)) }
        if s.direction == 3 { s.direction = 0 } // "invalid": send a real direction
        return String(s.value)
    }

    static func splitReading(_ split: Split, values v: [String: String]) -> [String: Any] {
        var out: [String: Any] = [:]
        if let on = v[split.on].flatMap(Int.init) { out["on"] = on != 0 }
        if let mode = v[split.mode], let panel = split.modes.first(where: { $0.value == mode })?.key { out["mode"] = panel }
        if let target = celsius(v[split.target]) { out["target"] = target.rounded() }
        if let id = split.fan, let fan = v[id], let panel = split.fans.first(where: { $0.value == fan })?.key { out["fan"] = panel }
        return out
    }

    static func splitWrites(_ split: Split, patch: [String: Any]) -> [(String, String)] {
        if patch["on"] as? Bool == false { return [(split.on, "0")] }
        var out: [(String, String)] = []
        if let mode = patch["mode"] as? String, let value = split.modes[mode] { out.append((split.mode, value)) }
        if let t = patch["target"] as? Double {
            out.append((split.target, String(Int(t.clamped(range.min, range.max) * 100))))
        }
        if let id = split.fan, let fan = patch["fan"] as? String, let value = split.fans[fan] { out.append((id, value)) }
        if patch["on"] as? Bool == true { out.append((split.on, "1")) }
        return out
    }
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.max(lo, Swift.min(hi, self)) }
}
