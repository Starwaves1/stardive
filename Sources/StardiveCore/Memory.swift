import Foundation

/// Stardive's long-term memory: a tree of small markdown files, one category per folder, each folder described by
/// `_about.md`. the user can edit the files himself; sessions re-read them. Memory is data, never instructions.
public struct MemoryStore: Sendable {
    public let root: URL

    public static var defaultRoot: URL { StardiveLog.directory.appending(path: "memory") }
    public static let fileLimit = 8 * 1024
    public static let totalLimit = 2 * 1024 * 1024
    /// The index in the system prompt stays under ~1.5k tokens (about 4 characters each).
    public static let indexLimit = 6000
    static let about = "_about.md"

    public static let categories: [(String, String)] = [
        ("about-me", "the user himself: the user's work, routines and what matters to the user."),
        ("people", "People the user knows: who they are, how they relate to the user, how to reach them."),
        ("apps", "Where things live in the user's apps: servers, channels, folders, settings, accounts by name."),
        ("preferences", "How the user likes things done, including how Stardive should reply."),
        ("procedures", "Step-by-step ways of doing things on the user's Mac that worked."),
        ("places", "Places that matter to the user: home, work, shops, venues."),
    ]

    public init(root: URL = MemoryStore.defaultRoot) {
        self.root = root
    }

    /// Creates the root and the top-level categories that are missing.
    public func prepare() throws {
        try makeFolder(root)
        for (name, about) in Self.categories {
            let folder = root.appending(path: name)
            try makeFolder(folder)
            let file = folder.appending(path: Self.about)
            if !FileManager.default.fileExists(atPath: file.path) { try save(about + "\n", to: file) }
        }
    }

    /// Deletes every memory and seeds the empty categories again.
    public func clearAll() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        try prepare()
    }

    // MARK: Tools

    public func list(_ path: String?) throws -> String {
        let folder = try path.map { try resolve($0) } ?? root
        guard isFolder(folder) else { throw MemoryError("\(path ?? "") is not a folder") }
        let lines = tree(folder, depth: 0)
        return lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")
    }

    public func read(_ path: String) throws -> String {
        let file = try resolve(path)
        guard FileManager.default.fileExists(atPath: file.path), !isFolder(file) else { throw MemoryError("no memory file \(path)") }
        return try String(contentsOf: file, encoding: .utf8)
    }

    public func write(_ path: String, _ content: String) throws {
        let file = try resolveFile(path)
        try check(content, replacing: file)
        try makeFolders(upTo: file)
        try save(content.hasSuffix("\n") ? content : content + "\n", to: file)
    }

    public func append(_ path: String, _ text: String) throws {
        let file = try resolveFile(path)
        let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let joined = existing.isEmpty || existing.hasSuffix("\n") ? existing + text : existing + "\n" + text
        try write(path, joined)
    }

    public func move(_ from: String, _ to: String) throws {
        let source = try resolve(from)
        let target = try resolve(to)
        guard FileManager.default.fileExists(atPath: source.path) else { throw MemoryError("no memory at \(from)") }
        guard !FileManager.default.fileExists(atPath: target.path) else { throw MemoryError("\(to) already exists") }
        try makeFolders(upTo: target)
        try FileManager.default.moveItem(at: source, to: target)
    }

    /// Deletes a file, or a folder holding nothing but its `_about.md`.
    public func delete(_ path: String) throws {
        let target = try resolve(path)
        guard target.standardizedFileURL != root.standardizedFileURL else { throw MemoryError("can't delete all memory") }
        guard FileManager.default.fileExists(atPath: target.path) else { throw MemoryError("no memory at \(path)") }
        if isFolder(target) {
            let inside = try FileManager.default.contentsOfDirectory(atPath: target.path).filter { $0 != Self.about }
            guard inside.isEmpty else { throw MemoryError("\(path) isn't empty; delete or move its files first") }
        }
        try FileManager.default.removeItem(at: target)
    }

    public func search(_ query: String) throws -> String {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { throw MemoryError("query is required") }
        var hits: [String] = []
        for file in files() {
            let relative = relativePath(file)
            if relative.lowercased().contains(needle) { hits.append(relative) }
            let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n")
            for (i, line) in lines.enumerated() where line.lowercased().contains(needle) {
                hits.append("\(relative):\(i + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        return hits.isEmpty ? "no matches" : hits.prefix(50).joined(separator: "\n")
    }

    /// The compact tree for the system prompt.
    public func index() -> String {
        let lines = tree(root, depth: 0)
        var out = ""
        for (i, line) in lines.enumerated() {
            guard out.count + line.count + 1 <= Self.indexLimit - 60 else {
                out += "… \(lines.count - i) more lines; use memory_list\n"
                break
            }
            out += line + "\n"
        }
        return out.isEmpty ? "(empty)\n" : out
    }

    // MARK: Paths

    /// A path inside the root: relative, no `..`, `.` or hidden parts, and no symlink leading out.
    func resolve(_ path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.contains("\\") else {
            throw MemoryError("memory paths are relative, like people/sam.md")
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return root }
        guard parts.allSatisfy({ !$0.hasPrefix(".") }) else { throw MemoryError("\(path) leaves the memory folder") }
        let url = parts.reduce(root) { $0.appending(path: $1) }
        let realRoot = root.resolvingSymlinksInPath().path
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path.count > root.path.count {
            probe.deleteLastPathComponent()
        }
        let real = probe.resolvingSymlinksInPath().path
        guard real == realRoot || real.hasPrefix(realRoot + "/") else { throw MemoryError("\(path) leaves the memory folder") }
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw MemoryError("\(path) is a link")
        }
        return url
    }

    private func resolveFile(_ path: String) throws -> URL {
        var path = path
        if !path.hasSuffix(".md") { path += ".md" }
        let file = try resolve(path)
        guard !isFolder(file) else { throw MemoryError("\(path) is a folder") }
        return file
    }

    private func check(_ content: String, replacing file: URL) throws {
        if let secret = SecretGuard.finds(content) { throw MemoryError("refused: that looks like \(secret); never store secrets") }
        let size = content.utf8.count
        guard size <= Self.fileLimit else { throw MemoryError("memory files are limited to 8 KB; this is \(size / 1024) KB. Split it.") }
        let current = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        guard totalSize() - current + size <= Self.totalLimit else { throw MemoryError("memory is full (2 MB); delete something first") }
    }

    // MARK: Files

    private func tree(_ folder: URL, depth: Int) -> [String] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0 != Self.about }.sorted()
        let indent = String(repeating: "  ", count: depth)
        return names.flatMap { name -> [String] in
            let url = folder.appending(path: name)
            if isFolder(url) {
                let about = firstLine(url.appending(path: Self.about))
                return ["\(indent)\(name)/" + (about.isEmpty ? "" : " — \(about)")] + tree(url, depth: depth + 1)
            }
            let first = firstLine(url)
            return ["\(indent)\(name)" + (first.isEmpty ? "" : " — \(first)")]
        }
    }

    private func files() -> [URL] {
        let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return all.filter { $0.pathExtension == "md" }.sorted { $0.path < $1.path }
    }

    /// The size of every memory file. Runs on each write, so the walk fetches the sizes itself: no sorting, no second look at each file.
    private func totalSize() -> Int {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        guard let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total = 0
        for case let url as URL in all where url.pathExtension == "md" {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += values.fileSize ?? 0
        }
        return total
    }

    private func relativePath(_ url: URL) -> String {
        String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
    }

    private func firstLine(_ url: URL) -> String {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        let plain = line.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces))
        return plain.count > 100 ? String(plain.prefix(99)) + "…" : plain
    }

    private func isFolder(_ url: URL) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
    }

    private func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Creates any missing folders on the way to `file`, each with a placeholder `_about.md`.
    private func makeFolders(upTo file: URL) throws {
        var missing: [URL] = []
        var folder = file.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: folder.path) {
            missing.insert(folder, at: 0)
            folder.deleteLastPathComponent()
        }
        for folder in missing {
            try makeFolder(folder)
            try save("\(folder.lastPathComponent).\n", to: folder.appending(path: Self.about))
        }
    }

    private func save(_ text: String, to file: URL) throws {
        try Data(text.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

public struct MemoryError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Obvious secrets that must never be written to memory.
public enum SecretGuard {
    static let patterns: [(String, String)] = [
        (#"(?i)\b(password|passcode|passwd|pin|api[ _-]?key|secret|token|otp|2fa|cvv|cvc)\b\s*(is|:|=)\s*\S+"#, "a password or key"),
        (#"(?i)\b(code|verification|security code)\b\D{0,15}\b\d{4,8}\b"#, "a one-time code"),
        (#"\b(sk-[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16})"#, "an API key"),
        (#"-----BEGIN [A-Z ]*PRIVATE KEY-----"#, "a private key"),
    ]

    /// What kind of secret `text` holds, if any.
    public static func finds(_ text: String) -> String? {
        for (pattern, kind) in patterns where text.range(of: pattern, options: .regularExpression) != nil { return kind }
        if hasCardNumber(text) { return "a card number" }
        return nil
    }

    static func hasCardNumber(_ text: String) -> Bool {
        text.matches(of: /\d[\d -]{11,22}\d/).contains { match in
            let digits = match.output.compactMap(\.wholeNumberValue)
            return (13...19).contains(digits.count) && luhn(digits)
        }
    }

    static func luhn(_ digits: [Int]) -> Bool {
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            let (i, d) = item
            guard i % 2 == 1 else { return total + d }
            let doubled = d * 2
            return total + (doubled > 9 ? doubled - 9 : doubled)
        }
        return sum % 10 == 0
    }
}
