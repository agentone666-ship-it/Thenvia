import Foundation

/// Loads the local classifier only for an actual request and releases its weights when idle.
@MainActor public final class LayaDecisionClient {
    public private(set) var status = "Laya 待命"
    private var workerURL: URL?
    private var process: Process?
    private var output: FileHandle?
    private var input: FileHandle?
    private var buffer = Data()
    private var generation = UUID()
    private var ready = false
    private var loading: CheckedContinuation<Bool, Never>?
    private var pending: (id: String, continuation: CheckedContinuation<RecordingDecision?, Never>)?
    private var deadline: Task<Void, Never>?
    private var idle: Task<Void, Never>?
    private var retryAfter = Date.distantPast

    public init() {}

    public func configure(workerURL: URL) {
        self.workerURL = workerURL
    }

    private func ensureReady() async -> Bool {
        if ready { return true }
        guard process == nil, let workerURL, Date() >= retryAfter else { return false }
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentOne/Laya")
        let python = root.appendingPathComponent(".venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            unavailable("Laya 未安装，模型分析暂不可用")
            return false
        }
        return await withCheckedContinuation { continuation in
            let process = Process(), stdin = Pipe(), stdout = Pipe()
            let generation = UUID()
            self.generation = generation
            self.process = process
            loading = continuation
            input = stdin.fileHandleForWriting
            output = stdout.fileHandleForReading
            process.executableURL = python
            process.arguments = ["-u", workerURL.path]
            var env = ProcessInfo.processInfo.environment
            env["HF_HOME"] = root.appendingPathComponent("cache").path
            env["USE_TF"] = "0"
            env["TOKENIZERS_PARALLELISM"] = "false"
            env["HF_HUB_OFFLINE"] = "1"
            env["TRANSFORMERS_OFFLINE"] = "1"
            env["OMP_NUM_THREADS"] = "2"
            env["MKL_NUM_THREADS"] = "2"
            env["VECLIB_MAXIMUM_THREADS"] = "2"
            process.environment = env
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            output?.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                DispatchQueue.main.async { self?.receive(data, generation: generation) }
            }
            process.terminationHandler = { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.unavailable("Laya 暂不可用，模型分析暂不可用")
                }
            }
            do {
                try process.run()
                status = "Laya 正在加载"
                scheduleDeadline(seconds: 30, reason: "Laya 加载超时")
            } catch {
                unavailable("Laya 启动失败，模型分析暂不可用")
            }
        }
    }

    private func receive(_ data: Data, generation: UUID) {
        guard self.generation == generation else { return }
        guard !data.isEmpty else { unavailable("Laya 已退出"); return }
        buffer.append(data)
        guard buffer.count <= 16_384 else { unavailable("Laya 响应超长"); return }
        while let newline = buffer.firstIndex(of: 10) {
            let line = buffer.prefix(upTo: newline)
            buffer.removeSubrange(...newline)
            guard let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if value["ready"] as? Bool == true, let loading {
                deadline?.cancel()
                deadline = nil
                ready = true
                status = "Laya 本机决策已就绪"
                self.loading = nil
                scheduleIdleRelease()
                loading.resume(returning: true)
                continue
            }
            guard let pending, value["id"] as? String == pending.id else { continue }
            let decision: RecordingDecision?
            if let choice = value["choice"] as? String,
               ["record", "wait", "work", "tasks", "personal", "learning", "media", "other"].contains(choice),
               let confidence = value["confidence"] as? Double, (0...1).contains(confidence) {
                decision = RecordingDecision(choice: choice, confidence: confidence)
            } else {
                decision = nil
            }
            complete(decision)
            scheduleIdleRelease()
        }
    }

    public func decide(state: [String: String]) async -> RecordingDecision? {
        let result = await request(["state": state])
        return result.flatMap { ["record", "wait"].contains($0.choice) ? $0 : nil }
    }

    public func classifyTranscript(_ text: String) async -> RecordingDecision? {
        await request(["task": "tag_transcript", "text": String(text.prefix(1600))])
    }

    private func request(_ payload: [String: Any]) async -> RecordingDecision? {
        guard await ensureReady(), !Task.isCancelled, pending == nil, let input else { return nil }
        let id = UUID().uuidString
        var payload = payload
        payload["id"] = id
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        data.append(10)
        idle?.cancel()
        return await withCheckedContinuation { continuation in
            pending = (id, continuation)
            scheduleDeadline(seconds: 10, reason: "Laya 判断超时")
            do { try input.write(contentsOf: data) }
            catch { unavailable("Laya 通信失败") }
        }
    }

    private func scheduleDeadline(seconds: Int, reason: String) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.unavailable(reason)
        }
    }

    private func scheduleIdleRelease() {
        idle?.cancel()
        idle = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            self?.stop()
        }
    }

    private func complete(_ result: RecordingDecision?) {
        deadline?.cancel()
        deadline = nil
        let continuation = pending?.continuation
        pending = nil
        continuation?.resume(returning: result)
    }

    private func unavailable(_ message: String) {
        stop()
        retryAfter = Date().addingTimeInterval(120)
        status = message
    }

    public func stop() {
        generation = UUID()
        ready = false
        idle?.cancel()
        idle = nil
        output?.readabilityHandler = nil
        output = nil
        input?.closeFile()
        input = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil
        buffer.removeAll(keepingCapacity: false)
        let continuation = loading
        loading = nil
        continuation?.resume(returning: false)
        complete(nil)
        status = "Laya 待命"
    }
}
