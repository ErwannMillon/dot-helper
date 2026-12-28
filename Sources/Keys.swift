import Carbon
import AppKit

enum Shortcut: UInt32 { case message = 1, call, tasks, cancel, dotWindow }

final class Keys {
    private var registered = [Shortcut: EventHotKeyRef]()
    private var eventHandler: EventHandlerRef?
    private var held = false
    private var picked = false
    private var timer: Timer?
    private var show: DispatchWorkItem?
    var choose: (Shortcut) -> Void = { _ in }
    var radial: (Bool) -> Void = { _ in }
    var number: (Int) -> Void = { _ in }
    private var digits = [EventHotKeyRef]()
    private static let digitBase: UInt32 = 100

    // Control–Shift–1 to 9 exist only while a card offers that many choices.
    func numbers(_ count: Int) {
        let codes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                     kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        let wanted = max(0, min(count, codes.count))
        while digits.count > wanted { UnregisterEventHotKey(digits.removeLast()) }
        while digits.count < wanted {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x446F7448, id: Self.digitBase + UInt32(digits.count) + 1)
            guard RegisterEventHotKey(UInt32(codes[digits.count]), UInt32(controlKey | shiftKey), id,
                                      GetApplicationEventTarget(), 0, &ref) == noErr, let ref else { return }
            digits.append(ref)
        }
    }

    private func bind(_ key: Shortcut, _ code: Int, _ flags: Int = 0) -> Bool {
        if registered[key] != nil { return true }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x446F7448, id: key.rawValue)
        // The Dot window key must have a single handler. A second action could navigate an old chat.
        let options = key == .dotWindow ? UInt32(kEventHotKeyExclusive) : 0
        let status = RegisterEventHotKey(UInt32(code), UInt32(flags), id, GetApplicationEventTarget(), options, &ref)
        guard status == noErr, let ref else { return false }
        registered[key] = ref
        return true
    }

    func registerDotWindow() -> Bool {
        bind(.dotWindow, kVK_ANSI_Semicolon, controlKey | shiftKey)
    }

    func install() -> Bool {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == 0x446F7448
                else { return OSStatus(eventNotHandledErr) }
            let keys = Unmanaged<Keys>.fromOpaque(context).takeUnretainedValue()
            if id.id > Keys.digitBase {
                if keys.settle() { keys.number(Int(id.id - Keys.digitBase)) }
                return noErr
            }
            guard let key = Shortcut(rawValue: id.id) else { return OSStatus(eventNotHandledErr) }
            keys.dispatch(key)
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        let flags = controlKey | shiftKey
        let registered = [bind(.message, kVK_ANSI_J, flags), bind(.tasks, kVK_ANSI_K, flags),
                          bind(.call, kVK_ANSI_L, flags), registerDotWindow()]
        // Read modifier flags only. No accessibility permission or global text monitoring.
        let timer = Timer(timeInterval: 1 / 36, repeats: true) { [weak self] _ in self?.modifiers() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        return status == noErr && !registered.contains(false)
    }

    private func modifiers() {
        let flags = NSEvent.modifierFlags.intersection([.shift, .command, .option, .control])
        let now = flags == [.shift, .control]
        guard now != held else { return }
        held = now
        show?.cancel()
        if now {
            let item = DispatchWorkItem { [weak self] in
                guard let self, held, !picked else { return }
                radial(true)
            }
            show = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: item)
        } else { picked = false; radial(false) }
    }

    // One shortcut per hold of Control and Shift. Returns false for a second one.
    private func settle() -> Bool {
        modifiers()
        guard !picked else { return false }
        picked = held
        show?.cancel()
        radial(false)
        return true
    }

    func dispatch(_ key: Shortcut) {
        if key != .cancel, !settle() { return }
        choose(key)
    }
    func escapeWhileWaiting(_ enable: Bool) {
        if let ref = registered.removeValue(forKey: .cancel) { UnregisterEventHotKey(ref) }
        if enable { _ = bind(.cancel, kVK_Escape) }
    }
    deinit {
        timer?.invalidate()
        for ref in Array(registered.values) + digits { UnregisterEventHotKey(ref) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
}
