// kvbox-agent's own build, and taking a newer one from the host (kvbox: agent updates for Mac boxes). A box's disk
// is a copy of its image's, so its agent is the one the image was built with, for as long as the box lives; what
// the host learns to ask of a box later would never reach it. So the agent says which build it is (the SHA-256 of
// its own program, in "ping"), and the host, which keeps the current agent beside its images, sends that one to a
// box whose build differs:
//
//   {"op": "update", "build": "<sha256 of the program>", "program": "<the program, base64>"}  -> {"ok": true}
//
// The program is checked against `build`, written beside the agent, run once (`kvbox-agent build` prints its build
// and exits) and only then put in the agent's place: a program that does not run here would leave the box with no
// agent at all. After the answer this process ends, and launchd (KeepAlive) starts the new one.
import CryptoKit
import Darwin
import Foundation

let agentPath = "/usr/local/sbin/kvbox-agent"

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// This process's own program, read once at start: the file is replaced under a running agent by an update.
let ownBuild: String = {
    guard let path = Bundle.main.executablePath, let program = FileManager.default.contents(atPath: path) else { return "" }
    return sha256Hex(program)
}()

func takeUpdate(_ req: [String: Any]) throws {
    guard let build = req["build"] as? String, build.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
          let text = req["program"] as? String, let program = Data(base64Encoded: text), !program.isEmpty else {
        throw AgentError(description: "update: 'build' is the SHA-256 of 'program', the new agent in base64")
    }
    guard sha256Hex(program) == build else { throw AgentError(description: "update: the program is not the build it was said to be") }
    let new = agentPath + ".new"
    try? FileManager.default.removeItem(atPath: new)
    guard FileManager.default.createFile(atPath: new, contents: program, attributes: [.posixPermissions: 0o755]) else {
        throw AgentError(description: "update: cannot write \(new)")
    }
    chown(new, 0, 0)
    do {
        let said = try run(new, ["build"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard said == build else { throw AgentError(description: "it says it is build '\(said)'") }
    } catch {
        try? FileManager.default.removeItem(atPath: new)
        throw AgentError(description: "update: the new agent does not run in this box (\(error)); the box keeps the agent it has")
    }
    guard rename(new, agentPath) == 0 else {
        let why = String(cString: strerror(errno))
        try? FileManager.default.removeItem(atPath: new)
        throw AgentError(description: "update: cannot replace \(agentPath): \(why)")
    }
}
