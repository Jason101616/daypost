// Account sign-in sheets, laid out after OpenMinis's sign-in sheets
// (KimiDeviceLoginSheet, CopilotDeviceLoginSheet and the browser sign-ins,
// https://github.com/OpenMinis/OpenMinis, GPL-3.0), written for Daypost. Each
// vendor's sign-in exists only when the build's Config/AIVendors.xcconfig
// turns it on with a client ID that vendor issued to Daypost; nothing here
// presents itself as another company's app.
import AuthenticationServices
import LocalJournalCore
import SwiftUI

enum DiaryAIVendorSignIns {
    static var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }

    static func configuration(_ vendor: DiaryAIVendorSignIn) -> DiaryAIVendorSignIn.Configuration? {
        vendor.configuration(in: info)
    }

    static let tokens = DiaryAISetupChecker.isScripted ? DiaryAIVendorTokenStore.inMemory() : DiaryAIVendorTokenStore()
}

struct DiaryAIVendorSignInView: View {
    var vendor: DiaryAIVendorSignIn
    var configuration: DiaryAIVendorSignIn.Configuration
    /// Called when the sheet closes, with whether the sign-in finished.
    var onFinish: (Bool) -> Void

    private enum Phase: Equatable {
        case starting
        case browser
        case awaitingCode(DiaryAIVendorOAuth.DeviceCode)
        case done
        case failed(String)
    }

    @Environment(\.webAuthenticationSession) private var webAuthentication
    @Environment(\.openURL) private var openURL
    @State private var phase = Phase.starting
    @State private var copied = false
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                switch phase {
                case .starting, .browser:
                    ProgressView()
                    Text(phase == .browser ? "Finish signing in in the browser…" : "Contacting \(vendor.displayName)…")
                        .foregroundStyle(.secondary)
                case let .awaitingCode(code):
                    awaiting(code)
                case .done:
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 44)).foregroundStyle(DiaryAIColors.good)
                    Text("Signed in to \(vendor.displayName)").font(.headline)
                        .accessibilityIdentifier("ai-signin-done")
                case let .failed(message):
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(DiaryAIColors.bad)
                    Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        .accessibilityIdentifier("ai-signin-error")
                    Button("Try Again") { attempt += 1 }.buttonStyle(.borderedProminent)
                }
                Spacer()
                Text("The sign-in happens on \(vendor.displayName)'s own page. Daypost keeps the sign-in on this device only.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .navigationTitle(vendor.displayName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(phase == .done ? "Done" : "Cancel") { onFinish(phase == .done) }
                        .accessibilityIdentifier("ai-signin-close")
                }
            }
        }
        .task(id: attempt) { await run() }
    }

    private func awaiting(_ code: DiaryAIVendorOAuth.DeviceCode) -> some View {
        VStack(spacing: 14) {
            Text("Enter this code on \(vendor.displayName)'s page:").foregroundStyle(.secondary)
            Text(code.userCode)
                .font(.system(.largeTitle, design: .monospaced).weight(.bold))
                .textSelection(.enabled)
                .accessibilityIdentifier("ai-signin-code")
            HStack {
                Button(copied ? "Copied" : "Copy Code") {
                    copy(code.userCode)
                    copied = true
                }
                .buttonStyle(.bordered)
                Button("Open Page") { openURL(code.verificationURL) }
                    .buttonStyle(.borderedProminent)
            }
            ProgressView().padding(.top, 6)
        }
    }

    private func run() async {
        phase = .starting
        copied = false
        let oauth = DiaryAIVendorOAuth(configuration)
        do {
            let token: DiaryAIVendorToken
            switch configuration.flow {
            case .browser:
                let browser = try oauth.startBrowser()
                guard let scheme = URL(string: configuration.redirectURI)?.scheme else { throw DiaryAIVendorOAuth.Failure.unreadable }
                phase = .browser
                let callback = try await webAuthentication.authenticate(
                    using: browser.url, callbackURLScheme: scheme, preferredBrowserSession: .ephemeral
                )
                token = try await oauth.exchange(code: oauth.code(from: callback, for: browser), for: browser)
            case .deviceCode:
                let code = try await oauth.startDevice()
                phase = .awaitingCode(code)
                token = try await Self.poll(oauth, code)
            }
            try DiaryAIVendorSignIns.tokens.save(token, for: vendor)
            phase = .done
        } catch is CancellationError {
            return
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            onFinish(false)
        } catch {
            phase = .failed(message(error))
        }
    }

    /// Asks at the vendor's pace until the person has signed in.
    private static func poll(_ oauth: DiaryAIVendorOAuth, _ code: DiaryAIVendorOAuth.DeviceCode) async throws -> DiaryAIVendorToken {
        var wait = code.interval
        while true {
            try await Task.sleep(for: .seconds(wait))
            switch try await oauth.poll(code) {
            case .waiting: continue
            case let .slowDown(seconds): wait = seconds
            case let .done(token): return token
            }
        }
    }

    private func message(_ error: Error) -> String {
        switch error as? DiaryAIVendorOAuth.Failure {
        case .denied?: "\(vendor.displayName) did not allow the sign-in."
        case .expired?: "The code ran out. Try again."
        case .wrongCallback?: "The sign-in came back to the wrong place. Try again."
        case .network?: "No connection to \(vendor.displayName)."
        default: "\(vendor.displayName) didn't finish the sign-in."
        }
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
