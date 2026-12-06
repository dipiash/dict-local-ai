import Foundation

#if os(macOS)
  public enum PeopleDirectory {
    public static let name = "People"

    public static func url(dataDirectory: URL) -> URL {
      dataDirectory.appendingPathComponent(name, isDirectory: true)
    }

    public static func lockURL(for directory: URL) -> URL {
      directory.deletingLastPathComponent().appendingPathComponent(".people-purge.lock")
    }

    public static func prepare(_ directory: URL) throws {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: directory.path)
      var folder = directory
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try folder.setResourceValues(values)
    }

    public static func createPrivateFile(_ url: URL) throws {
      let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
      guard descriptor >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      close(descriptor)
    }

    public static func isExcludedFromBackup(_ directory: URL) -> Bool {
      (try? directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup)
        ?? false
    }

    public static func harden(_ directory: URL) throws {
      let manager = FileManager.default
      for name in try manager.contentsOfDirectory(atPath: directory.path) {
        let path = directory.appendingPathComponent(name).path
        let mode = try manager.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        if let mode, mode & 0o177 != 0 {
          try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
      }
    }
  }
#endif
