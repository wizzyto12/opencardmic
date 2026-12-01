import SwiftUI
import AVFoundation
import UIKit

struct QRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void
    var onAccess: (CameraAccess) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCode = onCode
        vc.onAccess = onAccess
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.onCode = onCode
        uiViewController.onAccess = onAccess
    }
}

final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onAccess: ((CameraAccess) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var configured = false
    private var delivered = false
    private let captureQueue = DispatchQueue(label: "opencardmic.qr.capture")
    private let stateLock = NSLock()
    private var wantRunning = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    if granted {
                        self.onAccess?(.authorized)
                        self.configure()
                        self.startSession()
                    } else {
                        self.onAccess?(.denied)
                    }
                }
            }
        default:
            onAccess?(.denied)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startSession()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopSession()
    }

    private func configure() {
        if configured { return }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onAccess?(.unavailable)
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onAccess?(.unavailable)
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
        configured = true
    }

    private func startSession() {
        setRunning(true)
    }

    private func stopSession() {
        setRunning(false)
    }

    private func setRunning(_ run: Bool) {
        stateLock.lock()
        wantRunning = run
        stateLock.unlock()
        let s = session
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let want = self.wantRunning
            self.stateLock.unlock()
            if want && !s.isRunning {
                s.startRunning()
            } else if !want && s.isRunning {
                s.stopRunning()
            }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        if delivered { return }
        for object in metadataObjects {
            guard let code = object as? AVMetadataMachineReadableCodeObject,
                  let text = code.stringValue,
                  text.hasPrefix("opencardmic://setup") else { continue }
            delivered = true
            stopSession()
            onCode?(text)
            return
        }
    }
}
