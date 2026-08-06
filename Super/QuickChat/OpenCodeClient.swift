import Darwin
import Foundation

private let openCodeQuickChatAgentName = "super-quick-chat"
private let openCodeQuickChatSystemPrompt = """
You are the general-purpose assistant in Super's Quick Chat. Answer the user's request directly and conversationally. Use Markdown when helpful. You have no tools and must not claim to inspect local files, run commands, or take actions on the user's machine.
"""

@MainActor
final class OpenCodeServerManager {
    static let shared = OpenCodeServerManager()

    struct ActiveChatError: LocalizedError {
        var errorDescription: String? {
            "Wait for the current Quick Chat response to finish before refreshing OpenCode."
        }
    }

    struct Connection: Sendable {
        let baseURL: URL
        let authorizationHeader: String

        func request(path: String) -> URLRequest {
            let relativePath = path.hasPrefix("/") ? String(path.dropFirst()) : path
            let url = URL(string: relativePath, relativeTo: baseURL)!.absoluteURL
            var request = URLRequest(url: url)
            request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
            return request
        }
    }

    private var process: Process?
    private var activeConnection: Connection?
    private var startupTask: Task<Connection, Error>?
    private var startupID: UUID?
    private var runtimeDirectoryURL: URL?
    private var serverLifetimePipe: Pipe?
    private var activeChatCount = 0
    private var stopWhenIdle = false

    func connect() async throws -> Connection {
        stopWhenIdle = false
        if let activeConnection, process?.isRunning == true {
            return activeConnection
        }
        if let startupTask {
            return try await startupTask.value
        }

        let id = UUID()
        let task = Task { @MainActor in
            try await startServer()
        }
        startupID = id
        startupTask = task
        do {
            let connection = try await task.value
            if startupID == id {
                startupID = nil
                startupTask = nil
            }
            try Task.checkCancellation()
            return connection
        } catch {
            if startupID == id {
                startupID = nil
                startupTask = nil
                stopProcess()
            }
            throw error
        }
    }

    func restart() async throws -> Connection {
        guard activeChatCount == 0 else {
            throw ActiveChatError()
        }
        stop(force: true)
        try Task.checkCancellation()
        return try await connect()
    }

    func beginChat() {
        stopWhenIdle = false
        activeChatCount += 1
    }

    func endChat() {
        activeChatCount = max(0, activeChatCount - 1)
        if activeChatCount == 0, stopWhenIdle {
            stop(force: true)
        }
    }

    func stop(force: Bool = false) {
        if activeChatCount > 0, !force {
            stopWhenIdle = true
            return
        }
        stopWhenIdle = false
        startupTask?.cancel()
        startupTask = nil
        startupID = nil
        stopProcess()
    }

    private func startServer() async throws -> Connection {
        try Task.checkCancellation()
        stopProcess()
        let executableURL = try locateExecutable()

        var lastError: Error?
        var disabledMCPNames = Set<String>()
        for _ in 0..<5 {
            try Task.checkCancellation()
            let runtimeDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "Super-QuickChat-OpenCode-\(UUID().uuidString)",
                    isDirectory: true
                )
            let workingDirectory = runtimeDirectory
                .appendingPathComponent("workspace", isDirectory: true)
            try FileManager.default.createDirectory(
                at: workingDirectory,
                withIntermediateDirectories: true
            )
            runtimeDirectoryURL = runtimeDirectory

            let port = Int.random(in: 49_152...65_535)
            let username = "super"
            let password = UUID().uuidString + UUID().uuidString
            let validationNonce = UUID().uuidString + UUID().uuidString
            let credentials = Data("\(username):\(password)".utf8).base64EncodedString()
            let connection = Connection(
                baseURL: URL(string: "http://127.0.0.1:\(port)/")!,
                authorizationHeader: "Basic \(credentials)"
            )

            let lifetimePipe = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c",
                Self.watchdogScript,
                "super-opencode-watchdog",
                executableURL.path,
                // Configured plugins are disabled; built-in auth plugins remain for existing OAuth sessions.
                "--pure",
                "serve",
                "--hostname", "127.0.0.1",
                "--port", String(port),
            ]
            process.currentDirectoryURL = workingDirectory
            process.standardInput = lifetimePipe
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.environment = try serverEnvironment(
                runtimeDirectory: runtimeDirectory,
                username: username,
                password: password,
                validationNonce: validationNonce,
                disabledMCPNames: disabledMCPNames
            )
            serverLifetimePipe = lifetimePipe
            self.process = process

            do {
                try process.run()
                lifetimePipe.fileHandleForReading.closeFile()
                if try await waitUntilReady(process: process, connection: connection) {
                    let configuration = try await runtimeConfiguration(connection)
                    guard configuration.instructions?.isEmpty != false else {
                        throw ConfigurationError(
                            message: "OpenCode supplied external instructions that cannot be isolated for Quick Chat."
                        )
                    }
                    guard configuration.defaultAgent == openCodeQuickChatAgentName,
                          let agent = configuration.agents?[openCodeQuickChatAgentName],
                          agent.prompt == openCodeQuickChatSystemPrompt,
                          agent.description == validationNonce,
                          agent.mode == "primary",
                          agent.steps == nil,
                          agent.hasOnlyExpectedKeys,
                          agent.permission?.isDenyAll == true else {
                        throw ConfigurationError(
                            message: "OpenCode overrode Super's isolated Quick Chat agent configuration."
                        )
                    }

                    let enabledMCPNames = Set(
                        (configuration.mcp ?? [:]).compactMap { name, configuration in
                            configuration.enabled == false ? nil : name
                        }
                    )
                    if !enabledMCPNames.isEmpty {
                        disabledMCPNames.formUnion((configuration.mcp ?? [:]).keys)
                        lastError = ServerError(
                            message: "Restarting OpenCode with external MCP servers disabled."
                        )
                        stopProcess(ifCurrent: process)
                        continue
                    }

                    try Task.checkCancellation()
                    guard self.process === process, process.isRunning else {
                        throw CancellationError()
                    }
                    activeConnection = connection
                    HotkeyLogger.log(
                        "OpenCode server ready pid=\(process.processIdentifier) port=\(port)"
                    )
                    return connection
                }
                lastError = ServerError(
                    message: "The local OpenCode server exited before it became ready."
                )
            } catch is CancellationError {
                stopProcess(ifCurrent: process)
                throw CancellationError()
            } catch let error as ConfigurationError {
                stopProcess(ifCurrent: process)
                throw error
            } catch {
                lastError = error
            }
            stopProcess(ifCurrent: process)
        }

        throw ServerError(
            message: "Could not start the local OpenCode server. \(lastError?.localizedDescription ?? "")"
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func serverEnvironment(
        runtimeDirectory: URL,
        username: String,
        password: String,
        validationNonce: String,
        disabledMCPNames: Set<String>
    ) throws -> [String: String] {
        let userHome = FileManager.default.homeDirectoryForCurrentUser.path
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "OPENCODE_CONFIG")
        environment.removeValue(forKey: "OPENCODE_CONFIG_DIR")
        environment.removeValue(forKey: "OPENCODE_TEST_HOME")
        environment["HOME"] = runtimeDirectory.appendingPathComponent("home").path
        environment["XDG_CONFIG_HOME"] = runtimeDirectory.appendingPathComponent("config").path
        // Keep OpenCode-owned authentication while isolating configuration, cache, state, and sessions.
        environment["XDG_DATA_HOME"] = environment["XDG_DATA_HOME"]
            ?? URL(fileURLWithPath: userHome)
                .appendingPathComponent(".local/share").path
        environment["XDG_CACHE_HOME"] = runtimeDirectory.appendingPathComponent("cache").path
        environment["XDG_STATE_HOME"] = runtimeDirectory.appendingPathComponent("state").path
        environment["OPENCODE_SERVER_USERNAME"] = username
        environment["OPENCODE_SERVER_PASSWORD"] = password
        environment["OPENCODE_DISABLE_PROJECT_CONFIG"] = "1"
        environment["OPENCODE_DISABLE_CLAUDE_CODE"] = "1"
        environment["OPENCODE_DISABLE_EXTERNAL_SKILLS"] = "1"
        environment["OPENCODE_DISABLE_LSP_DOWNLOAD"] = "1"
        environment["OPENCODE_DISABLE_EMBEDDED_WEB_UI"] = "1"
        environment["OPENCODE_DISABLE_AUTOUPDATE"] = "1"
        environment["OPENCODE_DISABLE_SHARE"] = "1"
        environment["OPENCODE_DB"] = ":memory:"

        let mcp = Dictionary(uniqueKeysWithValues: disabledMCPNames.map {
            ($0, ["enabled": false])
        })
        let configuration: [String: Any] = [
            "agent": [
                openCodeQuickChatAgentName: [
                    "description": validationNonce,
                    "mode": "primary",
                    "prompt": openCodeQuickChatSystemPrompt,
                    "permission": ["*": "deny"],
                ],
            ],
            "autoupdate": false,
            "default_agent": openCodeQuickChatAgentName,
            "instructions": [],
            "mcp": mcp,
            "plugin": [],
            "share": "disabled",
            "snapshot": false,
        ]
        let data = try JSONSerialization.data(withJSONObject: configuration)
        environment["OPENCODE_CONFIG_CONTENT"] = String(decoding: data, as: UTF8.self)
        return environment
    }

    private func runtimeConfiguration(
        _ connection: Connection
    ) async throws -> RuntimeConfiguration {
        var request = connection.request(path: "/config")
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            throw ServerError(message: "OpenCode could not validate its isolated configuration.")
        }
        return try JSONDecoder().decode(RuntimeConfiguration.self, from: data)
    }

    private func waitUntilReady(
        process: Process,
        connection: Connection
    ) async throws -> Bool {
        for _ in 0..<60 {
            try Task.checkCancellation()
            guard process.isRunning else { return false }
            if await isHealthy(connection) {
                return true
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private func isHealthy(_ connection: Connection) async -> Bool {
        var request = connection.request(path: "/global/health")
        request.timeoutInterval = 1
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200...299).contains(http.statusCode)
        } catch {
            return false
        }
    }

    private func locateExecutable() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if let override = environment["OPENCODE_BIN"], !override.isEmpty {
            candidates.append(override)
        }
        candidates.append(contentsOf: [
            "\(home)/.opencode/bin/opencode",
            "\(home)/.local/bin/opencode",
            "/opt/homebrew/bin/opencode",
            "/usr/local/bin/opencode",
            "/usr/bin/opencode",
        ])
        if let path = environment["PATH"] {
            candidates.append(contentsOf: path.split(separator: ":").map {
                String($0) + "/opencode"
            })
        }

        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        throw ServerError(
            message: "OpenCode was not found. Install and sign in to OpenCode, then refresh the models."
        )
    }

    private func stopProcess() {
        activeConnection = nil
        let serverLifetimePipe = self.serverLifetimePipe
        self.serverLifetimePipe = nil
        serverLifetimePipe?.fileHandleForWriting.closeFile()

        let runtimeDirectoryURL = self.runtimeDirectoryURL
        self.runtimeDirectoryURL = nil
        defer {
            if let runtimeDirectoryURL {
                try? FileManager.default.removeItem(at: runtimeDirectoryURL)
            }
        }

        guard let process else { return }
        self.process = nil
        guard process.isRunning else { return }

        let pid = process.processIdentifier
        for _ in 0..<10 where process.isRunning {
            usleep(10_000)
        }
        if process.isRunning {
            process.terminate()
            for _ in 0..<10 where process.isRunning {
                usleep(10_000)
            }
        }
        if process.isRunning {
            _ = kill(pid, SIGKILL)
        }
        HotkeyLogger.log("OpenCode server stopped pid=\(pid)")
    }

    private func stopProcess(ifCurrent expectedProcess: Process) {
        guard process === expectedProcess else { return }
        stopProcess()
    }

    private struct ServerError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct ConfigurationError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct RuntimeConfiguration: Decodable {
        let instructions: [String]?
        let mcp: [String: MCPConfiguration]?
        let defaultAgent: String?
        let agents: [String: AgentConfiguration]?

        private enum CodingKeys: String, CodingKey {
            case instructions, mcp, agents = "agent"
            case defaultAgent = "default_agent"
        }
    }

    private struct MCPConfiguration: Decodable {
        let enabled: Bool?
    }

    private struct AgentConfiguration: Decodable {
        let description: String?
        let prompt: String?
        let mode: String?
        let steps: Int?
        let permission: PermissionConfiguration?
        let hasOnlyExpectedKeys: Bool

        private struct Key: CodingKey {
            let stringValue: String
            let intValue: Int? = nil

            init?(stringValue: String) {
                self.stringValue = stringValue
            }

            init?(intValue: Int) {
                return nil
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            description = try container.decodeIfPresent(
                String.self,
                forKey: Key(stringValue: "description")!
            )
            prompt = try container.decodeIfPresent(
                String.self,
                forKey: Key(stringValue: "prompt")!
            )
            mode = try container.decodeIfPresent(
                String.self,
                forKey: Key(stringValue: "mode")!
            )
            steps = try container.decodeIfPresent(
                Int.self,
                forKey: Key(stringValue: "steps")!
            )
            permission = try container.decodeIfPresent(
                PermissionConfiguration.self,
                forKey: Key(stringValue: "permission")!
            )
            let optionsKey = Key(stringValue: "options")!
            let options = try container.nestedContainer(keyedBy: Key.self, forKey: optionsKey)
            let expectedKeys = Set([
                "description", "prompt", "mode", "permission", "options",
            ])
            hasOnlyExpectedKeys = options.allKeys.isEmpty
                && Set(container.allKeys.map(\.stringValue)) == expectedKeys
        }
    }

    private struct PermissionConfiguration: Decodable {
        let isDenyAll: Bool

        private struct Key: CodingKey {
            let stringValue: String
            let intValue: Int? = nil

            init?(stringValue: String) {
                self.stringValue = stringValue
            }

            init?(intValue: Int) {
                return nil
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            let wildcard = try container.decodeIfPresent(
                String.self,
                forKey: Key(stringValue: "*")!
            )
            isDenyAll = container.allKeys.count == 1 && wildcard == "deny"
        }
    }

    private static let watchdogScript = """
    exec 3<&0
    "$@" &
    child=$!
    (
      cat <&3 >/dev/null
      kill "$child" 2>/dev/null || true
      count=0
      while kill -0 "$child" 2>/dev/null && [ "$count" -lt 20 ]; do
        sleep 0.05
        count=$((count + 1))
      done
      kill -9 "$child" 2>/dev/null || true
    ) &
    watcher=$!
    exec 3<&-
    wait "$child"
    status=$?
    kill "$watcher" 2>/dev/null || true
    wait "$watcher" 2>/dev/null || true
    exit "$status"
    """
}

@MainActor
enum OpenCodeClient {
    struct ModelCatalog: Sendable {
        let models: [QuickChatModel]
        let defaultModelID: String?
        let connectedProviderCount: Int
    }

    static func availableModels(restartServer: Bool = false) async throws -> ModelCatalog {
        let connection = if restartServer {
            try await OpenCodeServerManager.shared.restart()
        } else {
            try await OpenCodeServerManager.shared.connect()
        }
        let providerData = try await requestData(
            connection: connection,
            path: "/provider"
        )
        let response = try JSONDecoder().decode(ProviderListResponse.self, from: providerData)
        var configuredModel: String?
        if let configData = try? await requestData(connection: connection, path: "/config") {
            configuredModel = try? JSONDecoder().decode(ConfigResponse.self, from: configData).model
        }

        let connected = Set(response.connected)
        var models: [QuickChatModel] = []
        var providerIDsWithModels = Set<String>()
        for provider in response.all where connected.contains(provider.id) {
            for model in provider.models.values {
                guard model.capabilities.input.text,
                      model.capabilities.output.text,
                      model.status != "deprecated" else {
                    continue
                }
                let providerID = model.providerID ?? provider.id
                let fullID = "\(providerID)/\(model.id)"
                let availableVariants = Set(model.variants?.names ?? [])
                let variants = QuickChatReasoningEffort.allCases.filter {
                    $0 != .automatic &&
                    availableVariants.contains($0.rawValue)
                }
                models.append(QuickChatModel(
                    id: fullID,
                    displayName: "\(model.name) (\(provider.name))",
                    reasoningEfforts: [.automatic] + variants,
                    supportsAttachments: model.capabilities.input.image
                ))
                providerIDsWithModels.insert(provider.id)
            }
        }
        models.sort {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }

        let defaultModelID = configuredModel.flatMap { candidate in
            models.contains(where: { $0.id == candidate }) ? candidate : nil
        } ?? models.first?.id
        return ModelCatalog(
            models: models,
            defaultModelID: defaultModelID,
            connectedProviderCount: providerIDsWithModels.count
        )
    }

    static func runChat(
        messages: [QuickChatClient.Message],
        configuration: QuickChatConfiguration,
        emit: (QuickChatClient.StreamEvent) -> Void
    ) async throws -> String {
        guard !configuration.modelID.isEmpty,
              let separator = configuration.modelID.firstIndex(of: "/") else {
            throw QuickChatClient.StreamError(
                message: "Choose an authenticated OpenCode model in Super Settings -> Quick Chat."
            )
        }
        guard let lastUserIndex = messages.lastIndex(where: { $0.role == "user" }) else {
            throw QuickChatClient.StreamError(message: "There is no user message to send.")
        }

        let providerID = String(configuration.modelID[..<separator])
        let modelID = String(configuration.modelID[configuration.modelID.index(after: separator)...])
        let images = messages[lastUserIndex].imageDataURLs
        if !images.isEmpty, !configuration.supportsAttachments {
            throw QuickChatClient.StreamError(
                message: "The selected OpenCode model does not support image attachments."
            )
        }

        let serverManager = OpenCodeServerManager.shared
        serverManager.beginChat()
        defer { serverManager.endChat() }

        let connection = try await serverManager.connect()
        let sessionID = try await createSession(
            connection: connection,
            providerID: providerID,
            modelID: modelID,
            variant: configuration.reasoningVariant
        )

        do {
            let answer = try await streamResponse(
                connection: connection,
                sessionID: sessionID,
                providerID: providerID,
                modelID: modelID,
                variant: configuration.reasoningVariant,
                messages: messages,
                lastUserIndex: lastUserIndex,
                images: images,
                emit: emit
            )
            try? await deleteSession(connection: connection, sessionID: sessionID)
            return answer
        } catch {
            let cleanupTask = Task { @MainActor in
                try? await abortSession(connection: connection, sessionID: sessionID)
                try? await deleteSession(connection: connection, sessionID: sessionID)
            }
            await cleanupTask.value
            throw error
        }
    }

    private static func createSession(
        connection: OpenCodeServerManager.Connection,
        providerID: String,
        modelID: String,
        variant: String?
    ) async throws -> String {
        var model: [String: Any] = [
            "id": modelID,
            "providerID": providerID,
        ]
        if let variant {
            model["variant"] = variant
        }
        let body: [String: Any] = [
            "title": "Super Quick Chat",
            "model": model,
            "permission": [[
                "permission": "*",
                "pattern": "*",
                "action": "deny",
            ]],
        ]
        let data = try await requestData(
            connection: connection,
            path: "/session",
            method: "POST",
            body: body
        )
        return try JSONDecoder().decode(SessionResponse.self, from: data).id
    }

    private static func streamResponse(
        connection: OpenCodeServerManager.Connection,
        sessionID: String,
        providerID: String,
        modelID: String,
        variant: String?,
        messages: [QuickChatClient.Message],
        lastUserIndex: Int,
        images: [String],
        emit: (QuickChatClient.StreamEvent) -> Void
    ) async throws -> String {
        var eventRequest = connection.request(path: "/event")
        eventRequest.timeoutInterval = 600
        eventRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await URLSession.shared.bytes(for: eventRequest)
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            throw QuickChatClient.StreamError(
                message: "OpenCode could not open its event stream."
            )
        }

        let userMessageID = "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var body: [String: Any] = [
            "messageID": userMessageID,
            "model": [
                "providerID": providerID,
                "modelID": modelID,
            ],
            "agent": openCodeQuickChatAgentName,
            "system": openCodeQuickChatSystemPrompt,
            "tools": try await disabledTools(connection: connection),
            "parts": promptParts(
                messages: messages,
                lastUserIndex: lastUserIndex,
                images: images
            ),
        ]
        if let variant {
            body["variant"] = variant
        }
        _ = try await requestData(
            connection: connection,
            path: "/session/\(sessionID)/prompt_async",
            method: "POST",
            body: body
        )

        var answer = ""
        var partKinds: [String: String] = [:]
        var pendingPartDeltas: [String: [String]] = [:]
        var snapshotValues: [String: String] = [:]
        var partsWithDeltas = Set<String>()
        var didFinish = false

        func emitDelta(_ delta: String, kind: String) {
            guard !delta.isEmpty else { return }
            if kind == "reasoning" {
                emit(.reasoningDelta(delta))
            } else if kind == "text" {
                answer += delta
                emit(.text(delta))
            }
        }

        func flushPendingDeltas(for partID: String) {
            guard let kind = partKinds[partID],
                  let deltas = pendingPartDeltas.removeValue(forKey: partID) else {
                return
            }
            for delta in deltas {
                emitDelta(delta, kind: kind)
            }
        }

        func consumeLine(_ rawLine: String) throws {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") else { return }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String,
                  let properties = event["properties"] as? [String: Any] else {
                return
            }
            let eventSessionID = properties["sessionID"] as? String
                ?? (properties["part"] as? [String: Any])?["sessionID"] as? String
            guard eventSessionID == sessionID else { return }

            switch type {
            case "message.updated":
                guard let info = properties["info"] as? [String: Any],
                      info["role"] as? String == "assistant",
                      let error = info["error"] else {
                    return
                }
                throw QuickChatClient.StreamError(
                    message: errorMessage(from: error)
                        ?? "OpenCode could not complete the response."
                )
            case "message.part.updated":
                guard let part = properties["part"] as? [String: Any],
                      let partID = part["id"] as? String,
                      let kind = part["type"] as? String,
                      part["messageID"] as? String != userMessageID else {
                    return
                }
                if kind == "tool" {
                    throw QuickChatClient.StreamError(
                        message: "OpenCode attempted to invoke a tool that Quick Chat does not grant."
                    )
                }
                partKinds[partID] = kind
                flushPendingDeltas(for: partID)
                guard (kind == "text" || kind == "reasoning"),
                      let fullValue = part["text"] as? String else {
                    return
                }
                guard !partsWithDeltas.contains(partID) else { return }

                let previous = snapshotValues[partID] ?? ""
                guard fullValue != previous else { return }
                guard fullValue.unicodeScalars.starts(with: previous.unicodeScalars) else {
                    throw QuickChatClient.StreamError(
                        message: "OpenCode rewrote a streamed response after it was displayed."
                    )
                }
                snapshotValues[partID] = fullValue
                let suffix = fullValue.unicodeScalars.dropFirst(previous.unicodeScalars.count)
                emitDelta(String(suffix), kind: kind)
            case "message.part.delta":
                guard let partID = properties["partID"] as? String,
                      let field = properties["field"] as? String,
                      field == "text",
                      let delta = properties["delta"] as? String,
                      properties["messageID"] as? String != userMessageID else {
                    return
                }
                partsWithDeltas.insert(partID)
                if let kind = partKinds[partID] {
                    emitDelta(delta, kind: kind)
                } else {
                    pendingPartDeltas[partID, default: []].append(delta)
                }
            case "session.idle":
                didFinish = true
            case "session.error":
                throw QuickChatClient.StreamError(
                    message: errorMessage(from: properties["error"])
                        ?? "OpenCode could not complete the response."
                )
            case "permission.updated", "permission.v2.asked", "permission.asked",
                 "question.asked", "session.next.shell.started":
                throw QuickChatClient.StreamError(
                    message: "OpenCode requested a permission that Quick Chat does not grant."
                )
            default:
                break
            }
        }

        streamLoop: for try await line in bytes.lines {
            try Task.checkCancellation()
            try consumeLine(line)
            if didFinish { break streamLoop }
        }
        guard didFinish else {
            throw QuickChatClient.StreamError(
                message: "OpenCode's response stream ended before completion."
            )
        }

        if answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let finalText = try await finalAssistantText(
                connection: connection,
                sessionID: sessionID
            )
            guard !finalText.isEmpty else {
                throw QuickChatClient.StreamError(message: "OpenCode returned an empty response.")
            }
            answer = finalText
            emit(.text(finalText))
        }
        return answer
    }

    private static func promptParts(
        messages: [QuickChatClient.Message],
        lastUserIndex: Int,
        images: [String]
    ) -> [[String: Any]] {
        let priorMessages = messages[..<lastUserIndex]
        let current = messages[lastUserIndex]
        let transcript = priorMessages.compactMap { message -> String? in
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return "\(message.role.uppercased()): \(text)"
        }.joined(separator: "\n\n")

        let currentText = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String
        if transcript.isEmpty {
            prompt = currentText.isEmpty ? "Please respond to the attached image." : currentText
        } else {
            prompt = """
            Continue this conversation naturally.

            <conversation_history>
            \(transcript)
            </conversation_history>

            <current_user_message>
            \(currentText.isEmpty ? "Please respond to the attached image." : currentText)
            </current_user_message>
            """
        }

        var parts: [[String: Any]] = [[
            "type": "text",
            "text": prompt,
        ]]
        for (index, dataURL) in images.enumerated() {
            let mime = imageMIMEType(from: dataURL)
            parts.append([
                "type": "file",
                "mime": mime,
                "filename": "quick-chat-image-\(index + 1).\(fileExtension(for: mime))",
                "url": dataURL,
            ])
        }
        return parts
    }

    private static func disabledTools(
        connection: OpenCodeServerManager.Connection
    ) async throws -> [String: Bool] {
        let data = try await requestData(
            connection: connection,
            path: "/experimental/tool/ids"
        )
        let toolIDs = try JSONDecoder().decode([String].self, from: data)
        var disabled = Dictionary(uniqueKeysWithValues: toolIDs.map { ($0, false) })
        disabled["*"] = false
        return disabled
    }

    private static func finalAssistantText(
        connection: OpenCodeServerManager.Connection,
        sessionID: String
    ) async throws -> String {
        let data = try await requestData(
            connection: connection,
            path: "/session/\(sessionID)/message",
            timeout: 10
        )
        guard let messages = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return ""
        }
        for message in messages.reversed() {
            guard let info = message["info"] as? [String: Any],
                  info["role"] as? String == "assistant",
                  let parts = message["parts"] as? [[String: Any]] else {
                continue
            }
            return parts.compactMap { part in
                part["type"] as? String == "text" ? part["text"] as? String : nil
            }.joined()
        }
        return ""
    }

    private static func abortSession(
        connection: OpenCodeServerManager.Connection,
        sessionID: String
    ) async throws {
        _ = try await requestData(
            connection: connection,
            path: "/session/\(sessionID)/abort",
            method: "POST",
            timeout: 2
        )
    }

    private static func deleteSession(
        connection: OpenCodeServerManager.Connection,
        sessionID: String
    ) async throws {
        _ = try await requestData(
            connection: connection,
            path: "/session/\(sessionID)",
            method: "DELETE",
            timeout: 2
        )
    }

    private static func requestData(
        connection: OpenCodeServerManager.Connection,
        path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        timeout: TimeInterval = 30
    ) async throws -> Data {
        var request = connection.request(path: path)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw QuickChatClient.StreamError(message: "OpenCode returned an invalid response.")
        }
        guard (200...299).contains(http.statusCode) else {
            let object = try? JSONSerialization.jsonObject(with: data)
            let detail = errorMessage(from: object)
            throw QuickChatClient.StreamError(
                message: "OpenCode HTTP \(http.statusCode)"
                    + (detail.map { ": \($0)" } ?? ".")
            )
        }
        return data
    }

    private static func errorMessage(from value: Any?) -> String? {
        guard let error = value as? [String: Any] else { return nil }
        if let message = error["message"] as? String { return message }
        if let data = error["data"] as? [String: Any],
           let message = data["message"] as? String {
            return message
        }
        return error["name"] as? String
    }

    private static func imageMIMEType(from dataURL: String) -> String {
        guard dataURL.hasPrefix("data:"),
              let separator = dataURL.firstIndex(of: ";") else {
            return "image/jpeg"
        }
        return String(dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<separator])
    }

    private static func fileExtension(for mime: String) -> String {
        switch mime {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        default: return "jpg"
        }
    }

    private struct ProviderListResponse: Decodable {
        let all: [Provider]
        let connected: [String]
    }

    private struct Provider: Decodable {
        let id: String
        let name: String
        let models: [String: Model]
    }

    private struct Model: Decodable {
        let id: String
        let providerID: String?
        let name: String
        let capabilities: Capabilities
        let status: String
        let variants: VariantNames?
    }

    private struct Capabilities: Decodable {
        let input: InputCapabilities
        let output: OutputCapabilities
    }

    private struct InputCapabilities: Decodable {
        let text: Bool
        let image: Bool
    }

    private struct OutputCapabilities: Decodable {
        let text: Bool
    }

    private struct VariantNames: Decodable {
        let names: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DynamicCodingKey.self)
            names = container.allKeys.map(\.stringValue)
        }
    }

    private struct DynamicCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            return nil
        }
    }

    private struct ConfigResponse: Decodable {
        let model: String?
    }

    private struct SessionResponse: Decodable {
        let id: String
    }
}
