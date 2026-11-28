import Darwin
import Foundation

enum ShelfCommand {
    enum Target: Codable {
        case new
        case active
        case named(String)
    }

    struct Request: Codable {
        let target: Target
        let paths: [String]
        let deadline: TimeInterval
    }

    struct ItemResult: Codable {
        enum Status: String, Codable {
            case added
            case duplicate
            case unavailable
        }

        let path: String
        let status: Status
    }

    struct Response: Codable {
        var shelf: String? = nil
        var items: [ItemResult] = []
        var error: String? = nil
    }

    private enum CommandError: LocalizedError {
        case usage
        case temporaryDirectory
        case launchFailed
        case timedOut

        var errorDescription: String? {
            switch self {
            case .usage: return ShelfCommand.usage
            case .temporaryDirectory: return "无法找到当前用户的 macOS 临时目录。"
            case .launchFailed: return "无法通过 macOS 打开 DropPoint。"
            case .timedOut: return "等待 DropPoint 返回结果超时，请检查文件架。"
            }
        }
    }

    private static let scheme = "droppoint-local-command"
    private static let action = "shelf-command"
    static let launchArgument = "--launch-for-shelf-command"
    private static let usage = """
        用法：
          droppoint add --new [--] FILE...
          droppoint add --active [--] FILE...
          droppoint add --shelf NAME [--] FILE...
        """

    static func run(_ arguments: [String]) -> Int32 {
        if arguments == ["--help"] || arguments == ["-h"] || arguments == ["add", "--help"] {
            print(usage)
            return 0
        }

        do {
            let request = try parse(arguments)
            let id = UUID()
            let directory = try requestDirectory(id)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
            defer { try? FileManager.default.removeItem(at: directory) }

            try JSONEncoder().encode(request).write(to: directory.appendingPathComponent("request.json"), options: .atomic)
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launcher.arguments = [
                "-g", "-a", Bundle.main.bundleURL.path, "\(scheme)://\(action)/\(id.uuidString)",
                "--args", launchArgument
            ]
            try launcher.run()
            launcher.waitUntilExit()
            guard launcher.terminationStatus == 0 else { throw CommandError.launchFailed }

            let responseURL = directory.appendingPathComponent("response.json")
            while ProcessInfo.processInfo.systemUptime < request.deadline {
                if FileManager.default.fileExists(atPath: responseURL.path) {
                    let data = try Data(contentsOf: responseURL)
                    let response = try JSONDecoder().decode(Response.self, from: data)
                    FileHandle.standardOutput.write(data)
                    FileHandle.standardOutput.write(Data([0x0A]))
                    return response.error == nil && !response.items.contains { $0.status == .unavailable } ? 0 : 1
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            throw CommandError.timedOut
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return (error as? CommandError) == .usage ? 2 : 1
        }
    }

    static func requestID(from url: URL) -> UUID? {
        guard url.scheme == scheme, url.host == action, url.pathComponents.count == 2 else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }

    @MainActor
    static func receive(_ id: UUID, using manager: ShelfWindowManager) async {
        guard let directory = try? requestDirectory(id) else { return }
        let claimedURL = directory.appendingPathComponent("processing.json")
        do {
            // Claim the request once, even if LaunchServices delivers the URL again.
            try FileManager.default.moveItem(at: directory.appendingPathComponent("request.json"), to: claimedURL)
        } catch {
            return
        }

        let response: Response
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: claimedURL))
            guard !request.paths.isEmpty, request.paths.allSatisfy({ $0.hasPrefix("/") }) else {
                throw CommandError.usage
            }
            var candidates: [(path: String, item: ShelfItem?)] = []
            for path in request.paths {
                guard ProcessInfo.processInfo.systemUptime < request.deadline else { return }
                let url = URL(fileURLWithPath: path)
                let item = await ShelfItem.loadPreview(url: url, requiresReadableFile: true)
                candidates.append((path, item))
            }
            guard ProcessInfo.processInfo.systemUptime < request.deadline,
                  FileManager.default.fileExists(atPath: claimedURL.path) else { return }
            response = manager.addFromCommand(candidates, to: request.target)
        } catch {
            response = Response(error: error.localizedDescription)
        }

        do {
            try JSONEncoder().encode(response).write(to: directory.appendingPathComponent("response.json"), options: .atomic)
        } catch {
            AppDiagnostics.record("shelf-command-response-failed")
        }
    }

    private static func parse(_ arguments: [String]) throws -> Request {
        guard arguments.count >= 3, arguments[0] == "add" else { throw CommandError.usage }
        let target: Target
        var files = arguments.dropFirst(2)
        switch arguments[1] {
        case "--new": target = .new
        case "--active": target = .active
        case "--shelf":
            guard let name = files.popFirst()?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { throw CommandError.usage }
            target = .named(name)
        default: throw CommandError.usage
        }
        if files.first == "--" {
            files = files.dropFirst()
        } else if files.contains(where: { $0.hasPrefix("-") }) {
            throw CommandError.usage
        }
        guard !files.isEmpty, files.allSatisfy({ !$0.isEmpty }) else { throw CommandError.usage }
        let paths = files.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path
        }
        return Request(target: target, paths: paths, deadline: ProcessInfo.processInfo.systemUptime + 30)
    }

    static func requestDirectory(_ id: UUID) throws -> URL {
        // Use the same per-user directory in the GUI and in shells that override TMPDIR.
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 0 else { throw CommandError.temporaryDirectory }
        var path = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count) == size else {
            throw CommandError.temporaryDirectory
        }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
            .appendingPathComponent("DropPointCommand-\(id.uuidString)", isDirectory: true)
    }
}
