// kvbox-credential for macOS (kvbox #274): asks the box's host for the credential of an integration, as
// base/rootfs/usr/local/bin/kvbox-credential does in a Linux box, with the same answers and exit codes:
//
//   kvbox-credential github            # the answer as one JSON line (or: claude)
//   kvbox-credential --token github    # the token alone; prints nothing when there is none
//
// Nothing is kept in the box: each call asks the host over vsock, the one channel that is this box's alone (host
// CID 2, port 53; one JSON line each way). Any user in the box may ask. The answer is
// {"ok": true, "kind", "token", "expiresAt"?, "identity"?} or {"ok": false, "code", "message", "connected"?}, and
// the exit code says which:
//   0 a credential     3 off (not turned on for this box)     4 not-connected (the account is not)
//   5 needs-reconnect  6 unavailable (never for this box, or the host could not say)
//
// Called as git-credential-kvbox (/usr/local/lib/kvbox/git-credential-kvbox is a link to it) it is git's credential
// helper for https://github.com, named in /etc/gitconfig: git calls it with `get`, `store` or `erase` and the
// request on stdin, and only `get` does anything. With no token it prints nothing, and git goes on to the user's
// own helpers and then asks. Swift and not Python: whether Xcode's python3 can open a vsock socket is not known.
import Darwin
import Foundation

let hostCid: UInt32 = 2
let hostPort: UInt32 = 53
let timeoutSec = 20.0
let exitCodes: [String: Int32] = ["off": 3, "not-connected": 4, "needs-reconnect": 5, "unavailable": 6]
// No listener on the host, or a Mac that is not a kvbox box.
let noAnswer = #"{"ok": false, "code": "unavailable", "message": "this box's host does not answer for integrations"}"#

enum Mode { case answer, token, git }

func complain(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
}

/// The host's answer line, or nil when there was none.
func ask(_ integration: String) -> String? {
    guard var request = try? JSONSerialization.data(withJSONObject: ["op": "credential", "integration": integration]) else { return nil }
    request.append(UInt8(ascii: "\n"))
    let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var addr = sockaddr_vm()
    addr.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
    addr.svm_family = sa_family_t(AF_VSOCK)
    addr.svm_port = hostPort
    addr.svm_cid = hostCid
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
    }
    guard connected == 0 else { return nil }
    let sent = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    guard sent == request.count else { return nil }
    var line = Data()
    var byte: UInt8 = 0
    while read(fd, &byte, 1) == 1 {
        if byte == UInt8(ascii: "\n") { break }
        line.append(byte)
        if line.count > 1 << 20 { return nil }
    }
    return String(data: line, encoding: .utf8)
}

func parse(_ line: String) -> [String: Any]? {
    guard let answer = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], answer["ok"] is Bool else { return nil }
    return answer
}

/// Held by whoever ends the program: the answer and the time limit may come together.
let ending = NSLock()

/// Says what the host answered, in the way `mode` asks for, and ends.
func finish(_ said: String?, _ mode: Mode) -> Never {
    ending.lock()
    var line = noAnswer
    if let said, parse(said) != nil { line = said }
    let answer = parse(line) ?? [:]
    let ok = answer["ok"] as? Bool == true
    let token = answer["token"] as? String ?? ""
    let code = answer["code"] as? String ?? ""
    switch mode {
    case .answer:
        print(line)
    case .token:
        if ok { print(token) }
    case .git:
        if ok, !token.isEmpty {
            print("username=x-access-token")
            print("password=\(token)")
        } else if code == "off", answer["connected"] as? Bool == true {
            var buf = [CChar](repeating: 0, count: 256)
            gethostname(&buf, buf.count)
            complain("kvbox: GitHub is connected but not turned on for this box: kvbox vm set \(String(cString: buf)) --integration github")
        } else if code == "needs-reconnect" {
            complain("kvbox: GitHub no longer accepts the connected account: connect it again in the kvbox web app (Integrations)")
        }
        exit(0)
    }
    exit(ok ? 0 : exitCodes[code] ?? 6)
}

/// Asks and ends. The time limit is for all of it: a connection the host never takes would otherwise hold git.
func answer(_ integration: String, _ mode: Mode) -> Never {
    DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSec) { finish(nil, mode) }
    finish(ask(integration), mode)
}

/// Whether git asks for a login at GitHub over HTTPS: the request is key=value lines on stdin.
func gitAsksForGitHub() -> Bool {
    var request: [String: String] = [:]
    for line in String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n") {
        let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if pair.count == 2 { request[String(pair[0])] = String(pair[1]) }
    }
    return request["protocol"] == "https" && ["github.com", "gist.github.com"].contains(request["host"] ?? "")
}

signal(SIGPIPE, SIG_IGN)
let args = Array(CommandLine.arguments.dropFirst())
if (CommandLine.arguments[0] as NSString).lastPathComponent == "git-credential-kvbox" {
    guard args.first == "get", gitAsksForGitHub() else { exit(0) }
    answer("github", .git)
}
let names = args.filter { !$0.hasPrefix("-") }
guard names.count == 1 else {
    complain("usage: kvbox-credential [--token] <integration>   (e.g. github)")
    exit(2)
}
answer(names[0], args.contains("--token") ? .token : .answer)
