import Foundation

/// Finds a plugin's or the user's own MCP server's definition where Claude Code reads it, so Stardive can declare it in its own
/// `--mcp-config` (keeping --strict-mcp-config and project-only settings). Definitions are copied as they are, kept in
/// memory and passed to claude; their env and header values are never logged or written anywhere.
public struct ServerResolver: Sendable {
    public let home: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    /// The definition to put under the connector's id in `--mcp-config`, or nil when it can't be found.
    public func definition(for connector: Connector) -> JSONValue? {
        switch connector.kind {
        case .plugin: plugin(connector.plugin ?? "", server: connector.name)
        case .server: ownServer(connector.name) ?? localServer(connector.name)
        case .claudeAI, .claudeCode: nil
        }
    }

    /// `found` plus the servers Stardive offers itself (Ardia, the user's browser), unless the user's Claude Code already lists them.
    public func addingLocalServers(to found: ConnectorDiscovery.Found) -> ConnectorDiscovery.Found {
        guard !found.failed, localServer("ardia") != nil, !found.connectors.contains(where: { $0.name.lowercased() == "ardia" }) else { return found }
        return .init(connectors: found.connectors + [Connector(name: "ardia", kind: .server)], failed: false, listed: found.listed)
    }

    /// Ardia's MCP server, when its CLI is installed. Its own session keeps Stardive's tabs and refs apart from other agents'.
    func localServer(_ name: String) -> JSONValue? {
        let cli = home.appending(path: ".local/bin/ardia").path
        guard name == "ardia", FileManager.default.isExecutableFile(atPath: cli) else { return nil }
        return .object(["type": "stdio", "command": .string(cli), "args": ["--session", "stardive", "mcp"]])
    }

    /// The user's own servers: user scope in ~/.claude.json, then any project's.
    func ownServer(_ name: String) -> JSONValue? {
        guard let config = read(home.appending(path: ".claude.json")) else { return nil }
        if let found = config["mcpServers"]?[name] { return found }
        for project in config["projects"]?.object?.values ?? [:].values {
            if let found = project["mcpServers"]?[name] { return found }
        }
        return nil
    }

    /// An installed plugin's server, from its .mcp.json or plugin manifest, with ${CLAUDE_PLUGIN_ROOT} filled in.
    func plugin(_ plugin: String, server: String) -> JSONValue? {
        for root in pluginRoots(plugin) {
            if let found = servers(in: root)?[server] { return Self.substitute(found, root: root.path) }
        }
        return nil
    }

    private func pluginRoots(_ plugin: String) -> [URL] {
        let plugins = home.appending(path: ".claude/plugins")
        var roots: [URL] = []
        if let installed = read(plugins.appending(path: "installed_plugins.json"))?["plugins"]?.object {
            for (key, entries) in installed where key.split(separator: "@").first.map(String.init) == plugin {
                let list = entries.array ?? [entries]
                roots += list.compactMap { $0["installPath"]?.string }.map { URL(fileURLWithPath: $0) }
            }
        }
        let synced = plugins.appending(path: "synced")
        let fm = FileManager.default
        for group in (try? fm.contentsOfDirectory(atPath: synced.path)) ?? [] {
            for dir in (try? fm.contentsOfDirectory(atPath: synced.appending(path: group).path)) ?? []
            where dir == plugin || dir.hasPrefix(plugin + "~") {
                roots.append(synced.appending(path: group).appending(path: dir))
            }
        }
        return roots
    }

    private func servers(in root: URL) -> [String: JSONValue]? {
        if let file = read(root.appending(path: ".mcp.json")) {
            return file["mcpServers"]?.object ?? file.object
        }
        guard let manifest = read(root.appending(path: ".claude-plugin/plugin.json")), let declared = manifest["mcpServers"] else { return nil }
        if let path = declared.string { return read(root.appending(path: path)).flatMap { $0["mcpServers"]?.object ?? $0.object } }
        return declared.object
    }

    static func substitute(_ value: JSONValue, root: String) -> JSONValue {
        switch value {
        case .string(let s): .string(s.replacingOccurrences(of: "${CLAUDE_PLUGIN_ROOT}", with: root))
        case .array(let items): .array(items.map { substitute($0, root: root) })
        case .object(let fields): .object(fields.mapValues { substitute($0, root: root) })
        default: value
        }
    }

    private func read(_ url: URL) -> JSONValue? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }
}
