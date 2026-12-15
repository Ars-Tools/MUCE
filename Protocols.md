# MUCE.ACP / MUCE.MCP

SwiftPM の製品名は `MUCE.ACP` と `MUCE.MCP`、モジュール名は `ACP` と `MCP` です。両製品とも共通の JSONRPC ターゲットだけに依存します。片方だけでも使えます。

`Packet.encode()` は JSON-RPC 2.0 オブジェクト1件を UTF-8 の Data にします。`Packet(decode:)` には1件分の Data を渡します。改行の付加・分割、HTTP ヘッダ、SSE の取り出し、送受信、応答 ID の照合、再試行、認証は呼び出し元が扱います。

## ACP

```swift
import ACP
import Foundation

func prompt(session: String, text: String) throws -> Data {
    try ACP.Methods.prompt.request(id: .integer(1), .init(sessionId: session, text: text)).encode()
}

func readUpdate(_ data: Data) throws -> ACP.SessionEvent? {
    guard case .notification(ACP.Methods.update.name, let params) = try ACP.Packet(decode: data)
    else { return nil }
    return try ACP.Methods.update.parameters(params).event
}
```

[ACP v1](https://agentclientprotocol.com/protocol/v1/schema) の初期化、セッション作成・復元、プロンプト、更新、許可要求、中断を型として提供します。`ACP.MCPServer` は ACP で渡す標準入出力型の接続設定です。プロセスは起動しません。

## MCP

```swift
import MCP
import Foundation

func decodeCall(_ data: Data) throws -> (MCP.ID, MCP.CallTool)? {
    guard case .request(let id, MCP.Methods.callTool.name, let params) = try MCP.Packet(decode: data)
    else { return nil }
    return (id, try MCP.Methods.callTool.parameters(params))
}

func reply(id: MCP.ID, text: String) throws -> Data {
    try MCP.Methods.callTool.response(id: id, .init(text: text)).encode()
}
```

[MCP](https://modelcontextprotocol.io/specification/2025-11-25/schema) の初期化、ping、ツール、リソース、プロンプト、進捗、中断を扱います。バージョンは呼び出し元で指定します。引数・スキーマ・拡張フィールドには `Value` を使います。型定義にないフィールドも維持する中継処理では、構造体に変換せず Packet のまま扱います。追加メソッドは `Method<Params, Result>`、通知は `Notice<Params>` で定義できます。
