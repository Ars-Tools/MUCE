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

public struct Initialize: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var clientCapabilities: Object
    public var clientInfo: Implementation?
    public init(protocolVersion: Int = 1, clientCapabilities: Object = [:], clientInfo: Implementation? = nil) {
        self.protocolVersion = protocolVersion
        self.clientCapabilities = clientCapabilities
        self.clientInfo = clientInfo
    }
}

public struct Initialized: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var agentCapabilities: Object
    public var agentInfo: Implementation?
    public var authMethods: [Object]?
    public init(protocolVersion: Int, agentCapabilities: Object = [:], agentInfo: Implementation? = nil, authMethods: [Object]? = nil) {
        self.protocolVersion = protocolVersion
        self.agentCapabilities = agentCapabilities
        self.agentInfo = agentInfo
        self.authMethods = authMethods
    }
}

public struct EnvironmentVariable: Codable, Sendable, Equatable {
    public var name: String
    public var value: String
    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct MCPServer: Codable, Sendable, Equatable {
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [EnvironmentVariable]
    public init(name: String, command: String, args: [String] = [], env: [EnvironmentVariable] = []) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
    }
}

public struct NewSession: Codable, Sendable, Equatable {
    public var cwd: String
    public var mcpServers: [MCPServer]
    public init(cwd: String, mcpServers: [MCPServer] = []) {
        self.cwd = cwd
        self.mcpServers = mcpServers
    }
}

public struct ExistingSession: Codable, Sendable, Equatable {
    public var sessionId: String
    public var cwd: String
    public var mcpServers: [MCPServer]
    public init(sessionId: String, cwd: String, mcpServers: [MCPServer] = []) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.mcpServers = mcpServers
    }
}

public struct SessionResult: Codable, Sendable, Equatable {
    public var sessionId: String?
    public var modes: Object?
    public var models: Object?
    public var configOptions: [Object]?
    public init(sessionId: String? = nil, modes: Object? = nil, models: Object? = nil, configOptions: [Object]? = nil) {
        self.sessionId = sessionId
        self.modes = modes
        self.models = models
        self.configOptions = configOptions
    }
}

public struct Session: Codable, Sendable, Equatable {
    public var sessionId: String
    public init(sessionId: String) {
        self.sessionId = sessionId
    }
}

public struct Prompt: Codable, Sendable, Equatable {
    public var sessionId: String
    public var prompt: [Object]
    public init(sessionId: String, prompt: [Object]) {
        self.sessionId = sessionId
        self.prompt = prompt
    }
}

extension Prompt {
    public init(sessionId: String, text: String) {
        self.init(sessionId: sessionId, prompt: [["type": "text", "text": .string(text)]])
    }
}

public struct PromptResult: Codable, Sendable, Equatable {
    public var stopReason: String
    public var usage: Object?
    public init(stopReason: String, usage: Object? = nil) {
        self.stopReason = stopReason
        self.usage = usage
    }
}

public struct Update: Codable, Sendable, Equatable {
    public var sessionId: String
    public var update: Object
    public init(sessionId: String, update: Object) {
        self.sessionId = sessionId
        self.update = update
    }
}

public struct PermissionOption: Codable, Sendable, Equatable {
    public var optionId: String
    public var kind: String
    public var name: String?
    public init(optionId: String, kind: String, name: String? = nil) {
        self.optionId = optionId
        self.kind = kind
        self.name = name
    }
}

public struct PermissionRequest: Codable, Sendable, Equatable {
    public var sessionId: String
    public var toolCall: Object
    public var options: [PermissionOption]
    public init(sessionId: String, toolCall: Object, options: [PermissionOption]) {
        self.sessionId = sessionId
        self.toolCall = toolCall
        self.options = options
    }
}

public struct PermissionResult: Codable, Sendable, Equatable {
    public struct Outcome: Codable, Sendable, Equatable {
        public let outcome: String
        public let optionId: String?
    }
    public let outcome: Outcome

    public init(selected optionId: String?) {
        outcome = Outcome(outcome: optionId == nil ? "cancelled" : "selected", optionId: optionId)
    }
}

public enum Methods {
    public static let initialize = JSONRPC.Method<Initialize, Initialized>("initialize")
    public static let newSession = JSONRPC.Method<NewSession, SessionResult>("session/new")
    public static let load = JSONRPC.Method<ExistingSession, SessionResult>("session/load")
    public static let resume = JSONRPC.Method<ExistingSession, SessionResult>("session/resume")
    public static let prompt = JSONRPC.Method<Prompt, PromptResult>("session/prompt")
    public static let requestPermission = JSONRPC.Method<PermissionRequest, PermissionResult>("session/request_permission")
    public static let cancel = JSONRPC.Notification<Session>("session/cancel")
    public static let update = JSONRPC.Notification<Update>("session/update")
}
