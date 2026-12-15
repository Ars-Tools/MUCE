/// Typed views of common session events. The original fields remain available
/// through Update.update, including vendor extensions and unknown event types.
public enum SessionEvent: Equatable, Sendable {
    case message(content: Object, messageId: String?)
    case thought(content: Object)
    case toolCall(id: String?, kind: String?, status: String?)
    case toolCallUpdate(id: String?, kind: String?, status: String?)
    case plan(entries: [PlanEntry])
    case other(String?)
}

public struct PlanEntry: Codable, Sendable, Equatable {
    public var content: String
    public var status: String
    public var priority: String?

    public init(content: String, status: String, priority: String? = nil) {
        self.content = content
        self.status = status
        self.priority = priority
    }
}

extension Update {
    public var metadata: Object? { update["_meta"]?.object }

    public var event: SessionEvent {
        let type = update["sessionUpdate"]?.string
        switch type {
        case "agent_message_chunk":
            if let content = update["content"]?.object {
                return .message(content: content, messageId: update["messageId"]?.string)
            }
        case "agent_thought_chunk":
            if let content = update["content"]?.object { return .thought(content: content) }
        case "tool_call", "tool_call_update":
            let id = update["toolCallId"]?.string
            let kind = update["kind"]?.string
            let status = update["status"]?.string
            return type == "tool_call"
                ? .toolCall(id: id, kind: kind, status: status)
                : .toolCallUpdate(id: id, kind: kind, status: status)
        case "plan", "plan_update":
            if let entries = try? update["entries"]?.decode([PlanEntry].self) {
                return .plan(entries: entries)
            }
        default: break
        }
        return .other(type)
    }
}
