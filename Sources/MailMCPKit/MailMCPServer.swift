import Foundation
import MCP
import MailAutomation
import MailStore

public enum MailMCPVersion {
    /// The app bundle's version when running from "Apple Mail MCP.app" (stamped at release), else the source version.
    public static let current = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
        .flatMap { $0.hasPrefix("__") ? nil : $0 } ?? "0.8.1"

    /// The commit this build was made from: stamped by `Scripts/build-app.sh` in the bundle (`AppleMailMCPCommit`), and
    /// passed by the Claude extension's manifest (`APPLE_MAIL_MCP_COMMIT`); nil for a plain `swift build`.
    public static let commit: String? = {
        let stamped = Bundle.main.infoDictionary?["AppleMailMCPCommit"] as? String
            ?? ProcessInfo.processInfo.environment["APPLE_MAIL_MCP_COMMIT"]
        return stamped.flatMap { $0.isEmpty || $0.hasPrefix("__") ? nil : $0 }
    }()

    /// The version with its build as semver build metadata (`0.6.2+1a2b3c4`, `0.6.2+1a2b3c4.mcpb` for the Claude
    /// extension, `0.6.2+dev` for an unstamped build): what
    /// `initialize`, replies that change mail and the activity log report, so it shows which build a client started.
    public static let build = "\(current)+\(commit ?? "dev")"

    /// Whether `version` (a ``build`` string; nil for a server before 0.6.2, which did not log one) is older than
    /// `reference`, comparing the numeric parts only.
    public static func isOlder(_ version: String?, than reference: String = current) -> Bool {
        let numbers = { (text: String) in
            text.split(separator: "+")[0].split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        guard let version, !version.isEmpty else { return true }
        let (a, b) = (numbers(version), numbers(reference))
        for index in 0..<max(a.count, b.count) {
            let (x, y) = (index < a.count ? a[index] : 0, index < b.count ? b[index] : 0)
            if x != y { return x < y }
        }
        return false
    }
}

/// Binds a ``MailToolbox`` to an MCP `Server`.
public enum MailMCPServer {
    /// `clientName` names the client in the activity log, from what it said of itself.
    public static func make(
        toolbox: MailToolbox, watchInterval: TimeInterval = 5,
        clientName: @escaping @Sendable (Implementation) -> String = { $0.title ?? $0.name }
    ) async -> Server {
        let server = Server(
            info: Implementation(name: "apple-mail", version: MailMCPVersion.build, title: "Apple Mail"),
            instructions: MailToolbox.instructions,
            capabilities: .init(
                prompts: .init(listChanged: false), resources: .init(subscribe: true, listChanged: false),
                tools: .init(listChanged: false)),
            // One client per session, named when it initializes: the 2026-07-28 revision has neither.
            configuration: .handshake,
            admissionCheck: { context in
                if let client = context.clientInfo { toolbox.clientName = clientName(client) }
            })
        await server.setHandler(for: ListTools.self) { _, _ in
            ListTools.Result(tools: toolbox.listedDefinitions.map(\.tool))
        }
        await server.setHandler(for: CallTool.self) { params, _ in
            await toolbox.call(params.name, arguments: params.arguments)
        }
        let resources = MailResources(toolbox: toolbox)
        await server.setHandler(for: ListResources.self) { _, _ in ListResources.Result(resources: resources.resources) }
        await server.setHandler(for: ReadResource.self) { params, _ in try resources.read(params.uri) }
        await server.setHandler(for: SubscribeToResource.self) { params, _ in
            try resources.subscribe(params.uri)
            _ = resources.changedSubscriptions()  // remember the current state; changes from here on are news
            return .init()
        }
        await server.setHandler(for: UnsubscribeFromResource.self) { params, _ in
            resources.unsubscribe(params.uri)
            return .init()
        }
        // Mail's database version is one cheap PRAGMA; nothing is read unless someone subscribed.
        Task { [weak server] in
            while let server, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(watchInterval * 1_000_000_000))
                for uri in resources.changedSubscriptions() {
                    try? await server.notify(ResourceUpdatedNotification.message(.init(uri: uri)))
                }
            }
        }
        await server.setHandler(for: ListPrompts.self) { _, _ in ListPrompts.Result(prompts: toolbox.prompts) }
        await server.setHandler(for: GetPrompt.self) { params, _ in
            try toolbox.prompt(named: params.name, arguments: params.arguments)
        }
        return server
    }

    /// Runs over stdio until the client disconnects.
    public static func runStdio(toolbox: MailToolbox) async throws {
        let server = await make(toolbox: toolbox)
        // Tool calls skip the SDK's request decoding (see `ToolCallFastPath`); everything else goes through it.
        let running = RunningCalls()
        let transport = LineTransport(intercept: { line, transport in
            guard let call = ToolCallFastPath.call(in: line) else {
                // A call the client gave up on stops between messages and lets go of Mail and the lock.
                if let id = ToolCallFastPath.cancelledRequest(in: line) { running.cancel(id) }
                return false
            }
            let respond: @Sendable () async -> Void = {
                defer { running.remove(call.id) }
                let result = await toolbox.call(call.name, arguments: call.arguments)
                if let reply = try? ToolCallFastPath.reply(to: call, result: result) { try? transport.write(line: reply) }
            }
            if toolbox.runsOnReaderThread(call.name, arguments: call.arguments) {
                // A quick read runs right here, on the thread that read the request: no other thread to wake on a
                // busy Mac. Should it await something, it carries on wherever that resumes.
                Task(executorPreference: InlineExecutor.shared, priority: .userInitiated) { await respond() }
            } else {
                running.start(call.id) { Task(priority: .userInitiated) { await respond() } }
            }
            return true
        })
        defer { toolbox.activity?.flush() }
        try await server.start(transport: transport)
        try await server.waitUntilFinished()
    }
}

/// Tool calls in progress by request id (as JSON), so a `notifications/cancelled` can cancel their task.
final class RunningCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Data: Task<Void, Never>] = [:]
    private var cancelled: Set<Data> = []

    /// Starts the call's task under the lock, so its `remove` cannot come first.
    func start(_ id: Data, _ make: () -> Task<Void, Never>) {
        lock.withLock {
            let task = make()
            if cancelled.remove(id) != nil { task.cancel() }
            tasks[id] = task
        }
    }

    func remove(_ id: Data) { _ = lock.withLock { tasks.removeValue(forKey: id) } }

    func cancel(_ id: Data) {
        lock.withLock {
            if let task = tasks.removeValue(forKey: id) {
                task.cancel()
            } else {
                // Not started yet, or a quick read (not tracked); keep only a few.
                if cancelled.count > 100 { cancelled.removeAll() }
                cancelled.insert(id)
            }
        }
    }
}

/// Runs each job on the thread that enqueues it (see `runStdio`).
final class InlineExecutor: TaskExecutor {
    static let shared = InlineExecutor()

    func enqueue(_ job: consuming ExecutorJob) {
        job.runSynchronously(on: asUnownedTaskExecutor())
    }
}
