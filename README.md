# SwiftFTP

A simple synchronous Swift client for FTP, FTPS, and SFTP, backed by [libcurl](https://curl.se/libcurl/) via [curl-apple](https://github.com/nohackjustnoobb/curl-apple). Directory listings can include metadata, and transfers use Foundation `Data`.

## Installation

SwiftFTP requires Swift 6.4 or later.

In Xcode, choose **File → Add Package Dependencies**, enter the repository URL, and add the `SwiftFTP` product to your target. [SwiftFTP repository](https://github.com/nohackjustnoobb/swift-ftp)

For a Swift package, add this entry to the package's `dependencies` in `Package.swift`.

```swift
.package(url: "https://github.com/nohackjustnoobb/swift-ftp", from: "1.0.0")
```

Then add the library to your target's `dependencies`.

```swift
.product(name: "SwiftFTP", package: "swift-ftp")
```

## Usage

```swift
import Foundation
import SwiftFTP

let client = try FTPClient(
    baseURL: URL(string: "ftp://example.com/files/")!,
    username: "user",
    password: "password"
)

let names = try client.list()
let data = try client.download("report.pdf") { transferred, total in
    print("Downloaded \(transferred) of \(total.map(String.init) ?? "?") bytes")
}
try client.upload(data, to: "uploaded.pdf") { transferred, _ in
    print("Uploaded \(transferred) bytes")
}
try client.move("uploaded.pdf", to: "renamed.pdf")
try client.delete("renamed.pdf")
```

Use `ftps://` for implicit FTPS, or `ftp://` with `explicitTLS: true` for explicit FTPS. For a private TLS CA, pass its PEM file URL as `tlsCAFile`. Use `sftp://` with a local OpenSSH `sshKnownHostsFile` to verify the server's SSH key.

To connect without a `known_hosts` file, pass `allowUnverifiedSSHHost: true` to `FTPClient`. This skips server host-key verification when the file argument is omitted. If you supply a file, SwiftFTP still verifies the key against it.

Upload and download progress callbacks are optional and run synchronously. The total is `nil` while unknown. For offset downloads, progress counts only the bytes after the offset.

Paths are relative to the base URL. Move uses the server's rename operation and requires an existing destination directory.

- `createDirectory(_:)` creates a directory under an existing parent. `removeDirectory(_:)` removes an empty directory.
- `download(_:from:)` returns the remaining bytes from a specified offset.
- `listDetails(_:)` and `itemInfo(_:)` expose the facts available from the server. Common keys include `type` (`file`, `dir`, or `slink`), `size` in bytes, and `modify` as a UTC timestamp. FTP and FTPS use MLSD and MLST, with a size and timestamp query as an `itemInfo(_:)` fallback. SFTP uses the long listing and stores its displayed timestamp as `sftp.mtime`. `itemInfo(_:)` adds an exact `modify` timestamp when libcurl can retrieve it.

## Pre-commit hook

Enable automatic Swift formatting once per clone.

```sh
git config --local core.hooksPath .githooks
```

The hook runs `swift format` with `.swift-format` on staged Swift files and stages the results. If a file has unstaged edits that would be overwritten, the hook asks you to format and stage it manually. If you commit with explicit paths, rerun the command after the hook formats the files.

## Integration tests

With Docker Compose running on macOS, run:

```sh
Tests/Integration/run.sh
```

The script starts local FTP, implicit FTPS, explicit FTPS, and SFTP servers, runs the Swift tests, then removes the containers.
