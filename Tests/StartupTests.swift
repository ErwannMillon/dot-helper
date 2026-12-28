import AppKit

@main struct StartupTests {
    static func main() {
        func launch(_ reason: AEKeyword? = nil) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                                               targetDescriptor: nil, returnID: -1, transactionID: 0)
            if let reason { event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: keyAEPropData) }
            return event
        }
        precondition(!Startup.shouldRecord(quiet: false, event: launch(keyAELaunchedAsLogInItem)))
        precondition(!Startup.shouldRecord(quiet: false, event: launch(keyAELaunchedAsServiceItem)))
        for keyword in [keyAELaunchedAsLogInItem, keyAELaunchedAsServiceItem] {
            let event = launch()
            event.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: keyword)
            precondition(!Startup.shouldRecord(quiet: false, event: event))
        }
        precondition(!Startup.shouldRecord(quiet: true, event: launch()))
        precondition(!Startup.shouldRecord(quiet: false, event: nil))
        precondition(Startup.shouldRecord(quiet: false, event: launch()))
        print("Passed silent login, service launch, quiet restart and deliberate launch checks.")
    }
}
