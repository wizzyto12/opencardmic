import AVFoundation

enum CameraAccess: Equatable {
    case notDetermined
    case authorized
    case denied
    case unavailable

    static var current: CameraAccess {
        if AVCaptureDevice.default(for: .video) == nil { return .unavailable }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }
}
