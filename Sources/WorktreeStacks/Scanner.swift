import Darwin
import Foundation

struct Listener { let pid: Int32; let command: String }

enum Ports {
    /// Listening TCP ports of this user's processes, with the process holding each.
    static func listening() -> [Int: Listener] {
        var result: [Int: Listener] = [:]
        var pid: Int32 = 0, command = ""
        let out = Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"], mergeStderr: false).1
        for line in out.split(separator: "\n") {
            switch line.first ?? " " {
            case "p": pid = Int32(line.dropFirst()) ?? 0
            case "c": command = String(line.dropFirst())
            case "n": if let port = Int(line.split(separator: ":").last ?? "") { result[port] = Listener(pid: pid, command: command) }
            default: break
            }
        }
        return result
    }
}

struct Worktree: Identifiable, Hashable {
    var id: String { path }
    let path: String
    /// The main checkout of the repository this worktree belongs to.
    let repo: String
    let branch: String
    let lastChange: Date
    var isMain: Bool { path == repo }
    var shortName: String { (path as NSString).lastPathComponent }
    var name: String { isMain ? "\(shortName) (main checkout)" : shortName }
}

struct StackInfo {
    /// Set for stacks started by Worktree Stacks; nil for ones found running from elsewhere.
    var managed: StackState?
    /// Ports this stack is listening on.
    var listening: [Int] = []
    /// Processes of a stack started elsewhere.
    var pids: Set<Int32> = []

    var isExternal: Bool { managed == nil }
    var slot: Int? { managed?.slot }
    var isReady: Bool {
        guard let m = managed else { return !listening.isEmpty }
        return m.phase == "running" && Set(m.ports.values).isSubset(of: Set(listening))
    }
}

enum Scanner {
    /// The main checkout of the repository containing `folder` (which may be any worktree), or nil.
    static func mainCheckout(of folder: String) -> String? {
        let (status, out) = Shell.tool(["git", "-C", folder, "worktree", "list", "--porcelain"], timeout: 20)
        guard status == 0, let first = out.split(separator: "\n").first, first.hasPrefix("worktree ") else { return nil }
        return String(first.dropFirst(9))
    }

    static func worktrees(repo: String) -> [Worktree] {
        let (status, out) = Shell.tool(["git", "-C", repo, "worktree", "list", "--porcelain"], timeout: 20)
        guard status == 0 else { return [] }
        var result: [Worktree] = []
        var main: String?
        for block in out.components(separatedBy: "\n\n") {
            var path = "", branch = "(detached)", skip = false
            for line in block.split(separator: "\n").map(String.init) {
                if line.hasPrefix("worktree ") { path = String(line.dropFirst(9)) }
                if line.hasPrefix("branch ") { branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
                if line.hasPrefix("prunable") || line == "bare" { skip = true }
            }
            guard !path.isEmpty else { continue }
            if main == nil { main = path }
            guard !skip, FileManager.default.fileExists(atPath: path) else { continue }
            result.append(Worktree(path: path, repo: main ?? path, branch: branch, lastChange: lastChange(path)))
        }
        return result
    }

    static func lastChange(_ path: String) -> Date {
        let fm = FileManager.default
        var gitDir = path + "/.git"
        if let s = try? String(contentsOfFile: gitDir, encoding: .utf8), s.hasPrefix("gitdir: ") {
            gitDir = s.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
            if !gitDir.hasPrefix("/") { gitDir = path + "/" + gitDir }
        }
        let dates = ["index", "HEAD", "logs/HEAD"].compactMap {
            (try? fm.attributesOfItem(atPath: gitDir + "/" + $0))?[.modificationDate] as? Date
        }
        return dates.max() ?? .distantPast
    }

    /// Keywords from each repository's "detect" list, for finding stacks started outside the app.
    static func keywords(for worktrees: [Worktree]) -> [String] {
        var result = Set<String>()
        for main in Set(worktrees.map(\.repo)) {
            if let loaded = try? ConfigLoader.load(worktree: main, main: main) { result.formUnion(loaded.0.detect ?? []) }
        }
        return Array(result)
    }

    /// Stacks started by Worktree Stacks whose supervisor is still alive. Removes stale state files.
    static func liveStates() -> [StackState] {
        let fm = FileManager.default
        var result: [StackState] = []
        for file in (try? fm.contentsOfDirectory(atPath: Paths.state)) ?? [] where file.hasSuffix(".json") {
            let path = Paths.state + "/" + file
            guard let s = StackState.read(path) else { continue }
            if Spawn.isAlive(s.pid) { result.append(s) } else { try? fm.removeItem(atPath: path) }
        }
        return result
    }

    /// Longest worktree path that `text` lives under.
    static func owner(of text: String, in paths: [String]) -> String? {
        paths.filter { p in
            var range = text.startIndex..<text.endIndex
            while let r = text.range(of: p, range: range) {
                if r.upperBound == text.endIndex || "/ '\"".contains(text[r.upperBound]) { return true }
                range = r.upperBound..<text.endIndex
            }
            return false
        }.max { $0.count < $1.count }
    }

    /// Apps that often sit in a worktree but are never part of a stack.
    static let excluded = ["Contents/MacOS/claude", "Claude.app/Contents", "Code Helper", "Cursor Helper",
                           "Contents/MacOS/WorktreeStacks", "shell-snapshots", "Contents/MacOS/Electron"]

    /// Running stacks per worktree path, and open Claude Code sessions per worktree path.
    static func scan(worktrees: [Worktree], keywords: [String]) -> (stacks: [String: StackInfo], claude: [String: Int]) {
        let paths = worktrees.map(\.path)
        var all: [Int32: String] = [:], commands: [Int32: String] = [:]
        for line in Shell.run("/bin/ps", ["-axo", "pid=,command="], mergeStderr: false).1.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard let sp = s.firstIndex(of: " "), let pid = Int32(s[..<sp]) else { continue }
            let command = String(s[sp...]).trimmingCharacters(in: .whitespaces)
            all[pid] = command
            if !excluded.contains(where: { command.contains($0) }) { commands[pid] = command }
        }
        let listeners = Ports.listening()
        var portsByPid: [Int32: [Int]] = [:]
        for (port, l) in listeners { portsByPid[l.pid, default: []].append(port) }

        var stacks: [String: StackInfo] = [:]
        for s in liveStates() {
            // A recycled pid that isn't a supervisor: the stack is gone.
            if let command = all[s.pid], !command.contains("--run") {
                try? FileManager.default.removeItem(atPath: Paths.stateFile(s.worktree))
                continue
            }
            let ports = Set(s.ports.values)
            stacks[s.worktree] = StackInfo(managed: s, listening: listeners.keys.filter { ports.contains($0) }.sorted())
        }

        // Stacks started outside the app: a listening process whose working directory and command
        // line both point into the worktree, plus processes matching the repo's "detect" keywords.
        let unmanaged = paths.filter { stacks[$0] == nil }
        // Match against every worktree, then keep only unmanaged owners: matching against the unmanaged
        // ones alone credits a managed worktree's processes to a checkout its folder sits inside.
        let unmanagedSet = Set(unmanaged)
        func unmanagedOwner(_ text: String) -> String? { owner(of: text, in: paths).flatMap { unmanagedSet.contains($0) ? $0 : nil } }
        if !unmanaged.isEmpty {
            let candidates = portsByPid.keys.filter { commands[$0] != nil }
            if !candidates.isEmpty {
                let list = candidates.map(String.init).joined(separator: ",")
                var current: Int32 = 0
                for line in Shell.run("/usr/sbin/lsof", ["-a", "-p", list, "-d", "cwd", "-Fpn"], mergeStderr: false).1.split(separator: "\n") {
                    if line.hasPrefix("p") { current = Int32(line.dropFirst()) ?? 0 }
                    if line.hasPrefix("n"), let wt = unmanagedOwner(String(line.dropFirst())),
                       let command = commands[current], unmanagedOwner(command) == wt {
                        stacks[wt, default: StackInfo()].pids.insert(current)
                        stacks[wt]!.listening.append(contentsOf: portsByPid[current] ?? [])
                    }
                }
            }
            if !keywords.isEmpty {
                for (pid, command) in commands where keywords.contains(where: { command.contains($0) }) {
                    if let wt = unmanagedOwner(command) { stacks[wt, default: StackInfo()].pids.insert(pid) }
                }
            }
            for k in unmanaged where stacks[k] != nil { stacks[k]!.listening = Array(Set(stacks[k]!.listening)).sorted() }
        }

        return (stacks, claudeSessions(all: all, paths: paths))
    }

    /// Claude Code sessions per worktree, by the session process's working directory.
    private static func claudeSessions(all: [Int32: String], paths: [String]) -> [String: Int] {
        let pids = all.compactMap { pid, command -> Int32? in
            let exe = command.components(separatedBy: " --").first ?? command
            return exe.hasSuffix("claude.app/Contents/MacOS/claude") || exe == "claude" || exe.hasSuffix("/bin/claude") ? pid : nil
        }
        guard !pids.isEmpty else { return [:] }
        var result: [String: Int] = [:]
        let list = pids.map(String.init).joined(separator: ",")
        for line in Shell.run("/usr/sbin/lsof", ["-a", "-p", list, "-d", "cwd", "-Fn"], mergeStderr: false).1.split(separator: "\n") where line.hasPrefix("n") {
            if let wt = owner(of: String(line.dropFirst()), in: paths) { result[wt, default: 0] += 1 }
        }
        return result
    }
}

enum StackControl {
    /// Stops a stack. Managed stacks: TERM the supervisor, which stops its processes; KILL everything
    /// if it hasn't exited after its timeout. External stacks: TERM their processes, KILL after 8s.
    static func stop(_ info: StackInfo, path: String, worktrees: [Worktree], keywords: [String]) {
        if let m = info.managed {
            kill(m.pid, SIGTERM)
            let deadline = Date().addingTimeInterval(m.stopTimeout + 5)
            while Date() < deadline, Spawn.isAlive(m.pid) { usleep(250_000) }
            if Spawn.isAlive(m.pid) {
                for g in m.groups { kill(-g, SIGKILL) }
                kill(m.pid, SIGKILL)
                try? FileManager.default.removeItem(atPath: Paths.stateFile(m.worktree))
            }
            return
        }
        for pid in info.pids { kill(pid, SIGTERM) }
        for _ in 0..<16 {
            usleep(500_000)
            if Scanner.scan(worktrees: worktrees, keywords: keywords).stacks[path] == nil { return }
        }
        if let left = Scanner.scan(worktrees: worktrees, keywords: keywords).stacks[path] {
            for pid in left.pids { kill(pid, SIGKILL) }
        }
    }
}
