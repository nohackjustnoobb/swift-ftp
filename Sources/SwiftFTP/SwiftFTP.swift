import CCurl
import Foundation

public enum FTPClientError: LocalizedError {
    case invalidBaseURL
    case invalidRemotePath
    case missingSSHKnownHosts
    case invalidDownloadOffset
    case invalidServerReply
    case transferFailed(code: Int, message: String)

    public var errorDescription: String? {
        switch self { case .invalidBaseURL:
            "Expected an ftp://, ftps://, or sftp:// server URL. Explicit TLS requires ftp://."
            case .invalidRemotePath: "Expected a path relative to the server URL."
            case .missingSSHKnownHosts: "SFTP requires a local OpenSSH known_hosts file."
            case .invalidDownloadOffset: "Expected a nonnegative download offset."
            case .invalidServerReply: "The FTP server returned an invalid reply."
            case .transferFailed(let code, let message): "curl error \(code) (\(message))"
        }
    }
}

/// A path and the metadata facts reported by the server.
public struct FTPEntry: Sendable {
    public let name: String
    /// Fact names are lowercase. SFTP facts depend on the server's listing format.
    public let facts: [String: String]
}

/// Reports transferred bytes and the total, which is nil while unknown.
/// Called synchronously on the thread performing the transfer.
public typealias FTPProgressHandler = (_ transferredBytes: Int64, _ totalBytes: Int64?) -> Void

/// A synchronous, in-memory FTP, FTPS, and SFTP client.
public struct FTPClient: Sendable {
    private let base: URLComponents
    private let username: String?
    private let password: String?
    private let requiresTLS: Bool
    private let usesSFTP: Bool
    private let tlsCAFile: URL?
    private let sshKnownHostsFile: URL?

    private struct TransferContext {
        var response = Data()
        let progress: FTPProgressHandler?
        let isUpload: Bool
        let isResumedDownload: Bool
        let receiveChunk: ((UnsafeRawBufferPointer) -> Void)?
    }

    private static let pathCharacters = CharacterSet.urlPathAllowed.subtracting(
        CharacterSet(charactersIn: "%;"))

    /// Use `ftps://` for implicit FTPS or `ftp://` with `explicitTLS: true` for explicit FTPS.
    /// Pass a PEM CA file for a private FTPS CA and an OpenSSH known_hosts file for SFTP.
    public init(
        baseURL: URL, username: String? = nil, password: String? = nil, explicitTLS: Bool = false,
        tlsCAFile: URL? = nil, sshKnownHostsFile: URL? = nil
    ) throws {
        try self.init(
            baseURL: baseURL, username: username, password: password, explicitTLS: explicitTLS,
            tlsCAFile: tlsCAFile, sshKnownHostsFile: sshKnownHostsFile,
            allowUnverifiedSSHHost: false)
    }

    /// Set `allowUnverifiedSSHHost` to allow an SFTP connection without verifying the server's
    /// host key when no `sshKnownHostsFile` is supplied. A supplied file still verifies the key.
    public init(
        baseURL: URL, username: String? = nil, password: String? = nil, explicitTLS: Bool = false,
        tlsCAFile: URL? = nil, sshKnownHostsFile: URL? = nil, allowUnverifiedSSHHost: Bool
    ) throws {
        guard let base = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
            let scheme = base.scheme?.lowercased(), ["ftp", "ftps", "sftp"].contains(scheme),
            let host = base.host, !host.isEmpty, base.query == nil, base.fragment == nil,
            !explicitTLS || scheme == "ftp"
        else { throw FTPClientError.invalidBaseURL }
        if scheme == "sftp" {
            let allowsMissingFile = allowUnverifiedSSHHost && sshKnownHostsFile == nil
            guard sshKnownHostsFile?.isFileURL == true || allowsMissingFile else {
                throw FTPClientError.missingSSHKnownHosts
            }
        }

        self.base = base
        self.username = username
        self.password = password
        self.requiresTLS = explicitTLS || scheme == "ftps"
        self.usesSFTP = scheme == "sftp"
        self.tlsCAFile = tlsCAFile
        self.sshKnownHostsFile = sshKnownHostsFile
    }

    /// Returns the entry names reported by the server for a directory relative to the base URL.
    public func list(_ path: String = "") throws -> [String] {
        let data = try transfer(CCURL_LIST, url: remoteURL(path, isDirectory: true))
        return Self.lines(in: data).filter { ![".", ".."].contains($0) }
    }

    /// Returns structured directory entries over FTP, FTPS, or SFTP.
    public func listDetails(_ path: String = "") throws -> [FTPEntry] {
        let url = try remoteURL(path, isDirectory: true)
        if usesSFTP { return try sftpListDetails(url) }
        let data = try transfer(CCURL_LIST_DETAILS, url: url)
        return try Self.lines(in: data).map(Self.parseEntry)
            .filter { entry in
                ![".", ".."].contains(entry.name)
                    && !["cdir", "pdir"].contains(entry.facts["type"]?.lowercased() ?? "")
            }
    }

    /// Returns the structured metadata of a file or directory over FTP, FTPS, or SFTP.
    public func itemInfo(_ path: String) throws -> FTPEntry {
        if usesSFTP { return try sftpItemInfo(path) }
        let command = "MLST \(try commandPath(path))"
        let data: Data
        do {
            data = try runCommands([command], captureReply: true)
        } catch FTPClientError.transferFailed(let code, _)
            where code == Int(CURLE_QUOTE_ERROR.rawValue)
        {
            // FTP servers without MLST can still support SIZE and MDTM.
            let url = try remoteURL(path)
            return Self.addFileMetadata(
                try fileMetadata(at: url), to: FTPEntry(name: try resolvedPath(at: url), facts: [:])
            )
        }
        guard let entry = Self.replyLines(in: data, code: "250").first else {
            throw FTPClientError.invalidServerReply
        }
        let item = try Self.parseEntry(entry)
        if item.facts["type"]?.lowercased() == "file",
            item.facts["size"] == nil || item.facts["modify"] == nil,
            let info = try? fileMetadata(at: remoteURL(path))
        {
            return Self.addFileMetadata(info, to: item)
        }
        return item
    }

    private func fileMetadata(at url: URL) throws -> CCurlFileInfo {
        var info = CCurlFileInfo()
        _ = try transfer(CCURL_DOWNLOAD, url: url, fileInfo: &info)
        return info
    }

    /// Downloads a file relative to the base URL.
    public func download(_ path: String) throws -> Data { try download(path, progress: nil) }

    /// Downloads the remaining bytes of a file starting at a nonnegative byte offset.
    public func download(_ path: String, from offset: Int64) throws -> Data {
        try download(path, from: offset, progress: nil)
    }

    /// Downloads the bytes starting at the given offset and reports progress for those bytes.
    public func download(_ path: String, from offset: Int64 = 0, progress: FTPProgressHandler?)
        throws -> Data
    {
        guard offset >= 0, let curlOffset = curl_off_t(exactly: offset) else {
            throw FTPClientError.invalidDownloadOffset
        }
        do {
            return try transfer(
                CCURL_DOWNLOAD, url: remoteURL(path), offset: curlOffset, progress: progress)
        } catch let error as FTPClientError {
            // libcurl's SFTP range parser rejects an offset exactly at the end of the file.
            if usesSFTP, case .transferFailed(let code, _) = error,
                code == Int(CURLE_RANGE_ERROR.rawValue),
                let info = try? fileMetadata(at: remoteURL(path)), info.size == curlOffset
            {
                progress?(0, 0)
                return Data()
            }
            throw error
        }
    }

    /// Uploads a file relative to the base URL. The parent directory must exist.
    public func upload(_ data: Data, to path: String) throws {
        try upload(data, to: path, progress: nil)
    }

    /// Uploads a file and optionally reports progress. The parent directory must exist.
    public func upload(_ data: Data, to path: String, progress: FTPProgressHandler?) throws {
        _ = try transfer(CCURL_UPLOAD, url: remoteURL(path), upload: data, progress: progress)
    }

    /// Creates a directory. Its parent directory must exist.
    public func createDirectory(_ path: String) throws {
        let command = usesSFTP ? "mkdir" : "MKD"
        try runCommands(["\(command) \(commandPath(path))"])
    }

    /// Removes an empty directory relative to the base URL.
    public func removeDirectory(_ path: String) throws {
        let command = usesSFTP ? "rmdir" : "RMD"
        try runCommands(["\(command) \(commandPath(path))"])
    }

    /// Deletes a file relative to the base URL.
    public func delete(_ path: String) throws {
        let command = usesSFTP ? "rm" : "DELE"
        try runCommands(["\(command) \(commandPath(path))"])
    }

    /// Moves or renames a remote path. The destination parent directory must exist.
    public func move(_ source: String, to destination: String) throws {
        let sourcePath = try commandPath(source)
        let destinationPath = try commandPath(destination)
        if usesSFTP {
            try runCommands(["rename \(sourcePath) \(destinationPath)"])
        } else {
            try runCommands(["RNFR \(sourcePath)", "RNTO \(destinationPath)"])
        }
    }

    @discardableResult private func runCommands(_ commands: [String], captureReply: Bool = false)
        throws -> Data
    {
        var root = base
        root.percentEncodedPath = "/"
        guard let url = root.url else { throw FTPClientError.invalidBaseURL }

        var quotes: UnsafeMutablePointer<curl_slist>?
        defer { curl_slist_free_all(quotes) }
        for command in commands {
            guard let appended = curl_slist_append(quotes, command) else {
                throw Self.transferError(CURLE_OUT_OF_MEMORY)
            }
            quotes = appended
        }

        return try transfer(CCURL_DOWNLOAD, url: url, commands: quotes, captureReply: captureReply)
    }

    private func resolvedPath(at url: URL) throws -> String {
        guard let parsed = curl_url() else { throw Self.transferError(CURLE_OUT_OF_MEMORY) }
        defer { curl_url_cleanup(parsed) }

        // Resolve dot segments the same way as curl's upload and download URLs.
        var encoded: UnsafeMutablePointer<CChar>?
        guard curl_url_set(parsed, CURLUPART_URL, url.absoluteString, 0) == CURLUE_OK,
            curl_url_get(parsed, CURLUPART_PATH, &encoded, 0) == CURLUE_OK, let encoded
        else { throw FTPClientError.invalidRemotePath }
        defer { curl_free(encoded) }

        guard let pathname = String(cString: encoded).removingPercentEncoding,
            !pathname.utf8.contains(0)
        else { throw FTPClientError.invalidRemotePath }
        return pathname
    }

    private func commandPath(_ path: String) throws -> String {
        let pathname = try resolvedPath(at: remoteURL(path))
        guard !pathname.hasSuffix("/"), usesSFTP || !pathname.utf8.contains(where: { $0 < 32 })
        else { throw FTPClientError.invalidRemotePath }
        if !usesSFTP {
            // FTP's first URL slash separates the host from the path.
            return String(pathname.dropFirst())
        }
        guard pathname != "/~" else { throw FTPClientError.invalidRemotePath }

        // SFTP resolves relative command paths from the same directory as /~/ URLs.
        let sftpPath = pathname.hasPrefix("/~/") ? ".\(pathname.dropFirst(2))" : pathname
        let escaped = sftpPath.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static let sftpListingPattern = try! NSRegularExpression(
        pattern:
            #"\A([bcdlps-][rwxstST-]{9})[+@.]?[ \t]+[0-9]+[ \t]+(\S+)[ \t]+(\S+)[ \t]+([0-9]+(?:,[ \t]+[0-9]+)?)[ \t]+(\S+[ \t]+[0-9]{1,2}[ \t]+(?:[0-9]{4}|[0-9]{1,2}:[0-9]{2}))[ \t]([\s\S]+)\z"#
    )

    private static func parseSFTPEntry(_ line: String) -> FTPEntry? {
        let raw = line as NSString
        guard
            let match = sftpListingPattern.firstMatch(
                in: line, range: NSRange(location: 0, length: raw.length))
        else { return nil }

        let mode = raw.substring(with: match.range(at: 1))
        let owner = raw.substring(with: match.range(at: 2))
        let group = raw.substring(with: match.range(at: 3))
        let size = raw.substring(with: match.range(at: 4))
        let time = raw.substring(with: match.range(at: 5))
        let name = raw.substring(with: match.range(at: 6))
        let type: String
        switch mode.first { case "-": type = "file" case "d": type = "dir" case "l": type = "slink"
            case "b": type = "block"
            case "c": type = "char"
            case "p": type = "fifo"
            case "s": type = "socket"
            default: return nil
        }
        var facts = [
            "type": type, "sftp.permissions": mode, "unix.owner": owner, "unix.group": group,
            "sftp.mtime": time
        ]
        if let size = UInt64(size) { facts["size"] = String(size) }
        return FTPEntry(name: name, facts: facts)
    }

    private func sftpListDetails(_ url: URL) throws -> [FTPEntry] {
        var entries: [FTPEntry] = []
        var needsNames = false

        // The bundled curl writes each SFTP long entry in one callback, including its final LF.
        // Preserve that boundary because SFTP filenames can contain LF or CR.
        _ = try transfer(
            CCURL_DOWNLOAD, url: url,
            receiveChunk: { bytes in
                guard bytes.last == 0x0A,
                    let entry = Self.parseSFTPEntry(
                        String(decoding: bytes.dropLast(), as: UTF8.self))
                else {
                    needsNames = true
                    return
                }
                needsNames = needsNames || entry.facts["type"] == "slink"
                entries.append(entry)
            })
        if !needsNames { return entries.filter { $0.name != "." && $0.name != ".." } }

        // SFTP long names are display strings.
        // A server can use a different format,and curl appends a link target to symlink entries.
        // Fetch the exact names when we cannot extract them unambiguously from the long listing.
        var names: [String] = []
        var isName = true
        _ = try transfer(
            CCURL_LIST, url: url,
            receiveChunk: { bytes in
                // In names-only mode the bundled curl writes the filename and LF separately.
                if isName { names.append(String(decoding: bytes, as: UTF8.self)) }
                isName.toggle()
            })

        let ordinary = Dictionary(
            entries.filter { $0.facts["type"] != "slink" }.map { (Data($0.name.utf8), $0.facts) },
            uniquingKeysWith: { first, _ in first })
        let possibleLinks = Set(names.map { Data($0.utf8) }).subtracting(ordinary.keys)
        var links: [Data: [String: String]] = [:]
        for entry in entries where entry.facts["type"] == "slink" {
            let parts = entry.name.components(separatedBy: " -> ")
            var prefix = parts[0]
            var matches: [Data] = []
            for part in parts.dropFirst() {
                let candidate = Data(prefix.utf8)
                if possibleLinks.contains(candidate) { matches.append(candidate) }
                prefix += " -> " + part
            }
            if matches.count == 1 { links[matches[0]] = entry.facts }
        }

        return names.filter { $0 != "." && $0 != ".." }
            .map { name in
                let key = Data(name.utf8)
                return FTPEntry(name: name, facts: ordinary[key] ?? links[key] ?? [:])
            }
    }

    private func sftpItemInfo(_ path: String) throws -> FTPEntry {
        let url = try remoteURL(path)
        let resolved = try resolvedPath(at: url)
        let pathname = resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
        let entry: FTPEntry?
        if pathname.isEmpty || pathname == "/~" {
            _ = try sftpListDetails(url)
            entry = FTPEntry(name: resolved, facts: ["type": "dir"])
        } else {
            guard let separator = pathname.lastIndex(of: "/"),
                let parentPath = pathname[...separator]
                    .addingPercentEncoding(withAllowedCharacters: Self.pathCharacters)
            else { throw FTPClientError.invalidRemotePath }
            let name = pathname[pathname.index(after: separator)...]
            var parent = base
            parent.percentEncodedPath = parentPath
            guard let parentURL = parent.url else { throw FTPClientError.invalidRemotePath }

            do {
                entry = try sftpListDetails(parentURL)
                    .first { $0.name.utf8.elementsEqual(name.utf8) }
            } catch FTPClientError.transferFailed(let code, _)
                where code == Int(CURLE_REMOTE_ACCESS_DENIED.rawValue)
            {
                // A server can allow stat on an entry without allowing its parent to be listed.
                entry = nil
            }
        }

        let item = FTPEntry(name: resolved, facts: entry?.facts ?? [:])
        let type = item.facts["type"]
        // curl's STAT follows links. The listing supplies facts about the link itself.
        guard type == nil || type == "file" || type == "dir" else { return item }

        let statURL =
            type == "dir" && !resolved.hasSuffix("/")
            ? url.appendingPathComponent("", isDirectory: true) : url
        do {
            return Self.addFileMetadata(try fileMetadata(at: statURL), to: item)
        } catch FTPClientError.transferFailed(let code, _)
            where entry != nil && code == Int(CURLE_REMOTE_ACCESS_DENIED.rawValue)
        {
            // File metadata may still be visible in the listing when open is forbidden.
            return item
        }
    }

    private static let factDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter
    }()

    private static func addFileMetadata(_ info: CCurlFileInfo, to entry: FTPEntry) -> FTPEntry {
        var facts = entry.facts
        if facts["size"] == nil, info.size >= 0 { facts["size"] = String(info.size) }
        if facts["modify"] == nil, info.modification_time != -1 {
            let date = Date(timeIntervalSince1970: TimeInterval(info.modification_time))
            facts["modify"] = factDateFormatter.string(from: date)
        }
        return FTPEntry(name: entry.name, facts: facts)
    }

    private func transfer(
        _ operation: CCurlOperation, url: URL, upload: Data = Data(),
        commands: UnsafeMutablePointer<curl_slist>? = nil, captureReply: Bool = false,
        offset: curl_off_t = 0, fileInfo: UnsafeMutablePointer<CCurlFileInfo>? = nil,
        progress: FTPProgressHandler? = nil, receiveChunk: ((UnsafeRawBufferPointer) -> Void)? = nil
    ) throws -> Data {
        var context = TransferContext(
            progress: progress, isUpload: operation == CCURL_UPLOAD, isResumedDownload: offset > 0,
            receiveChunk: receiveChunk)
        let progressCallback: curl_xferinfo_callback? =
            progress == nil
            ? nil
            : { pointer, downloadTotal, downloadNow, uploadTotal, uploadNow in
                guard let pointer else { return 0 }
                let state = pointer.assumingMemoryBound(to: TransferContext.self).pointee
                let transferred = state.isUpload ? uploadNow : downloadNow
                let total = state.isUpload ? uploadTotal : downloadTotal
                // FTP may report the full file size before applying a restart offset.
                let knowsTotal = total > 0 && (!state.isResumedDownload || transferred > 0)
                state.progress?(Int64(transferred), knowsTotal ? Int64(total) : nil)
                return 0
            }

        let result = withUnsafeMutablePointer(to: &context) { contextPointer in
            upload.withUnsafeBytes { bytes in
                ccurl_transfer(
                    url.absoluteString, username, password, tlsCAFile?.path,
                    sshKnownHostsFile?.path, requiresTLS, operation,
                    { buffer, size, count, context in
                        let length = size * count
                        if let buffer, let context, length > 0 {
                            let bytes = UnsafeRawBufferPointer(start: buffer, count: length)
                            let state = context.assumingMemoryBound(to: TransferContext.self)
                            if let receiveChunk = state.pointee.receiveChunk {
                                receiveChunk(bytes)
                            } else {
                                state.pointee.response.append(contentsOf: bytes)
                            }
                        }
                        return length
                    }, contextPointer, bytes.baseAddress, bytes.count,
                    CCurlTransferOptions(
                        commands: commands, file_info: fileInfo, offset: offset,
                        capture_reply: captureReply, progress_callback: progressCallback))
            }
        }

        guard result == CURLE_OK else { throw Self.transferError(result) }
        if let progress {
            let transferred = Int64(context.isUpload ? upload.count : context.response.count)
            progress(transferred, transferred)
        }
        return context.response
    }

    private static func lines(in data: Data) -> [String] {
        data.split(separator: 0x0A)
            .compactMap { line in
                let bytes = line.last == 0x0D ? line.dropLast() : line
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
    }

    private static func replyLines(in data: Data, code: String) -> [String] {
        let lines = lines(in: data)
        guard let start = lines.firstIndex(where: { $0.hasPrefix("\(code)-") }) else { return [] }
        return lines.dropFirst(start + 1).prefix { !$0.hasPrefix("\(code) ") }
            .filter { $0.hasPrefix(" ") }.map { String($0.dropFirst()) }
    }

    private static func parseEntry(_ line: String) throws -> FTPEntry {
        guard let separator = line.firstIndex(of: " ") else {
            throw FTPClientError.invalidServerReply
        }
        let name = String(line[line.index(after: separator)...])
        let fields = line[..<separator]
        guard !name.isEmpty, fields.isEmpty || fields.hasSuffix(";") else {
            throw FTPClientError.invalidServerReply
        }

        var facts: [String: String] = [:]
        for field in fields.split(separator: ";") {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty else { throw FTPClientError.invalidServerReply }
            facts[pair[0].lowercased()] = String(pair[1])
        }
        return FTPEntry(name: name, facts: facts)
    }

    private static func transferError(_ result: CURLcode) -> FTPClientError {
        .transferFailed(
            code: Int(result.rawValue), message: String(cString: curl_easy_strerror(result)))
    }

    private func remoteURL(_ path: String, isDirectory: Bool = false) throws -> URL {
        guard !path.hasPrefix("/"), isDirectory || (!path.isEmpty && !path.hasSuffix("/")),
            let encoded = path.addingPercentEncoding(withAllowedCharacters: Self.pathCharacters)
        else { throw FTPClientError.invalidRemotePath }

        var url = base
        if !url.percentEncodedPath.hasSuffix("/") { url.percentEncodedPath += "/" }
        url.percentEncodedPath += encoded
        if isDirectory, !url.percentEncodedPath.hasSuffix("/") { url.percentEncodedPath += "/" }

        guard let remoteURL = url.url else { throw FTPClientError.invalidRemotePath }

        return remoteURL
    }
}
