import Foundation

struct AppifyConfig: Codable {
  var command: String?
  /// Bundle-relative path of an executable shipped inside the app.
  var exe: String?
  /// Escaped arguments that follow `exe`.
  var args: String?
  var title: String?
  var cwd: String?
  var env: [String: String]?
  var width: Double?
  var height: Double?

  static func load() -> AppifyConfig {
    guard let url = Bundle.main.url(forResource: "appify", withExtension: "json") else {
      fatalError("appify.json not found in bundle")
    }

    do {
      let data = try Data(contentsOf: url)
      return try JSONDecoder().decode(AppifyConfig.self, from: data)
    } catch {
      fatalError("appify: failed to read appify.json: \(error)")
    }
  }

  var resolvedCommand: String {
    if let exe {
      let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
      let path = resources.appendingPathComponent(exe).path
      let quoted = AppifyConfig.shellQuote(path)
      let extra = (args ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return extra.isEmpty ? quoted : quoted + " " + extra
    }

    let trimmed = (command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      fatalError("appify: appify.json has neither command nor exe")
    }
    return trimmed
  }

  var resolvedTitle: String {
    let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      return trimmed
    }
    if let exe {
      return (exe as NSString).lastPathComponent
    }
    return resolvedCommand
  }

  /// The working directory for a standalone app is written as `~` so the app
  /// resolves it on the machine it runs on, not where it was built.
  var resolvedCwd: String? {
    guard let cwd else { return nil }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if cwd == "~" {
      return home
    }
    if cwd.hasPrefix("~/") {
      return home + String(cwd.dropFirst())
    }
    return cwd
  }

  static func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
  }

  var envPairs: [(String, String)] {
    return (env ?? [:]).map { ($0.key, $0.value) }
  }

  var resolvedWidth: Double {
    return AppifyConfig.sanitizedDimension(width, defaultValue: 800)
  }

  var resolvedHeight: Double {
    return AppifyConfig.sanitizedDimension(height, defaultValue: 600)
  }

  var hasCustomSize: Bool {
    return width != nil || height != nil
  }

  private static func sanitizedDimension(_ value: Double?, defaultValue: Double) -> Double {
    guard let value, value > 0 else {
      return defaultValue
    }
    return value
  }
}
