import ApplicationServices
import CoreGraphics

/// The four Accessibility calls everything else is built from. A seam for the tests, which run
/// the window manager against simulated windows.
protocol AXBackend: Sendable {
    func copy(_ element: AXUIElement, _ attribute: String) -> (error: AXError, value: CFTypeRef?)
    func set(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> AXError
    func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool
    func perform(_ element: AXUIElement, _ action: String) -> AXError
    /// Position and size in one round trip to the app.
    func frame(_ element: AXUIElement) -> CGRect?
}

struct SystemAX: AXBackend {
    func copy(_ element: AXUIElement, _ attribute: String) -> (error: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (error, value)
    }
    func set(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(element, attribute as CFString, value)
    }
    func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
    }
    func perform(_ element: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }
    func frame(_ element: AXUIElement) -> CGRect? {
        var values: CFArray?
        let names = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
              let pair = values as? [AnyObject], pair.count == 2,
              pair.allSatisfy({ CFGetTypeID($0) == AXValueGetTypeID() }) else { return nil }
        // An attribute that failed comes back as an AXValue holding the error, which these reject.
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(pair[0] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(pair[1] as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

/// Thin, crash-safe wrappers over the C Accessibility API. Every call returns an
/// optional / Bool rather than trapping, and centralizes the CFType bridging.
enum AXClient {
    /// Task-local so tests running side by side can each have their own simulated Mac. The app
    /// never sets it.
    @TaskLocal static var backend: any AXBackend = SystemAX()

    /// Cap how long any one Accessibility call may block. The default is about six seconds,
    /// and every call runs on the main thread, so a single hung app would freeze tiling and
    /// hotkeys for that long per call. Setting it on the system-wide element makes it the
    /// default for the whole process.
    static func limitMessagingTimeout(seconds: Float = 1) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
    }

    static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        let (error, value) = backend.copy(element, attribute)
        return error == .success ? value : nil
    }

    /// Raw `AXError` from reading an attribute — lets callers distinguish a destroyed
    /// element (`.invalidUIElement`) or a dead app (`.cannotComplete`) from a normal miss.
    static func attributeError(_ element: AXUIElement, _ attribute: String) -> AXError {
        backend.copy(element, attribute).error
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        copyAttribute(element, attribute) as? Bool
    }

    static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let v = copyAttribute(element, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let v = copyAttribute(element, attribute), CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
        return (v as? [AXUIElement]) ?? []
    }

    @discardableResult
    static func setPoint(_ element: AXUIElement, _ attribute: String, _ point: CGPoint) -> Bool {
        var p = point
        guard let value = AXValueCreate(.cgPoint, &p) else { return false }
        return backend.set(element, attribute, value) == .success
    }

    @discardableResult
    static func setSize(_ element: AXUIElement, _ attribute: String, _ size: CGSize) -> Bool {
        var s = size
        guard let value = AXValueCreate(.cgSize, &s) else { return false }
        return backend.set(element, attribute, value) == .success
    }

    @discardableResult
    static func setAttribute(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> Bool {
        backend.set(element, attribute, value) == .success
    }

    static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        backend.isSettable(element, attribute)
    }

    @discardableResult
    static func performAction(_ element: AXUIElement, _ action: String) -> Bool {
        backend.perform(element, action) == .success
    }
}
