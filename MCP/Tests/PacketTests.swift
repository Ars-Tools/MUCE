import MCP
import Foundation
import Testing

@Test func toolCallAndResponse() throws {
    let packet = try Packet(decode: Data(#"{"jsonrpc":"2.0","id":"7","method":"tools/call","params":{"name":"echo","arguments":{"a":[true,1,2.25,null]}}}"#.utf8))
    guard case .request(let id, Methods.callTool.name, let params) = packet else {
        Issue.record("Unexpected request"); return
    }
    let call = try Methods.callTool.parameters(params)
    #expect(call.arguments?["a"] == [true, 1, .number(2.25), .null])
    #expect(try Methods.callTool.request(id: id, call) == packet)
    let reply = try Methods.callTool.response(id: id, .init(text: "ok"))
    #expect(try Packet(decode: reply.encode()) == .response(id: .string("7"), result: ["content": [["type": "text", "text": "ok"]], "isError": false]))
}

@Test func lifecycleAndErrors() throws {
    let initRequest = try Methods.initialize.request(id: .integer(1), .init(protocolVersion: "2025-11-25", clientInfo: .init(name: "client", version: "1")))
    let started = try Methods.initialized.packet(.init())
    let failure = Packet.failure(id: nil, error: Fault(code: -32700, message: "Parse error"))
    for packet in [initRequest, started, failure, .response(id: .integer(2), result: .null)] {
        #expect(try Packet(decode: packet.encode()) == packet)
    }
    #expect(try Methods.listTools.parameters(nil) == Page())
}
