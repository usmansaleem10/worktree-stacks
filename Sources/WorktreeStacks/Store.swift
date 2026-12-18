import AppKit
import SwiftUI

struct RepoGroup: Identifiable {
    var id: String { repo }
    let repo: String
    let items: [Worktree]
}

@MainActor
final class Store: ObservableObject {
    @Published var repos: [String] {
        didSet {
            UserDefaults.standard.set(repos, forKey: "repos")
            refresh(force: true)
        }
    }
    @Published var recentDays: Int {
        didSet { UserDefaults.standard.set(recentDays, forKey: "recentDays") }
    }
    @Published var worktrees: [Worktree] = []
    @Published var stacks: [String: StackInfo] = [:]
    @Published var claude: [String: Int] = [:]
    /// Worktrees whose last start failed or whose stack ended unexpectedly, with the reason from the log.
    @Published var failed: [String: String] = [:]
    @Published var busy: Set<String> = []
    @Published var search = ""
    @Published var loadingEnvironment = true

    private var launches: [String: Date] = [:]
    private var userStopped: Set<String> = []
    private var keywords: [String] = []
    private var lastWorktreeScan = Date.distantPast
    private var scanning = false
    private var timer: Timer?

    init() {
        Paths.ensure()
        let defaults = UserDefaults.standard
        var repos = defaults.stringArray(forKey: "repos") ?? []
        if repos.isEmpty, let legacy = defaults.string(forKey: "repoRoot") { repos = [legacy] }
        self.repos = repos
        self.recentDays = defaults.object(forKey: "recentDays") as? Int ?? 14
        DispatchQueue.global(qos: .userInitiated).async {
            _ = Shell.environment
            DispatchQueue.main.async {
                self.loadingEnvironment = false
                self.refresh(force: true)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    // MARK: Scanning

    func refresh(force: Bool = false) {
        guard !loadingEnvironment, !scanning || force else { return }
        scanning = true
        let rescan = force || Date().timeIntervalSince(lastWorktreeScan) > 60
        let known = worktrees, repos = repos, keywords = keywords
        DispatchQueue.global(qos: .userInitiated).async {
            var wts = known
            var kw = keywords
            if rescan {
                var seen = Set<String>()
                wts = repos.flatMap { Scanner.worktrees(repo: $0) }.filter { seen.insert($0.path).inserted }
                kw = Scanner.keywords(for: wts)
            }
            let (st, cl) = Scanner.scan(worktrees: wts, keywords: kw)
            DispatchQueue.main.async {
                self.scanning = false
                if rescan {
                    self.worktrees = wts
                    self.keywords = kw
                    self.lastWorktreeScan = Date()
                }
                self.claude = cl
                self.checkLaunches(st)
                self.noticeEndedStacks(st)
                self.stacks = st
            }
        }
    }

    /// A start whose supervisor is gone a few seconds after launch has failed: say why.
    private func checkLaunches(_ st: [String: StackInfo]) {
        for (path, at) in launches {
            if let info = st[path] {
                if info.isReady { launches[path] = nil }
                continue
            }
            guard Date().timeIntervalSince(at) > 5 else { continue }
            launches[path] = nil
            let reason = Self.failureReason(path)
            failed[path] = reason
            let name = (path as NSString).lastPathComponent
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = "\(name) didn't start"
            a.informativeText = reason
            a.addButton(withTitle: "Show Log")
            a.addButton(withTitle: "Close")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { openLog(path) }
        }
    }

    /// A managed stack that disappears without Stop having been pressed has crashed.
    private func noticeEndedStacks(_ st: [String: StackInfo]) {
        for (path, old) in stacks where old.managed != nil && st[path] == nil {
            if !userStopped.contains(path) && launches[path] == nil && old.isReady {
                failed[path] = Self.failureReason(path)
            }
            userStopped.remove(path)
        }
    }

    nonisolated static func failureReason(_ path: String) -> String {
        let lines = ((try? String(contentsOfFile: Paths.log(path), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let pattern = "ERROR|Error|Exception|exited with code|killed by signal"
        let line = lines.last { $0.range(of: pattern, options: .regularExpression) != nil } ?? lines.last ?? "No log output."
        // Drop the "12:34:56 name   | " prefix the supervisor adds.
        if let bar = line.range(of: " | ") { return String(line[bar.upperBound...]) }
        return line
    }

    // MARK: Lists

    /// Listed worktrees, plus any running stack whose worktree isn't in a listed repository.
    var allWorktrees: [Worktree] {
        let known = Set(worktrees.map(\.path))
        let orphans = stacks.compactMap { path, info -> Worktree? in
            guard !known.contains(path), let m = info.managed else { return nil }
            return Worktree(path: path, repo: m.main, branch: "not in a listed repository", lastChange: m.started)
        }
        return worktrees + orphans
    }

    var running: [Worktree] { allWorktrees.filter { stacks[$0.path] != nil } }

    var visible: [Worktree] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let cutoff = Date().addingTimeInterval(-Double(recentDays) * 86400)
        let list = allWorktrees.filter { wt in
            if !query.isEmpty { return wt.path.lowercased().contains(query) || wt.branch.lowercased().contains(query) }
            return stacks[wt.path] != nil || claude[wt.path] != nil || failed[wt.path] != nil || wt.lastChange > cutoff
        }
        return list.sorted {
            let a = stacks[$0.path] != nil, b = stacks[$1.path] != nil
            if a != b { return a }
            let ca = claude[$0.path] != nil, cb = claude[$1.path] != nil
            return ca != cb ? ca : $0.lastChange > $1.lastChange
        }
    }

    var groups: [RepoGroup] {
        var order: [String] = [], items: [String: [Worktree]] = [:]
        for wt in visible {
            if items[wt.repo] == nil { order.append(wt.repo) }
            items[wt.repo, default: []].append(wt)
        }
        order.sort { (repos.firstIndex(of: $0) ?? .max) < (repos.firstIndex(of: $1) ?? .max) }
        return order.map { RepoGroup(repo: $0, items: items[$0] ?? []) }
    }

    // MARK: Start

    func start(_ wt: Worktree) {
        let config: StackConfig
        do {
            config = try ConfigLoader.load(worktree: wt.path, main: wt.repo).0
        } catch ConfigError.missing {
            return offerConfig(repo: wt.repo)
        } catch {
            return alert("Can't start \(wt.shortName)", error.localizedDescription)
        }
        if let path = configPath(repo: wt.repo), ConfigLoader.isUneditedTemplate(path, repo: wt.repo) {
            let a = NSAlert()
            a.messageText = "Edit the stack configuration first"
            a.informativeText = "\((wt.repo as NSString).lastPathComponent)'s \(ConfigLoader.fileName) is still the starter template, which guesses one web process and its port. Describe the repository's real processes and ports, then press Start again."
            a.addButton(withTitle: "Edit Configuration")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { openConfig(repo: wt.repo) }
            return
        }

        let others = running.filter { $0.path != wt.path && $0.repo == wt.repo }
        var stopFirst: [Worktree] = []
        if !others.isEmpty {
            let a = NSAlert()
            a.messageText = "\(others.map(\.shortName).joined(separator: ", ")) \(others.count == 1 ? "is" : "are") already running"
            a.addButton(withTitle: "Stop and Start Here")
            if config.make == nil {
                a.informativeText = "Stop \(others.count == 1 ? "it" : "them") and start \(wt.shortName) on the usual ports, or run \(wt.shortName) alongside on the next free ports? Stacks of one repository usually share databases and other services, so they can affect each other."
                a.addButton(withTitle: "Run Alongside")
            } else if let make = config.make {
                a.informativeText = "\(wt.shortName) starts with make \(make.target), whose ports are fixed by the Makefile, so only one stack of this repository can run. Stop \(others.count == 1 ? "it" : "them") and start \(wt.shortName)?"
            }
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            switch a.runModal() {
            case .alertFirstButtonReturn: stopFirst = others
            case .alertSecondButtonReturn where config.make == nil: break
            default: return
            }
        }

        var setup = false
        if config.hasSetup {
            let steps = (config.setup ?? []).enumerated().map { $1.name ?? "step \($0 + 1)" }
            let a = NSAlert()
            a.messageText = "Start \(wt.shortName)"
            a.informativeText = "Quick start skips setup. Full setup first runs: \(steps.joined(separator: ", "))."
            a.addButton(withTitle: "Quick Start")
            a.addButton(withTitle: "Full Setup")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            switch a.runModal() {
            case .alertFirstButtonReturn: setup = false
            case .alertSecondButtonReturn: setup = true
            default: return
            }
        }

        busy.insert(wt.path)
        let stopping = stopFirst.map { ($0, stacks[$0.path] ?? StackInfo()) }
        for (o, _) in stopping { busy.insert(o.path); userStopped.insert(o.path); launches[o.path] = nil }
        let all = allWorktrees, keywords = keywords
        DispatchQueue.global(qos: .userInitiated).async {
            for (o, info) in stopping { StackControl.stop(info, path: o.path, worktrees: all, keywords: keywords) }
            let listening = Set(Ports.listening().keys)
            let reserved = Set(Scanner.liveStates().flatMap { $0.ports.values })
            let slot = (0..<config.slotCount).first { n in
                config.ports(slot: n).values.allSatisfy { !listening.contains($0) && !reserved.contains($0) }
            }
            DispatchQueue.main.async {
                for (o, _) in stopping { self.busy.remove(o.path) }
                guard let slot else {
                    self.busy.remove(wt.path)
                    return self.alert("No free ports for \(wt.shortName)", config.make != nil
                                      ? "A port of make \(config.make?.target ?? "") is in use. Stop whatever holds it, then start again."
                                      : "All \(config.slotCount) slots have a port in use. Stop a stack, or raise \"maxSlots\" in the configuration.")
                }
                self.launch(wt, slot: slot, setup: setup)
            }
        }
    }

    private func launch(_ wt: Worktree, slot: Int, setup: Bool) {
        failed[wt.path] = nil
        do {
            guard let exe = Bundle.main.executablePath else { throw SpawnError(code: ENOENT) }
            let fd = open(Paths.log(wt.path), O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { throw SpawnError(code: errno) }
            defer { close(fd) }
            var args = [exe, "--run", wt.path, "--main", wt.repo, "--slot", String(slot)]
            if setup { args.append("--setup") }
            let pid = try Spawn.start(args, env: Shell.environment, stdout: fd, stderr: fd, newSession: true)
            // Reap the supervisor when it ends; it outlives the app if the app quits first.
            Thread.detachNewThread { _ = Spawn.wait(pid) }
            launches[wt.path] = Date()
        } catch {
            busy.remove(wt.path)
            return alert("Couldn't start \(wt.shortName)", error.localizedDescription)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.busy.remove(wt.path)
            self.refresh(force: false)
        }
    }

    // MARK: Stop and delete

    func stop(_ wt: Worktree) {
        guard let info = stacks[wt.path] else { return }
        launches[wt.path] = nil
        userStopped.insert(wt.path)
        busy.insert(wt.path)
        let all = allWorktrees, keywords = keywords
        DispatchQueue.global(qos: .userInitiated).async {
            StackControl.stop(info, path: wt.path, worktrees: all, keywords: keywords)
            DispatchQueue.main.async {
                self.busy.remove(wt.path)
                self.refresh(force: false)
            }
        }
    }

    func delete(_ wt: Worktree) {
        guard !wt.isMain else { return }
        if stacks[wt.path] != nil { return alert("Stop \(wt.shortName) first", "Its stack is still running.") }
        busy.insert(wt.path)
        DispatchQueue.global(qos: .userInitiated).async {
            let dirty = Shell.tool(["git", "-C", wt.path, "status", "--porcelain"]).1.split(separator: "\n").count
            let unpushed = Shell.tool(["git", "-C", wt.path, "log", "--oneline", "HEAD", "--not", "--remotes"]).1.split(separator: "\n").count
            DispatchQueue.main.async {
                self.busy.remove(wt.path)
                self.confirmDelete(wt, dirty: dirty, unpushed: unpushed)
            }
        }
    }

    private func confirmDelete(_ wt: Worktree, dirty: Int, unpushed: Int) {
        let sessions = claude[wt.path] ?? 0
        let detached = wt.branch == "(detached)"
        var lines = [detached ? "The folder is removed. It's on a detached HEAD, so no branch keeps its commits."
                              : "The folder is removed. The branch \(wt.branch) is kept."]
        if dirty > 0 { lines.append("\(dirty) uncommitted file\(dirty == 1 ? "" : "s") will be lost.") }
        if unpushed > 0 {
            lines.append("\(unpushed) commit\(unpushed == 1 ? " is" : "s are") on no remote." + (detached ? " They'll be lost." : " They stay on the branch."))
        }
        if sessions > 0 { lines.append("\(sessions) Claude session\(sessions == 1 ? " is" : "s are") open in this worktree and will lose their folder.") }

        let a = NSAlert()
        a.alertStyle = dirty > 0 || sessions > 0 || (detached && unpushed > 0) ? .critical : .warning
        a.messageText = "Delete worktree \(wt.shortName)?"
        a.informativeText = lines.joined(separator: "\n\n")
        a.addButton(withTitle: dirty > 0 ? "Delete and Lose Changes" : "Delete")
        a.addButton(withTitle: "Cancel")
        a.buttons.first?.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }

        busy.insert(wt.path)
        var args = ["git", "-C", wt.repo, "worktree", "remove"]
        if dirty > 0 { args.append("--force") }
        args.append(wt.path)
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, output) = Shell.tool(args, timeout: 120)
            if status == 0 {
                try? FileManager.default.removeItem(atPath: Paths.log(wt.path))
                try? FileManager.default.removeItem(atPath: Paths.cache(wt.path))
            }
            DispatchQueue.main.async {
                self.busy.remove(wt.path)
                if status != 0 { self.alert("Couldn't delete \(wt.shortName)", output) }
                self.refresh(force: true)
            }
        }
    }

    // MARK: Repositories and configuration

    func addRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        panel.message = "Choose a git repository or any of its worktrees."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let main = Scanner.mainCheckout(of: url.path)
            DispatchQueue.main.async {
                guard let main else { return self.alert("Not a git repository", "\(url.path) isn't inside a git repository.") }
                if !self.repos.contains(main) { self.repos.append(main) }
            }
        }
    }

    func removeRepository(_ repo: String) { repos.removeAll { $0 == repo } }

    func configPath(repo: String) -> String? { ConfigLoader.path(worktree: repo, main: repo) }

    func configProblem(repo: String) -> String? {
        do { _ = try ConfigLoader.load(worktree: repo, main: repo); return nil } catch ConfigError.missing { return nil } catch {
            return error.localizedDescription
        }
    }

    func openConfig(repo: String) {
        guard let path = configPath(repo: repo) else { return offerConfig(repo: repo) }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func offerConfig(repo: String) {
        let name = (repo as NSString).lastPathComponent
        let a = NSAlert()
        a.messageText = "\(name) has no stack configuration"
        a.informativeText = "Worktree Stacks starts a repository's stack from \(ConfigLoader.fileName). Create one from a template? Put it in the repository and commit it so everyone gets it, or keep a private copy in Worktree Stacks."
        a.addButton(withTitle: "Create in Repository")
        a.addButton(withTitle: "Create Private Copy")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let path: String
        switch a.runModal() {
        case .alertFirstButtonReturn: path = repo + "/" + ConfigLoader.fileName
        case .alertSecondButtonReturn: path = ConfigLoader.privateCopy(repo)
        default: return
        }
        if !FileManager.default.fileExists(atPath: path) {
            do { try ConfigLoader.template(for: repo).write(toFile: path, atomically: true, encoding: .utf8) } catch {
                return alert("Couldn't create the configuration", error.localizedDescription)
            }
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
        objectWillChange.send()
    }

    // MARK: Small actions

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    func hasLog(_ wt: Worktree) -> Bool { FileManager.default.fileExists(atPath: Paths.log(wt.path)) }
    func openLog(_ path: String) {
        let log = Paths.log(path)
        guard FileManager.default.fileExists(atPath: log) else { return }
        Shell.sh("open -a Console \(q(log))")
    }
    func openURL(_ port: Int) { NSWorkspace.shared.open(URL(string: "http://localhost:\(port)")!) }
    func reveal(_ wt: Worktree) { NSWorkspace.shared.open(URL(fileURLWithPath: wt.path)) }
    func terminal(_ wt: Worktree) { Shell.sh("open -a Terminal \(q(wt.path))") }
    func copyPath(_ wt: Worktree) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(wt.path, forType: .string)
    }
    func reloadEnvironment() {
        loadingEnvironment = true
        DispatchQueue.global(qos: .userInitiated).async {
            Shell.reload()
            DispatchQueue.main.async {
                self.loadingEnvironment = false
                self.refresh(force: true)
            }
        }
    }
}
