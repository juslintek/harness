import SwiftUI

public struct PairEnrollView: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var origin = ""
    @State private var enrolling = false
    @State private var email = ""
    @State private var name = ""
    @State private var recoveryCodes: [String] = []
    @State private var enrollmentSessionError: String?
    @State private var pairCode: String = ""
    @State private var isScanning = false
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                if recoveryCodes.isEmpty {
                    connectionForm
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Save your recovery codes").font(.title2.bold())
                        Text("Store these single-use codes in a safe place. You won’t see them again.")
                        Text(recoveryCodes.joined(separator: "\n"))
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .privacySensitive()
                        if let failure = enrollmentSessionError ?? store.errorMessage {
                            Text(failure).foregroundStyle(StudioNorthTheme.danger)
                        }
                        ActionPill(title: "I saved my codes") {
                            if enrollmentSessionError != nil || store.instances.isEmpty {
                                enrollmentSessionError = nil
                                recoveryCodes = []
                                pairCode = ""
                                enrolling = false
                            } else {
                                dismiss()
                            }
                        }
                    }
                    .padding(20)
                }
            }
            .background(StudioNorthTheme.surface)
            .navigationTitle(recoveryCodes.isEmpty ? "Pair Device" : "Recovery Codes")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSubmitting || !recoveryCodes.isEmpty)
            .sheet(isPresented: $isScanning) {
                QRScannerSheet { parseScannedUri($0) }
            }
            .onChange(of: store.pendingDeepLink, initial: true) { _, link in
                guard let link, case .pair = DeepLinkRouter.parse(link)?.target else { return }
                parseScannedUri(link.absoluteString)
                store.pendingDeepLink = nil
            }
            .onAppear {
                let environment = ProcessInfo.processInfo.environment
                if origin.isEmpty, let testOrigin = environment["HARNESS_TEST_ORIGIN"] {
                    origin = testOrigin
                    let testCode = environment["HARNESS_TEST_PAIR_CODE"] ?? ""
                    pairCode = testCode.isEmpty ? environment["HARNESS_TEST_ENROLL_CODE"] ?? "" : testCode
                }
            }
        }
    }

    private var connectionForm: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text("Connect Harness")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(StudioNorthTheme.ink)

                Text("Use the server address your phone can reach. Scan the QR code or paste the code from your Harness account.")
                    .font(.subheadline)
                    .foregroundStyle(StudioNorthTheme.inkMuted)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 16)

            RaisedCard {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Instance Origin")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioNorthTheme.inkMuted)

                        TextField("https://harness.example.com", text: $origin)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("pair.origin")
                    }

                    Picker("Connection method", selection: $enrolling) {
                        Text("Pair").tag(false)
                        Text("Enroll").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if enrolling {
                        TextField("Name", text: $name)
                            .textContentType(.name)
                            .textFieldStyle(.roundedBorder)
                        TextField("Email", text: $email)
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(enrolling ? "Enrollment Code" : "Pairing Code")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioNorthTheme.inkMuted)

                        TextField(enrolling ? "Paste enrollment code" : "Paste pairing code", text: $pairCode)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("pair.code")
                    }

                    HairlineDivider()

                    HStack {
                        SecondaryLinkButton(title: "Scan QR", icon: "qrcode") {
                            isScanning = true
                        }
                        .accessibilityIdentifier("pair.scanQR")
                        .disabled(enrolling)

                        Spacer()

                        if isSubmitting {
                            ProgressView()
                        } else {
                            ActionPill(title: enrolling ? "Enroll Device" : "Pair Device") {
                                submitPairing()
                            }
                            .accessibilityIdentifier("pair.submit")
                        }
                    }
                }
            }

            CloudflareSignInSection(
                origin: $origin,
                errorMessage: $errorMessage,
                store: store,
                onSuccess: { dismiss() }
            )

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(StudioNorthTheme.danger)
                    .padding(.horizontal)
                    .accessibilityIdentifier("pair.error")
            }

            Spacer()
        }
        .padding(20)
        .disabled(isSubmitting)
    }

    private func parseScannedUri(_ uri: String) {
        guard let url = URL(string: uri),
              case .pair(let address?, let code?) = DeepLinkRouter.parse(url)?.target,
              let validated = HarnessAPIClient.validatedOrigin(address) else {
            errorMessage = "Use a Harness pairing link that includes the server address and code."
            return
        }
        errorMessage = nil
        origin = validated
        pairCode = code
        enrolling = false
    }

    private func submitPairing() {
        let code = pairCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = HarnessAPIClient.validatedOrigin(origin), !code.isEmpty else {
            errorMessage = "Enter the server address including https:// or http:// and the code."
            return
        }
        if enrolling && (cleanName.isEmpty || cleanEmail.isEmpty || !code.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })) {
            errorMessage = "Enter your name, email and enrollment code."
            return
        }

        isSubmitting = true
        errorMessage = nil

        Task {
            do {
                if enrolling {
                    let enrollment = try await store.enroll(origin: address, code: code, email: cleanEmail, name: cleanName)
                    recoveryCodes = enrollment.recoveryCodes
                    enrollmentSessionError = enrollment.sessionError
                    if recoveryCodes.isEmpty {
                        if let enrollmentSessionError {
                            errorMessage = enrollmentSessionError
                        } else {
                            dismiss()
                        }
                    }
                } else {
                    try await store.pair(origin: address, code: code)
                    dismiss()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}

private struct CloudflareSignInSection: View {
    @Binding var origin: String
    @Binding var errorMessage: String?
    let store: AppSessionStore
    let onSuccess: () -> Void

    @State private var expanded = false
    @State private var assertion = ""
    @State private var busy = false

    var body: some View {
        DisclosureGroup("Sign in with Cloudflare Access", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                SecureField("Cloudflare Access JWT (CF_Authorization)", text: $assertion)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("cloudflare.assertion")

                Button {
                    submit()
                } label: {
                    if busy {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else {
                        Text("Verify Cloudflare SSO")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(busy || origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || assertion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("cloudflare.submit")
            }
            .padding(.top, 8)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func submit() {
        guard let cleanOrigin = HarnessAPIClient.validatedOrigin(origin) else {
            errorMessage = "Enter the server address including https:// or http://."
            return
        }
        let cleanAssertion = assertion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOrigin.isEmpty, !cleanAssertion.isEmpty else { return }
        busy = true
        errorMessage = nil
        Task {
            do {
                try await store.signInWithCloudflare(origin: cleanOrigin, assertion: cleanAssertion)
                onSuccess()
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
        }
    }
}
