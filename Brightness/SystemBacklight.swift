import CoreGraphics
import Darwin
import Foundation
import ObjectiveC

enum SystemBacklight {
    static func open(_ backlight: Backlight) throws -> BacklightDevice {
        switch backlight {
        case .display: try display()
        case .keyboard: try keyboard()
        }
    }

    // Keep the system frameworks loaded for the lifetime of their function pointers.
    private static let displayServices = Result { try SystemFramework("DisplayServices") }
    private static let coreBrightness = Result { try SystemFramework("CoreBrightness") }

    private static func display() throws -> BacklightDevice {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            throw BrightnessError.unavailable(.display)
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else {
            throw BrightnessError.unavailable(.display)
        }
        let builtIn = displays.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) != 0 }
        guard builtIn.count == 1, let id = builtIn.first,
              CGDisplayIsAsleep(id) == 0, CGDisplayIsActive(id) != 0
        else { throw BrightnessError.unavailable(.display) }

        let framework = try displayServices.get()
        typealias ReadLevel = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        typealias WriteLevel = @convention(c) (CGDirectDisplayID, Float) -> Int32
        typealias ReadAutomatic = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Bool>) -> Int32
        let get = try framework.symbol("DisplayServicesGetBrightness", as: ReadLevel.self)
        let set = try framework.symbol("DisplayServicesSetBrightness", as: WriteLevel.self)
        let getAutomatic = try framework.symbol("DisplayServicesAmbientLightCompensationEnabled", as: ReadAutomatic.self)

        return BacklightDevice(id: UInt64(id), readLevel: {
            var value = Float.nan
            guard get(id, &value) == 0 else { throw BrightnessError.operationFailed("无法读取内屏亮度。") }
            return value
        }, readAutomatic: {
            var automatic = false
            guard getAutomatic(id, &automatic) == 0 else {
                throw BrightnessError.operationFailed("无法读取内屏自动调节设定。")
            }
            return automatic
        }, writeLevel: { value in
            guard set(id, value) == 0 else { throw BrightnessError.operationFailed("无法设置内屏亮度。") }
        })
    }

    private static func keyboard() throws -> BacklightDevice {
        _ = try coreBrightness.get()
        guard let clientClass = NSClassFromString("KeyboardBrightnessClient") else {
            throw BrightnessError.unavailable(.keyboard)
        }
        typealias ObjectMethod = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        typealias ReadLevel = @convention(c) (AnyObject, Selector, UInt64) -> Float
        typealias WriteLevel = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
        typealias ReadAutomatic = @convention(c) (AnyObject, Selector, UInt64) -> Bool
        typealias WriteAutomatic = @convention(c) (AnyObject, Selector, Bool, UInt64) -> Bool

        let initializer = NSSelectorFromString("new")
        guard let method = class_getClassMethod(clientClass, initializer) else {
            throw BrightnessError.unavailable(.keyboard)
        }
        let make = unsafeBitCast(method_getImplementation(method), to: ObjectMethod.self)
        guard let client = make(clientClass as AnyObject, initializer)?.takeRetainedValue() else {
            throw BrightnessError.unavailable(.keyboard)
        }

        let (copySelector, copy) = try keyboardMethod(clientClass, "copyKeyboardBacklightIDs", "@@:", ObjectMethod.self)
        let (builtInSelector, isBuiltIn) = try keyboardMethod(clientClass, "isKeyboardBuiltIn:", "B@:Q", ReadAutomatic.self)
        guard let ids = copy(client, copySelector)?.takeRetainedValue() as? [NSNumber] else {
            throw BrightnessError.unavailable(.keyboard)
        }
        let builtIn = ids.map(\.uint64Value).filter { isBuiltIn(client, builtInSelector, $0) }
        guard builtIn.count == 1, let id = builtIn.first else { throw BrightnessError.unavailable(.keyboard) }

        let (getSelector, get) = try keyboardMethod(clientClass, "brightnessForKeyboard:", "f@:Q", ReadLevel.self)
        let (setSelector, set) = try keyboardMethod(clientClass, "setBrightness:forKeyboard:", "B@:fQ", WriteLevel.self)
        let (autoSelector, automatic) = try keyboardMethod(clientClass, "isAutoBrightnessEnabledForKeyboard:", "B@:Q", ReadAutomatic.self)
        let (setAutoSelector, setAutomatic) = try keyboardMethod(clientClass, "enableAutoBrightness:forKeyboard:", "B@:BQ", WriteAutomatic.self)

        return BacklightDevice(id: id, readLevel: {
            get(client, getSelector, id)
        }, readAutomatic: {
            automatic(client, autoSelector, id)
        }, writeLevel: { value in
            guard set(client, setSelector, value, id) else {
                throw BrightnessError.operationFailed("无法设置键盘背光。")
            }
        }, writeAutomatic: { enabled in
            guard setAutomatic(client, setAutoSelector, enabled, id) else {
                throw BrightnessError.operationFailed("无法设置键盘背光自动调节。")
            }
        })
    }

    private static func keyboardMethod<Implementation>(
        _ clientClass: AnyClass, _ name: String, _ signature: String, _ type: Implementation.Type
    ) throws -> (Selector, Implementation) {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(clientClass, selector),
              let encoding = method_getTypeEncoding(method)
        else { throw BrightnessError.unavailable(.keyboard) }
        let types = String(cString: encoding).filter { !$0.isNumber }
        guard types == signature else {
            throw BrightnessError.operationFailed("键盘背光接口签名发生变化。")
        }
        return (selector, unsafeBitCast(method_getImplementation(method), to: type))
    }
}

private final class SystemFramework: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer

    init(_ name: String) throws {
        let path = "/System/Library/PrivateFrameworks/\(name).framework/\(name)"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            throw BrightnessError.operationFailed("无法加载 \(name)。")
        }
        self.handle = handle
    }

    deinit { dlclose(handle) }

    func symbol<Symbol>(_ name: String, as type: Symbol.Type) throws -> Symbol {
        guard let address = dlsym(handle, name) else {
            throw BrightnessError.operationFailed("亮度接口 \(name) 不可用。")
        }
        return unsafeBitCast(address, to: type)
    }
}
