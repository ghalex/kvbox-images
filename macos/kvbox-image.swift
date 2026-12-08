// kvbox-image (kvbox #253): the host-side steps of making a macOS image, used by make-image.sh. Needs the
// virtualization entitlement (build.sh signs it with kvbox-image.entitlements), for the install and the run.
//
//   kvbox-image install <dir> [--ipsw <file>]
//       installs macOS into <dir> (disk.img, aux.img, hardware-model, machine-id) from Apple's restore image: the
//       given file, downloaded into it first when it does not exist, or the newest this Mac supports downloaded
//       into <dir>/restore.ipsw and removed after. Writes <dir>/image.json with the macOS version and build, and
//       autoHibernate false.
//   kvbox-image drop-recovery <disk.img>
//       takes macOS's recovery partition out of both copies of the disk's GPT (decision "A macOS image has no
//       recovery partition…"): it sits after the main container, so nothing could grow past it, and SIP refuses
//       to delete it with diskutil in the guest and on the host alike. The file is only bytes here.
//   kvbox-image user <users dir> <name> <uid>
//       writes <users dir>/<name>.plist, a local user as opendirectoryd keeps one (staff, zsh, /Users/<name>),
//       with a random password nobody knows (never printed or kept: sshd's PAM account check refuses an account
//       with none, even with a good key) and its account policy record. Prints the user's generated UID.
//   kvbox-image run <dir> --vsock <socket> [--mac <aa:bb:..>] [--cpus <n>] [--memory-mib <n>]
//   kvbox-image agent <socket> '<json>'
//       boot an installed VM with no window, and speak to the kvbox-agent inside it: kvbox-image-run.swift.
import CommonCrypto
import Foundation
import Virtualization

func say(_ message: String) { print(message); fflush(stdout) }
func fail(_ message: String) -> Never {
    FileHandle.standardError.write("kvbox-image: \(message)\n".data(using: .utf8)!)
    exit(1)
}

// MARK: install

/// macOS with Xcode, the simulator runtime and Homebrew fills about 50 GB of it; a box's disk is a clone, never smaller.
let diskBytes: UInt64 = 128 << 30

@MainActor
func install(_ dir: URL, ipsw given: URL?) async {
    let fm = FileManager.default
    let disk = dir.appendingPathComponent("disk.img")
    if fm.fileExists(atPath: disk.path) { fail("\(disk.path) exists: \(dir.path) is installed already") }
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let ipsw = given ?? dir.appendingPathComponent("restore.ipsw")
    if !fm.fileExists(atPath: ipsw.path) {
        let latest: VZMacOSRestoreImage
        do { latest = try await VZMacOSRestoreImage.latestSupported } catch { fail("cannot ask Apple for the latest restore image: \(error.localizedDescription)") }
        say("Downloading macOS \(latest.buildVersion) (about 19 GB) to \(ipsw.path)")
        let partial = ipsw.appendingPathExtension("part")
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-L", "--fail", "-C", "-", "-o", partial.path, latest.url.absoluteString]
        do { try curl.run() } catch { fail("cannot start curl: \(error.localizedDescription)") }
        curl.waitUntilExit()
        if curl.terminationStatus != 0 { fail("the download failed (curl exit \(curl.terminationStatus)); run again to resume it") }
        do { try fm.moveItem(at: partial, to: ipsw) } catch { fail("cannot keep \(ipsw.path): \(error.localizedDescription)") }
    }

    let image: VZMacOSRestoreImage
    do { image = try await VZMacOSRestoreImage.image(from: ipsw) } catch { fail("cannot read \(ipsw.path): \(error.localizedDescription)") }
    guard let req = image.mostFeaturefulSupportedConfiguration, req.hardwareModel.isSupported else {
        fail("this Mac cannot run the macOS in \(ipsw.path)")
    }

    let platform = VZMacPlatformConfiguration()
    platform.hardwareModel = req.hardwareModel
    platform.machineIdentifier = VZMacMachineIdentifier()
    let config = VZVirtualMachineConfiguration()
    do {
        platform.auxiliaryStorage = try VZMacAuxiliaryStorage(
            creatingStorageAt: dir.appendingPathComponent("aux.img"), hardwareModel: req.hardwareModel, options: [])
        try req.hardwareModel.dataRepresentation.write(to: dir.appendingPathComponent("hardware-model"))
        try platform.machineIdentifier.dataRepresentation.write(to: dir.appendingPathComponent("machine-id"))
        fm.createFile(atPath: disk.path, contents: nil)
        let handle = try FileHandle(forWritingTo: disk)
        try handle.truncate(atOffset: diskBytes)
        try handle.close()

        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()
        config.cpuCount = max(req.minimumSupportedCPUCount, 4)
        config.memorySize = max(req.minimumSupportedMemorySize, 8 << 30)
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 1920, heightInPixels: 1200, pixelsPerInch: 80)]
        config.graphicsDevices = [graphics]
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: false))]
        try config.validate()
    } catch {
        fail("cannot make the VM's files: \(error.localizedDescription)")
    }

    let v = image.operatingSystemVersion
    let version = v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
    say("Installing macOS \(version) (\(image.buildVersion)) into \(dir.path)")
    let installer = VZMacOSInstaller(virtualMachine: VZVirtualMachine(configuration: config), restoringFromImageAt: ipsw)
    var shown = -10
    let watch = installer.progress.observe(\.fractionCompleted) { progress, _ in
        let pct = Int(progress.fractionCompleted * 100)
        if pct >= shown + 10 { shown = pct - pct % 10; say("  \(shown)%") }
    }
    do { try await installer.install() } catch { fail("the install failed: \(error.localizedDescription)") }
    watch.invalidate()
    if given == nil { try? fm.removeItem(at: ipsw) }

    // A Mac box never auto-hibernates: idle is read from traffic counters a Mac host does not have yet.
    let manifest: [String: Any] = ["macos": version, "build": image.buildVersion, "autoHibernate": false]
    do {
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: dir.appendingPathComponent("image.json"))
    } catch {
        fail("cannot write image.json: \(error.localizedDescription)")
    }
    say("macOS \(version) is installed in \(dir.path)")
}

// MARK: drop-recovery

let sector = 512
// Apple_APFS_Recovery, 52637672-7900-11AA-AA11-00306543ECAC, as a GPT stores it (first three fields little-endian).
let recoveryType: [UInt8] = [0x72, 0x76, 0x63, 0x52, 0x00, 0x79, 0xAA, 0x11, 0xAA, 0x11, 0x00, 0x30, 0x65, 0x43, 0xEC, 0xAC]

let crcTable: [UInt32] = (0..<256).map { n in
    var c = UInt32(n)
    for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    return c
}
func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
}
func u32(_ b: [UInt8], _ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[at + $1]) << (8 * $1) } }
func u64(_ b: [UInt8], _ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }
func put32(_ b: inout [UInt8], _ at: Int, _ v: UInt32) { for i in 0..<4 { b[at + i] = UInt8((v >> (8 * i)) & 0xFF) } }

func dropRecovery(_ path: String) {
    guard let file = FileHandle(forUpdatingAtPath: path) else { fail("cannot open \(path)") }
    func readAt(_ offset: UInt64, _ count: Int) -> [UInt8] {
        try! file.seek(toOffset: offset)
        return [UInt8](file.readData(ofLength: count))
    }
    func writeAt(_ offset: UInt64, _ bytes: [UInt8]) {
        try! file.seek(toOffset: offset)
        file.write(Data(bytes))
    }
    /// Rewrites one copy of the GPT (its header at `lba`) without the recovery entry; false when that copy has none.
    func drop(headerAt lba: UInt64) -> Bool {
        var header = readAt(lba * UInt64(sector), sector)
        guard header.count == sector, Array(header[0..<8]) == Array("EFI PART".utf8) else { fail("no GPT header at sector \(lba) of \(path)") }
        let headerSize = Int(u32(header, 12)), entriesLba = u64(header, 72)
        let count = Int(u32(header, 80)), size = Int(u32(header, 84))
        var entries = readAt(entriesLba * UInt64(sector), count * size)
        var found = false
        for i in 0..<count where Array(entries[(i * size)..<(i * size + 16)]) == recoveryType {
            for j in (i * size)..<((i + 1) * size) { entries[j] = 0 }
            found = true
        }
        guard found else { return false }
        put32(&header, 88, crc32(entries[...]))
        put32(&header, 16, 0)
        put32(&header, 16, crc32(header[0..<headerSize]))
        writeAt(entriesLba * UInt64(sector), entries)
        writeAt(lba * UInt64(sector), header)
        return true
    }
    let backupLba = u64(readAt(UInt64(sector), sector), 32)
    let inPrimary = drop(headerAt: 1)
    // The backup copy sits at the disk's old end; a disk grown since has it there still, which macOS mends.
    let inBackup = drop(headerAt: backupLba)
    try! file.synchronize()
    say(inPrimary || inBackup ? "Recovery partition removed" : "No recovery partition")
}

// MARK: user

func user(_ dir: String, name: String, uid: String) {
    func random(_ n: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: n)
        guard SecRandomCopyBytes(kSecRandomDefault, n, &bytes) == errSecSuccess else { fail("no random bytes") }
        return Data(bytes)
    }
    let password = random(32), salt = random(32), iterations: UInt32 = 100_000
    var entropy = [UInt8](repeating: 0, count: 128)
    let status = password.withUnsafeBytes { pw in
        salt.withUnsafeBytes { s in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pw.baseAddress!.assumingMemoryBound(to: Int8.self), pw.count,
                                 s.baseAddress!.assumingMemoryBound(to: UInt8.self), s.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), iterations, &entropy, entropy.count)
        }
    }
    guard status == kCCSuccess else { fail("cannot derive the password hash") }
    let now = Date().timeIntervalSince1970
    let guid = UUID().uuidString
    do {
        let shadow = try PropertyListSerialization.data(fromPropertyList: [
            "SALTED-SHA512-PBKDF2": ["entropy": Data(entropy), "salt": salt, "iterations": Int(iterations)],
        ], format: .binary, options: 0)
        let policy = try PropertyListSerialization.data(fromPropertyList: [
            "creationTime": now, "passwordLastSetTime": now, "failedLoginCount": 0, "failedLoginTimestamp": 0,
        ], format: .xml, options: 0)
        let record: [String: Any] = [
            "name": [name], "realname": [name], "uid": [uid], "gid": ["20"], "home": ["/Users/\(name)"],
            "shell": ["/bin/zsh"], "generateduid": [guid], "passwd": ["********"],
            "authentication_authority": [";ShadowHash;HASHLIST:<SALTED-SHA512-PBKDF2>"],
            "ShadowHashData": [shadow], "accountPolicyData": [policy],
        ]
        try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).plist"))
    } catch {
        fail("cannot write the user \(name): \(error.localizedDescription)")
    }
    print(guid)
}

// MARK: main

@main
enum KvboxImage {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        switch args.first {
        case "install" where args.count == 2 || (args.count == 4 && args[2] == "--ipsw"):
            let dir = URL(fileURLWithPath: args[1])
            let ipsw = args.count == 4 ? URL(fileURLWithPath: args[3]) : nil
            Task { @MainActor in
                await install(dir, ipsw: ipsw)
                exit(0)
            }
            RunLoop.main.run()
        case "drop-recovery" where args.count == 2:
            dropRecovery(args[1])
        case "user" where args.count == 4:
            user(args[1], name: args[2], uid: args[3])
        case "run" where args.count >= 2:
            let spec = parseRun(Array(args.dropFirst()))
            signal(SIGPIPE, SIG_IGN)
            MainActor.assumeIsolated { run(spec) }
            dispatchMain()
        case "agent" where args.count == 3:
            agent(args[1], request: args[2])
        default:
            fail("usage: kvbox-image install <dir> [--ipsw <file>] | drop-recovery <disk.img> | user <users dir> <name> <uid> | run <dir> --vsock <socket> [--mac <address>] [--cpus <n>] [--memory-mib <n>] | agent <socket> '<json>'")
        }
    }
}
