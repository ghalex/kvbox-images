// kvbox-agent's `volumes` op (kvbox #271): a box's volumes are disks of their own beside its boot disk, APFS, which
// only macOS writes, so the host never formats one. The host names the volumes the box has; for each this
//
//   - formats the disk when it is new. A new volume's disk is empty but for one line at its start,
//     `kvbox-volume 1 <name>`, written by the host when the volume was made (kvbox core/drivers/vz/volumes.ts).
//     Formatting writes a partition table over the line, so a disk is formatted once; a disk without the line is
//     never formatted, whatever it looks like.
//   - grows the volume into its disk when the host made the disk bigger (`kvbox volume grow`).
//   - mounts it at /Volumes/<name> when macOS has not already.
//
// A volume is known by its name on a disk that is not the boot disk, never by the order of the disks. One that
// cannot be made ready is answered with its own `error`; the others are not held up by it.
import Darwin
import Foundation

let newVolumeMark = "kvbox-volume 1 "
/// What the host's own rule for a volume's name allows (kvbox @kvbox/shared/api VOLUME_NAME_RE).
let volumeNameRule = "^[a-z0-9][a-z0-9-]{0,11}$"
/// A disk this much bigger than what its volume can hold was grown by the host: more than the partition table
/// and the small partition formatting puts before the volume, less than the 1 GB a grow adds at least.
let volumeGrowSlack: UInt64 = 768 << 20
let diskutil = "/usr/sbin/diskutil"

func diskutilPlist(_ args: [String]) throws -> [String: Any] {
    let out = try run(diskutil, args)
    guard let plist = try PropertyListSerialization.propertyList(from: Data(out.utf8), format: nil) as? [String: Any] else {
        throw AgentError(description: "diskutil \(args.joined(separator: " ")) did not answer with a property list")
    }
    return plist
}

/// "disk4s2" -> "disk4".
func wholeDisk(_ device: String) -> String {
    guard let range = device.range(of: "^disk[0-9]+", options: .regularExpression) else { return device }
    return String(device[range])
}

func number(_ value: Any?) -> UInt64 {
    (value as? NSNumber)?.uint64Value ?? 0
}

/// The disk the box boots from: the one that holds the container of /.
func bootDisk() -> String {
    if let info = try? diskutilPlist(["info", "-plist", "/"]),
       let stores = info["APFSPhysicalStores"] as? [[String: Any]],
       let store = stores.first?["APFSPhysicalStore"] as? String {
        return wholeDisk(store)
    }
    return "disk0"
}

/// The name on a new volume's disk: its first line when that is the host's mark, and nothing a partition table left.
func newVolumeName(_ disk: String) -> String? {
    let fd = open("/dev/r\(disk)", O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    // A raw disk is read in whole blocks: 4096 is one or eight of them.
    var block = [UInt8](repeating: 0, count: 4096)
    guard read(fd, &block, block.count) >= 512 else { return nil }
    // A partition table ends its first block with 55 AA: such a disk holds something, whatever its first line says.
    if block[510] == 0x55 && block[511] == 0xAA { return nil }
    guard let end = block.firstIndex(of: UInt8(ascii: "\n")),
          let line = String(bytes: block[..<end], encoding: .utf8), line.hasPrefix(newVolumeMark) else { return nil }
    return String(line.dropFirst(newVolumeMark.count))
}

struct FoundVolume {
    let disk: String        // disk4
    let container: String   // disk5
    let device: String      // disk5s1
    let capacity: UInt64    // what the container can hold
}

/// The volume named `name` on one of `disks` (never the boot disk's own volumes).
func findVolume(_ name: String, in apfs: [String: Any], on disks: [String]) -> FoundVolume? {
    for container in apfs["Containers"] as? [[String: Any]] ?? [] {
        guard let reference = container["ContainerReference"] as? String,
              let store = (container["PhysicalStores"] as? [[String: Any]])?.first?["DeviceIdentifier"] as? String,
              disks.contains(wholeDisk(store)) else { continue }
        for volume in container["Volumes"] as? [[String: Any]] ?? [] where volume["Name"] as? String == name {
            guard let device = volume["DeviceIdentifier"] as? String else { continue }
            return FoundVolume(disk: wholeDisk(store), container: reference, device: device, capacity: number(container["CapacityCeiling"]))
        }
    }
    return nil
}

/// Grown when its disk is bigger, mounted when it is not: what the host is told of the volume.
func readyVolume(_ name: String, _ found: FoundVolume, formatted: Bool) throws -> [String: Any] {
    var grown = false
    let diskSize = number(try diskutilPlist(["info", "-plist", found.disk])["Size"])
    if found.capacity > 0, diskSize > found.capacity + volumeGrowSlack {
        // The partition table still ends where the disk ended before the host grew it: mended first (it asks y/N).
        try run(diskutil, ["repairDisk", found.disk], input: "y\n")
        try run(diskutil, ["apfs", "resizeContainer", found.container, "0"])
        grown = true
    }
    var mount = try diskutilPlist(["info", "-plist", found.device])["MountPoint"] as? String ?? ""
    if mount.isEmpty {
        try run(diskutil, ["mount", found.device])
        mount = try diskutilPlist(["info", "-plist", found.device])["MountPoint"] as? String ?? ""
    }
    guard !mount.isEmpty else { throw AgentError(description: "volume \(name) could not be mounted") }
    if formatted {
        // A new volume is the box's user's, like its home: owners are kept, and its top folder is theirs.
        _ = try? run(diskutil, ["enableOwnership", found.device])
        if let pw = getpwnam(sshUser) { chown(mount, pw.pointee.pw_uid, pw.pointee.pw_gid) }
    }
    var fs = statfs()
    let total = statfs(mount, &fs) == 0 ? UInt64(fs.f_blocks) * UInt64(fs.f_bsize) : 0
    return ["name": name, "mountPath": mount, "totalBytes": total, "formatted": formatted, "grown": grown]
}

func setUpVolumes(_ value: Any?) throws -> [[String: Any]] {
    guard let names = value as? [String],
          names.allSatisfy({ $0.range(of: volumeNameRule, options: .regularExpression) != nil }) else {
        throw AgentError(description: "volumes: 'names' must be a list of volume names")
    }
    if names.isEmpty { return [] }
    let boot = bootDisk()
    let disks = (try diskutilPlist(["list", "-plist", "physical"])["WholeDisks"] as? [String] ?? []).filter { $0 != boot }
    var formatted = Set<String>()
    var failed: [String: String] = [:]
    for disk in disks {
        guard let name = newVolumeName(disk), names.contains(name) else { continue }
        do {
            try run(diskutil, ["eraseDisk", "APFS", name, "GPT", "/dev/\(disk)"])
            formatted.insert(name)
            log("volume \(name): new, formatted (\(disk))")
        } catch {
            failed[name] = "\(error)"
        }
    }
    let apfs = try diskutilPlist(["apfs", "list", "-plist"])
    return names.map { name in
        if let why = failed[name] { return ["name": name, "error": why] }
        guard let found = findVolume(name, in: apfs, on: disks) else {
            return ["name": name, "error": "none of this box's disks holds a volume named \(name)"]
        }
        do {
            let ready = try readyVolume(name, found, formatted: formatted.contains(name))
            if ready["grown"] as? Bool == true { log("volume \(name): grown to \(ready["totalBytes"] ?? 0) bytes") }
            return ready
        } catch {
            return ["name": name, "error": "\(error)"]
        }
    }
}
