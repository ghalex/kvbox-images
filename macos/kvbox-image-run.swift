// kvbox-image run and agent (kvbox #266): the image is booted once on the Mac that makes it, so Xcode and Homebrew
// can be installed into it (provision.sh). Borrowed from kvbox's own helper for macOS boxes, kvbox-vz.
//
//   kvbox-image run <dir> --vsock <socket> [--mac <aa:bb:..>] [--cpus <n>] [--memory-mib <n>]
//       Boots the VM in <dir> (disk.img, aux.img, hardware-model, machine-id) with no window, behind the Mac's own
//       NAT network, and prints `up` once it runs. A <dir> without a machine-id gets a new one, as a box does.
//       <socket> is the guest's vsock with the handshake kvbox uses: `CONNECT <port>\n`, then `OK <port>\n` and
//       the guest port's stream. Exits 0 when the guest shuts down (the agent's poweroff); SIGTERM cuts the power
//       and exits. Never kill it outright: the network it holds is then kept from the next VM for a while.
//   kvbox-image agent <socket> '<json>'
//       One request to the kvbox-agent in the guest (vsock port 52) through that socket. Prints the answer; exits
//       1 when the agent does not answer or answers "ok": false.
import Foundation
import Virtualization

// MARK: run

struct RunSpec {
    let dir: URL
    let vsock: String
    let mac: VZMACAddress
    let cpus: Int
    let memoryMib: UInt64
}

func parseRun(_ args: [String]) -> RunSpec {
    var values: [String: String] = [:]
    var i = 1
    while i < args.count {
        guard args[i].hasPrefix("--"), i + 1 < args.count else { fail("run: bad argument \(args[i])") }
        values[args[i]] = args[i + 1]
        i += 2
    }
    guard let vsock = values["--vsock"] else { fail("run wants --vsock <socket>") }
    let mac: VZMACAddress
    if let given = values["--mac"] {
        guard let parsed = VZMACAddress(string: given) else { fail("--mac is not a MAC address") }
        mac = parsed
    } else {
        mac = VZMACAddress.randomLocallyAdministered()
    }
    guard let cpus = Int(values["--cpus"] ?? "4"), let mib = UInt64(values["--memory-mib"] ?? "8192") else {
        fail("--cpus and --memory-mib want numbers")
    }
    return RunSpec(dir: URL(fileURLWithPath: args[0]), vsock: vsock, mac: mac, cpus: cpus, memoryMib: mib)
}

func configuration(_ spec: RunSpec) -> VZVirtualMachineConfiguration {
    let file = { (name: String) in spec.dir.appendingPathComponent(name) }
    guard let modelData = try? Data(contentsOf: file("hardware-model")),
          let model = VZMacHardwareModel(dataRepresentation: modelData) else {
        fail("\(spec.dir.path) has no hardware-model of a macOS VM")
    }
    let id: VZMacMachineIdentifier
    if let data = try? Data(contentsOf: file("machine-id")) {
        guard let known = VZMacMachineIdentifier(dataRepresentation: data) else { fail("\(file("machine-id").path) is not a machine identity") }
        id = known
    } else {
        id = VZMacMachineIdentifier()
        do { try id.dataRepresentation.write(to: file("machine-id")) } catch { fail("cannot write \(file("machine-id").path): \(error.localizedDescription)") }
    }
    let platform = VZMacPlatformConfiguration()
    platform.hardwareModel = model
    platform.machineIdentifier = id
    platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: file("aux.img"))

    let config = VZVirtualMachineConfiguration()
    config.platform = platform
    config.bootLoader = VZMacOSBootLoader()
    config.cpuCount = min(max(spec.cpus, VZVirtualMachineConfiguration.minimumAllowedCPUCount), VZVirtualMachineConfiguration.maximumAllowedCPUCount)
    config.memorySize = min(max(spec.memoryMib << 20, VZVirtualMachineConfiguration.minimumAllowedMemorySize), VZVirtualMachineConfiguration.maximumAllowedMemorySize)
    // No window is ever shown, but macOS wants a display to boot its login session.
    let graphics = VZMacGraphicsDeviceConfiguration()
    graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 1920, heightInPixels: 1200, pixelsPerInch: 80)]
    config.graphicsDevices = [graphics]
    let nic = VZVirtioNetworkDeviceConfiguration()
    nic.macAddress = spec.mac
    nic.attachment = VZNATNetworkDeviceAttachment()
    config.networkDevices = [nic]
    config.keyboards = [VZUSBKeyboardConfiguration()]
    config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
    config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    do {
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(
            attachment: try VZDiskImageStorageDeviceAttachment(url: file("disk.img"), readOnly: false))]
        try config.validate()
    } catch {
        fail("the VM in \(spec.dir.path) cannot be started: \(error.localizedDescription)")
    }
    return config
}

final class Watcher: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        say("the guest shut down")
        exit(0)
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        fail("the VM stopped: \(error.localizedDescription)")
    }
}

// Kept alive for the life of the process.
var keep: [AnyObject] = []
var streams: [ObjectIdentifier: VZVirtioSocketConnection] = [:]

/// Every Virtualization.framework object is made and used on the main queue.
@MainActor
func run(_ spec: RunSpec) {
    let vm = VZVirtualMachine(configuration: configuration(spec))
    let watcher = Watcher()
    vm.delegate = watcher
    keep += [vm, watcher]
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    for sig in [SIGTERM, SIGINT] {
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { vm.stop { _ in exit(0) } }
        source.resume()
        keep.append(source)
    }
    vm.start { result in
        if case .failure(let error) = result { fail("the VM did not start: \(error.localizedDescription)") }
        keep.append(listenUnix(spec.vsock) { vsockBridge(vm, $0) })
        say("up")
    }
}

/// `CONNECT <port>\n` from the client, then `OK <port>\n` and the guest port's stream.
@MainActor
func vsockBridge(_ vm: VZVirtualMachine, _ fd: Int32) {
    setReadTimeout(fd, seconds: 2)   // read on the main queue: a silent client must not hold the VM up
    guard let line = readLine(fd), line.hasPrefix("CONNECT "),
          let port = UInt32(line.dropFirst(8).trimmingCharacters(in: .whitespaces)),
          let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
        writeLine(fd, "error: say CONNECT <port>")
        close(fd)
        return
    }
    device.connect(toPort: port) { result in
        switch result {
        case .success(let connection):
            setReadTimeout(fd, seconds: 0)
            writeLine(fd, "OK \(port)")
            let id = ObjectIdentifier(connection)
            streams[id] = connection
            splice(fd, connection.fileDescriptor) {
                close(fd)
                connection.close()
                streams[id] = nil
            }
        case .failure(let error):
            writeLine(fd, "error: \(error.localizedDescription)")
            close(fd)
        }
    }
}

// MARK: agent

func agent(_ socket: String, request: String) {
    guard var addr = unixAddress(socket) else { fail("socket path too long: \(socket)") }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { fail("no VM listens on \(socket)") }
    setReadTimeout(fd, seconds: 180)   // growDisk, the slowest op, takes up to two minutes
    writeLine(fd, "CONNECT 52")
    guard let hello = readLine(fd), hello.hasPrefix("OK ") else { fail("kvbox-agent in the guest is not up") }
    writeLine(fd, request)
    guard let answer = readLine(fd) else { fail("kvbox-agent gave no answer") }
    print(answer)
    let parsed = (try? JSONSerialization.jsonObject(with: Data(answer.utf8))) as? [String: Any]
    exit(parsed?["ok"] as? Bool == true ? 0 : 1)
}

// MARK: sockets

/// nil when the path does not fit a socket address (104 bytes on macOS).
func unixAddress(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    if bytes.count >= MemoryLayout.size(ofValue: addr.sun_path) { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes) }
    return addr
}

/// The socket appears at `path` only once it is listened on: its appearance is the VM being up.
func listenUnix(_ path: String, _ handle: @escaping (Int32) -> Void) -> DispatchSourceRead {
    let pending = path + ".new"
    unlink(path)
    unlink(pending)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard var addr = unixAddress(pending) else { fail("socket path too long: \(pending)") }
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if bound != 0 || listen(fd, 16) != 0 || rename(pending, path) != 0 { fail("cannot listen on \(path): \(String(cString: strerror(errno)))") }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setEventHandler {
        let client = accept(fd, nil, nil)
        if client >= 0 { handle(client) }
    }
    source.resume()
    return source
}

func setReadTimeout(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

/// One line, without its newline; nil when the other side says nothing (or not in the fd's read timeout).
func readLine(_ fd: Int32) -> String? {
    var line = [UInt8]()
    var byte: UInt8 = 0
    while read(fd, &byte, 1) == 1 {
        if byte == 10 { return String(decoding: line, as: UTF8.self) }
        line.append(byte)
        if line.count > 1 << 20 { return nil }
    }
    return line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
}

func writeLine(_ fd: Int32, _ text: String) {
    let bytes = Array((text + "\n").utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
}

/// Copies bytes both ways between two descriptors until either side ends, each way on a thread of its own.
func splice(_ a: Int32, _ b: Int32, done: @escaping @Sendable () -> Void) {
    let copy: @Sendable (Int32, Int32) -> Void = { from, to in
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(from, &buffer, buffer.count)
            if n <= 0 { break }
            var sent = 0
            while sent < n {
                let w = buffer[sent..<n].withUnsafeBytes { write(to, $0.baseAddress, $0.count) }
                if w <= 0 { break }
                sent += w
            }
            if sent < n { break }
        }
        shutdown(to, SHUT_WR)
    }
    let group = DispatchGroup()
    for (from, to) in [(a, b), (b, a)] {
        group.enter()
        Thread { copy(from, to); group.leave() }.start()
    }
    group.notify(queue: .main) { done() }
}
