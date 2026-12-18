import Foundation

enum TartError: Error, LocalizedError, Equatable {
    case notInstalled
    case commandFailed(String)
    case parse(String)
    var errorDescription: String? {
        switch self {
        case .notInstalled: "tart CLI not found (looked in /opt/homebrew/bin and /usr/local/bin)."
        case .commandFailed(let m): m
        case .parse(let m): "Could not parse tart output: \(m)"
        }
    }
}

/// Everything TartBar needs from the Tart CLI.
protocol TartClient: Sendable {
    func list() async throws -> [VM]
    func config(of name: String) async throws -> VMConfig
    func ip(of name: String) async throws -> String?
    func start(_ name: String) async throws
    func stop(_ name: String) async throws
}

/// Pure parsing helpers, kept separate so they can be unit-tested.
enum TartParser {
    static func parseList(_ data: Data) throws -> [VM] {
        do { return try JSONDecoder().decode([VM].self, from: data) }
        catch { throw TartError.parse("\(error)") }
    }

    static func parseConfig(_ data: Data) throws -> VMConfig {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TartError.parse("config is not a JSON object")
        }
        return VMConfig(
            cpuCount: obj["CPU"] as? Int ?? 1,
            memoryMB: obj["Memory"] as? Int ?? 0,
            macAddress: obj["MACAddress"] as? String,
            display: obj["Display"] as? String)
    }

    static func parseIP(_ output: String) -> String? {
        let s = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = s.split(separator: ".")
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return s
    }
}

struct CommandResult: Sendable { var status: Int32; var stdout: Data; var stderr: String }

/// Abstraction over running executables, so the CLI client is testable.
protocol CommandRunner: Sendable {
    func run(_ executable: String, _ arguments: [String]) async throws -> CommandResult
    /// Starts a process and returns immediately; it keeps running after TartBar quits.
    func spawnDetached(_ executable: String, _ arguments: [String]) throws
}

struct ProcessCommandRunner: CommandRunner {
    func run(_ executable: String, _ arguments: [String]) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = arguments
            let out = Pipe(), err = Pipe()
            p.standardOutput = out; p.standardError = err
            // Drain pipes concurrently to avoid blocking on full buffers.
            nonisolated(unsafe) var outData = Data(), errData = Data()
            let group = DispatchGroup()
            group.enter(); group.enter()
            DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            p.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    cont.resume(returning: CommandResult(
                        status: proc.terminationStatus, stdout: outData,
                        stderr: String(decoding: errData, as: UTF8.self)))
                }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }

    func spawnDetached(_ executable: String, _ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
    }
}

struct CLITartClient: TartClient {
    let runner: CommandRunner
    let executable: String?

    init(runner: CommandRunner = ProcessCommandRunner(), executable: String? = CLITartClient.locate()) {
        self.runner = runner; self.executable = executable
    }

    static func locate() -> String? {
        ["/opt/homebrew/bin/tart", "/usr/local/bin/tart"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    private func tart(_ args: [String]) async throws -> CommandResult {
        guard let executable else { throw TartError.notInstalled }
        let r = try await runner.run(executable, args)
        guard r.status == 0 else {
            throw TartError.commandFailed(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return r
    }

    func list() async throws -> [VM] {
        try TartParser.parseList(try await tart(["list", "--format", "json"]).stdout)
    }

    func config(of name: String) async throws -> VMConfig {
        try TartParser.parseConfig(try await tart(["get", name, "--format", "json"]).stdout)
    }

    func ip(of name: String) async throws -> String? {
        // `tart ip` exits non-zero while the guest has no lease yet.
        guard let executable else { throw TartError.notInstalled }
        let r = try await runner.run(executable, ["ip", name, "--wait", "0"])
        return r.status == 0 ? TartParser.parseIP(String(decoding: r.stdout, as: UTF8.self)) : nil
    }

    func start(_ name: String) async throws {
        guard let executable else { throw TartError.notInstalled }
        try runner.spawnDetached(executable, ["run", "--no-graphics", name])
    }

    func stop(_ name: String) async throws {
        _ = try await tart(["stop", name])
    }
}
