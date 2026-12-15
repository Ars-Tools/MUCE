import ACP
import Foundation
import Testing

@Test func promptWireFormat() throws {
    let packet = try Methods.prompt.request(id: .integer(7), .init(sessionId: "s", text: "日本語\n🎵"))
    let data = try packet.encode()
    #expect(!data.contains(10))
    let expected = Data(#"{"jsonrpc":"2.0","id":7,"method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"日本語\n🎵"}]}}"#.utf8)
    #expect(try Packet(decode: expected) == packet)
    #expect(try Packet(decode: data) == packet)
}

@Test func sessionAndPermissions() throws {
    let params = NewSession(cwd: "/tmp", mcpServers: [.init(name: "tools", command: "server")])
    let packet = try Methods.newSession.request(id: .string("1"), params)
    guard case .request(.string("1"), "session/new", let payload) = try Packet(decode: packet.encode()) else {
        Issue.record("Unexpected request"); return
    }
    #expect(try Methods.newSession.parameters(payload) == params)
    let result = try Methods.requestPermission.response(id: .string("x"), .init(selected: "ok"))
    #expect(result == .response(id: .string("x"), result: ["outcome": ["outcome": "selected", "optionId": "ok"]]))
    let cancel = try Methods.cancel.packet(.init(sessionId: "s"))
    #expect(cancel == .notification(method: "session/cancel", params: ["sessionId": "s"]))
}

@Test func malformedPackets() {
    for json in [#"{"id":1,"result":{}}"#, #"{"jsonrpc":"1.0","method":"initialize"}"#,
                 #"{"jsonrpc":"2.0","id":true,"result":{}}"#, #"{"jsonrpc":"2.0","id":1,"result":null,"error":{}}"#,
                 #"{"jsonrpc":"2.0","method":"x","params":1}"#] {
        #expect(throws: (any Error).self) { try Packet(decode: Data(json.utf8)) }
    }
}
