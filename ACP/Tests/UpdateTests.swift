import ACP
import Testing

@Test func notificationAndExtension() throws {
    let update = Update(sessionId: "s", update: [
        "sessionUpdate": "plan", "entries": [["content": "build", "status": "in_progress"]],
        "_meta": ["vendor": ["flag": true]]
    ])
    let value = try Methods.update.packet(update)
    guard case .notification("session/update", let params) = try Packet(decode: value.encode()) else {
        Issue.record("Missing update"); return
    }
    let decoded = try Methods.update.parameters(params)
    #expect(decoded.event == .plan(entries: [.init(content: "build", status: "in_progress")]))
    #expect(decoded.metadata?["vendor"]?["flag"] == true)
    let other = Update(sessionId: "s", update: ["sessionUpdate": "_custom", "value": 1])
    #expect(other.event == .other("_custom"))
    #expect(try Value(encoding: other).decode(Update.self) == other)
}
