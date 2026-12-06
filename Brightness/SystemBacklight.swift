import CoreGraphics
import Darwin
import Foundation
import IOKit
import ObjectiveC

enum SystemBacklight {
    private typealias KeyboardObjectMethod = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?

    static func open(_ backlight: Backlight) throws -> BacklightDevice {
        switch backlight {
        case .display: try display()
        case .keyboard: try keyboard()
        }
    }

    // Keep the system frameworks loaded for the lifetime of their function pointers.
    private static let displayServices = Result { try SystemFramework("DisplayServices") }
    private static let coreBrightness = Result { try SystemFramework("CoreBrightness") }

    static func isLidClosed() -> Bool {
        let powerDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard powerDomain != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(powerDomain) }
        let property = IORegistryEntryCreateCFProperty(powerDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return (property?.takeRetainedValue() as? Bool) == true
    }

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
        }, control: .display(writeLevel: { value in
            guard set(id, value) == 0 else { throw BrightnessError.operationFailed("无法设置内屏亮度。") }
        }))
    }

    private static func keyboard() throws -> BacklightDevice {
        _ = try coreBrightness.get()
        let (clientClass, client): (AnyClass, AnyObject) = try makeKeyboardClient("KeyboardBrightnessClient")
        typealias ReadLevel = @convention(c) (AnyObject, Selector, UInt64) -> Float
        typealias ReadAutomatic = @convention(c) (AnyObject, Selector, UInt64) -> Bool

        let (copySelector, copy) = try keyboardMethod(clientClass, "copyKeyboardBacklightIDs", "@@:", KeyboardObjectMethod.self)
        let (builtInSelector, isBuiltIn) = try keyboardMethod(clientClass, "isKeyboardBuiltIn:", "B@:Q", ReadAutomatic.self)
        guard let ids = copy(client, copySelector)?.takeRetainedValue() as? [NSNumber] else {
            throw BrightnessError.unavailable(.keyboard)
        }
        let builtIn = ids.map(\.uint64Value).filter { isBuiltIn(client, builtInSelector, $0) }
        guard builtIn.count == 1, let id = builtIn.first else { throw BrightnessError.unavailable(.keyboard) }

        let (getSelector, get) = try keyboardMethod(clientClass, "brightnessForKeyboard:", "f@:Q", ReadLevel.self)
        let (autoSelector, automatic) = try keyboardMethod(clientClass, "isAutoBrightnessEnabledForKeyboard:", "B@:Q", ReadAutomatic.self)
        let (levelSelector, level) = try keyboardMethod(clientClass, "backlightLevelForKeyboard:", "f@:Q", ReadLevel.self)

        let output = try keyboardOutput(id: id, readLevel: { level(client, levelSelector, id) })
        return BacklightDevice(id: id, readLevel: {
            get(client, getSelector, id)
        }, readAutomatic: {
            automatic(client, autoSelector, id)
        }, control: .keyboard(output))
    }

    private static func keyboardOutput(id: UInt64, readLevel: @escaping () -> Float) throws -> KeyboardBacklightOutput {
        let (clientClass, client): (AnyClass, AnyObject) = try makeKeyboardClient("BrightnessSystemClient")
        typealias ReadProperty = @convention(c) (AnyObject, Selector, NSString, UInt64) -> Unmanaged<AnyObject>?
        typealias WriteProperty = @convention(c) (AnyObject, Selector, NSNumber, NSString, UInt64) -> Bool

        let (copySelector, copy) = try keyboardMethod(clientClass, "copyPropertyForKey:keyboardID:", "@@:@Q", ReadProperty.self)
        let (setSelector, set) = try keyboardMethod(clientClass, "setProperty:withKey:keyboardID:", "B@:@@Q", WriteProperty.self)
        let key = "DisplayBrightnessFactor" as NSString
        return KeyboardBacklightOutput(readFactor: {
            guard let value = copy(client, copySelector, key, id)?.takeRetainedValue() as? NSNumber,
                  (0...1).contains(value.doubleValue) else {
                throw BrightnessError.operationFailed("当前系统无法读取键盘背光临时控制状态。")
            }
            return value.doubleValue
        }, writeFactor: { factor in
            guard set(client, setSelector, NSNumber(value: factor), key, id) else {
                throw BrightnessError.operationFailed("无法设置键盘背光临时控制状态。")
            }
        }, readLevel: readLevel, adjustmentIsInProgress: {
            let value = copy(client, copySelector, "KeyboardBacklightABSuspend", id)?.takeRetainedValue() as? NSNumber
            return value?.boolValue == true
        })
    }

    private static func makeKeyboardClient(_ name: String) throws -> (AnyClass, AnyObject) {
        let initializer = NSSelectorFromString("new")
        guard let clientClass = NSClassFromString(name),
              let method = class_getClassMethod(clientClass, initializer) else {
            throw BrightnessError.unavailable(.keyboard)
        }
        let make = unsafeBitCast(method_getImplementation(method), to: KeyboardObjectMethod.self)
        guard let client = make(clientClass as AnyObject, initializer)?.takeRetainedValue() else {
            throw BrightnessError.unavailable(.keyboard)
        }
        return (clientClass, client)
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
