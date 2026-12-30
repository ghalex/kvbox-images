// The integrations turned on for a macOS box (kvbox #274): accounts its owner connected in the web app (GitHub,
// Claude Code). The same request, files and answer as the Linux agent's:
//
//   {"op": "integrations", "list": ["github"], "identity": {"name": "Ada", "email": "ada@example.com"}}
//                                       -> {"ok": true, "list": 1, "known": ["github", "claude"]}
//
// Sent whenever the list changes and each time the box comes up; the whole list replaces the previous one. It never
// holds a credential: programs in the box ask the host for one each time (kvbox-credential.swift). The list is kept
// in /etc/kvbox/integrations, one name a line. While "github" is in it, /etc/kvbox/gitconfig (included by
// /etc/gitconfig) sends SSH-style GitHub URLs over HTTPS, where the credential helper answers, and sets who commits
// from "identity" (absent for a connection that names nobody); when it is not, that file is removed. While "claude"
// is in it, ~/.claude.json is marked as onboarded, so the `claude` wrapper's first start goes straight in.
import Darwin
import Foundation

let integrationsFile = "/etc/kvbox/integrations"
let gitInclude = "/etc/kvbox/gitconfig"
let knownIntegrations = ["github", "claude"]

/// Written beside the file and put in its place, so a reader finds the old one or the new one, whole.
func writeWhole(_ path: String, _ body: Data, mode: Int, uid: uid_t = 0, gid: gid_t = 0) throws {
    let tmp = path + ".tmp"
    guard FileManager.default.createFile(atPath: tmp, contents: body, attributes: [.posixPermissions: mode]) else {
        throw AgentError(description: "integrations: cannot write \(tmp)")
    }
    chown(tmp, uid, gid)
    guard rename(tmp, path) == 0 else {
        throw AgentError(description: "integrations: cannot replace \(path): \(String(cString: strerror(errno)))")
    }
}

/// Claude Code's own state file: only the onboarding flag is set, everything else in it is kept. A file that is not
/// JSON is the user's business and is left alone.
func markClaudeOnboarded() throws {
    guard let pw = getpwnam(sshUser) else { throw AgentError(description: "no user \(sshUser)") }
    let path = String(cString: pw.pointee.pw_dir) + "/.claude.json"
    let uid = pw.pointee.pw_uid, gid = pw.pointee.pw_gid
    var state: [String: Any] = [:]
    if FileManager.default.fileExists(atPath: path) {
        guard let body = FileManager.default.contents(atPath: path),
              let kept = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
        state = kept
    }
    if state["hasCompletedOnboarding"] as? Bool == true { return }
    state["hasCompletedOnboarding"] = true
    var body = try JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .withoutEscapingSlashes])
    body.append(UInt8(ascii: "\n"))
    try writeWhole(path, body, mode: 0o600, uid: uid, gid: gid)
}

/// A git config value in double quotes: one line, `\` and `"` escaped.
func gitQuoted(_ value: String) -> String {
    var out = ""
    for c in value.unicodeScalars {
        switch c {
        case "\r", "\n", "\0": out += " "
        case "\\": out += "\\\\"
        case "\"": out += "\\\""
        default: out.unicodeScalars.append(c)
        }
    }
    return "\"\(out)\""
}

/// Answers the names now on for the box.
func setIntegrations(_ req: [String: Any]) throws -> [String] {
    guard let names = req["list"] as? [String],
          names.allSatisfy({ $0.range(of: "\\A[a-z][a-z0-9-]{0,31}\\z", options: .regularExpression) != nil }) else {
        throw AgentError(description: "integrations: 'list' must be a list of names")
    }
    var who: (name: String, email: String)?
    if let given = req["identity"], !(given is NSNull) {
        guard let identity = given as? [String: Any], let name = identity["name"] as? String, let email = identity["email"] as? String else {
            throw AgentError(description: "integrations: 'identity' must be {name, email}")
        }
        if !name.isEmpty, !email.isEmpty { who = (name, email) }
    }
    try FileManager.default.createDirectory(atPath: "/etc/kvbox", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    try writeWhole(integrationsFile, Data(names.map { $0 + "\n" }.joined().utf8), mode: 0o644)
    if names.contains("github") {
        var text = "# Written by kvbox-agent while GitHub is turned on for this box; do not edit, it is replaced.\n"
            + "[url \"https://github.com/\"]\n"
            + "\tinsteadOf = git@github.com:\n"
            + "\tinsteadOf = ssh://git@github.com/\n"
        if let who { text += "[user]\n\tname = \(gitQuoted(who.name))\n\temail = \(gitQuoted(who.email))\n" }
        try writeWhole(gitInclude, Data(text.utf8), mode: 0o644)
    } else if unlink(gitInclude) != 0, errno != ENOENT {
        throw AgentError(description: "integrations: cannot remove \(gitInclude): \(String(cString: strerror(errno)))")
    }
    if names.contains("claude") { try markClaudeOnboarded() }
    return names
}
