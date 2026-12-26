import Foundation

/// This run's own folder for scratch files, deleted when the run exits. It isn't in macOS's per-user temporary folder because starting
/// a script there gets slow once that folder holds hundreds of thousands of files.
let testTemp: URL = {
    // mkdtemp makes a new folder that only this user can open.
    var path = "/tmp/sdt-\(getpid())-XXXXXX".utf8CString.map { $0 }
    guard mkdtemp(&path) != nil else { fatalError("no folder for test files in /tmp: \(String(cString: strerror(errno)))") }
    atexit { try? FileManager.default.removeItem(at: testTemp) }
    return URL(fileURLWithPath: String(decoding: path.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self), isDirectory: true)
}()
