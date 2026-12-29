// The names of kvbox's own domain inside a macOS box (kvbox #273): `<name>.kvbox` and `<name>.<slug>.kvbox` are
// answered by the box's host, everything else by the box's normal resolver. macOS has a file for exactly that,
// /etc/resolver/<domain> (man 5 resolver): lookups under that domain, and only those, go to the server it names.
//
//   {"op": "resolver", "domain": "kvbox", "server": "172.30.0.17", "port": 10053}  -> {"ok": true}
//
// The file is on the box's disk, so it outlives a restart and a wake; the host says it again at each boot, since a
// box that moved to another address has another gateway. `dig` and `nslookup` do not read these files: `dscacheutil
// -q host -a name <name>.kvbox` asks as programs do.
import Darwin
import Foundation

let resolverDir = "/etc/resolver"

/// Writes the domain's file, whole or not at all, and gives a line for the log. Every field ends up in a file name
/// or a line of the file, so each is checked: a plain label, an IPv4 address, a port.
func setResolver(_ req: [String: Any]) throws -> String {
    guard let domain = req["domain"] as? String, domain.range(of: "\\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\z", options: .regularExpression) != nil else {
        throw AgentError(description: "resolver: 'domain' must be a single DNS label in lower case")
    }
    var address = in_addr()
    guard let server = req["server"] as? String, server.range(of: "\\A[0-9]{1,3}(\\.[0-9]{1,3}){3}\\z", options: .regularExpression) != nil,
          inet_pton(AF_INET, server, &address) == 1 else {
        throw AgentError(description: "resolver: 'server' must be an IPv4 address")
    }
    guard let port = req["port"] as? Int, port >= 1, port <= 65535 else {
        throw AgentError(description: "resolver: 'port' must be a port between 1 and 65535")
    }
    try FileManager.default.createDirectory(atPath: resolverDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    // Written beside the folder, not in it: macOS takes every file in there for a domain.
    let path = resolverDir + "/" + domain, tmp = "/etc/.kvbox-resolver.tmp"
    let body = "nameserver \(server)\nport \(port)\ntimeout 2\n"
    guard FileManager.default.createFile(atPath: tmp, contents: body.data(using: .utf8), attributes: [.posixPermissions: 0o644]) else {
        throw AgentError(description: "resolver: cannot write \(tmp)")
    }
    guard rename(tmp, path) == 0 else { throw AgentError(description: "resolver: cannot replace \(path): \(String(cString: strerror(errno)))") }
    return "names under .\(domain) are asked of \(server) port \(port)"
}
