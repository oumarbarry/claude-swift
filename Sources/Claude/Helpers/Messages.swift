extension Message {
    /// The text of the reply, without thinking, tool calls and citations.
    public var text: String {
        content.compactMap { if case .text(let block) = $0 { block.text } else { nil } }.joined()
    }

    public var toolUses: [ToolUseBlock] {
        content.compactMap { if case .toolUse(let block) = $0 { block } else { nil } }
    }
}

extension BetaMessage {
    /// The text of the reply, without thinking, tool calls and citations.
    public var text: String {
        content.compactMap { if case .text(let block) = $0 { block.text } else { nil } }.joined()
    }
}

extension MessageParam {
    public static func user(_ content: MessageContentParam) -> Self { .user(UserMessageParam(content: content)) }
    public static func assistant(_ content: MessageContentParam) -> Self {
        .assistant(AssistantMessageParam(content: content))
    }

    /// Puts a reply back into the conversation. Everything in it is kept, because the API checks that
    /// thinking blocks come back unchanged.
    public init(_ message: Message) throws {
        self = .assistant(.blocks(try message.content.map { try ContentBlockParam(json: $0.toJSON()) }))
    }
}

extension BetaMessageParam {
    public static func user(_ content: BetaMessageContentParam) -> Self { .user(BetaUserMessageParam(content: content)) }

    /// Puts a reply back into the conversation, unchanged.
    public init(_ message: BetaMessage) throws {
        self = .assistant(
            .init(content: .blocks(try message.content.map { try BetaContentBlockParam(json: $0.toJSON()) })))
    }
}
