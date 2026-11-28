import Foundation

/// Lists a folder with one SMB round-trip for names and metadata.
enum DirectoryListing {
    static func entries(at directory: URL, relativeRoot: String) throws -> [DirectoryEntry] {
        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .isHiddenKey,
        ]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )
        return urls.compactMap { url -> DirectoryEntry? in
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isHidden == true { return nil }
            let name = url.lastPathComponent
            if name.hasPrefix(".") { return nil }
            let isDirectory = values?.isDirectory == true
            let relative = relativeRoot.isEmpty ? name : (relativeRoot as NSString).appendingPathComponent(name)
            return DirectoryEntry(
                name: name,
                path: relative,
                isDirectory: isDirectory,
                byteSize: isDirectory ? nil : Int64(values?.fileSize ?? 0),
                modifiedAt: values?.contentModificationDate
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
