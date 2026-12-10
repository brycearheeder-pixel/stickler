// Stickler (Rufus for Mac) — unofficial macOS port of Rufus 4.16 (https://rufus.ie), GPLv3.
// Small helpers: logging, running tools, property lists.
import Foundation

struct RufusError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

final class Log {
    static let shared = Log()
    private let q = DispatchQueue(label: "stickler.log")
    private(set) var lines: [String] = []
    var onLine: ((String) -> Void)?
    var echo = false
    private let fileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Stickler.log")
    }()
    func add(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "[\(f.string(from: Date()))] \(s)"
        q.sync {
            lines.append(line)
            if let h = try? FileHandle(forWritingTo: fileURL) { h.seekToEndOfFile(); h.write((line + "\n").data(using: .utf8)!); try? h.close() }
            else { try? (line + "\n").write(to: fileURL, atomically: false, encoding: .utf8) }
        }
        if echo { print(line); fflush(stdout) }
        onLine?(line)
    }
    var path: String { fileURL.path }
}
func uprintf(_ s: String) { Log.shared.add(s) }

/// Runs a command line tool. `onOutput` gets each output line (split on \n and \r, so progress lines arrive live).
@discardableResult
func runTool(_ exe: String, _ args: [String], onOutput: ((String) -> Void)? = nil, process: ((Process) -> Void)? = nil) throws -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment; env["LC_ALL"] = "C"; p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe; p.standardError = pipe
    var all = Data(); var pending = ""
    let lock = NSLock()
    pipe.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { return }
        lock.lock(); all.append(d)
        pending += String(decoding: d, as: UTF8.self)
        var parts = pending.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
        pending = parts.removeLast()
        lock.unlock()
        for l in parts where !l.isEmpty { onOutput?(l) }
    }
    try p.run()
    process?(p)
    p.waitUntilExit()
    pipe.fileHandleForReading.readabilityHandler = nil
    let rest = pipe.fileHandleForReading.readDataToEndOfFile()
    lock.lock(); all.append(rest); pending += String(decoding: rest, as: UTF8.self); lock.unlock()
    if !pending.isEmpty { for l in pending.components(separatedBy: CharacterSet(charactersIn: "\r\n")) where !l.isEmpty { onOutput?(l) } }
    return (p.terminationStatus, String(decoding: all, as: UTF8.self))
}

func plistTool(_ exe: String, _ args: [String]) -> [String: Any]? {
    guard let r = try? runTool(exe, args), r.status == 0, let d = r.output.data(using: .utf8),
          let o = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return nil }
    return o
}

let DISKUTIL = "/usr/sbin/diskutil", HDIUTIL = "/usr/bin/hdiutil"

func sizeString(_ b: Int64) -> String {
    let gb = Double(b) / 1_000_000_000
    if gb >= 1 { return gb >= 10 ? "\(Int(gb.rounded())) GB" : String(format: "%.1f GB", gb) }
    return "\(Int((Double(b) / 1_000_000).rounded())) MB"
}

/// Path of the bundled wimlib-imagex (inside the .app), or next to the binary when run from the build folder.
var wimlibPath: String {
    let fm = FileManager.default
    if let r = Bundle.main.resourceURL?.appendingPathComponent("wimlib-imagex").path, fm.isExecutableFile(atPath: r) { return r }
    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for c in [exeDir.appendingPathComponent("wimlib-imagex").path, exeDir.appendingPathComponent("../Resources/wimlib-imagex").path] where fm.isExecutableFile(atPath: c) { return c }
    return "/usr/local/bin/wimlib-imagex"
}
func resourcePath(_ name: String) -> String? {
    if let r = Bundle.main.resourceURL?.appendingPathComponent(name).path, FileManager.default.fileExists(atPath: r) { return r }
    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for c in [exeDir.appendingPathComponent(name).path, exeDir.appendingPathComponent("../Resources/\(name)").path] where FileManager.default.fileExists(atPath: c) { return c }
    return nil
}
