import XCTest
import Darwin
@testable import WiFiChillShieldApp
@testable import WiFiChillShieldCore

private final class MockUnixDaemonServer: @unchecked Sendable {
    let socketPath: String
    private let queue = DispatchQueue(label: "com.wifichillshield.tests.mock-unix-server")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clientFD: Int32 = -1
    private var clientSource: DispatchSourceRead?
    private var buffer = Data()

    private let lock = NSLock()
    private var receivedCommandsValue: [DaemonCommand] = []
    private var onCommand: (@Sendable (DaemonCommand) -> Void)?

    var receivedCommands: [DaemonCommand] {
        lock.withLock { receivedCommandsValue }
    }

    init() {
        self.socketPath = "/tmp/wifichillshield-test-\(UUID().uuidString.prefix(8)).sock"
    }

    deinit {
        stop()
    }

    func start(initialStatus: DaemonStatus, onCommand: @escaping @Sendable (DaemonCommand) -> Void) throws {
        self.onCommand = onCommand
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        self.listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptClient(initialStatus: initialStatus)
        }
        source.setCancelHandler { Darwin.close(fd) }
        self.acceptSource = source
        source.resume()
    }

    func sendStatus(_ status: DaemonStatus) {
        guard let line = try? IPCFraming.encodeLine(DaemonMessage.status(status)) else { return }
        queue.async { [weak self] in
            guard let self, self.clientFD >= 0 else { return }
            _ = line.withUnsafeBytes { raw in
                Darwin.write(self.clientFD, raw.baseAddress!, line.count)
            }
        }
    }

    func stop() {
        queue.sync {
            clientSource?.cancel()
            clientSource = nil
            clientFD = -1
            acceptSource?.cancel()
            acceptSource = nil
            listenFD = -1
            unlink(socketPath)
        }
    }

    private func acceptClient(initialStatus: DaemonStatus) {
        var addr = sockaddr_un()
        var len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let cfd = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.accept(listenFD, saPtr, &len)
            }
        }
        guard cfd >= 0 else { return }
        _ = fcntl(cfd, F_SETFL, fcntl(cfd, F_GETFL, 0) | O_NONBLOCK)
        self.clientFD = cfd

        let src = DispatchSource.makeReadSource(fileDescriptor: cfd, queue: queue)
        src.setEventHandler { [weak self] in
            self?.readFromClient()
        }
        src.setCancelHandler { Darwin.close(cfd) }
        self.clientSource = src
        src.resume()

        sendStatus(initialStatus)
    }

    private func readFromClient() {
        guard clientFD >= 0 else { return }
        var temp = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(clientFD, &temp, temp.count)
            if n > 0 {
                buffer.append(contentsOf: temp[0..<n])
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer.subdata(in: buffer.startIndex..<nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let cmd = try? IPCFraming.decodeLine(DaemonCommand.self, from: line) {
                        lock.withLock { receivedCommandsValue.append(cmd) }
                        onCommand?(cmd)
                    }
                }
            } else {
                break
            }
        }
    }
}

@MainActor
final class DaemonIPCClientTests: XCTestCase {
    func testClientConnectsReceivesStatusAndSendsCommands() async throws {
        let server = MockUnixDaemonServer()
        let initial = DaemonStatus(
            state: .secureDNSActive,
            isEnabled: true,
            disableIPv6: true,
            primaryInterface: "en0",
            queriesForwarded: 99,
            daemonVersion: WiFiChillShieldConstants.daemonVersion
        )

        try server.start(initialStatus: initial, onCommand: { _ in })
        defer { server.stop() }

        let client = DaemonIPCClient(socketPath: server.socketPath)
        client.start()
        defer { client.stop() }

        // Wait until client connects and receives initial status
        let deadline = Date().addingTimeInterval(3.0)
        while (!client.isConnected || client.status.queriesForwarded != 99) && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }

        XCTAssertTrue(client.isConnected)
        XCTAssertEqual(client.status.state, .secureDNSActive)
        XCTAssertTrue(client.status.disableIPv6)
        XCTAssertEqual(client.status.queriesForwarded, 99)

        // Send commands and verify server receives them
        client.setEnabled(false)
        client.setDisableIPv6(false)
        client.forceReprobe()

        let cmdDeadline = Date().addingTimeInterval(3.0)
        while server.receivedCommands.count < 4 && Date() < cmdDeadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }

        XCTAssertEqual(
            server.receivedCommands,
            [.resumeFromAppLaunch, .setEnabled(false), .setDisableIPv6(false), .forceReprobe]
        )

        // Push a live status update from server -> client reflects it
        let updated = DaemonStatus(state: .captivePortalWaiting, isEnabled: true, captivePortalURL: "https://wifi.ais.co.th/login")
        server.sendStatus(updated)

        let updateDeadline = Date().addingTimeInterval(3.0)
        while client.status.state != .captivePortalWaiting && Date() < updateDeadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(client.status.state, .captivePortalWaiting)
        XCTAssertEqual(client.status.captivePortalURL, "https://wifi.ais.co.th/login")
    }
}
