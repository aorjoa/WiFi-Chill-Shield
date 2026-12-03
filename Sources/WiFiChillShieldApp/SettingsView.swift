import SwiftUI
import WiFiChillShieldCore

/// In-popover Settings view for configuring AIS WiFi and True WiFi auto-sign-in.
struct SettingsView: View {
    @ObservedObject var autoLoginStore: CaptiveAutoLoginStore
    let onBack: () -> Void

    @State private var aisEnabled: Bool = false
    @State private var aisUsername: String = ""
    @State private var aisPassword: String = ""
    @State private var showAISPassword: Bool = false

    @State private var trueEnabled: Bool = false
    @State private var trueUsername: String = ""
    @State private var truePassword: String = ""
    @State private var showTruePassword: Bool = false

    @State private var saveError: String?
    @State private var didSaveRecently: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top bar with Back button
            HStack(spacing: 8) {
                Button {
                    onBack()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Back")
                            .font(.subheadline.weight(.medium))
                    }
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)

                Spacer()

                Text("Auto Sign-In")
                    .font(.headline)

                Spacer()

                // Balance spacing against the Back button
                Color.clear
                    .frame(width: 44, height: 1)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    providerCard(
                        provider: .aisWiFi,
                        isEnabled: $aisEnabled,
                        username: $aisUsername,
                        password: $aisPassword,
                        showPassword: $showAISPassword,
                        accent: Color(red: 0.48, green: 0.80, blue: 0.16)
                    )

                    providerCard(
                        provider: .trueWiFi,
                        isEnabled: $trueEnabled,
                        username: $trueUsername,
                        password: $truePassword,
                        showPassword: $showTruePassword,
                        accent: Color(red: 0.92, green: 0.22, blue: 0.24)
                    )
                }
            }
            .frame(maxHeight: 330)

            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                    Text("Saved in macOS Keychain")
                        .font(.caption2)
                }
                .foregroundColor(.secondary)

                Spacer()

                if didSaveRecently {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.green)
                }

                Button("Save") {
                    saveAll()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 310)
        .onAppear {
            loadFromStore()
        }
    }

    // MARK: - Provider Card

    @ViewBuilder
    private func providerCard(
        provider: CaptiveProvider,
        isEnabled: Binding<Bool>,
        username: Binding<String>,
        password: Binding<String>,
        showPassword: Binding<Bool>,
        accent: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle()
                    .fill(accent)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(provider.displayName)
                        .font(.subheadline.weight(.semibold))
                    Text(provider.ssidHint)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                TextField(provider.usernamePlaceholder, text: username)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)

                HStack(spacing: 4) {
                    Group {
                        if showPassword.wrappedValue {
                            TextField("Password", text: password)
                        } else {
                            SecureField("Password", text: password)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)

                    Button {
                        showPassword.wrappedValue.toggle()
                    } label: {
                        Image(systemName: showPassword.wrappedValue ? "eye.slash" : "eye")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(showPassword.wrappedValue ? "Hide password" : "Show password")
                }
            }

            HStack {
                Text(provider.credentialHelpText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !username.wrappedValue.isEmpty || !password.wrappedValue.isEmpty {
                    Button("Clear") {
                        clearProvider(provider)
                    }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
    }

    // MARK: - Persistence

    private func loadFromStore() {
        autoLoginStore.reload()

        let ais = autoLoginStore.setting(for: .aisWiFi)
        aisEnabled = ais.isEnabled
        aisUsername = ais.username
        aisPassword = autoLoginStore.password(for: .aisWiFi)

        let trueCfg = autoLoginStore.setting(for: .trueWiFi)
        trueEnabled = trueCfg.isEnabled
        trueUsername = trueCfg.username
        truePassword = autoLoginStore.password(for: .trueWiFi)
    }

    private func saveAll() {
        saveError = nil
        do {
            try autoLoginStore.save(
                provider: .aisWiFi,
                isEnabled: aisEnabled,
                username: aisUsername,
                password: aisPassword
            )
            try autoLoginStore.save(
                provider: .trueWiFi,
                isEnabled: trueEnabled,
                username: trueUsername,
                password: truePassword
            )
            didSaveRecently = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                didSaveRecently = false
            }
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func clearProvider(_ provider: CaptiveProvider) {
        autoLoginStore.clear(provider: provider)
        switch provider {
        case .aisWiFi:
            aisEnabled = false
            aisUsername = ""
            aisPassword = ""
        case .trueWiFi:
            trueEnabled = false
            trueUsername = ""
            truePassword = ""
        }
    }
}
