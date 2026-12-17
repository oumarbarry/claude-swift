// A chat in the terminal, in which Claude can read files of the current folder.
//
//     ANTHROPIC_API_KEY=… swift run Chat
import Claude
import Foundation

struct File: Decodable { let path: String }
struct Nothing: Decodable {}
struct NotAllowed: Error { let path: String }

let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
let tools = [
    RunnableTool("list_files", description: "Lists the files of the current folder.") { (_: Nothing) in
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().joined(separator: "\n")
    },
    RunnableTool(
        "read_file", description: "Reads a text file of the current folder.",
        input: .object(["path": .string("Relative to the current folder")])
    ) { (file: File) in
        let url = folder.appendingPathComponent(file.path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(folder.path + "/") else { throw NotAllowed(path: file.path) }
        return try String(contentsOf: url, encoding: .utf8)
    },
]

let client = try ClaudeClient()
var params = MessageCreateParams(model: .claudeOpus5_5, messages: [], maxTokens: 16_000)

while true {
    print("\n> ", terminator: "")
    guard let line = readLine() else { break }
    if line.isEmpty { continue }
    params.messages.append(.user(.text(line)))
    var runner = client.messages.run(params, tools: tools).makeAsyncIterator()
    while let reply = try await runner.next() {
        for call in reply.toolUses { print("[\(call.name) \(call.input)]") }
        if !reply.text.isEmpty { print(reply.text) }
        params.messages = runner.params.messages + [try MessageParam(reply)]
    }
}
