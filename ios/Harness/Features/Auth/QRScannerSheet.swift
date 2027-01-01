import SwiftUI
import AVFoundation
import VisionKit

public struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let onCodeScanned: (String) -> Void
    @State private var manualInput = ""
    @State private var cameraReady = false
    @State private var cameraUnavailable = false

    public init(onCodeScanned: @escaping (String) -> Void) {
        self.onCodeScanned = onCodeScanned
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("Scan Pair QR Code")
                    .font(.headline)
                    .foregroundStyle(StudioNorthTheme.ink)

                Group {
                    if cameraReady {
                        PairingCamera(onScan: { uri in
                            onCodeScanned(uri)
                            dismiss()
                        }, onFailure: {
                            cameraReady = false
                            cameraUnavailable = true
                        })
                    } else if cameraUnavailable {
                        Text("Camera unavailable. Allow camera access in Settings or paste the pairing link below.")
                            .foregroundStyle(StudioNorthTheme.inkMuted)
                    } else {
                        ProgressView()
                    }
                }
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: StudioNorthTheme.Radii.md))
                .padding(.horizontal)
                .task {
                    guard DataScannerViewController.isSupported,
                          await AVCaptureDevice.requestAccess(for: .video),
                          DataScannerViewController.isAvailable else {
                        cameraUnavailable = true
                        return
                    }
                    cameraReady = true
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Or paste URI manually:")
                        .font(.caption)
                        .foregroundStyle(StudioNorthTheme.inkMuted)

                    TextField("harness://pair?origin=...&code=...", text: $manualInput)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                .padding(.horizontal)

                Spacer()

                HStack {
                    SecondaryLinkButton(title: "Cancel") {
                        dismiss()
                    }

                    Spacer()

                    ActionPill(title: "Use URI") {
                        let trimmed = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            onCodeScanned(trimmed)
                            dismiss()
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 16)
            }
            .padding(.top, 16)
            .background(StudioNorthTheme.surface)
            .navigationTitle("Scanner")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct PairingCamera: UIViewControllerRepresentable {
    let onScan: (String) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(camera: self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do {
                try scanner.startScanning()
            } catch {
                onFailure()
            }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    final class Coordinator: DataScannerViewControllerDelegate {
        let camera: PairingCamera

        init(camera: PairingCamera) {
            self.camera = camera
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                guard let uri = barcode.payloadStringValue else { continue }
                scanner.stopScanning()
                camera.onScan(uri)
                return
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            camera.onFailure()
        }
    }
}
