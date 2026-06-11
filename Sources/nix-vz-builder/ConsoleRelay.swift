import Foundation

/// Relays the guest serial console to our stdout, normalizing CRLF to LF.
///
/// The guest tty layer emits "\r\n" line endings, and Nix's log renderer
/// treats a bare CR as "erase the current line" — so without this filter
/// every guest log line shows up empty. Lone CRs (progress bars) are
/// passed through untouched.
final class ConsoleRelay {
    private let pipe = Pipe()
    private let output = FileHandle.standardOutput
    private let lock = NSLock()
    private var pendingCR = false

    /// Hand this to VZFileHandleSerialPortAttachment as the write side.
    var guestOutputHandle: FileHandle { pipe.fileHandleForWriting }

    func start() {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.consume(data)
        }
    }

    /// Drain whatever the guest flushed before powering off. Called once,
    /// after the VM has stopped. A non-blocking read guarantees we capture
    /// the tail (typically the failing build's error) without hanging even
    /// if the VZ attachment still holds the pipe's write end open.
    func finish() {
        pipe.fileHandleForReading.readabilityHandler = nil
        let fd = pipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break } // 0 = EOF, -1 = EAGAIN (nothing buffered)
            consume(Data(buffer[0..<n]))
        }
        lock.lock()
        pendingCR = false // a trailing lone CR has nothing to erase
        lock.unlock()
    }

    /// Serialized so the readabilityHandler (FileHandle's queue) and finish()
    /// (caller's thread) never race on pendingCR or interleave a write.
    private func consume(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        output.write(normalize(data))
    }

    private func normalize(_ data: Data) -> Data {
        var result = Data(capacity: data.count)
        for byte in data {
            if pendingCR {
                pendingCR = false
                if byte != 0x0A {
                    result.append(0x0D)
                }
            }
            if byte == 0x0D {
                pendingCR = true
            } else {
                result.append(byte)
            }
        }
        return result
    }
}
