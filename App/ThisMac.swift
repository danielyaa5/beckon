import AppKit
import CryptoKit
import FindMyRingKit
import IOKit
import SystemConfiguration

/// The Mac Beckon runs on. Read locally and only compared with Apple's reply:
/// nothing here is sent anywhere or added to the saved device list.
enum ThisMac {
    /// "Mac16,1"
    static let model = sysctl("hw.model") ?? ""
    static var name: String { SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "" }

    /// A virtual machine has no Find My Mac to turn on.
    static let isVirtual: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value != 0
    }()

    static var findMySwitch: FindMyMacSwitch {
        #if BECKON_QA
        AvailabilityQA.findMySwitch
        #else
        FindMyMacSwitch()
        #endif
    }

    static var dismissal: ThisMacDismissal { ThisMacDismissal(defaults: .standard, macID: id) }

    /// A hash, so the settings file never holds the hardware ID itself.
    private static let id: String = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return "" }
        defer { IOObjectRelease(service) }
        guard let uuid = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String else { return "" }
        return SHA256.hash(data: Data(("beckon " + uuid).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    private static func sysctl(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
