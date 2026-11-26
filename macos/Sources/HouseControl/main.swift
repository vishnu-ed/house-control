import AppKit
import HouseCore
import HouseSmartLife

MainActor.assumeIsolated {
    // `--selftest-mapper`, `--selftest-infrared`, `--selftest-transport` and
    // `--diagnose <id>…` print their result and exit without starting the app (so does `--diagnose-aqara`).
    SelfTest.runIfRequested()

    // `--diagnose-aqara [region]`: what Aqara lists for the signed-in account, as JSON. Reads only.
    if CommandLine.arguments.contains("--diagnose-aqara") {
        let folder = ProcessInfo.processInfo.environment["HOUSE_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("HouseControl")
        let aqara = AqaraService(vault: FileSecretStore(url: folder.appendingPathComponent("aqara.json")))
        Task { @MainActor in
            let args = CommandLine.arguments
            let region = args.firstIndex(of: "--diagnose-aqara").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            let report = await aqara.diagnose(region: region)
            let data = (try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            print(String(data: data, encoding: .utf8) ?? "{}")
            exit(0)
        }
        RunLoop.main.run()
    }

    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    // Menu bar only: no Dock icon (HOUSE_DOCK=1 shows one, handy for UI automation).
    app.setActivationPolicy(ProcessInfo.processInfo.environment["HOUSE_DOCK"] != nil ? .regular : .accessory)
    app.run()
}
