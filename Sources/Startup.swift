import AppKit
import ServiceManagement

enum Startup {
    // Only an intentional launch opens the microphone. loginwindow sends
    // an open-application event with a login or service marker.
    static func shouldRecord(quiet: Bool, event: NSAppleEventDescriptor?) -> Bool {
        guard !quiet, let event, event.eventID == kAEOpenApplication else { return false }
        let reason = event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        return reason != keyAELaunchedAsLogInItem && reason != keyAELaunchedAsServiceItem
            && event.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) == nil
            && event.paramDescriptor(forKeyword: keyAELaunchedAsServiceItem) == nil
    }

    // Registration is explicit. Respect changes the owner makes in System Settings.
    static func loginItem(enable: Bool) -> Int32 {
        let service = SMAppService.mainApp
        if enable && (service.status == .notRegistered || service.status == .notFound) {
            do { try service.register() }
            catch { print(error.localizedDescription); return 1 }
        }
        switch service.status {
        case .enabled: print("Dot Helper is enabled at login."); return 0
        case .requiresApproval: print("Allow Dot Helper in Login Items."); return 2
        case .notRegistered: print("Dot Helper is off at login."); return 3
        default: print("Dot Helper login item unavailable."); return 1
        }
    }
}
