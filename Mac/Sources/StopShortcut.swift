import Carbon.HIToolbox

/// Reserve one shortcut during active connections without observing other keystrokes.
@MainActor final class StopShortcut {
    typealias Register = (@escaping () -> Void) -> (() -> Void)?
    private let register: Register
    private let stop: () -> Void
    private var unregister: (() -> Void)?
    private var busy = false
    var available: Bool { unregister != nil }

    init(register: @escaping Register, stop: @escaping () -> Void) {
        self.register = register
        self.stop = stop
    }

    func update(busy: Bool) {
        guard self.busy != busy else { return }
        self.busy = busy
        if busy {
            unregister = register { [weak self] in
                guard let self, self.busy else { return }
                self.stop()
            }
        } else {
            unregister?()
            unregister = nil
        }
    }

    private final class Handler {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
    }

    static func install(_ stop: @escaping () -> Void) -> (() -> Void)? {
        let handler = Handler(stop)
        var ref: EventHandlerRef?
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let installed = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == 0x546F7761, key.id == 1 else { return OSStatus(eventNotHandledErr) }
            let handler = Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue()
            handler.action()
            return noErr
        }, 1, &type, Unmanaged.passUnretained(handler).toOpaque(), &ref)
        guard installed == noErr, let ref else { return nil }
        var hotKey: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x546F7761, id: 1)
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_Period), UInt32(controlKey | optionKey | cmdKey),
                                         id, target, 0, &hotKey)
        guard result == noErr, let hotKey else {
            RemoveEventHandler(ref)
            return nil
        }
        return {
            withExtendedLifetime(handler) {
                UnregisterEventHotKey(hotKey)
                RemoveEventHandler(ref)
            }
        }
    }
}
