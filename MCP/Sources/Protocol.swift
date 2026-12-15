import JSONRPC

public typealias Packet = JSONRPC.Packet
public typealias Value = JSONRPC.Value
public typealias ID = JSONRPC.ID
public typealias Fault = JSONRPC.Fault
public typealias Object = [String: Value]
public typealias Method<P: Codable & Sendable, R: Codable & Sendable> = JSONRPC.Method<P, R>
public typealias Notice<P: Codable & Sendable> = JSONRPC.Notification<P>

public struct Implementation: Codable, Sendable, Equatable {
    public var name: String
    public var version: String
    public var title: String?
    public init(name: String, version: String, title: String? = nil) {
        self.name = name
        self.version = version
        self.title = title
    }
}

public struct Empty: Codable, Sendable, Equatable {
    public init() {
    }
}

public struct Initialize: Codable, Sendable, Equatable {
    public var protocolVersion: String
    public var capabilities: Object
    public var clientInfo: Implementation
    public init(protocolVersion: String, capabilities: Object = [:], clientInfo: Implementation) {
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.clientInfo = clientInfo
    }
}

public struct Initialized: Codable, Sendable, Equatable {
    public var protocolVersion: String
    public var capabilities: Object
    public var serverInfo: Implementation
    public var instructions: String?
    public init(protocolVersion: String, capabilities: Object = [:], serverInfo: Implementation, instructions: String? = nil) {
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.serverInfo = serverInfo
        self.instructions = instructions
    }
}

public struct Page: Codable, Sendable, Equatable {
    public var cursor: String?
    public init(cursor: String? = nil) {
        self.cursor = cursor
    }
}

public struct Tool: Codable, Sendable, Equatable {
    public var name: String
    public var description: String?
    public var inputSchema: Object
    public var outputSchema: Object?
    public var annotations: Object?
    public init(name: String, description: String? = nil, inputSchema: Object, outputSchema: Object? = nil, annotations: Object? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }
}

public struct Tools: Codable, Sendable, Equatable {
    public var tools: [Tool]
    public var nextCursor: String?
    public init(tools: [Tool], nextCursor: String? = nil) {
        self.tools = tools
        self.nextCursor = nextCursor
    }
}

public struct CallTool: Codable, Sendable, Equatable {
    public var name: String
    public var arguments: Object?
    public var _meta: Object?
    public init(name: String, arguments: Object? = nil, _meta: Object? = nil) {
        self.name = name
        self.arguments = arguments
        self._meta = _meta
    }
}

public struct ToolResult: Codable, Sendable, Equatable {
    public var content: [Object]
    public var structuredContent: Object?
    public var isError: Bool?
    public init(content: [Object], structuredContent: Object? = nil, isError: Bool? = nil) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }
}

extension ToolResult {
    public init(text: String, isError: Bool = false) {
        self.init(content: [["type": "text", "text": .string(text)]], isError: isError)
    }
}

public struct Resource: Codable, Sendable, Equatable {
    public var uri: String
    public var name: String
    public var description: String?
    public var mimeType: String?
    public init(uri: String, name: String, description: String? = nil, mimeType: String? = nil) {
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }
}

public struct Resources: Codable, Sendable, Equatable {
    public var resources: [Resource]
    public var nextCursor: String?
    public init(resources: [Resource], nextCursor: String? = nil) {
        self.resources = resources
        self.nextCursor = nextCursor
    }
}

public struct ReadResource: Codable, Sendable, Equatable {
    public var uri: String
    public init(uri: String) {
        self.uri = uri
    }
}

public struct ResourceResult: Codable, Sendable, Equatable {
    public var contents: [Object]
    public init(contents: [Object]) {
        self.contents = contents
    }
}

public struct Prompt: Codable, Sendable, Equatable {
    public var name: String
    public var description: String?
    public var arguments: [Object]?
    public init(name: String, description: String? = nil, arguments: [Object]? = nil) {
        self.name = name
        self.description = description
        self.arguments = arguments
    }
}

public struct Prompts: Codable, Sendable, Equatable {
    public var prompts: [Prompt]
    public var nextCursor: String?
    public init(prompts: [Prompt], nextCursor: String? = nil) {
        self.prompts = prompts
        self.nextCursor = nextCursor
    }
}

public struct GetPrompt: Codable, Sendable, Equatable {
    public var name: String
    public var arguments: [String: String]?
    public init(name: String, arguments: [String: String]? = nil) {
        self.name = name
        self.arguments = arguments
    }
}

public struct PromptResult: Codable, Sendable, Equatable {
    public var description: String?
    public var messages: [Object]
    public init(description: String? = nil, messages: [Object]) {
        self.description = description
        self.messages = messages
    }
}

public struct Progress: Codable, Sendable, Equatable {
    public var progressToken: ID
    public var progress: Double
    public var total: Double?
    public var message: String?
    public init(progressToken: ID, progress: Double, total: Double? = nil, message: String? = nil) {
        self.progressToken = progressToken
        self.progress = progress
        self.total = total
        self.message = message
    }
}

public struct Cancellation: Codable, Sendable, Equatable {
    public var requestId: ID
    public var reason: String?
    public init(requestId: ID, reason: String? = nil) {
        self.requestId = requestId
        self.reason = reason
    }
}

public enum Methods {
    public static let initialize = JSONRPC.Method<Initialize, Initialized>("initialize")
    public static let initialized = JSONRPC.Notification<Empty>("notifications/initialized")
    public static let ping = JSONRPC.Method<Empty, Empty>("ping")
    public static let listTools = JSONRPC.Method<Page, Tools>("tools/list")
    public static let callTool = JSONRPC.Method<CallTool, ToolResult>("tools/call")
    public static let listResources = JSONRPC.Method<Page, Resources>("resources/list")
    public static let readResource = JSONRPC.Method<ReadResource, ResourceResult>("resources/read")
    public static let listPrompts = JSONRPC.Method<Page, Prompts>("prompts/list")
    public static let getPrompt = JSONRPC.Method<GetPrompt, PromptResult>("prompts/get")
    public static let progress = JSONRPC.Notification<Progress>("notifications/progress")
    public static let cancel = JSONRPC.Notification<Cancellation>("notifications/cancelled")
    public static let toolsChanged = JSONRPC.Notification<Empty>("notifications/tools/list_changed")
}
