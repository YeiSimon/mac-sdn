import Foundation

/// Reads netsw's state files directly, so polling does not start a Python (or any) process.
///
/// Mirrors `netsw status`:
/// - running  = someone holds an exclusive flock on `generated/owner` (controller.running())
/// - mode     = running + live.json with a `tun` inbound -> tun, other inbounds -> local, no live.json -> starting;
///              not running + `generated/unclean` -> shutdown unverified; otherwise off
/// - status.json is shown only while running (it is not deleted at stop, only at the next start)
/// - pins.json is plain JSON (the CLI prints it as a Python dict repr)
public struct StateReader: Sendable {
    public let root: URL
    public var state: URL { root.appendingPathComponent("generated", isDirectory: true) }

    public init(root: URL) { self.root = root }

    public func status() throws -> Status {
        let fm = FileManager.default
        let running = Self.isLocked(state.appendingPathComponent("owner"))
        let mode: Mode
        if running {
            let live = state.appendingPathComponent("live.json")
            if let data = try? Data(contentsOf: live) {
                mode = try Self.mode(fromLiveConfig: data)
            } else {
                mode = .starting
            }
        } else {
            mode = fm.fileExists(atPath: state.appendingPathComponent("unclean").path) ? .shutdownUnverified : .off
        }
        var destinations: [DestinationStatus] = []
        if running, let text = try? String(contentsOf: state.appendingPathComponent("status.json"), encoding: .utf8) {
            destinations = try StatusParser.parseDestinations(text)
        }
        var pins: [String: String] = [:]
        if let data = try? Data(contentsOf: state.appendingPathComponent("pins.json")) {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw ParseError.badPins("pins.json")
            }
            pins = object
        }
        return Status(mode: mode, destinations: destinations, savedPins: pins)
    }

    /// Only the inbound types are read; live.json also holds the API secret, which is never kept.
    static func mode(fromLiveConfig data: Data) throws -> Mode {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inbounds = object["inbounds"] as? [[String: Any]]
        else { throw ParseError.badJSON("live.json") }
        return inbounds.contains { $0["type"] as? String == "tun" } ? .tun : .local
    }

    /// True if another open file description holds an exclusive flock (same test as netsw's `running()`).
    public static func isLocked(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }
}

/// Incremental reader for `generated/switch.log`: reads only bytes appended since the last call, restarts from the
/// beginning when the file shrinks or is replaced, and leaves a partial last line for the next call.
public struct LogTail: Sendable {
    public let url: URL
    public let keep: Int
    public private(set) var events: [LogEvent] = []
    private var offset: UInt64 = 0
    private var inode: UInt64 = 0
    private var lineNumber = 0

    public init(url: URL, keep: Int = 500) {
        self.url = url
        self.keep = keep
    }

    /// Returns true when new events were read.
    @discardableResult
    public mutating func refresh() -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            if !events.isEmpty || offset != 0 { reset(); return true }
            return false
        }
        let ino = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        if size < offset || ino != inode {
            reset()
            inode = ino
        }
        guard size > offset, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        // On first read of a large file, skip to roughly the last `keep` lines.
        if offset == 0 && size > 256 * 1024 { offset = size - 256 * 1024 }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return false }
        guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { return false }
        let complete = data[data.startIndex...lastNewline]
        offset += UInt64(complete.count)
        var added = false
        for raw in complete.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            lineNumber += 1
            if let e = LogParser.parseLine(String(decoding: raw, as: UTF8.self), line: lineNumber) {
                events.append(e)
                added = true
            }
        }
        if events.count > keep { events.removeFirst(events.count - keep) }
        return added
    }

    private mutating func reset() {
        events = []
        offset = 0
        lineNumber = 0
    }
}
