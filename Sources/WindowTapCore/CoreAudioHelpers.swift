import CoreAudio
import Foundation

public enum CoreAudioHALError: LocalizedError, Sendable {
    case osStatus(OSStatus, context: String)
    case propertyUnavailable(String)
    case invalidData(String)

    public var errorDescription: String? {
        switch self {
        case let .osStatus(status, context):
            return "\(context) failed (\(CoreAudioHAL.formatStatus(status)))"
        case let .propertyUnavailable(prop):
            return "Core Audio property unavailable: \(prop)"
        case let .invalidData(reason):
            return "Invalid Core Audio data: \(reason)"
        }
    }
}

public enum CoreAudioHAL {
    public static func formatStatus(_ status: OSStatus) -> String {
        let n = UInt32(bitPattern: status)
        let bytes: [UInt8] = [
            UInt8((n >> 24) & 0xFF),
            UInt8((n >> 16) & 0xFF),
            UInt8((n >> 8) & 0xFF),
            UInt8(n & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }), let fourCC = String(bytes: bytes, encoding: .ascii) {
            return "'\(fourCC)' (\(status))"
        }
        return "\(status)"
    }

    public static func makeAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func hasProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Bool {
        var address = makeAddress(selector, scope: scope, element: element)
        return AudioObjectHasProperty(objectID, &address)
    }

    public static func getProperty<T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        as type: T.Type = T.self
    ) throws -> T {
        var address = makeAddress(selector, scope: scope, element: element)
        var dataSize = UInt32(MemoryLayout<T>.size)
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { buffer.deallocate() }
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, buffer)
        guard status == noErr else {
            throw CoreAudioHALError.osStatus(status, context: "Get property \(formatStatus(Int32(bitPattern: selector)))")
        }
        return buffer.pointee
    }

    public static func getPropertyWithQualifier<Q, T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        qualifier: Q,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        as type: T.Type = T.self
    ) throws -> T {
        var address = makeAddress(selector, scope: scope, element: element)
        var mutableQualifier = qualifier
        var dataSize = UInt32(MemoryLayout<T>.size)
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { buffer.deallocate() }
        let status = withUnsafePointer(to: &mutableQualifier) { qPtr in
            AudioObjectGetPropertyData(
                objectID,
                &address,
                UInt32(MemoryLayout<Q>.size),
                qPtr,
                &dataSize,
                buffer
            )
        }
        guard status == noErr else {
            throw CoreAudioHALError.osStatus(status, context: "Get qualified property \(formatStatus(Int32(bitPattern: selector)))")
        }
        return buffer.pointee
    }

    public static func getArrayProperty<T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        as type: T.Type = T.self
    ) throws -> [T] {
        var address = makeAddress(selector, scope: scope, element: element)
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &dataSize)
        guard status == noErr else {
            throw CoreAudioHALError.osStatus(status, context: "Get array size \(formatStatus(Int32(bitPattern: selector)))")
        }
        let stride = MemoryLayout<T>.stride
        guard stride > 0, dataSize >= stride else {
            return []
        }
        let count = Int(dataSize) / stride
        let raw = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { raw.deallocate() }
        status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, raw)
        guard status == noErr else {
            throw CoreAudioHALError.osStatus(status, context: "Get array data \(formatStatus(Int32(bitPattern: selector)))")
        }
        let actualCount = min(count, Int(dataSize) / stride)
        return Array(UnsafeBufferPointer(start: raw, count: actualCount))
    }

    public static func getStringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) throws -> String {
        var address = makeAddress(selector, scope: scope, element: element)
        var unmanaged: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { ptr in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, ptr)
        }
        guard status == noErr else {
            throw CoreAudioHALError.osStatus(status, context: "Get string property \(formatStatus(Int32(bitPattern: selector)))")
        }
        guard let cfStr = unmanaged?.takeRetainedValue() else {
            return ""
        }
        return cfStr as String
    }

    public static func allProcessObjectIDs() -> [AudioObjectID] {
        (try? getArrayProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyProcessObjectList,
            as: AudioObjectID.self
        )) ?? []
    }

    public static func translatePIDToProcessObject(_ pid: pid_t) -> AudioObjectID? {
        guard let objectID = try? getPropertyWithQualifier(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            qualifier: pid,
            as: AudioObjectID.self
        ), objectID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return objectID
    }

    public static func defaultOutputDeviceInfo() -> (id: AudioDeviceID, name: String, uid: String, sampleRate: Double)? {
        guard let devID = try? getProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            as: AudioDeviceID.self
        ), devID != kAudioObjectUnknown else {
            return nil
        }
        let name = (try? getStringProperty(objectID: devID, selector: kAudioObjectPropertyName)) ?? "Output Device"
        let uid = (try? getStringProperty(objectID: devID, selector: kAudioDevicePropertyDeviceUID)) ?? ""
        let rate = (try? getProperty(objectID: devID, selector: kAudioDevicePropertyNominalSampleRate, as: Float64.self)) ?? 48_000
        return (devID, name, uid, rate)
    }

    public static func updateTapDescription(tapID: AudioObjectID, description: CATapDescription) throws {
        if #available(macOS 15.0, *) {
            let tap = AudioHardwareTap(id: tapID)
            try tap.setDescription(description)
        } else {
            var address = makeAddress(kAudioTapPropertyDescription)
            var unmanaged = Unmanaged.passUnretained(description)
            let status = withUnsafePointer(to: &unmanaged) { ptr in
                AudioObjectSetPropertyData(
                    tapID,
                    &address,
                    0,
                    nil,
                    UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size),
                    ptr
                )
            }
            guard status == noErr else {
                throw CoreAudioHALError.osStatus(status, context: "Update kAudioTapPropertyDescription")
            }
        }
    }

    public static func getTapFormat(tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        try getProperty(
            objectID: tapID,
            selector: kAudioTapPropertyFormat,
            as: AudioStreamBasicDescription.self
        )
    }

    public static func getDeviceInputFormat(deviceID: AudioDeviceID) throws -> AudioStreamBasicDescription {
        try getProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyStreamFormat,
            scope: kAudioObjectPropertyScopeInput,
            element: kAudioObjectPropertyElementMain,
            as: AudioStreamBasicDescription.self
        )
    }
}
