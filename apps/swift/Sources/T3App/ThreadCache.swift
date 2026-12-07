import CryptoKit
import Foundation
import T3Core

/// Threads on disk, as the web keeps them in IndexedDB: opening one shows it at
/// once and asks the server only for the events since. A snapshot is up to a
/// megabyte, which a remote server takes seconds to send.
enum ThreadCache {
  private static let limit = 300
  private static let queue = DispatchQueue(label: "t3.thread-cache", qos: .utility)

  private static let root: URL = {
    if let home = Debug.environment["T3CODE_HOME"], !home.isEmpty {
      return URL(fileURLWithPath: home).appendingPathComponent("swift-thread-cache", isDirectory: true)
    }
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    return caches.appendingPathComponent("codes.t3.swift/threads", isDirectory: true)
  }()

  private static func directory(_ environment: String) -> URL {
    let digest = SHA256.hash(data: Data(environment.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    return root.appendingPathComponent(digest, isDirectory: true)
  }

  private static func file(_ environment: String, _ threadId: String) -> URL {
    directory(environment).appendingPathComponent(
      (threadId.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-"))) ?? threadId) + ".json")
  }

  static func load(environment: String, threadId: String) -> ThreadState? {
    guard let data = try? Data(contentsOf: file(environment, threadId)), let json = try? JSON.parse(data) else {
      return nil
    }
    return ThreadState(cached: json)
  }

  /// When the cached copy was written, to skip prefetching a thread that has not changed since.
  static func savedAt(environment: String, threadId: String) -> Date? {
    let values = try? file(environment, threadId).resourceValues(forKeys: [.contentModificationDateKey])
    return values?.contentModificationDate
  }

  static func save(_ state: ThreadState, environment: String, threadId: String) {
    guard let cached = state.cached else { return remove(environment: environment, threadId: threadId) }
    queue.async {
      let directory = directory(environment)
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try? cached.data().write(to: file(environment, threadId), options: .atomic)
      trim(directory)
    }
  }

  static func remove(environment: String, threadId: String) {
    queue.async { try? FileManager.default.removeItem(at: file(environment, threadId)) }
  }

  /// Keeps the most recently written threads per environment.
  private static func trim(_ directory: URL) {
    let key = URLResourceKey.contentModificationDateKey
    guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key]),
      files.count > limit
    else { return }
    let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [key]).contentModificationDate) ?? .distantPast) }
    for (url, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - limit) {
      try? FileManager.default.removeItem(at: url)
    }
  }
}
