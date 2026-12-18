import Foundation

/// A repository's description of its local stack, read from `.worktree-stacks.json`.
/// See docs/configuration.md for every field.
struct StackConfig: Codable {
    struct Step: Codable { var name: String?; var run: String; var cwd: String? }
    struct Requirement: Codable { var anyOf: [String]; var message: String? }
    struct ProcessSpec: Codable { var name: String; var run: String; var cwd: String? }
    struct Procfile: Codable {
        var path: String
        var cwd: String?
        var replace: [String: [[String]]]?
        var append: [String: String]?
    }
    /// A Makefile target run as the whole stack. Its ports are fixed by the Makefile, so it gets one slot.
    struct Make: Codable { var target: String; var cwd: String?; var args: String? }

    var name: String?
    var ports: [String: Int]
    var slotStep: Int?
    var maxSlots: Int?
    var copyFromMain: [String]?
    var pathPrepend: [String]?
    var env: [String: String]?
    var envDefaults: [String: String]?
    var slotEnv: [String: String]?
    var setup: [Step]?
    var requires: [Requirement]?
    var processes: [ProcessSpec]?
    var procfile: Procfile?
    var make: Make?
    var detect: [String]?
    var stopTimeout: Double?

    var step: Int { max(slotStep ?? 10, 1) }
    var slotCount: Int { make != nil ? 1 : min(max(maxSlots ?? 20, 1), 100) }
    var hasSetup: Bool { !(setup ?? []).isEmpty }
    var timeout: Double { min(max(stopTimeout ?? 8, 1), 120) }

    func ports(slot: Int) -> [String: Int] { ports.mapValues { $0 + slot * step } }

    func validate() throws {
        if ports.isEmpty { throw ConfigError.invalid("\"ports\" needs at least one entry.") }
        if (processes ?? []).isEmpty && procfile == nil && make == nil {
            throw ConfigError.invalid("Add \"processes\", \"procfile\" or \"make\" so there is something to start.")
        }
        if let make, make.target.isEmpty || make.target.contains(where: { $0.isWhitespace }) {
            throw ConfigError.invalid("\"make.target\" must be one Makefile target, e.g. \"run_full\".")
        }
        for (key, port) in ports {
            if port < 1 || port + (slotCount - 1) * step > 65535 {
                throw ConfigError.invalid("Port \"\(key)\" (\(port)) is out of range for \(slotCount) slots of \(step).")
            }
        }
        for p in processes ?? [] where p.name.isEmpty || p.run.isEmpty {
            throw ConfigError.invalid("Every process needs a \"name\" and a \"run\" command.")
        }
    }
}

enum ConfigError: LocalizedError {
    case missing(repo: String)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .missing(let repo): return "\((repo as NSString).lastPathComponent) has no \(ConfigLoader.fileName)."
        case .invalid(let message): return message
        }
    }
}

enum ConfigLoader {
    static let fileName = ".worktree-stacks.json"

    /// Where a worktree's configuration comes from; the first that exists wins: the worktree itself
    /// (so a branch can change it), the main checkout, then a private copy kept by the app.
    static func candidates(worktree: String, main: String) -> [String] {
        var list = [worktree + "/" + fileName]
        if main != worktree { list.append(main + "/" + fileName) }
        list.append(privateCopy(main))
        return list
    }

    static func privateCopy(_ main: String) -> String { "\(Paths.configs)/\(Paths.id(main)).json" }

    static func path(worktree: String, main: String) -> String? {
        candidates(worktree: worktree, main: main).first { FileManager.default.fileExists(atPath: $0) }
    }

    static func load(worktree: String, main: String) throws -> (StackConfig, String) {
        guard let path = path(worktree: worktree, main: main) else { throw ConfigError.missing(repo: main) }
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ConfigError.invalid("Can't read \(path).")
        }
        do {
            let config = try JSONDecoder().decode(StackConfig.self, from: data)
            try config.validate()
            return (config, path)
        } catch let error as DecodingError {
            throw ConfigError.invalid("\(path): \(describe(error))")
        } catch let error as ConfigError {
            throw ConfigError.invalid("\(path): \(error.localizedDescription)")
        }
    }

    static func describe(_ error: DecodingError) -> String {
        func at(_ path: [CodingKey]) -> String {
            let p = path.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            return p.isEmpty ? "" : " at \(p.hasPrefix(".") ? String(p.dropFirst()) : p)"
        }
        switch error {
        case .dataCorrupted(let c):
            let detail = c.underlyingError.map { ($0 as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? "\($0)" } ?? c.debugDescription
            return "not valid JSON\(at(c.codingPath)): \(detail)"
        case .keyNotFound(let key, let c): return "missing \"\(key.stringValue)\"\(at(c.codingPath))."
        case .typeMismatch(let type, let c): return "expected \(type)\(at(c.codingPath))."
        case .valueNotFound(let type, let c): return "missing value (\(type))\(at(c.codingPath))."
        @unknown default: return error.localizedDescription
        }
    }

    /// A starter configuration for `repo`: its folder name, and its package manager from the lockfile.
    /// It is a guess until edited, so `start` refuses to run it unchanged (see `isUneditedTemplate`).
    static func template(for repo: String) -> String {
        let fm = FileManager.default
        func has(_ file: String) -> Bool { fm.fileExists(atPath: repo + "/" + file) }
        let (install, dev): (String, String) =
            has("pnpm-lock.yaml") ? ("pnpm install", "pnpm dev --port {port.web}")
            : has("yarn.lock") ? ("yarn install", "yarn dev --port {port.web}")
            : has("bun.lockb") || has("bun.lock") ? ("bun install", "bun run dev --port {port.web}")
            : ("npm install", "npm run dev -- --port {port.web}")
        let name = (repo as NSString).lastPathComponent
            .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "name": "\(name)",
          "ports": { "web": 3000 },
          "slotStep": 10,
          "copyFromMain": [".env"],
          "setup": [
            { "name": "Install dependencies", "run": "\(install)" }
          ],
          "requires": [
            { "anyOf": ["node_modules"], "message": "Dependencies are missing. Start again with Full Setup." }
          ],
          "processes": [
            { "name": "web", "run": "\(dev)" }
          ]
        }

        """
    }

    /// The fixed npm starter that 2.0.0 wrote for every repository, still on disk where it was never edited.
    static let legacyTemplate = """
    {
      "name": "My project",
      "ports": { "web": 3000 },
      "slotStep": 10,
      "copyFromMain": [".env"],
      "setup": [
        { "name": "Install dependencies", "run": "npm install" }
      ],
      "requires": [
        { "anyOf": ["node_modules"], "message": "Dependencies are missing. Start again with Full setup." }
      ],
      "processes": [
        { "name": "web", "run": "npm run dev -- --port {port.web}" }
      ]
    }

    """

    /// True when the file at `path` is still exactly a starter: the one written for `repo`, or 2.0.0's.
    static func isUneditedTemplate(_ path: String, repo: String) -> Bool {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return text == template(for: repo) || text == legacyTemplate
    }
}

/// `{placeholder}` substitution for config values.
struct Vars {
    var values: [String: String]
    func apply(_ s: String) -> String {
        values.reduce(s) { $0.replacingOccurrences(of: "{\($1.key)}", with: $1.value) }
    }
}
