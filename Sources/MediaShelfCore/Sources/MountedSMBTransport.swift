import Foundation

#if os(macOS)
/// Real Synology / LAN SMB access: mount the share with Finder, then read it as local files.
public actor MountedSMBTransport: SMBTransport {
    private var root: URL?

    public init() {}

    public func connect(host: String, share: String, username: String?, password: String?) async throws {
        let volume = URL(fileURLWithPath: "/Volumes/\(share)", isDirectory: true)
        if FileManager.default.fileExists(atPath: volume.path) == false {
            let mounted = await Self.mount(host: host, share: share, username: username, password: password)
            guard mounted, FileManager.default.fileExists(atPath: volume.path) else {
                throw MediaShelfError.notFound("smb://\(host)/\(share)")
            }
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: volume.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw MediaShelfError.notFound(volume.path)
        }
        root = volume
    }

    public func disconnect() async {
        root = nil
    }

    public func listDirectory(path: String) async throws -> [DirectoryEntry] {
        let dir = try resolve(path)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        return names.sorted().compactMap { name -> DirectoryEntry? in
            if name.hasPrefix(".") { return nil }
            let child = dir.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: child.path, isDirectory: &isDirectory) else { return nil }
            let attrs = try? FileManager.default.attributesOfItem(atPath: child.path)
            let rel = path.isEmpty ? name : (path as NSString).appendingPathComponent(name)
            return DirectoryEntry(
                name: name,
                path: rel,
                isDirectory: isDirectory.boolValue,
                byteSize: isDirectory.boolValue ? nil : (attrs?[.size] as? NSNumber)?.int64Value,
                modifiedAt: attrs?[.modificationDate] as? Date
            )
        }
    }

    public func readFile(path: String, maxBytes: Int?) async throws -> Data {
        let url = try resolve(path)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if let maxBytes {
            return try handle.read(upToCount: maxBytes) ?? Data()
        }
        return try handle.readToEnd() ?? Data()
    }

    func localRoot() -> URL? { root }

    private func resolve(_ path: String) throws -> URL {
        guard let root else { throw MediaShelfError.notConnected }
        if path.isEmpty { return root }
        return root.appendingPathComponent(path)
    }

    private static func mount(host: String, share: String, username: String?, password: String?) async -> Bool {
        let encodedShare = share.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? share
        var target = "smb://\(host)/\(encodedShare)"
        if let username, username.isEmpty == false,
           let user = username.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed)
        {
            if let password, password.isEmpty == false,
               let pass = password.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed)
            {
                target = "smb://\(user):\(pass)@\(host)/\(encodedShare)"
            } else {
                target = "smb://\(user)@\(host)/\(encodedShare)"
            }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "mount volume \"\(target)\""]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        for _ in 0..<80 {
            if process.isRunning == false { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if process.isRunning { process.terminate() }
        let volume = "/Volumes/\(share)"
        for _ in 0..<40 where FileManager.default.fileExists(atPath: volume) == false {
            try? await Task.sleep(for: .milliseconds(250))
        }
        return FileManager.default.fileExists(atPath: volume)
    }
}
#endif
