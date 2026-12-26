import Foundation

/// One thing that happened in a `claude -p --output-format stream-json` session.
public enum AgentEvent: Sendable, Equatable {
    case started(model: String, tools: [String], mcpServers: [String: String])
    case text(String)
    case toolCall(id: String, name: String, input: [String: JSONValue])
    case toolResult(id: String, isError: Bool, text: String)
    case finished(isError: Bool, result: String, turns: Int, durationMs: Int)
    /// The `result` line itself, when it carries token usage; it comes just before `finished`.
    case usage(JSONValue)
    /// claude's id for this conversation, from its init line; `--resume` takes it.
    case session(String)
    /// claude couldn't get an answer from the API and will try again. `status` is the HTTP status, nil when nothing answered.
    case retrying(attempt: Int, status: Int?)
}

/// Fast mode as claude reports it on its init and `result` lines (`fast_mode_state`, `fast_mode_disabled_reason`).
/// A result reaches Stardive whole as `.usage`, so read it from there.
public struct FastModeStatus: Sendable, Equatable {
    /// "on" or "off" (other values may come).
    public var state: String
    /// Why it's off, such as "extra_usage_disabled" or "sdk_opt_in_required"; nil when on.
    public var disabledReason: String?
    /// The result's `usage.speed`: "fast" or "standard"; nil on init lines.
    public var speed: String?

    public init(state: String, disabledReason: String? = nil, speed: String? = nil) {
        (self.state, self.disabledReason, self.speed) = (state, disabledReason, speed)
    }

    /// Nil when the line says nothing about fast mode.
    public init?(_ line: JSONValue) {
        guard let state = line["fast_mode_state"]?.string else { return nil }
        self.init(state: state, disabledReason: line["fast_mode_disabled_reason"]?.string, speed: line["usage"]?["speed"]?.string)
    }

    public var isOn: Bool { state == "on" }
}

public enum StreamJSON {
    /// Parses one stdout line. Unknown or malformed lines yield no events.
    public static func events(fromLine line: some StringProtocol) -> [AgentEvent] {
        guard let data = line.data(using: .utf8),
              case .object(let msg)? = try? JSONDecoder().decode(JSONValue.self, from: data),
              let type = msg["type"]?.string
        else { return [] }

        switch type {
        case "system" where msg["subtype"]?.string == "init":
            let id: [AgentEvent] = msg["session_id"]?.string.map { [.session($0)] } ?? []
            var servers: [String: String] = [:]
            for server in msg["mcp_servers"]?.array ?? [] {
                if let name = server["name"]?.string { servers[name] = server["status"]?.string ?? "" }
            }
            return id + [.started(
                model: msg["model"]?.string ?? "",
                tools: msg["tools"]?.array?.compactMap(\.string) ?? [],
                mcpServers: servers
            )]
        case "system" where msg["subtype"]?.string == "api_retry":
            return [.retrying(attempt: msg["attempt"]?.int ?? 1, status: msg["error_status"]?.int)]
        // claude's own error text ("API Error: …"), not Claude's; the `result` line right after repeats it.
        case "assistant" where msg["message"]?["model"]?.string == "<synthetic>":
            return []
        case "assistant":
            return contentBlocks(msg).compactMap { block in
                switch block["type"]?.string {
                case "text":
                    guard let text = block["text"]?.string, !text.isEmpty else { return nil }
                    return .text(text)
                case "tool_use":
                    return .toolCall(
                        id: block["id"]?.string ?? "",
                        name: block["name"]?.string ?? "",
                        input: block["input"]?.object ?? [:]
                    )
                default:
                    return nil
                }
            }
        case "user":
            return contentBlocks(msg).compactMap { block in
                guard block["type"]?.string == "tool_result" else { return nil }
                return .toolResult(
                    id: block["tool_use_id"]?.string ?? "",
                    isError: block["is_error"]?.bool ?? false,
                    text: resultText(block["content"])
                )
            }
        case "result":
            let usage: [AgentEvent] = msg["modelUsage"] != nil || msg["model_usage_since_last_result"] != nil ? [.usage(.object(msg))] : []
            let finished: AgentEvent = .finished(
                isError: msg["is_error"]?.bool ?? (msg["subtype"]?.string != "success"),
                result: msg["result"]?.string ?? "",
                turns: msg["num_turns"]?.int ?? 0,
                durationMs: msg["duration_ms"]?.int ?? 0
            )
            return usage + [finished]
        default:
            return []
        }
    }

    /// A line for `--input-format stream-json` carrying one user message.
    /// A user message, with the screen as an image block before the text when there is one.
    public static func userMessage(_ text: String, jpeg: Data? = nil) -> Data {
        let content: JSONValue = jpeg.map { image in
            .array([
                .object(["type": "image", "source": .object([
                    "type": "base64", "media_type": "image/jpeg", "data": .string(image.base64EncodedString()),
                ])]),
                .object(["type": "text", "text": .string(text)]),
            ])
        } ?? .string(text)
        let msg: JSONValue = .object([
            "type": "user",
            "message": .object(["role": "user", "content": content]),
            "parent_tool_use_id": .null,
        ])
        return msg.lineData
    }

    private static func contentBlocks(_ msg: [String: JSONValue]) -> [JSONValue] {
        msg["message"]?["content"]?.array ?? []
    }

    private static func resultText(_ content: JSONValue?) -> String {
        switch content {
        case .string(let s): s
        case .array(let blocks): blocks.compactMap { $0["text"]?.string }.joined(separator: "\n")
        default: ""
        }
    }
}
