import AppKit
import Carbon.HIToolbox

/// 全局快捷键：基于 Carbon 的 `RegisterEventHotKey`。
///
/// 选它而不是 `NSEvent` 全局监听，是因为：
///   1. 不需要「辅助功能」权限，也不会弹系统授权框；
///   2. `NSEvent.addGlobalMonitor` 只能旁听、拦不到，键盘事件还是会先给别的 App。
/// 调用方要持有实例：注册信息在实例里，释放时会自动注销。
final class GlobalHotKey {

    fileprivate let id: UInt32
    fileprivate let signature: OSType = 0x4D44544B  // 'MDTK'
    private let action: () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    init(id: UInt32 = 1, action: @escaping () -> Void) {
        self.id = id
        self.action = action
    }

    deinit { unregister() }

    /// 注册成功返回 true；快捷键已被别的 App 占用时会失败（OSStatus != noErr）
    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32) -> Bool {
        unregister()

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let installStatus = InstallEventHandler(GetApplicationEventTarget(),
                                                hotKeyEventHandler,
                                                1, &eventType,
                                                Unmanaged.passUnretained(self).toOpaque(),
                                                &handlerRef)
        guard installStatus == noErr else { return false }

        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        let registerStatus = RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                                 GetApplicationEventTarget(), 0, &hotKeyRef)
        if registerStatus != noErr {
            if let h = handlerRef {
                RemoveEventHandler(h)
                handlerRef = nil
            }
            return false
        }
        return true
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let h = handlerRef {
            RemoveEventHandler(h)
            handlerRef = nil
        }
    }

    fileprivate func fire() {
        action()
    }
}

/// Carbon 事件回调是 C 函数指针，不能捕获上下文，所以用 userData 把实例带回来
private let hotKeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let userData, let event else { return noErr }
    let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event,
                                   EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID),
                                   nil,
                                   MemoryLayout<EventHotKeyID>.size,
                                   nil,
                                   &hotKeyID)
    if status == noErr, hotKeyID.signature == hotKey.signature, hotKeyID.id == hotKey.id {
        // 回调不一定在主线程，界面操作统一回主队列
        DispatchQueue.main.async { hotKey.fire() }
    }
    return noErr
}