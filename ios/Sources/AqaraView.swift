import HouseCore
import SwiftUI

/// Settings → Aqara: the keys of the owner's project on developer.aqara.com, then a sign-in
/// with the code Aqara sends to the account. Shared with the paired computer like Home Assistant.
struct AqaraView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.insideEditor) private var insideEditor
    @State private var region = "sg"
    @State private var appId = ""
    @State private var keyId = ""
    @State private var appKey = ""
    @State private var account = ""
    @State private var code = ""
    @State private var sent = false
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmDisconnect = false
    @FocusState private var focus: Field?

    private enum Field { case appId, keyId, appKey, account, code }

    private var connectedAccount: String? { model.aqaraExpired ? nil : model.aqaraAccount }

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                if let account = connectedAccount {
                    connected(account)
                } else {
                    if model.aqaraExpired {
                        ProblemLabel(text: String(localized: "Aqara ended the sign-in. Ask for a new code and sign in again to keep controlling its devices."))
                    }
                    project
                    signIn
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .readableWidth()
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: connectedAccount)
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: sent)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle("Aqara")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .task {
            guard model.aqaraExpired else { return }
            account = model.aqaraInfo["account"] as? String ?? ""
            region = model.aqaraInfo["region"] as? String ?? region
        }
    }

    // MARK: - Not connected

    private var project: some View {
        VStack(spacing: 10) {
            SectionTitle("Your Aqara developer project")
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Sign in at **developer.aqara.com** with your Aqara account, create a project (free), then copy its App ID, Key ID and App Key here.")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Region", comment: "Aqara: label of the picker for the data centre of the Aqara account")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted)
                        Picker(selection: $region) {
                            ForEach(AqaraService.regions, id: \.id) { r in Text(Self.regionName(r.id)).tag(r.id) }
                        } label: { EmptyView() }
                        .pickerStyle(.menu)
                        .tint(Theme.text)
                    }
                    InputField(title: "App ID", text: $appId, prompt: "", focused: focus == .appId) {
                        TextField("", text: $appId)
                            .focused($focus, equals: .appId)
                            .submitLabel(.next)
                            .onSubmit { focus = .keyId }
                    }
                    InputField(title: "Key ID", text: $keyId, prompt: "K.…", focused: focus == .keyId) {
                        TextField("", text: $keyId)
                            .focused($focus, equals: .keyId)
                            .submitLabel(.next)
                            .onSubmit { focus = .appKey }
                    }
                    InputField(title: "App Key", text: $appKey, prompt: "", focused: focus == .appKey) {
                        SecureField("", text: $appKey)
                            .focused($focus, equals: .appKey)
                            .submitLabel(.next)
                            .onSubmit { focus = .account }
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
        }
    }

    private var signIn: some View {
        VStack(spacing: 10) {
            SectionTitle("Sign in")
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    InputField(title: String(localized: "Aqara account", comment: "Aqara: label of the account field"), text: $account,
                               prompt: String(localized: "Email or phone number", comment: "Aqara: placeholder of the account field"),
                               focused: focus == .account) {
                        TextField("", text: $account)
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                            .focused($focus, equals: .account)
                            .submitLabel(.send)
                            .onSubmit(sendCode)
                    }
                    if sent {
                        InputField(title: String(localized: "Code", comment: "Aqara: label of the field for the code Aqara sent"), text: $code,
                                   prompt: "123456", focused: focus == .code) {
                            TextField("", text: $code)
                                .keyboardType(.numberPad)
                                .textContentType(.oneTimeCode)
                                .focused($focus, equals: .code)
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
            if let problem {
                ProblemLabel(text: problem)
            }
            if sent {
                Button(action: connect) {
                    if busy { ProgressView().tint(.white) } else { Text("Sign in", comment: "Aqara: button that signs in with the code") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(busy || code.filter(\.isNumber).count < 4)
                .padding(.top, 4)
                Button(action: sendCode) { Text("Send a new code", comment: "Aqara: button") }
                    .buttonStyle(SecondaryButtonStyle(tint: Theme.accent))
                    .disabled(!ready)
            } else {
                Button(action: sendCode) {
                    if busy { ProgressView().tint(.white) } else { Text("Send code", comment: "Aqara: button that asks Aqara for a sign-in code") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!ready)
                .padding(.top, 4)
            }
            Footnote(text: Device.isPad
                ? String(localized: "Choose the region your Aqara app uses. The keys and the sign-in stay on this iPad, in the Keychain, and go to the computer you paired, over your encrypted link. Changes made in the Aqara app show up within 12 seconds.")
                : String(localized: "Choose the region your Aqara app uses. The keys and the sign-in stay on this iPhone, in the Keychain, and go to the computer you paired, over your encrypted link. Changes made in the Aqara app show up within 12 seconds."))
        }
    }

    private var credentials: AqaraService.Credentials {
        .init(region: region, appId: appId, keyId: keyId, appKey: appKey, account: account)
    }

    private var ready: Bool {
        let c = credentials
        return !busy && !c.appId.isEmpty && !c.keyId.isEmpty && !c.appKey.isEmpty && !c.account.isEmpty
    }

    private func sendCode() {
        guard ready else { return }
        focus = nil
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await model.requestAqaraCode(credentials)
                sent = true
                code = ""
                focus = .code
            } catch {
                problem = error.localizedDescription
                Haptics.shared.play("error")
            }
        }
    }

    private func connect() {
        focus = nil
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await model.connectAqara(credentials, code: code)
                appKey = ""
                code = ""
                sent = false
            } catch {
                problem = error.localizedDescription
                Haptics.shared.play("error")
            }
        }
    }

    static func regionName(_ id: String) -> String {
        switch id {
        case "sg": String(localized: "Singapore (Asia, India, Oceania)", comment: "Aqara region")
        case "usa": String(localized: "United States (the Americas)", comment: "Aqara region")
        case "ger": String(localized: "Europe", comment: "Aqara region")
        case "cn": String(localized: "China mainland", comment: "Aqara region")
        case "kr": String(localized: "Korea", comment: "Aqara region")
        case "ru": String(localized: "Russia", comment: "Aqara region")
        default: id
        }
    }

    // MARK: - Connected

    private func connected(_ account: String) -> some View {
        VStack(spacing: 10) {
            SectionTitle("Account")
            Card {
                HStack(spacing: 14) {
                    IconBadge(symbol: ConnectionLook.symbol("aqara"), tint: ConnectionLook.aqara)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(account).font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                        HStack(spacing: 7) {
                            StatusDot(color: Theme.green)
                            Text(Self.regionName(model.aqaraInfo["region"] as? String ?? ""))
                                .font(.system(size: 13.5)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 70)
            }
            if !insideEditor {
                NavigationLink(value: SettingsRoute.devices) {
                    Label("Link devices to your plan", systemImage: "link")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 6)
            }
            Button { confirmDisconnect = true } label: { Text("Disconnect") }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.red))
                .confirmationDialog("Disconnect Aqara?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) { model.disconnect(service: "aqara") }
                } message: {
                    Text("Its devices go back to being simulated, here and on your paired computer.")
                }
            Footnote(text: Device.isPad
                ? String(localized: "Connected on this iPad or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server")
                : String(localized: "Connected on this iPhone or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server"))
        }
        .transition(.opacity)
    }
}
