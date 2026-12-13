import Foundation
import Darwin

// MARK: - Constants & Limits

public enum LocalIPCTransportLimits {
    /// Maximum frame size: 4 MB.
    public static let maximumFrameBytes: Int = 4 * 1024 * 1024

    /// Maximum concurrent peer connections per server instance.
    public static let maximumConcurrentPeers: Int = 4

    /// Default I/O deadline in seconds to prevent indefinite stalls.
    public static let defaultIODeadlineSeconds: TimeInterval = 5.0

    /// Minimum finite timeout clamped for any operation.
    public static let minimumTimeoutSeconds: TimeInterval = 0.05

    /// Maximum finite timeout clamped for any operation.
    public static let maximumTimeoutSeconds: TimeInterval = 60.0

    /// Canonical shared Application Support socket URL:
    /// `~/Library/Application Support/tinyVoiceBridge/ipc.sock`
    public static var defaultSocketURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: ("~/Library/Application Support" as NSString).expandingTildeInPath)
        return appSupport
            .appendingPathComponent("tinyVoiceBridge", isDirectory: true)
            .appendingPathComponent("ipc.sock")
    }

    /// Clamps timeout to a valid finite positive range.
    public static func clampTimeout(_ timeout: TimeInterval) -> TimeInterval {
        if timeout.isNaN || timeout <= 0 {
            return minimumTimeoutSeconds
        }
        return min(max(timeout, minimumTimeoutSeconds), maximumTimeoutSeconds)
    }

    /// Monotonic clock helper (in seconds).
    public static func monotonicNow() -> TimeInterval {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
    }
}

// MARK: - Errors

public enum LocalIPCTransportError: Error, LocalizedError, Equatable, Sendable {
    case invalidPath(String)
    case pathTooLong(String)
    case symlinkRejected(String)
    case ancestryStatFailed(String, Int32)
    case directoryMissing(String)
    case insecureDirectoryOwner(ownerUID: UInt32, expectedUID: UInt32)
    case insecureDirectoryPermissions(mode: UInt16, expected: UInt16)
    case insecureSocketPermissions(mode: UInt16, expected: UInt16)
    case existingPathNotAllowed(String)
    case existingFileNotSocket(String)
    case peerAuthenticationFailed(peerUID: UInt32, currentUID: UInt32)
    case serverAtCapacity(max: Int)
    case socketCreationFailed(Int32, String)
    case socketOptionFailed(Int32, String)
    case setNonBlockingFailed(Int32, String)
    case bindFailed(Int32, String)
    case listenFailed(Int32, String)
    case connectFailed(Int32, String)
    case chmodFailed(Int32, String)
    case frameTooLarge(actual: Int, maximum: Int)
    case malformedFrame(String)
    case connectionClosed
    case cancelled
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let p):
            return "Invalid socket path: \(p)"
        case .pathTooLong(let p):
            return "Socket path exceeds sockaddr_un buffer: \(p)"
        case .symlinkRejected(let p):
            return "Symlink rejected in path ancestry: \(p)"
        case .ancestryStatFailed(let p, let c):
            return "Stat failed in ancestry for \(p) (errno \(c))"
        case .directoryMissing(let p):
            return "Parent directory does not exist: \(p)"
        case .insecureDirectoryOwner(let actual, let exp):
            return "Directory owner UID \(actual) does not match process UID \(exp)"
        case .insecureDirectoryPermissions(let mode, let exp):
            return String(format: "Insecure directory permissions: 0o%o (expected 0o%o)", mode, exp)
        case .insecureSocketPermissions(let mode, let exp):
            return String(format: "Insecure socket permissions: 0o%o (expected 0o%o)", mode, exp)
        case .existingPathNotAllowed(let p):
            return "Socket path already exists (refusing to overwrite): \(p)"
        case .existingFileNotSocket(let p):
            return "Existing file at path is not a socket: \(p)"
        case .peerAuthenticationFailed(let peerUID, let curUID):
            return "Peer authentication failed: peer UID \(peerUID) != current UID \(curUID)"
        case .serverAtCapacity(let max):
            return "Server at peer capacity (\(max))"
        case .socketCreationFailed(let c, let m):
            return "Socket creation failed (\(c)): \(m)"
        case .socketOptionFailed(let c, let m):
            return "Socket option failed (\(c)): \(m)"
        case .setNonBlockingFailed(let c, let m):
            return "Failed to set non-blocking mode (\(c)): \(m)"
        case .bindFailed(let c, let m):
            return "Socket bind failed (\(c)): \(m)"
        case .listenFailed(let c, let m):
            return "Socket listen failed (\(c)): \(m)"
        case .connectFailed(let c, let m):
            return "Socket connect failed (\(c)): \(m)"
        case .chmodFailed(let c, let m):
            return "chmod failed (\(c)): \(m)"
        case .frameTooLarge(let actual, let max):
            return "Frame size \(actual) exceeds limit of \(max) bytes"
        case .malformedFrame(let m):
            return "Malformed frame: \(m)"
        case .connectionClosed:
            return "Connection closed by peer"
        case .cancelled:
            return "Operation cancelled"
        case .timedOut:
            return "Operation timed out"
        }
    }
}

// MARK: - Safe Managed File Descriptor (Point 2: Leased FD to prevent FD Reuse Race)

public final class ManagedFD: @unchecked Sendable {
    private let lock = NSLock()
    private var rawFD: Int32
    private var leaseCount: Int = 0
    private var isClosed: Bool = false

    public init(fd: Int32) {
        self.rawFD = fd
    }

    deinit {
        closeAndDrain()
    }

    /// Acquires a lease on rawFD. Returns nil if socket is already closed or shutting down.
    public func leaseFD() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, rawFD >= 0 else { return nil }
        leaseCount += 1
        return rawFD
    }

    /// Releases a previously leased rawFD. If isClosed is true and leaseCount hits 0, closes the OS descriptor.
    public func releaseFD() {
        lock.lock()
        leaseCount -= 1
        let shouldClose = isClosed && leaseCount <= 0 && rawFD >= 0
        let fdToClose = rawFD
        if shouldClose {
            rawFD = -1
        }
        lock.unlock()

        if shouldClose {
            Darwin.close(fdToClose)
        }
    }

    /// Initiates graceful shutdown and marks for close. The OS descriptor is only closed
    /// once all in-flight operations release their active lease.
    public func closeAndDrain() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let fdToShutdown = rawFD
        let shouldCloseNow = leaseCount <= 0 && rawFD >= 0
        if shouldCloseNow {
            rawFD = -1
        }
        // Safely perform shutdown while lock is still held so no concurrent releaseFD()
        // can close and allow OS to reuse the file descriptor before shutdown runs.
        if fdToShutdown >= 0 {
            _ = Darwin.shutdown(fdToShutdown, SHUT_RDWR)
        }
        lock.unlock()

        if shouldCloseNow {
            Darwin.close(fdToShutdown)
        }
    }

    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isClosed && rawFD >= 0
    }
}

// MARK: - Security & Path Validation (Point 3, 5, 6)

public enum LocalIPCSecurity {
    /// Validates socket path length against sockaddr_un.sun_path capacity before any copy.
    public static func validatePathLength(at url: URL) throws -> [CChar] {
        let pathBytes = url.path.utf8CString
        let dummy = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: dummy.sun_path)
        guard pathBytes.count <= maxLen else {
            throw LocalIPCTransportError.pathTooLong("Length \(pathBytes.count) exceeds buffer capacity \(maxLen): \(url.path)")
        }
        return Array(pathBytes)
    }

    /// Builds a sockaddr_un structure safely after verifying path bounds.
    public static func makeSockaddr(from pathBytes: [CChar]) -> (sockaddr_un, socklen_t) {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
                _ = pathBytes.withUnsafeBufferPointer { src in
                    memcpy(dest, src.baseAddress, pathBytes.count)
                }
            }
        }
        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count)
        return (addr, addrLen)
    }

    /// Recursively validates that no component in path ancestry is a symbolic link.
    /// Fails closed on any lstat error (missing, dangling, permission error).
    public static func validateNoSymlinks(at url: URL) throws {
        let standardized = url.standardized
        let pathComponents = standardized.pathComponents

        var currentPath = ""
        for component in pathComponents {
            if component == "/" {
                currentPath = "/"
                continue
            }
            if currentPath == "/" {
                currentPath = "/" + component
            } else {
                currentPath = currentPath + "/" + component
            }

            var statBuf = stat()
            let ret = lstat(currentPath, &statBuf)
            if ret != 0 {
                let err = errno
                // If the target leaf socket file itself doesn't exist yet, that's allowed; parent must exist
                if currentPath == standardized.path && err == ENOENT {
                    continue
                }
                throw LocalIPCTransportError.ancestryStatFailed(currentPath, err)
            }

            if (statBuf.st_mode & S_IFMT) == S_IFLNK {
                throw LocalIPCTransportError.symlinkRejected(currentPath)
            }
        }
    }

    /// Validates existing parent directory without altering permissions.
    public static func validateParentDirectory(at url: URL) throws {
        let dirURL = url.deletingLastPathComponent()
        try validateNoSymlinks(at: dirURL)

        var statBuf = stat()
        guard lstat(dirURL.path, &statBuf) == 0 else {
            throw LocalIPCTransportError.directoryMissing(dirURL.path)
        }

        guard (statBuf.st_mode & S_IFMT) == S_IFDIR else {
            throw LocalIPCTransportError.invalidPath("Parent path is not a directory: \(dirURL.path)")
        }

        let curUID = getuid()
        guard statBuf.st_uid == curUID else {
            throw LocalIPCTransportError.insecureDirectoryOwner(ownerUID: statBuf.st_uid, expectedUID: curUID)
        }

        let mode = UInt16(statBuf.st_mode & 0o777)
        guard mode == 0o700 else {
            throw LocalIPCTransportError.insecureDirectoryPermissions(mode: mode, expected: 0o700)
        }
    }

    /// Prepares a fresh directory for tests/app if it does not exist yet.
    public static func prepareOrValidateDirectory(at dirURL: URL) throws {
        try validateNoSymlinks(at: dirURL)
        let fm = FileManager.default
        if fm.fileExists(atPath: dirURL.path) {
            var statBuf = stat()
            guard lstat(dirURL.path, &statBuf) == 0 else {
                throw LocalIPCTransportError.directoryMissing(dirURL.path)
            }
            guard (statBuf.st_mode & S_IFMT) == S_IFDIR else {
                throw LocalIPCTransportError.invalidPath("Target path is not a directory: \(dirURL.path)")
            }
            let curUID = getuid()
            guard statBuf.st_uid == curUID else {
                throw LocalIPCTransportError.insecureDirectoryOwner(ownerUID: statBuf.st_uid, expectedUID: curUID)
            }
            let mode = UInt16(statBuf.st_mode & 0o777)
            guard mode == 0o700 else {
                throw LocalIPCTransportError.insecureDirectoryPermissions(mode: mode, expected: 0o700)
            }
        } else {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [
                .posixPermissions: 0o700
            ])
            if chmod(dirURL.path, 0o700) != 0 {
                let err = errno
                throw LocalIPCTransportError.chmodFailed(err, "chmod 0700 failed on directory: \(dirURL.path)")
            }
        }
    }

    /// Verifies that peer on socket has the same UID via getpeereid().
    public static func verifyPeerUID(socketFD: Int32) throws {
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        let ret = getpeereid(socketFD, &peerUID, &peerGID)
        guard ret == 0 else {
            throw LocalIPCTransportError.peerAuthenticationFailed(peerUID: 0, currentUID: getuid())
        }
        let curUID = getuid()
        guard peerUID == curUID else {
            throw LocalIPCTransportError.peerAuthenticationFailed(peerUID: peerUID, currentUID: curUID)
        }
    }

    /// Sets SO_NOSIGPIPE on a socket to avoid global SIGPIPE crashes.
    public static func setNoSigPipe(on fd: Int32) throws {
        var optVal: Int32 = 1
        let ret = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &optVal, socklen_t(MemoryLayout<Int32>.size))
        if ret != 0 {
            let err = errno
            throw LocalIPCTransportError.socketOptionFailed(err, "setsockopt SO_NOSIGPIPE failed: \(String(cString: strerror(err)))")
        }
    }

    /// Configures socket descriptor to non-blocking mode (O_NONBLOCK).
    public static func setNonBlocking(on fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else {
            let err = errno
            throw LocalIPCTransportError.setNonBlockingFailed(err, "fcntl(F_GETFL) failed: \(String(cString: strerror(err)))")
        }
        let setRet = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        guard setRet >= 0 else {
            let err = errno
            throw LocalIPCTransportError.setNonBlockingFailed(err, "fcntl(F_SETFL, O_NONBLOCK) failed: \(String(cString: strerror(err)))")
        }
    }
}

// MARK: - Framing: Bounded NDJSON (Point 7)

public enum LocalIPCFraming {
    private static let newlineByte: UInt8 = 0x0A

    /// Frames raw payload Data by appending a trailing newline delimiter.
    /// Validates that payload does NOT contain internal unescaped newlines.
    public static func frameData(_ payload: Data) throws -> Data {
        guard payload.count <= LocalIPCTransportLimits.maximumFrameBytes else {
            throw LocalIPCTransportError.frameTooLarge(
                actual: payload.count,
                maximum: LocalIPCTransportLimits.maximumFrameBytes
            )
        }
        if payload.contains(newlineByte) {
            throw LocalIPCTransportError.malformedFrame("Payload must not contain raw newline characters in NDJSON framing")
        }
        var copy = payload
        copy.append(newlineByte)
        return copy
    }

    /// Extracts all delimited payload chunks from `buffer`.
    public static func extractFrames(from buffer: inout Data) throws -> [Data] {
        var frames: [Data] = []

        while let newlineIdx = buffer.firstIndex(of: newlineByte) {
            let chunk = buffer.subdata(in: buffer.startIndex..<newlineIdx)
            buffer.removeSubrange(buffer.startIndex...newlineIdx)

            if chunk.isEmpty { continue }

            guard chunk.count <= LocalIPCTransportLimits.maximumFrameBytes else {
                throw LocalIPCTransportError.frameTooLarge(
                    actual: chunk.count,
                    maximum: LocalIPCTransportLimits.maximumFrameBytes
                )
            }
            frames.append(chunk)
        }

        if buffer.count > LocalIPCTransportLimits.maximumFrameBytes {
            throw LocalIPCTransportError.frameTooLarge(
                actual: buffer.count,
                maximum: LocalIPCTransportLimits.maximumFrameBytes
            )
        }

        return frames
    }
}

// MARK: - Local IPC Connection (Point 1, 2, 3: Non-blocking I/O & ManagedFD Lease)

public final class LocalIPCConnection: @unchecked Sendable {
    public let managedFD: ManagedFD
    public let isServerSide: Bool

    // Dedicated send lock so concurrent sends never interleave frames (Point 2)
    private let sendLock = NSLock()
    // Dedicated single-reader lock
    private let readLock = NSLock()
    private var readBuffer = Data()

    public init(fd: Int32, isServerSide: Bool = false) {
        self.managedFD = ManagedFD(fd: fd)
        self.isServerSide = isServerSide
    }

    deinit {
        close()
    }

    public var isOpen: Bool {
        managedFD.isOpen
    }

    public func close() {
        managedFD.closeAndDrain()
    }

    /// Sends a whole framed payload atomically using non-blocking I/O and monotonic deadlines.
    public func send(raw payload: Data, timeout: TimeInterval = LocalIPCTransportLimits.defaultIODeadlineSeconds) throws {
        let framed = try LocalIPCFraming.frameData(payload)

        // Serialize entire send operation
        sendLock.lock()
        defer { sendLock.unlock() }

        guard let fd = managedFD.leaseFD() else {
            throw LocalIPCTransportError.connectionClosed
        }
        defer { managedFD.releaseFD() }

        let clampedTimeout = LocalIPCTransportLimits.clampTimeout(timeout)
        let deadline = LocalIPCTransportLimits.monotonicNow() + clampedTimeout

        var remaining = framed
        while !remaining.isEmpty {
            let remainingTime = deadline - LocalIPCTransportLimits.monotonicNow()
            guard remainingTime > 0 else {
                throw LocalIPCTransportError.timedOut
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pollMs = Int32(max(1, remainingTime * 1000.0))
            let pRet = poll(&pfd, 1, pollMs)
            if pRet < 0 {
                let err = errno
                if err == EINTR { continue }
                close()
                throw LocalIPCTransportError.socketCreationFailed(err, "poll(POLLOUT) failed: \(String(cString: strerror(err)))")
            }
            if pRet == 0 {
                throw LocalIPCTransportError.timedOut
            }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                close()
                throw LocalIPCTransportError.connectionClosed
            }

            let written = remaining.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return Darwin.send(fd, base, remaining.count, 0)
            }

            if written < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { continue }
                close()
                throw LocalIPCTransportError.socketCreationFailed(err, "send() failed: \(String(cString: strerror(err)))")
            }
            if written == 0 {
                close()
                throw LocalIPCTransportError.connectionClosed
            }
            remaining.removeSubrange(0..<written)
        }
    }

    /// Reads frames using single-reader ownership, non-blocking recv, and monotonic deadlines.
    /// Optional idle polling never masks an incomplete-frame deadline.
    public func readNextFrames(timeout: TimeInterval = LocalIPCTransportLimits.defaultIODeadlineSeconds,
                               allowIdleTimeout: Bool = false) throws -> [Data] {
        readLock.lock()
        defer { readLock.unlock() }

        // Fast path: existing buffer already contains complete frames
        if !readBuffer.isEmpty {
            let existingFrames = try LocalIPCFraming.extractFrames(from: &readBuffer)
            if !existingFrames.isEmpty {
                return existingFrames
            }
        }

        guard let fd = managedFD.leaseFD() else {
            throw LocalIPCTransportError.connectionClosed
        }
        defer { managedFD.releaseFD() }

        let clampedTimeout = LocalIPCTransportLimits.clampTimeout(timeout)
        let deadline = LocalIPCTransportLimits.monotonicNow() + clampedTimeout
        var tempBuffer = [UInt8](repeating: 0, count: 65536)

        while true {
            let remainingTime = deadline - LocalIPCTransportLimits.monotonicNow()
            guard remainingTime > 0 else {
                if allowIdleTimeout && readBuffer.isEmpty { return [] }
                throw LocalIPCTransportError.timedOut
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollMs = Int32(max(1, remainingTime * 1000.0))
            let pRet = poll(&pfd, 1, pollMs)
            if pRet < 0 {
                let err = errno
                if err == EINTR { continue }
                close()
                throw LocalIPCTransportError.socketCreationFailed(err, "poll(POLLIN) failed: \(String(cString: strerror(err)))")
            }
            if pRet == 0 {
                if allowIdleTimeout && readBuffer.isEmpty { return [] }
                throw LocalIPCTransportError.timedOut
            }
            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                close()
                throw LocalIPCTransportError.connectionClosed
            }

            let bytesRead = Darwin.recv(fd, &tempBuffer, tempBuffer.count, 0)
            if bytesRead < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { continue }
                close()
                throw LocalIPCTransportError.socketCreationFailed(err, "recv() failed: \(String(cString: strerror(err)))")
            }
            if bytesRead == 0 {
                close()
                throw LocalIPCTransportError.connectionClosed
            }

            readBuffer.append(tempBuffer, count: bytesRead)
            let frames = try LocalIPCFraming.extractFrames(from: &readBuffer)
            if !frames.isEmpty {
                return frames
            }
        }
    }
}

// MARK: - Local IPC Server (Point 1, 3, 4, 5)

public final class LocalIPCServer: @unchecked Sendable {
    public let socketURL: URL
    private let lock = NSLock()
    private var managedServerFD: ManagedFD?
    private var isRunning = false
    private var createdDev: dev_t = 0
    private var createdIno: ino_t = 0
    private var acceptTask: Task<Void, Never>?
    private var activeConnections: [LocalIPCConnection] = []

    public init(socketURL: URL = LocalIPCTransportLimits.defaultSocketURL) {
        self.socketURL = socketURL
    }

    deinit {
        stop()
    }

    /// Starts server with non-blocking listener, safe inode tracking, and deadlock-free callback dispatch.
    public func start(onClientConnected: (@Sendable (LocalIPCConnection) -> Void)? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isRunning else { return }

        // 1. Validate parent directory and path bounds (Point 1 & 3)
        try LocalIPCSecurity.validateParentDirectory(at: socketURL)
        try LocalIPCSecurity.validateNoSymlinks(at: socketURL)
        let pathBytes = try LocalIPCSecurity.validatePathLength(at: socketURL)

        // 2. Reject existing path (Point 3 - simplest safe contract: refuse to overwrite)
        var statBuf = stat()
        if lstat(socketURL.path, &statBuf) == 0 {
            throw LocalIPCTransportError.existingPathNotAllowed(socketURL.path)
        }

        // 3. Create AF_UNIX SOCK_STREAM socket with owned FD cleanup
        let rawFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard rawFD >= 0 else {
            let err = errno
            throw LocalIPCTransportError.socketCreationFailed(err, String(cString: strerror(err)))
        }

        var isSetupComplete = false
        var isBindSuccessful = false
        defer {
            if !isSetupComplete {
                Darwin.close(rawFD)
                if isBindSuccessful {
                    unlink(socketURL.path)
                }
            }
        }

        // Apply non-blocking and SO_NOSIGPIPE (Point 1 & 5)
        try LocalIPCSecurity.setNoSigPipe(on: rawFD)
        try LocalIPCSecurity.setNonBlocking(on: rawFD)

        // Bind using safe helper
        var (addr, addrLen) = LocalIPCSecurity.makeSockaddr(from: pathBytes)
        let bindRet = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(rawFD, sa, addrLen)
            }
        }
        guard bindRet == 0 else {
            let err = errno
            throw LocalIPCTransportError.bindFailed(err, String(cString: strerror(err)))
        }
        isBindSuccessful = true

        // Check chmod return code (Point 5)
        if chmod(socketURL.path, 0o600) != 0 {
            let err = errno
            throw LocalIPCTransportError.chmodFailed(err, "chmod 0600 failed on socket file")
        }

        // Capture device and inode using lstat to ensure safe stop() cleanup (Point 5)
        var lstatBuf = stat()
        guard lstat(socketURL.path, &lstatBuf) == 0 else {
            let err = errno
            throw LocalIPCTransportError.ancestryStatFailed(socketURL.path, err)
        }
        self.createdDev = lstatBuf.st_dev
        self.createdIno = lstatBuf.st_ino

        // Listen with backlog of 5
        guard Darwin.listen(rawFD, 5) == 0 else {
            let err = errno
            throw LocalIPCTransportError.listenFailed(err, String(cString: strerror(err)))
        }

        let mfd = ManagedFD(fd: rawFD)
        self.managedServerFD = mfd
        self.isRunning = true
        isSetupComplete = true

        // 4. Accept loop with non-blocking poll and lock-free callback dispatch (Point 1 & 4)
        acceptTask = Task.detached { [weak self, mfd] in
            while !Task.isCancelled {
                guard let serverFD = mfd.leaseFD() else { break }

                var pfd = pollfd(fd: serverFD, events: Int16(POLLIN), revents: 0)
                let pRet = poll(&pfd, 1, 200) // 200ms periodic wake check
                if pRet < 0 {
                    let err = errno
                    mfd.releaseFD()
                    if err == EINTR { continue }
                    break
                }
                if pRet == 0 {
                    mfd.releaseFD()
                    continue
                }

                var clientAddr = sockaddr_un()
                var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientRawFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.accept(serverFD, sa, &clientLen)
                    }
                }
                mfd.releaseFD()

                if clientRawFD < 0 {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                    break
                }

                do {
                    try LocalIPCSecurity.setNoSigPipe(on: clientRawFD)
                    try LocalIPCSecurity.setNonBlocking(on: clientRawFD)
                    try LocalIPCSecurity.verifyPeerUID(socketFD: clientRawFD)

                    guard let strongSelf = self else {
                        Darwin.close(clientRawFD)
                        return
                    }

                    // Enforce capacity and register connection under lock, returning new connection
                    let connectionToDispatch: LocalIPCConnection? = strongSelf.registerNewClient(rawFD: clientRawFD)
                    // DISPATCH OUTSIDE LOCK: Never hold server lock while calling client handler (Point 4)
                    if let connection = connectionToDispatch {
                        onClientConnected?(connection)
                    }
                } catch {
                    Darwin.close(clientRawFD)
                }
            }
        }
    }

    private func registerNewClient(rawFD: Int32) -> LocalIPCConnection? {
        lock.lock()
        defer { lock.unlock() }

        activeConnections.removeAll(where: { !$0.isOpen })

        if activeConnections.count >= LocalIPCTransportLimits.maximumConcurrentPeers {
            Darwin.close(rawFD)
            return nil
        }

        let conn = LocalIPCConnection(fd: rawFD, isServerSide: true)
        activeConnections.append(conn)
        return conn
    }

    public func stop() {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        isRunning = false
        let mfd = self.managedServerFD
        self.managedServerFD = nil
        let targetDev = self.createdDev
        let targetIno = self.createdIno
        self.createdDev = 0
        self.createdIno = 0

        acceptTask?.cancel()
        acceptTask = nil

        let conns = self.activeConnections
        self.activeConnections.removeAll()
        lock.unlock()

        mfd?.closeAndDrain()

        // Remove socket only if lstat proves it is S_IFSOCK and matches target dev & ino (Point 5)
        var statBuf = stat()
        if lstat(socketURL.path, &statBuf) == 0 {
            if (statBuf.st_mode & S_IFMT) == S_IFSOCK,
               statBuf.st_dev == targetDev,
               statBuf.st_ino == targetIno {
                unlink(socketURL.path)
            }
        }

        for conn in conns {
            conn.close()
        }
    }
}

// MARK: - Local IPC Client (Point 1, 3, 5)

public final class LocalIPCClient: @unchecked Sendable {
    public let socketURL: URL
    private let lock = NSLock()
    private var activeConnection: LocalIPCConnection?

    public init(socketURL: URL = LocalIPCTransportLimits.defaultSocketURL) {
        self.socketURL = socketURL
    }

    deinit {
        disconnect()
    }

    /// Connects to server with non-blocking connect, EINPROGRESS handling, and strict socket permissions.
    public func connect(timeout: TimeInterval = LocalIPCTransportLimits.defaultIODeadlineSeconds) throws -> LocalIPCConnection {
        lock.lock()
        defer { lock.unlock() }

        if let existing = activeConnection, existing.isOpen {
            return existing
        }

        // 1. Path validation and bounds
        try LocalIPCSecurity.validateNoSymlinks(at: socketURL)
        try LocalIPCSecurity.validateParentDirectory(at: socketURL)
        let pathBytes = try LocalIPCSecurity.validatePathLength(at: socketURL)

        // 2. Strict socket file verification (Point 5: mode 0600 and UID verification)
        var statBuf = stat()
        guard lstat(socketURL.path, &statBuf) == 0 else {
            throw LocalIPCTransportError.connectFailed(ENOENT, "Socket file does not exist at \(socketURL.path)")
        }
        guard (statBuf.st_mode & S_IFMT) == S_IFSOCK else {
            throw LocalIPCTransportError.existingFileNotSocket(socketURL.path)
        }
        let curUID = getuid()
        guard statBuf.st_uid == curUID else {
            throw LocalIPCTransportError.peerAuthenticationFailed(peerUID: statBuf.st_uid, currentUID: curUID)
        }
        let mode = UInt16(statBuf.st_mode & 0o777)
        guard mode == 0o600 else {
            throw LocalIPCTransportError.insecureSocketPermissions(mode: mode, expected: 0o600)
        }

        // 3. Create AF_UNIX socket with owned FD cleanup
        let rawFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard rawFD >= 0 else {
            let err = errno
            throw LocalIPCTransportError.socketCreationFailed(err, String(cString: strerror(err)))
        }

        var isConnected = false
        defer {
            if !isConnected {
                Darwin.close(rawFD)
            }
        }

        try LocalIPCSecurity.setNoSigPipe(on: rawFD)
        try LocalIPCSecurity.setNonBlocking(on: rawFD)

        // 4. Non-blocking connect with monotonic deadline and EINPROGRESS handling (Point 1)
        var (addr, addrLen) = LocalIPCSecurity.makeSockaddr(from: pathBytes)
        let connRet = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(rawFD, sa, addrLen)
            }
        }

        if connRet != 0 {
            let err = errno
            guard err == EINPROGRESS else {
                throw LocalIPCTransportError.connectFailed(err, "connect() failed: \(String(cString: strerror(err)))")
            }

            // Wait for connect completion via poll(POLLOUT)
            let clampedTimeout = LocalIPCTransportLimits.clampTimeout(timeout)
            let deadline = LocalIPCTransportLimits.monotonicNow() + clampedTimeout
            var connectedSuccess = false

            while !connectedSuccess {
                let remainingTime = deadline - LocalIPCTransportLimits.monotonicNow()
                guard remainingTime > 0 else {
                    throw LocalIPCTransportError.timedOut
                }

                var pfd = pollfd(fd: rawFD, events: Int16(POLLOUT), revents: 0)
                let pollMs = Int32(max(1, remainingTime * 1000.0))
                let pRet = poll(&pfd, 1, pollMs)
                if pRet < 0 {
                    let pErr = errno
                    if pErr == EINTR { continue }
                    throw LocalIPCTransportError.connectFailed(pErr, "poll() during connect failed: \(String(cString: strerror(pErr)))")
                }
                if pRet == 0 {
                    throw LocalIPCTransportError.timedOut
                }

                // Verify connect status via getsockopt SO_ERROR
                var soError: Int32 = 0
                var soLen = socklen_t(MemoryLayout<Int32>.size)
                let optRet = getsockopt(rawFD, SOL_SOCKET, SO_ERROR, &soError, &soLen)
                if optRet != 0 {
                    let oErr = errno
                    throw LocalIPCTransportError.connectFailed(oErr, "getsockopt SO_ERROR failed: \(String(cString: strerror(oErr)))")
                }
                if soError != 0 {
                    throw LocalIPCTransportError.connectFailed(soError, "Async connect failed: \(String(cString: strerror(soError)))")
                }
                connectedSuccess = true
            }
        }

        // 5. Symmetric peer UID verification
        try LocalIPCSecurity.verifyPeerUID(socketFD: rawFD)

        let conn = LocalIPCConnection(fd: rawFD, isServerSide: false)
        self.activeConnection = conn
        isConnected = true
        return conn
    }

    public func disconnect() {
        lock.lock()
        defer { lock.unlock() }
        activeConnection?.close()
        activeConnection = nil
    }
}
