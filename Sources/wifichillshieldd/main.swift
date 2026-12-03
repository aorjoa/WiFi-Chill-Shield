import Foundation
import Darwin

// Ignore SIGPIPE globally so client disconnects never crash the daemon.
signal(SIGPIPE, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)

let runner = DaemonRunner()

let signalQueue = DispatchQueue(label: "com.wifichillshield.daemon.signals")
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)

let handleExit: () -> Void = {
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        await runner.shutdownAndRestore()
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 5.0)
    exit(0)
}

termSource.setEventHandler(handler: handleExit)
intSource.setEventHandler(handler: handleExit)
termSource.resume()
intSource.resume()

Task {
    await runner.start()
}

dispatchMain()
