import Foundation

/// Which filesystem a library folder lives on.
///
/// A path says nothing about what is mounted there. When an external drive is
/// detached, `/Volumes/name` can survive as a plain folder on the boot disk,
/// and macOS will happily mount a different disk at the same path. The volume
/// UUID is the only thing that distinguishes "my library drive" from either.
public struct VolumeIdentity: Codable, Sendable, Equatable {
    public let uuid: String
    public let name: String
    public let isInternal: Bool

    public init(uuid: String, name: String, isInternal: Bool) {
        self.uuid = uuid
        self.name = name
        self.isInternal = isInternal
    }
}

public enum VolumeCheck: Sendable, Equatable {
    /// The pinned volume is mounted and holds the library folder.
    case attached(VolumeIdentity)
    /// The folder exists but no volume has been pinned yet.
    case unpinned(VolumeIdentity)
    /// The folder is not there at all.
    case missing
    /// The folder exists, on some other filesystem than the pinned one.
    case wrongVolume(expected: VolumeIdentity, found: VolumeIdentity)

    public var isAttached: Bool {
        if case .attached = self { return true }
        return false
    }

    public var describing: String {
        switch self {
        case let .attached(v): return "On “\(v.name)”"
        case .unpinned: return "Library folder is not pinned to a drive yet"
        case .missing: return "Library drive is not attached"
        case let .wrongVolume(expected, found):
            return "Expected the drive “\(expected.name)” but found “\(found.name)”"
        }
    }
}

public enum VolumeProbe {
    /// The volume holding `path`, or nil when `path` is not an existing folder.
    public static func identity(ofPath path: String) -> VolumeIdentity? {
        guard !path.isEmpty else { return nil }
        // A fresh URL every time: resource values are cached per URL object,
        // and a cached answer is exactly wrong for a drive that just left.
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .volumeUUIDStringKey, .volumeNameKey,
                                         .volumeIsInternalKey, .volumeURLKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isDirectory == true else { return nil }
        // Network shares have no UUID. Their mount point is the best identity
        // available, and still tells a share apart from the boot disk.
        let uuid = values.volumeUUIDString
            ?? "mount:\(values.volume?.path ?? "unknown")"
        return VolumeIdentity(uuid: uuid,
                              name: values.volumeName ?? "untitled",
                              isInternal: values.volumeIsInternal ?? false)
    }

    /// The decision, separated from the probing so it can be tested.
    public static func evaluate(found: VolumeIdentity?, pinned: VolumeIdentity?) -> VolumeCheck {
        guard let found else { return .missing }
        guard let pinned else { return .unpinned(found) }
        return found.uuid == pinned.uuid ? .attached(found)
                                         : .wrongVolume(expected: pinned, found: found)
    }

    public static func check(path: String, pinned: VolumeIdentity?) -> VolumeCheck {
        evaluate(found: identity(ofPath: path), pinned: pinned)
    }
}
