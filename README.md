# claude-swift

The Claude API for Swift apps, on macOS 13, iOS 16 and later. No dependencies.

> **Unofficial and experimental.** Anthropic does not make or support this package. Its types and
> endpoints are translated from Anthropic's [Rust SDK](https://github.com/anthropics/anthropic-sdk-rust)
> by a script. The tests use a local server: it has not been tried against the live API yet.

```swift
import Claude

let client = try ClaudeClient()  // reads ANTHROPIC_API_KEY

let stream = try await client.messages.stream(.init(
    model: .claudeOpus5_5,
    messages: [.user("Write a haiku about Swift.")],
    maxTokens: 1024
))
for try await text in stream.text {
    print(text, terminator: "")
}
let message = try await stream.finalMessage()
print(message.usage.outputTokens)
```

To install it, add this to `Package.swift`, or paste the address in Xcode under File > Add Package Dependencies:

```swift
.package(url: "https://github.com/oumarbarry/claude-swift", branch: "main")
```

Do not ship an API key inside an app: anyone can extract it. Let users enter their own key and keep it in
the keychain, or send requests through your server with `client.baseURL`.

## Tools

The model calls your Swift functions until it has an answer. Calls of one reply run at the same time.

```swift
struct Place: Decodable { let city: String }

let weather = RunnableTool(
    "get_weather", description: "The current weather in a city.",
    input: .object(["city": .string("Such as Paris")])
) { (place: Place) in
    "Sunny in \(place.city)"
}

let answer = try await client.messages.run(
    .init(model: .claudeOpus5_5, messages: [.user("Do I need an umbrella in Paris?")], maxTokens: 1024),
    tools: [weather]
).finalMessage()
print(answer.text)
```

## Apple's `@Generable` types

On macOS 26 and iOS 26, one type can describe data to Claude and to Apple's on-device model.

```swift
import ClaudeFoundationModels
import FoundationModels

@Generable struct Recipe {
    @Guide(description: "A short name") var title: String
    var steps: [String]
}

let (recipe, _) = try await client.messages.create(
    .init(model: .claudeOpus5_5, messages: [.user("A quick tomato pasta")], maxTokens: 2048),
    generating: Recipe.self
)
print(recipe.title)
```

Anthropic's [ClaudeForFoundationModels](https://github.com/anthropics/ClaudeForFoundationModels) goes further:
it makes Claude a model of Apple's framework. It needs OS 27. Use it if your app already runs on
`LanguageModelSession`.

## The rest of the API

```swift
for try await model in try await client.models.list().all { print(model.id) }

let count = try await client.messages.countTokens(
    .init(messages: [.user("Hello")], model: .claudeOpus5_5))
print(count.inputTokens)
```

| Import | Contains |
|---|---|
| `Claude` | Messages, batches, models, files, skills, user profiles, and their beta versions |
| `ClaudeAgents` | Managed Agents |
| `ClaudeAdmin` | Organization administration and compliance |
| `ClaudeFoundationModels` | The bridge to `@Generable` |

For an endpoint that is not here yet: `try await client.send("POST", "/v1/…", body: ["key": "value"])`.

## Details that matter

- **The order of keys is kept.** Equal requests have equal bytes, which prompt caching needs, and the model
  fills in the fields of a schema in the order you wrote.
- **New things in the API don't break old apps.** An unknown field, block or stop reason is kept, and sent
  back unchanged.
- **Failed requests are repeated** twice, unless the request may have had an effect.
- **The API key is never sent to another host**, even if the server redirects there.

## What is missing

Compared with the Rust SDK: middleware, telemetry, the clients for other platforms (AWS, Bedrock, Google Cloud,
Vertex, Foundry), sign-in without a key, and webhook signatures. The tool runner covers
`client.messages`, not `client.beta.messages`.

## How it is made

```bash
git clone https://github.com/anthropics/anthropic-sdk-rust
python3 Tools/generate.py anthropic-sdk-rust    # writes Sources/*/Generated
python3 Tools/check_spec.py anthropic-sdk-rust  # compares them with the API description
swift test
```

`check_spec.py` checks the path, the query and the body fields of 488 operations, then makes about 5,500
sample values from the API description. The tests read each one and write it back, and fail if a field is
lost or has no Swift name.

To chat in a terminal: `ANTHROPIC_API_KEY=… swift run Chat`.

## License

Apache 2.0, like the SDK it comes from. See [NOTICE](NOTICE).
