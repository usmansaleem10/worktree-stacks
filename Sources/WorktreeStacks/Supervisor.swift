import Darwin
import Foundation

/// What a running supervisor records so the app, or a later instance of it, can find, show and stop the stack.
struct StackState: Codable {
    var pid: Int32
    var worktree: String
    var main: String
    var slot: Int
    var ports: [String: Int]
    var started: Date
    var groups: [Int32]
    var phase: String          // "setup", "starting" or "running"
    var stopTimeout: Double

    static func read(_ path: String) -> StackState? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(StackState.self, from: data)
    }

    func write() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: URL(fileURLWithPath: Paths.stateFile(worktree)), options: .atomic)
        }
    }
}

/// `WorktreeStacks --run <worktree> --main <main checkout> --slot <n> [--setup]`
///
/// Runs one stack in the foreground and writes everything to stdout, which the app points at the log.
/// Each process leads its own process group and its output is prefixed with its name. If one process
/// exits, the others are stopped; TERM, INT or HUP stop everything, with KILL after the timeout.
final class Supervisor {
    private let worktree: String
    private let main: String
    private let slot: Int
    private let setup: Bool

    private let lock = NSLock()
    private var groups: [pid_t: String] = [:]
    private var stopping = false
    private var state: StackState?
    private var stopTimeout: Double = 8
    private var nameWidth = 6
    private var signalSources: [DispatchSourceSignal] = []
    private let output = DispatchQueue(label: "worktree-stacks.output")
    private let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let ansi = try! NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]")

    static func main(_ args: [String]) -> Never {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let wt = value("--run"), let main = value("--main"), let slot = value("--slot").flatMap(Int.init), slot >= 0 else {
            FileHandle.standardError.write(Data("usage: WorktreeStacks --run <worktree> --main <main checkout> --slot <n> [--setup]\n".utf8))
            exit(2)
        }
        func absolute(_ p: String) -> String { URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL.path }
        Supervisor(worktree: absolute(wt), main: absolute(main), slot: slot, setup: args.contains("--setup")).run()
    }

    private init(worktree: String, main: String, slot: Int, setup: Bool) {
        self.worktree = worktree
        self.main = main
        self.slot = slot
        self.setup = setup
    }

    private func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        for (sig, name) in [(SIGTERM, "TERM"), (SIGINT, "INT"), (SIGHUP, "HUP")] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [unowned self] in
                self.log("received \(name), stopping")
                self.shutdown(0)
            }
            source.resume()
            signalSources.append(source)
        }
        Paths.ensure()
        Thread.detachNewThread { [self] in start() }
        dispatchMain()
    }

    // MARK: Output

    private func emit(_ name: String, _ text: String) {
        let clean = Self.ansi.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        output.sync {
            let padded = name.padding(toLength: max(nameWidth, name.count), withPad: " ", startingAt: 0)
            FileHandle.standardOutput.write(Data("\(clock.string(from: Date())) \(padded) | \(clean)\n".utf8))
        }
    }

    private func log(_ text: String) { emit("stacks", text) }

    /// Copies a child's output to the log line by line. The semaphore is signalled at end of file.
    @discardableResult
    private func pump(_ fd: Int32, name: String) -> DispatchSemaphore {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var pending = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    emit(name, String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex...newline)
                }
            }
            if !pending.isEmpty { emit(name, String(decoding: pending, as: UTF8.self)) }
            done.signal()
        }
        return done
    }

    // MARK: State

    private var isStopping: Bool { lock.lock(); defer { lock.unlock() }; return stopping }

    private func saveState(_ change: (inout StackState) -> Void = { _ in }) {
        lock.lock(); defer { lock.unlock() }
        guard var s = state else { return }
        change(&s)
        s.groups = Array(groups.keys)
        state = s
        s.write()
    }

    private func register(_ pid: pid_t, _ name: String) {
        lock.lock()
        groups[pid] = name
        let stop = stopping
        lock.unlock()
        if stop { kill(-pid, SIGKILL) }
        saveState()
    }

    private func unregister(_ pid: pid_t) {
        lock.lock(); groups[pid] = nil; lock.unlock()
        saveState()
    }

    // MARK: Start

    private func resolve(_ path: String) -> String {
        let p = (path as NSString).expandingTildeInPath
        if p.hasPrefix("/") { return p }
        if p.isEmpty || p == "." { return worktree }
        return worktree + "/" + p
    }

    private func spawnShell(_ command: String, cwd: String, env: [String: String], out: Int32) throws -> pid_t {
        var e = env
        e["WORKTREE_STACKS_CWD"] = cwd
        let script = "cd -- \"$WORKTREE_STACKS_CWD\" || exit 127\n" + command
        return try Spawn.start(["/bin/bash", "-c", script], env: e, stdout: out, stderr: out, newSession: false)
    }

    private func fail(_ message: String) {
        log("ERROR: \(message)")
        DispatchQueue.main.async { self.shutdown(1) }
    }

    private func start() {
        let fm = FileManager.default
        let loaded: (StackConfig, String)
        do { loaded = try ConfigLoader.load(worktree: worktree, main: main) } catch {
            return fail(error.localizedDescription)
        }
        let (config, configPath) = loaded
        stopTimeout = config.timeout
        let ports = config.ports(slot: slot)
        let sortedPorts = ports.sorted { $0.value < $1.value }
        let name = (worktree as NSString).lastPathComponent

        log("== \(config.name ?? name): \(name)  slot \(slot)  " + sortedPorts.map { "\($0.key) :\($0.value)" }.joined(separator: "  ")
            + "  setup=\(setup ? "yes" : "no")  \(Bundle.main.version)")
        log("config: \(configPath)")

        if let existing = StackState.read(Paths.stateFile(worktree)), existing.pid != getpid(), Spawn.isAlive(existing.pid) {
            return fail("a stack for this worktree is already running (pid \(existing.pid))")
        }
        let listening = Ports.listening()
        for (key, port) in sortedPorts {
            if let holder = listening[port] {
                return fail("port \(port) (\(key)) is already in use by \(holder.command) (pid \(holder.pid))")
            }
        }

        lock.lock()
        state = StackState(pid: getpid(), worktree: worktree, main: main, slot: slot, ports: ports, started: Date(),
                           groups: [], phase: setup ? "setup" : "starting", stopTimeout: stopTimeout)
        lock.unlock()
        saveState()

        let cache = Paths.cache(worktree)
        try? fm.createDirectory(atPath: cache, withIntermediateDirectories: true)
        var values = ["worktree": worktree, "main": main, "slot": String(slot), "name": name, "stateDir": cache]
        for (key, port) in ports { values["port.\(key)"] = String(port) }
        let vars = Vars(values: values)

        var env = Shell.environment
        for (k, v) in config.envDefaults ?? [:] where env[k] == nil { env[k] = vars.apply(v) }
        for (k, v) in config.env ?? [:] { env[k] = vars.apply(v) }
        if slot != 0 { for (k, v) in config.slotEnv ?? [:] { env[k] = vars.apply(v) } }
        let extraPath = (config.pathPrepend ?? []).map { resolve(vars.apply($0)) }
        if !extraPath.isEmpty { env["PATH"] = (extraPath + [env["PATH"] ?? ""]).joined(separator: ":") }
        env["WORKTREE_STACKS_SLOT"] = String(slot)
        env["WORKTREE_STACKS_WORKTREE"] = worktree
        env["WORKTREE_STACKS_MAIN"] = main
        for (key, port) in ports {
            let k = key.uppercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
            env["WORKTREE_STACKS_PORT_" + String(k)] = String(port)
        }

        if main != worktree {
            for rel in config.copyFromMain ?? [] {
                let dst = resolve(vars.apply(rel)), src = main + "/" + vars.apply(rel)
                guard !fm.fileExists(atPath: dst), fm.fileExists(atPath: src) else { continue }
                do {
                    try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    try fm.copyItem(atPath: src, toPath: dst)
                    log("copied \(rel) from the main checkout")
                } catch {
                    log("WARNING: couldn't copy \(rel) from the main checkout: \(error.localizedDescription)")
                }
            }
        }

        if setup {
            for (i, step) in (config.setup ?? []).enumerated() {
                if isStopping { return }
                let label = step.name ?? "step \(i + 1)"
                log("== setup: \(label)")
                let (r, w) = Spawn.pipe()
                let pid: pid_t
                do { pid = try spawnShell(vars.apply(step.run), cwd: resolve(vars.apply(step.cwd ?? ".")), env: env, out: w) } catch {
                    close(r); close(w)
                    return fail("couldn't run setup step \"\(label)\": \(error.localizedDescription)")
                }
                close(w)
                register(pid, "setup")
                let drained = pump(r, name: "setup")
                let status = Spawn.wait(pid)
                _ = drained.wait(timeout: .now() + 2)
                unregister(pid)
                if isStopping { return }
                if status != 0 { return fail("setup step \"\(label)\" \(Spawn.describe(status))") }
            }
            saveState { $0.phase = "starting" }
        }

        for requirement in config.requires ?? [] {
            if !requirement.anyOf.contains(where: { fm.fileExists(atPath: resolve(vars.apply($0))) }) {
                return fail(requirement.message ?? "\(requirement.anyOf.joined(separator: " or ")) is missing. Start again with Full setup.")
            }
        }

        var specs: [(name: String, run: String, cwd: String)] = (config.processes ?? []).map {
            ($0.name, vars.apply($0.run), resolve(vars.apply($0.cwd ?? ".")))
        }
        if let procfile = config.procfile {
            let path = resolve(vars.apply(procfile.path))
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                return fail("can't read the procfile \(procfile.path)")
            }
            let cwd = resolve(vars.apply(procfile.cwd ?? (procfile.path as NSString).deletingLastPathComponent))
            for line in text.split(whereSeparator: \.isNewline) {
                let l = line.trimmingCharacters(in: .whitespaces)
                guard !l.hasPrefix("#"), let colon = l.firstIndex(of: ":") else { continue }
                let name = l[..<colon].trimmingCharacters(in: .whitespaces)
                var command = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !command.isEmpty,
                      name.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) else { continue }
                for pair in procfile.replace?[name] ?? [] where pair.count == 2 {
                    command = command.replacingOccurrences(of: vars.apply(pair[0]), with: vars.apply(pair[1]))
                }
                if let extra = procfile.append?[name] { command += " " + vars.apply(extra) }
                specs.append((name, command, cwd))
            }
        }
        if let make = config.make {
            let args = make.args.map { " " + vars.apply($0) } ?? ""
            specs.append(("make", "make \(make.target)\(args)", resolve(vars.apply(make.cwd ?? "."))))
        }
        guard !specs.isEmpty else { return fail("the configuration has no processes to start") }
        nameWidth = max(6, specs.map { $0.name.count }.max() ?? 0)

        for spec in specs {
            if isStopping { return }
            let (r, w) = Spawn.pipe()
            let pid: pid_t
            do { pid = try spawnShell(spec.run, cwd: spec.cwd, env: env, out: w) } catch {
                close(r); close(w)
                return fail("couldn't start \(spec.name): \(error.localizedDescription)")
            }
            close(w)
            register(pid, spec.name)
            pump(r, name: spec.name)
            log("started \(spec.name) (pid \(pid)): \(spec.run)")
            Thread.detachNewThread { [self] in
                let status = Spawn.wait(pid)
                DispatchQueue.main.async { self.exited(spec.name, status: status) }
            }
        }
        saveState { $0.phase = "running" }
    }

    // MARK: Stop

    private func exited(_ name: String, status: Int32) {
        if isStopping { return }
        log("\(name) \(Spawn.describe(status)), stopping the other processes")
        shutdown(1)
    }

    /// Runs on the main queue. Never returns.
    private func shutdown(_ code: Int32) {
        lock.lock()
        if stopping { lock.unlock(); return }
        stopping = true
        let list = Array(groups.keys)
        let wroteState = state != nil
        lock.unlock()

        for g in list { kill(-g, SIGTERM) }
        let deadline = Date().addingTimeInterval(stopTimeout)
        while Date() < deadline, list.contains(where: { Spawn.groupAlive($0) }) { usleep(200_000) }
        let left = list.filter { Spawn.groupAlive($0) }
        if !left.isEmpty {
            log("still running after \(Int(stopTimeout))s, killing")
            for g in left { kill(-g, SIGKILL) }
        }
        if wroteState { try? FileManager.default.removeItem(atPath: Paths.stateFile(worktree)) }
        log(code == 0 ? "stopped" : "stopped after an error")
        output.sync {}
        exit(code)
    }
}
