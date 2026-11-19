import Darwin
import Foundation
import IOKit.hid
import Security
import SystemConfiguration

enum PetPairingError: Error {
    case networkName, password, address, credential, device, firmware, transfer, rejected, save, timeout

    /// Localizes at display time, including after the user changes the app language.
    var message: String {
        switch self {
        case .networkName: return L("请输入 1 到 32 字节的 Wi-Fi 名称。", "Enter a Wi-Fi network name of 1–32 bytes.")
        case .password: return L("请输入 8 到 63 字节的 Wi-Fi 密码，或 64 位十六进制密钥。开放网络请留空。", "Enter an 8–63 byte Wi-Fi password or a 64-digit hex key. Leave it empty for an open network.")
        case .address: return L("请输入 Mac 的 .local 名称或局域网 IPv4 地址。", "Enter the Mac’s .local name or its LAN IPv4 address.")
        case .credential: return L("无法读取或保存配对密钥。请解锁 Mac 的凭据存储后再试。", "Unlock your Mac’s credential store and try pairing again.")
        case .device: return L("请用 USB 数据线连接一只 MyType 小狗。", "Connect one MyType Pet using a USB data cable.")
        case .firmware: return L("这只小狗需要支持无线连接的固件。", "This Pet needs firmware with wireless support.")
        case .transfer: return L("USB 传输中断，请重新连接后再试。", "The USB transfer was interrupted. Reconnect the Pet and try again.")
        case .rejected: return L("小狗拒绝了这组网络设置。请检查输入后再试。", "The Pet rejected these network settings. Check the entries and try again.")
        case .save: return L("小狗未能保存网络设置，请重新配对。", "The Pet could not save the network settings. Pair it again.")
        case .timeout: return L("等待小狗保存设置超时。请保持 USB 连接后重试。", "The Pet did not confirm saving. Keep USB connected and retry.")
        }
    }
}

/// Provisions one physical Pet. Wi-Fi credentials exist only in the form, the USB transfer and Pet NVS.
enum PetWirelessPairing {
    static let deviceIDKey = "tf_petPairedDevice"
    private static let worker = DispatchQueue(label: "com.mytype.pet.usb-pairing", qos: .userInitiated)
    private typealias Wire = PetWirelessProtocol
    private typealias HID = HardwareCompanionConfiguration

    static var suggestedHost: String {
        SCDynamicStoreCopyLocalHostName(nil).map { ($0 as String) + ".local" } ?? ""
    }

    /// Loads only this physical unit's pairing key. A locked store never triggers key rotation.
    static func readKey(_ deviceID: String) throws -> Data? {
        guard let text = try KeychainService.loadCurrentScalarCheckingKeychain(key: "tf_pet_psk_" + deviceID) else { return nil }
        guard let key = Data(base64Encoded: text), key.count == Wire.secretBytes else { throw PetPairingError.credential }
        return key
    }

    /// Persists the new secret before the board commits it so interrupted pairing is retryable.
    private static func key(for deviceID: String) throws -> Data {
        do {
            if let previous = try readKey(deviceID) { return previous }
            var bytes = [UInt8](repeating: 0, count: Wire.secretBytes)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw PetPairingError.credential
            }
            let data = Data(bytes)
            try KeychainService.save(key: "tf_pet_psk_" + deviceID, value: data.base64EncodedString())
            return data
        } catch { throw PetPairingError.credential }
    }

    /// Writes on a private serial queue, keeping USB I/O and physical-device access off the UI thread.
    static func configure(ssid: String, password: String, host: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                continuation.resume(with: Result { try configureDevice(ssid: ssid, password: password, host: host) })
            }
        }
    }

    /// Pairs only after matching the device identity and verifying the firmware's read-only capability.
    private static func configureDevice(ssid: String, password: String, host: String) throws -> String {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: HID.vendorID, kIOHIDProductIDKey: HID.productID,
            kIOHIDDeviceUsagePageKey: HID.usagePage, kIOHIDDeviceUsageKey: HID.usage,
        ] as CFDictionary)
        guard IOHIDManagerOpen(manager, 0) == kIOReturnSuccess else { throw PetPairingError.device }
        defer { IOHIDManagerClose(manager, 0) }
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, devices.count == 1,
              let device = devices.first,
              IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String == HID.productName,
              let serial = IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String,
              serial.utf8.count == 12, serial.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }),
              IOHIDDeviceOpen(device, 0) == kIOReturnSuccess else { throw PetPairingError.device }
        defer { IOHIDDeviceClose(device, 0) }
        _ = try readStatus(device, initial: true)
        let blob = try Wire.pairingBlob(ssid: ssid, password: password, host: host, key: try key(for: serial))
        let transaction = UInt8.random(in: 1...255)
        for report in Wire.pairingReports(blob: blob, transaction: transaction) {
            let result = report.withUnsafeBufferPointer { bytes in
                IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(Wire.reportID), bytes.baseAddress!, bytes.count)
            }
            guard result == kIOReturnSuccess else { throw PetPairingError.transfer }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            let status = try readStatus(device, initial: false)
            guard status[5] == transaction else { throw PetPairingError.transfer }
            switch status[4] {
            case 3: return serial
            case 4: throw PetPairingError.rejected
            case 5: throw PetPairingError.save
            default: Thread.sleep(forTimeInterval: 0.04)
            }
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw PetPairingError.timeout
    }

    /// Reads a status-only report and rejects older firmware before any writes.
    private static func readStatus(_ device: IOHIDDevice, initial: Bool) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Wire.reportSize)
        bytes[0] = Wire.reportID
        var size = bytes.count
        let result = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(Wire.reportID), &bytes, &size)
        guard result == kIOReturnSuccess, size == Wire.reportSize,
              bytes.prefix(4).elementsEqual([Wire.reportID, 0x50, 0x57, 1]) else {
            throw initial ? PetPairingError.firmware : PetPairingError.transfer
        }
        return bytes
    }
}
