import CCurl
import Foundation

public enum FTPClientError: LocalizedError {
    case invalidBaseURL
    case invalidRemotePath
    case missingSSHKnownHosts
    case invalidDownloadOffset
    case requiresFTP
    case invalidServerReply
    case transferFailed(code: Int, message: String)

    public var errorDescription: String? {
        switch self { case .invalidBaseURL:
            "Expected an ftp://, ftps://, or sftp:// server URL. Explicit TLS requires ftp://."
            case .invalidRemotePath: "Expected a path relative to the server URL."
            case .missingSSHKnownHosts: "SFTP requires a local OpenSSH known_hosts file."
            case .invalidDownloadOffset: "Expected a nonnegative download offset."
            case .requiresFTP: "This operation requires FTP or FTPS."
            case .invalidServerReply: "The FTP server returned an invalid reply."
            case .transferFailed(let code, let message): "curl error \(code) (\(message))"
        }
    }
}

/// A path and the metadata facts reported by FTP MLST or MLSD.
public struct FTPEntry: Sendable {
    public let name: String
    /// Fact names are lowercase. Values are preserved as provided by the server.
    public let facts: [String: String]
}

/// File metadata. A missing value means the server did not report it.
public struct FTPFileInfo: Sendable {
    public let size: Int64?
    public let modificationDate: Date?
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

    /// Returns structured directory entries using MLSD on FTP or FTPS.
    public func listDetails(_ path: String = "") throws -> [FTPEntry] {
        guard !usesSFTP else { throw FTPClientError.requiresFTP }
        let data = try transfer(CCURL_LIST_DETAILS, url: remoteURL(path, isDirectory: true))
        return try Self.lines(in: data).map(Self.parseEntry)
            .filter { entry in
                ![".", ".."].contains(entry.name)
                    && !["cdir", "pdir"].contains(entry.facts["type"]?.lowercased() ?? "")
            }
    }

    /// Returns the structured metadata of a file or directory using FTP or FTPS MLST.
    public func itemInfo(_ path: String) throws -> FTPEntry {
        guard !usesSFTP else { throw FTPClientError.requiresFTP }
        let data = try runCommands(["MLST \(commandPath(path))"], captureReply: true)
        guard let entry = Self.replyLines(in: data, code: "250").first else {
            throw FTPClientError.invalidServerReply
        }
        return try Self.parseEntry(entry)
    }

    /// Returns file size and modification time without downloading the file contents.
    public func fileInfo(_ path: String) throws -> FTPFileInfo {
        var info = CCurlFileInfo()
        _ = try transfer(CCURL_DOWNLOAD, url: remoteURL(path), fileInfo: &info)
        return FTPFileInfo(
            size: info.size < 0 ? nil : Int64(info.size),
            modificationDate: info.modification_time == -1
                ? nil : Date(timeIntervalSince1970: TimeInterval(info.modification_time)))
    }

    /// Returns the extension lines advertised by an FTP or FTPS server through FEAT.
    public func features() throws -> [String] {
        guard !usesSFTP else { throw FTPClientError.requiresFTP }
        let data = try runCommands(["FEAT"], captureReply: true)
        return Self.replyLines(in: data, code: "211")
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
                code == Int(CURLE_RANGE_ERROR.rawValue), (try? fileInfo(path).size) == offset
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

    private func commandPath(_ path: String) throws -> String {
        let url = try remoteURL(path)
        guard let parsed = curl_url() else { throw Self.transferError(CURLE_OUT_OF_MEMORY) }
        defer { curl_url_cleanup(parsed) }

        // Resolve dot segments the same way as curl's upload and download URLs.
        var encoded: UnsafeMutablePointer<CChar>?
        guard curl_url_set(parsed, CURLUPART_URL, url.absoluteString, 0) == CURLUE_OK,
            curl_url_get(parsed, CURLUPART_PATH, &encoded, 0) == CURLUE_OK, let encoded
        else { throw FTPClientError.invalidRemotePath }
        defer { curl_free(encoded) }

        guard let pathname = String(cString: encoded).removingPercentEncoding,
            !pathname.hasSuffix("/"),
            !pathname.utf8.contains(where: { $0 == 0 || (!usesSFTP && $0 < 32) })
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

    private func transfer(
        _ operation: CCurlOperation, url: URL, upload: Data = Data(),
        commands: UnsafeMutablePointer<curl_slist>? = nil, captureReply: Bool = false,
        offset: curl_off_t = 0, fileInfo: UnsafeMutablePointer<CCurlFileInfo>? = nil,
        progress: FTPProgressHandler? = nil
    ) throws -> Data {
        var context = TransferContext(
            progress: progress, isUpload: operation == CCURL_UPLOAD, isResumedDownload: offset > 0)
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
                            context.assumingMemoryBound(to: TransferContext.self).pointee.response
                                .append(
                                    contentsOf: UnsafeRawBufferPointer(start: buffer, count: length)
                                )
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
