public enum CameraAccess: Equatable, Sendable {
    case unsupported
    case undecided
    case granted
    case refused
}

#if os(iOS)
    import AVFoundation
    import SwiftUI
    import Vision
    import VisionKit

    extension CameraAccess {
        @MainActor
        public static var current: CameraAccess {
            guard DataScannerViewController.isSupported else { return .unsupported }
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .notDetermined: return .undecided
            case .authorized: return DataScannerViewController.isAvailable ? .granted : .refused
            default: return .refused
            }
        }

        @MainActor
        public static func askingIfUndecided() async -> CameraAccess {
            guard current == .undecided else { return current }
            _ = await AVCaptureDevice.requestAccess(for: .video)
            return current
        }
    }

    public struct QRCodeScanner: UIViewControllerRepresentable {
        @MainActor
        public static var deviceCanScan: Bool {
            #if targetEnvironment(simulator)
                true
            #else
                DataScannerViewController.isSupported
            #endif
        }

        let accepts: (String) -> Bool
        let found: (String) -> Void
        let sawSomethingElse: () -> Void
        let stopped: () -> Void

        public init(
            accepts: @escaping (String) -> Bool,
            found: @escaping (String) -> Void,
            sawSomethingElse: @escaping () -> Void,
            stopped: @escaping () -> Void
        ) {
            self.accepts = accepts
            self.found = found
            self.sawSomethingElse = sawSomethingElse
            self.stopped = stopped
        }

        public func makeCoordinator() -> Coordinator { Coordinator(self) }

        public func makeUIViewController(context: Context) -> DataScannerViewController {
            let scanner = DataScannerViewController(
                recognizedDataTypes: [.barcode(symbologies: [.qr])],
                qualityLevel: .balanced,
                recognizesMultipleItems: false,
                isHighFrameRateTrackingEnabled: false,
                isPinchToZoomEnabled: true,
                isGuidanceEnabled: true,
                isHighlightingEnabled: true)
            scanner.delegate = context.coordinator
            let coordinator = context.coordinator
            Task { @MainActor in
                do {
                    try scanner.startScanning()
                } catch {
                    coordinator.parent.stopped()
                }
            }
            return scanner
        }

        public func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
            context.coordinator.parent = self
        }

        public static func dismantleUIViewController(
            _ scanner: DataScannerViewController, coordinator: Coordinator
        ) {
            scanner.stopScanning()
        }

        @MainActor
        public final class Coordinator: NSObject, DataScannerViewControllerDelegate {
            var parent: QRCodeScanner
            private var isFinished = false

            init(_ parent: QRCodeScanner) {
                self.parent = parent
            }

            public func dataScanner(
                _ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                allItems: [RecognizedItem]
            ) {
                guard !isFinished else { return }
                for item in addedItems {
                    guard case .barcode(let code) = item, let payload = code.payloadStringValue
                    else { continue }
                    guard parent.accepts(payload) else {
                        parent.sawSomethingElse()
                        continue
                    }
                    isFinished = true
                    dataScanner.stopScanning()
                    parent.found(payload)
                    return
                }
            }

            public func dataScanner(
                _ dataScanner: DataScannerViewController,
                becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
            ) {
                parent.stopped()
            }
        }
    }
#endif
