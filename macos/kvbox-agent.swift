// kvbox-agent for macOS (kvbox #253): the host's control channel into a macOS box, over vsock, like the Linux
// agent in base/rootfs/usr/local/sbin/kvbox-agent and speaking the same protocol. One JSON object per line, one
// request per connection, answered {"ok": true, ...} or {"ok": false, "error": "..."}:
//
//   {"op": "ping"}                      -> {"ok": true, "name": "<hostname>", "build": "<sha256 of this agent>"}
//   {"op": "update", "build": "…", "program": "<base64>"}
//                                       -> {"ok": true}   (the agent is replaced and starts again right after the answer)
//   {"op": "hostname", "name": "box2"}  -> {"ok": true}
//   {"op": "identity", "name": "box2", "ip": "172.30.0.21", "prefixLen": 28, "gateway": "172.30.0.17",
//    "mac": "06:00:AC:1E:00:15", "time": 1760000000}
//                                       -> {"ok": true}
//   {"op": "authorizedKeys", "lines": ["ssh-ed25519 AAAA… host", "cert-authority,… AAAA…"]}
//                                       -> {"ok": true, "lines": 2}
//   {"op": "resolver", "domain": "kvbox", "server": "172.30.0.17", "port": 10053}
//                                       -> {"ok": true}   (names under .kvbox are asked of the host from then on)
//   {"op": "integrations", "list": ["github"], "identity": {"name": "Ada", "email": "ada@example.com"}}
//                                       -> {"ok": true, "list": 1, "known": ["github", "claude"]}
//   {"op": "stats"}                     -> {"ok": true, "load": [0.12, 0.08, 0.01], "cpus": 4,
//                                           "memTotalMib": 8192, "memUsedMib": 2100,
//                                           "diskTotalBytes": 137000000000, "diskUsedBytes": 59000000000,
//                                           "uptimeSec": 5321}
//   {"op": "growDisk"}                  -> {"ok": true, "diskTotalBytes": 274000000000}
//   {"op": "volumes", "names": ["data"]}
//                                       -> {"ok": true, "volumes": [{"name": "data", "mountPath": "/Volumes/data",
//                                           "totalBytes": 10500000000, "formatted": false, "grown": false}]}
//                                          (one that could not be made ready: {"name": "data", "error": "…"})
//   {"op": "poweroff"}                  -> {"ok": true}   (the guest shuts down right after the answer)
//
// "identity" is what a box restored from its saved state gets (a wake): the clock, stopped when it was saved, is set
// to the host's, and the name to the box's. The address and network card are the box's own already (vmnet reserves
// the address for its card), so they are taken and left alone. "hostname" is a box's name, given at each boot: a box's disk is a clone of its image's, and a clone keeps the
// name of what it was cloned from. "growDisk" grows the APFS container holding / into the whole disk, after the
// host grew the disk file (a size's disk, or a rescale): macOS never does it by itself. "volumes" names the volumes
// the box has (kvbox #271), given after each boot: a new one is formatted, a grown one grown, each mounted
// (kvbox-agent-volumes.swift). "resolver" names who answers `<name>.kvbox` (kvbox #273, kvbox-agent-resolver.swift).
// "integrations" is the list of accounts turned on for the box (kvbox #274, kvbox-agent-integrations.swift).
// "update" is how a box gets a newer agent than its image was built with
// (kvbox-agent-update.swift); `kvbox-agent build` prints this program's build and exits. "poweroff" is a clean
// shutdown: the framework's own stop request is the power button, whose dialog nobody answers on a headless VM.
// Every other op of the Linux agent is refused as unknown, which the host reads as "this image cannot".
//
// Runs as root from /Library/LaunchDaemons/sh.kvbox.agent.plist: only root may listen on a vsock port below 1024.
// At start it turns sleep off for good.
import Darwin
import Foundation

let port: UInt32 = 52
let sshUser = "kvbox"

struct AgentError: Error, CustomStringConvertible { let description: String }

func log(_ message: String) {
    FileHandle.standardError.write("kvbox-agent: \(message)\n".data(using: .utf8)!)
}

/// Runs a program and gives its stdout; a non-zero exit is an error naming the command and what it said.
@discardableResult
func run(_ path: String, _ args: [String], input: String? = nil) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe(), err = Pipe(), stdin = Pipe()
    p.standardOutput = out
    p.standardError = err
    p.standardInput = stdin
    try p.run()
    if let input { stdin.fileHandleForWriting.write(input.data(using: .utf8)!) }
    try? stdin.fileHandleForWriting.close()
    let stdout = out.fileHandleForReading.readDataToEndOfFile()
    let stderr = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        let said = String(decoding: stderr.isEmpty ? stdout : stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw AgentError(description: "\(([path] + args).joined(separator: " ")): \(said)")
    }
    return String(decoding: stdout, as: UTF8.self)
}

func hostname() -> String {
    var buf = [CChar](repeating: 0, count: 256)
    gethostname(&buf, buf.count)
    return String(cString: buf)
}

/// The three names macOS keeps: HostName (the shell's), LocalHostName (Bonjour, a DNS label) and ComputerName.
func setHostname(_ name: Any?) throws {
    guard let name = name as? String, name.range(of: "^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$", options: .regularExpression) != nil else {
        throw AgentError(description: "hostname: 'name' must be a DNS label")
    }
    for key in ["HostName", "LocalHostName", "ComputerName"] {
        try run("/usr/sbin/scutil", ["--set", key, name])
    }
}

/** The clock, to the second the host gave (a restored guest's stopped when its state was saved). */
func setClock(_ unixSeconds: Double) throws {
    var tv = timeval(tv_sec: Int(unixSeconds), tv_usec: Int32((unixSeconds - floor(unixSeconds)) * 1_000_000))
    guard settimeofday(&tv, nil) == 0 else { throw AgentError(description: "cannot set the clock: \(String(cString: strerror(errno)))") }
}

func setAuthorizedKeys(_ value: Any?) throws -> Int {
    guard let lines = value as? [String], !lines.isEmpty,
          lines.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.contains("\n") }) else {
        throw AgentError(description: "authorizedKeys: 'lines' must be a non-empty list of single-line strings")
    }
    guard let pw = getpwnam(sshUser) else { throw AgentError(description: "no user \(sshUser)") }
    let dir = String(cString: pw.pointee.pw_dir) + "/.ssh"
    let uid = pw.pointee.pw_uid, gid = pw.pointee.pw_gid
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    chown(dir, uid, gid)
    let path = dir + "/authorized_keys", tmp = path + ".tmp"
    let body = lines.map { $0.trimmingCharacters(in: .whitespaces) + "\n" }.joined()
    guard FileManager.default.createFile(atPath: tmp, contents: body.data(using: .utf8), attributes: [.posixPermissions: 0o600]) else {
        throw AgentError(description: "cannot write \(tmp)")
    }
    chown(tmp, uid, gid)
    guard rename(tmp, path) == 0 else { throw AgentError(description: "cannot replace \(path): \(String(cString: strerror(errno)))") }
    return lines.count
}

/// The data volume's numbers: every volume of the container shares its space, so total minus free is all used.
func disk() -> (total: UInt64, used: UInt64) {
    var fs = statfs()
    guard statfs("/System/Volumes/Data", &fs) == 0 else { return (0, 0) }
    let block = UInt64(fs.f_bsize)
    return (UInt64(fs.f_blocks) * block, (UInt64(fs.f_blocks) - UInt64(fs.f_bfree)) * block)
}

func stats() -> [String: Any] {
    var load = [Double](repeating: 0, count: 3)
    getloadavg(&load, 3)
    let total = ProcessInfo.processInfo.physicalMemory
    // Available as Activity Monitor counts it: free, inactive, speculative and purgeable pages can be taken back.
    var vm = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let got = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
    }
    var used = total
    if got == KERN_SUCCESS {
        let page = UInt64(vm_kernel_page_size)
        let available = (UInt64(vm.free_count) + UInt64(vm.inactive_count) + UInt64(vm.speculative_count) + UInt64(vm.purgeable_count)) * page
        used = total > available ? total - available : 0
    }
    var boot = timeval()
    var size = MemoryLayout<timeval>.size
    sysctlbyname("kern.boottime", &boot, &size, nil, 0)
    let d = disk()
    return [
        "ok": true,
        "load": load,
        "cpus": ProcessInfo.processInfo.activeProcessorCount,
        "memTotalMib": total / 1_048_576,
        "memUsedMib": used / 1_048_576,
        "diskTotalBytes": d.total,
        "diskUsedBytes": d.used,
        "uptimeSec": max(0, Int(Date().timeIntervalSince1970) - boot.tv_sec),
    ]
}

/// Grows the APFS container that holds / into the free space after it (0: as large as it can be). The disk's
/// partition table still ends where the disk ended before the host grew it, so it is mended first (repairDisk asks
/// y/N). The image has no recovery partition after the container (kvbox-image drop-recovery), or nothing could grow.
func growDisk() throws -> UInt64 {
    // The disk / is on, not disk0 by its place: a box with volumes has more disks (kvbox #271 F4).
    try run("/usr/sbin/diskutil", ["repairDisk", bootDisk()], input: "y\n")
    let info = try run("/usr/sbin/diskutil", ["info", "-plist", "/"])
    guard let plist = try PropertyListSerialization.propertyList(from: Data(info.utf8), format: nil) as? [String: Any],
          let container = plist["APFSContainerReference"] as? String else {
        throw AgentError(description: "growDisk: no APFS container found for /")
    }
    try run("/usr/sbin/diskutil", ["apfs", "resizeContainer", container, "0"])
    return disk().total
}

/// Runs after the answer is written: a shutdown that began first could cut the host's connection before it.
var afterAnswer: (() -> Void)?

func handle(_ req: [String: Any]) throws -> [String: Any] {
    switch req["op"] as? String {
    case "ping":
        return ["ok": true, "name": hostname(), "build": ownBuild]
    case "hostname":
        try setHostname(req["name"])
        log("now \(req["name"] as! String)")
        return ["ok": true]
    case "identity":
        if let name = req["name"] as? String, name != hostname() { try setHostname(name) }
        if let time = req["time"] as? Double { try setClock(time) }
        log("restored as \(req["name"] as? String ?? hostname())")
        return ["ok": true]
    case "authorizedKeys":
        let n = try setAuthorizedKeys(req["lines"])
        log("authorized_keys of \(sshUser) replaced (\(n) lines)")
        return ["ok": true, "lines": n]
    case "resolver":
        log(try setResolver(req))
        return ["ok": true]
    case "integrations":
        let on = try setIntegrations(req)
        log("integrations: \(on.isEmpty ? "none" : on.joined(separator: ", "))")
        return ["ok": true, "list": on.count, "known": knownIntegrations]
    case "stats":
        return stats()
    case "growDisk":
        let total = try growDisk()
        log("disk grown to \(total) bytes")
        return ["ok": true, "diskTotalBytes": total]
    case "volumes":
        return ["ok": true, "volumes": try setUpVolumes(req["names"])]
    case "update":
        try takeUpdate(req)
        log("a newer agent was put in place (build \(req["build"] as? String ?? "")); starting it")
        // launchd keeps the agent alive: this one ends, the new one starts.
        afterAnswer = { exit(0) }
        return ["ok": true]
    case "poweroff":
        log("powering off for the host")
        afterAnswer = { _ = try? run("/sbin/shutdown", ["-h", "now"]) }
        return ["ok": true]
    case let op:
        throw AgentError(description: "unknown op \(op.map { "'\($0)'" } ?? "(none)")")
    }
}

/// Every op runs one at a time: none of them is slow enough to hold another up.
let oneAtATime = NSLock()

func readLine(_ fd: Int32) -> Data? {
    var line = Data()
    var byte: UInt8 = 0
    while read(fd, &byte, 1) == 1 {
        if byte == UInt8(ascii: "\n") { return line }
        line.append(byte)
        // An update carries the agent itself, a few hundred KB in base64.
        if line.count > 16 << 20 { return nil }
    }
    return line.isEmpty ? nil : line
}

func serve(_ fd: Int32) {
    defer { close(fd) }
    guard let line = readLine(fd) else { return }
    var reply: [String: Any]
    var after: (() -> Void)?
    oneAtATime.lock()
    do {
        guard let req = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw AgentError(description: "a request is one JSON object")
        }
        reply = try handle(req)
    } catch {
        reply = ["ok": false, "error": "\(error)"]
    }
    after = afterAnswer
    afterAnswer = nil
    oneAtATime.unlock()
    var out = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data(#"{"ok":false,"error":"unanswerable"}"#.utf8)
    out.append(UInt8(ascii: "\n"))
    out.withUnsafeBytes { _ = write(fd, $0.baseAddress, out.count) }
    after?()
}

func listen() -> Int32 {
    let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
    guard fd >= 0 else { log("socket: \(String(cString: strerror(errno)))"); exit(1) }
    var addr = sockaddr_vm()
    addr.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
    addr.svm_family = sa_family_t(AF_VSOCK)
    addr.svm_port = port
    addr.svm_cid = VMADDR_CID_ANY
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
    }
    guard bound == 0, Darwin.listen(fd, 8) == 0 else { log("bind vsock port \(port): \(String(cString: strerror(errno)))"); exit(1) }
    return fd
}

@main
enum KvboxAgent {
    static func main() {
        // What an update runs before it puts a new agent in place, and what the host's installer may ask.
        if CommandLine.arguments.dropFirst().first == "build" {
            print(ownBuild)
            exit(0)
        }
        signal(SIGPIPE, SIG_IGN)
        log("build \(ownBuild)")
        // A box never sleeps: nobody is at its screen, and a sleeping Mac drops its network and the host's channel.
        do { try run("/usr/bin/pmset", ["-a", "sleep", "0", "disksleep", "0", "displaysleep", "0"]) } catch { log("pmset: \(error)") }
        let server = listen()
        log("listening on vsock port \(port)")
        while true {
            let conn = accept(server, nil, nil)
            if conn < 0 { usleep(100_000); continue }
            Thread.detachNewThread { serve(conn) }
        }
    }
}
