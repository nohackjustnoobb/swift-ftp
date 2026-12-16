import Foundation
import SwiftFTP
import Testing

private let integrationDirectory = ProcessInfo.processInfo.environment["SWIFTFTP_INTEGRATION_DIR"]

@Test func sftpRequiresKnownHostsByDefault() throws {
    let address = try #require(URL(string: "sftp://example.com/files/"))
    #expect(throws: FTPClientError.self) { try FTPClient(baseURL: address) }
    _ = try FTPClient(baseURL: address, allowUnverifiedSSHHost: true)

    let remoteKnownHosts = try #require(URL(string: "https://example.com/known_hosts"))
    #expect(throws: FTPClientError.self) {
        try FTPClient(
            baseURL: address, sshKnownHostsFile: remoteKnownHosts, allowUnverifiedSSHHost: true)
    }
}

@Suite(.serialized, .enabled(if: integrationDirectory != nil)) struct FTPIntegrationTests {
    enum Endpoint: CaseIterable, Sendable {
        case ftp, implicitFTPS, explicitFTPS, sftp

        func client(trustDirectory: URL, trusted: Bool = true) throws -> FTPClient {
            let address: String
            let caFile: String?
            switch self { case .ftp:
                address = "ftp://127.0.0.1:2121/files"
                caFile = nil
                case .implicitFTPS:
                    address = "ftps://127.0.0.1:2990/files"
                    caFile = "implicit.pem"
                case .explicitFTPS:
                    address = "ftp://127.0.0.1:2122/%2Ffiles"
                    caFile = "explicit.pem"
                case .sftp:
                    address = "sftp://127.0.0.1:2222/~/files"
                    caFile = nil
            }

            let knownHosts = trusted ? "known_hosts" : "empty_known_hosts"
            return try FTPClient(
                baseURL: try #require(URL(string: address)), username: "ftpuser",
                password: "test-password", explicitTLS: self == .explicitFTPS,
                tlsCAFile: trusted ? caFile.map { trustDirectory.appendingPathComponent($0) } : nil,
                sshKnownHostsFile: self == .sftp
                    ? trustDirectory.appendingPathComponent(knownHosts) : nil)
        }
    }

    @Test(arguments: Endpoint.allCases) func uploadListDownload(_ endpoint: Endpoint) throws {
        let directory = URL(fileURLWithPath: try #require(integrationDirectory), isDirectory: true)
        let client = try endpoint.client(trustDirectory: directory)
        let filename = "sample \(UUID()) 漢字 #?;%25.bin"
        let data = Data((0..<256_000).map { UInt8(truncatingIfNeeded: $0) })

        var uploaded: [(bytes: Int64, total: Int64?)] = []
        try client.upload(data, to: filename) { uploaded.append(($0, $1)) }
        #expect(uploaded.contains { $0.bytes == 0 })
        #expect(uploaded.last?.bytes == Int64(data.count))
        #expect(uploaded.last?.total == Int64(data.count))
        #expect(try client.list().contains(filename))

        var downloaded: [(bytes: Int64, total: Int64?)] = []
        let result = try client.download(filename) { downloaded.append(($0, $1)) }
        #expect(result == data)
        #expect(downloaded.contains { $0.bytes == 0 })
        #expect(downloaded.last?.bytes == Int64(data.count))
        #expect(downloaded.last?.total == Int64(data.count))

        try client.upload(Data(), to: "empty.bin", progress: nil)
        var emptyTotal: Int64?
        let empty = try client.download("empty.bin") { _, total in emptyTotal = total }
        #expect(empty.isEmpty)
        #expect(emptyTotal == 0)
        #expect(throws: FTPClientError.self) { try client.download("missing-\(UUID()).bin") }
    }

    @Test(arguments: Endpoint.allCases) func moveAndDelete(_ endpoint: Endpoint) throws {
        let directory = URL(fileURLWithPath: try #require(integrationDirectory), isDirectory: true)
        let client = try endpoint.client(trustDirectory: directory)
        let source = #"source "\#(UUID())" \ 漢字 #?;%25.bin"#
        let moved = #"archive dir/moved "\#(UUID())" \ 漢字 #?;%25.bin"#
        let data = Data([0, 1, 127, 255])

        try client.upload(data, to: source)
        #expect(throws: FTPClientError.self) { try client.move(source, to: "missing-dir/file.bin") }
        #expect(try client.download(source) == data)

        try client.move(source, to: moved)
        #expect(try client.download(moved) == data)
        #expect(throws: FTPClientError.self) { try client.download(source) }

        try client.delete(moved)
        #expect(throws: FTPClientError.self) { try client.download(moved) }
        #expect(throws: FTPClientError.self) { try client.delete(moved) }
    }

    @Test(arguments: Endpoint.allCases) func directoryMetadataAndResume(_ endpoint: Endpoint) throws
    {
        let directory = URL(fileURLWithPath: try #require(integrationDirectory), isDirectory: true)
        let client = try endpoint.client(trustDirectory: directory)
        let folder = "new dir \(UUID()) 漢字"
        let path = "\(folder)/data.bin"
        let data = Data([0, 1, 2, 3, 4, 255])

        try client.createDirectory(folder)
        try client.upload(data, to: path)
        #expect(try client.list(folder).contains("data.bin"))
        #expect(throws: FTPClientError.self) { try client.removeDirectory(folder) }

        let info = try client.itemInfo(path)
        #expect(info.facts["size"] == String(data.count))
        #expect(info.facts["modify"] != nil)
        var resumeProgress: [(bytes: Int64, total: Int64?)] = []
        let resumed = try client.download(path, from: 3) { resumeProgress.append(($0, $1)) }
        #expect(resumed == Data(data.dropFirst(3)))
        #expect(resumeProgress.last?.bytes == 3)
        #expect(resumeProgress.last?.total == 3)
        #expect(resumeProgress.allSatisfy { $0.total == nil || $0.total == 3 })

        var endTotal: Int64?
        let remainder = try client.download(path, from: Int64(data.count)) { _, total in
            endTotal = total
        }
        #expect(remainder.isEmpty)
        #expect(endTotal == 0)
        #expect(throws: FTPClientError.self) { try client.download(path, from: -1) }
        #expect(throws: FTPClientError.self) {
            try client.download(path, from: Int64(data.count + 1))
        }

        try client.delete(path)
        try client.removeDirectory(folder)
        #expect(throws: FTPClientError.self) { try client.list(folder) }
    }

    @Test(arguments: [Endpoint.ftp, .explicitFTPS]) func structuredListings(_ endpoint: Endpoint)
        throws
    {
        let directory = URL(fileURLWithPath: try #require(integrationDirectory), isDirectory: true)
        let client = try endpoint.client(trustDirectory: directory)
        let name = " leading space \(UUID()) 漢字.bin "
        let path = "archive dir/\(name)"
        let data = Data([1, 2, 3])
        try client.upload(data, to: path)

        let entry = try #require(client.listDetails("archive dir").first { $0.name == name })
        #expect(entry.facts["type"] == "file")
        #expect(entry.facts["size"] == "3")
        #expect(entry.facts["modify"] != nil)

        let item = try client.itemInfo(path)
        #expect(item.name.hasSuffix(name))
        #expect(item.facts["size"] == String(data.count))
        #expect(item.facts["modify"] != nil)
        #expect(try client.itemInfo("archive dir").facts["type"] == "dir")
    }

    @Test func sftpStructuredMetadata() throws {
        let directory = URL(fileURLWithPath: try #require(integrationDirectory), isDirectory: true)
        let client = try Endpoint.sftp.client(trustDirectory: directory)
        let folder = "metadata \(UUID())"
        let name = " leading space\n漢字 -> #?;%25.bin\r"
        let path = "\(folder)/\(name)"
        let data = Data([1, 2, 3])

        try client.createDirectory(folder)
        try client.upload(data, to: path)
        try client.createDirectory("\(folder)/child")
        defer {
            try? client.delete(path)
            try? client.removeDirectory("\(folder)/child")
            try? client.removeDirectory(folder)
        }

        let entries = try client.listDetails(folder)
        #expect(Set(entries.map(\.name)) == [name, "child"])
        let file = try #require(entries.first { $0.name == name })
        #expect(file.facts["type"] == "file")
        #expect(file.facts["size"] == "3")
        #expect(entries.first { $0.name == "child" }?.facts["type"] == "dir")

        let item = try client.itemInfo(path)
        #expect(item.name.hasSuffix(name))
        #expect(item.facts["type"] == "file")
        #expect(item.facts["size"] == String(data.count))
        #expect(item.facts["modify"]?.count == 14)
        #expect(try client.itemInfo(folder).facts["type"] == "dir")
        #expect(throws: FTPClientError.self) { try client.itemInfo("\(folder)/missing") }
    }

    @Test func allowsUnverifiedSFTPHostWhenOptedIn() throws {
        let address = try #require(URL(string: "sftp://127.0.0.1:2222/~/files"))
        let client = try FTPClient(
            baseURL: address, username: "ftpuser", password: "test-password",
            allowUnverifiedSSHHost: true)
        #expect(try client.list().contains("archive dir"))

        let directory = URL(fileURLWithPath: try #require(integrationDirectory), isDirectory: true)
        let verifyingClient = try FTPClient(
            baseURL: address, username: "ftpuser", password: "test-password",
            sshKnownHostsFile: directory.appendingPathComponent("empty_known_hosts"),
            allowUnverifiedSSHHost: true)
        #expect(throws: FTPClientError.self) { try verifyingClient.list() }
    }

    @Test(arguments: [Endpoint.implicitFTPS, .explicitFTPS, .sftp]) func rejectsUntrustedServer(
        _ endpoint: Endpoint
    ) throws {
        let directory = URL(fileURLWithPath: try #require(integrationDirectory), isDirectory: true)
        let client = try endpoint.client(trustDirectory: directory, trusted: false)
        do {
            _ = try client.list()
            Issue.record("Expected peer verification to fail")
        } catch FTPClientError.transferFailed(let code, _) {
            #expect(code == 60)  // CURLE_PEER_FAILED_VERIFICATION
        }
    }
}
