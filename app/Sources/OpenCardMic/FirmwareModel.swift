import Foundation
import SwiftUI

/// What the last device read said, used to show unmet requirements before the user taps Update.
struct FirmwareSnapshot: Equatable {
    var serial: String
    var battery: Int?
    var recording: Bool
    var wifiOn: Bool
    var usbOn: Bool
    var freeKB: Int?
    var at: Date
}

/// Observed by the Update screen only, so progress ticks never redraw Home or Settings.
@MainActor
final class FirmwareUpdateModel: ObservableObject {
    @Published var state: FirmwareUiState = .ready
    @Published var snapshot: FirmwareSnapshot?
    @Published var readError: String?
}
