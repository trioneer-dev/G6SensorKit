//
//  G6PackageScannerView.swift
//  G6SensorKitUI
//
//  Copyright © 2026 Nightscout Foundation. MIT License.
//

import AVFoundation
import G6SensorCore
import SwiftUI
import VisionKit

/// Camera scanner for the GS1 Data Matrix barcodes on Dexcom packaging:
/// the applicator label and the transmitter box. The box carries two Data
/// Matrices — serial-only (21) and the full (241)(10)(21)(17) — and
/// either yields the transmitter ID.
///
/// A code the screen can't use doesn't end the scan: `problem` says why it
/// is unusable, that is shown over the camera, and scanning goes on, so the
/// user can move to the other code on the box.
struct G6PackageScannerView: UIViewControllerRepresentable {
    /// nil when the scan has what the screen needs; otherwise the hint shown.
    let problem: (G6PackageScan) -> String?
    let onScan: (G6PackageScan) -> Void
    let onStartFailure: (Error) -> Void

    static var isSupported: Bool {
        return DataScannerViewController.isSupported
            && Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil
    }

    static var cameraAuthorization: AVAuthorizationStatus {
        return AVCaptureDevice.authorizationStatus(for: .video)
    }

    static func requestCameraAccess(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.dataMatrix])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        context.coordinator.installHint(in: scanner.overlayContainerView)
        do {
            try scanner.startScanning()
        } catch {
            DispatchQueue.main.async { onStartFailure(error) }
        }
        return scanner
    }

    func updateUIViewController(_: DataScannerViewController, context _: Context) {}

    func makeCoordinator() -> Coordinator {
        return Coordinator(problem: problem, onScan: onScan)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let problem: (G6PackageScan) -> String?
        private let onScan: (G6PackageScan) -> Void
        private var didDeliver = false
        private let hintLabel = HintLabel()

        init(problem: @escaping (G6PackageScan) -> String?, onScan: @escaping (G6PackageScan) -> Void) {
            self.problem = problem
            self.onScan = onScan
        }

        func installHint(in container: UIView) {
            hintLabel.translatesAutoresizingMaskIntoConstraints = false
            hintLabel.isHidden = true
            container.addSubview(hintLabel)
            NSLayoutConstraint.activate([
                hintLabel.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 24),
                hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24),
                hintLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                hintLabel.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor, constant: -32)
            ])
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems _: [RecognizedItem]
        ) {
            guard !didDeliver else { return }
            for item in addedItems {
                guard case let .barcode(barcode) = item,
                      let payload = barcode.payloadStringValue
                else { continue }
                let scan = G6PackageScan(payload: payload)
                if let message = problem(scan) {
                    hintLabel.text = message
                    hintLabel.isHidden = false
                    continue
                }
                didDeliver = true
                AudioServicesPlaySystemSound(SystemSoundID(kSystemSoundID_Vibrate))
                onScan(scan)
                dataScanner.stopScanning()
                return
            }
        }
    }

    /// A padded, rounded caption over the camera.
    final class HintLabel: UILabel {
        private let insets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)

        override init(frame: CGRect) {
            super.init(frame: frame)
            numberOfLines = 0
            textAlignment = .center
            font = .preferredFont(forTextStyle: .subheadline)
            adjustsFontForContentSizeCategory = true
            textColor = .white
            backgroundColor = UIColor.black.withAlphaComponent(0.7)
            layer.cornerRadius = 12
            layer.masksToBounds = true
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func drawText(in rect: CGRect) {
            super.drawText(in: rect.inset(by: insets))
        }

        override var intrinsicContentSize: CGSize {
            let size = super.intrinsicContentSize
            return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
        }

        override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines numberOfLines: Int) -> CGRect {
            let rect = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: numberOfLines)
            return rect.inset(by: UIEdgeInsets(top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right))
        }
    }
}
