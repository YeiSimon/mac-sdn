import Foundation

public enum ParseError: Error, Equatable {
    case empty
    case badJSON(String)
    case badPins(String)
}

/// Parses `netsw status`:
///
///     running (tun)
///     {"github": {"outlet": "direct", "healthy": ["direct"], "pin": null}, ...}
///     saved pins {'github': 'iphone'}
///
/// The JSON line is only printed while running and after the first check. `saved pins` is a Python dict repr.
public enum StatusParser {
    public static func parse(_ text: String) throws -> Status {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let first = lines.first else { throw ParseError.empty }
        let mode = parseMode(first)
        var destinations: [DestinationStatus] = []
        var pins: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.hasPrefix("{") {
                destinations = try parseDestinations(line)
            } else if line.hasPrefix("saved pins") {
                pins = try PythonDict.parseStringDict(String(line.dropFirst("saved pins".count)))
            }
        }
        return Status(mode: mode, destinations: destinations, savedPins: pins)
    }

    public static func parseMode(_ line: String) -> Mode {
        switch line {
        case "running (tun)": .tun
        case "running (local)": .local
        case "running (starting)": .starting
        case "off": .off
        case "shutdown unverified": .shutdownUnverified
        default: .unknown(line)
        }
    }

    /// Decodes the status.json object, keeping the key order netsw wrote.
    public static func parseDestinations(_ json: String) throws -> [DestinationStatus] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw ParseError.badJSON(json) }
        return orderedKeys(json).compactMap { name in
            guard let entry = object[name] as? [String: Any] else { return nil }
            let health: Health
            switch entry["healthy"] {
            case let list as [String]: health = .outlets(list)
            case let s as String where s == "pending": health = .pending
            default: health = .unavailable
            }
            return DestinationStatus(
                name: name,
                outlet: entry["outlet"] as? String ?? "?",
                health: health,
                pin: entry["pin"] as? String
            )
        }
    }

    /// Top-level keys of a flat-ish JSON object, in source order (JSONSerialization loses it).
    static func orderedKeys(_ json: String) -> [String] {
        var keys: [String] = []
        var depth = 0
        var i = json.startIndex
        var expectingKey = false
        while i < json.endIndex {
            let c = json[i]
            if c == "\"" {
                var j = json.index(after: i)
                var s = ""
                while j < json.endIndex, json[j] != "\"" {
                    if json[j] == "\\" { j = json.index(after: j) }
                    if j < json.endIndex { s.append(json[j]) ; j = json.index(after: j) }
                }
                if depth == 1 && expectingKey { keys.append(s); expectingKey = false }
                i = j < json.endIndex ? json.index(after: j) : j
                continue
            }
            switch c {
            case "{", "[":
                depth += 1
                if depth == 1 { expectingKey = true }
            case "}", "]": depth -= 1
            case ",": if depth == 1 { expectingKey = true }
            default: break
            }
            i = json.index(after: i)
        }
        return keys
    }
}

/// Minimal parser for a Python `repr()` of a `dict[str, str]`, e.g. `{'github': 'iphone'}`.
public enum PythonDict {
    public static func parseStringDict(_ raw: String) throws -> [String: String] {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("{"), s.hasSuffix("}") else { throw ParseError.badPins(raw) }
        var tokens: [String] = []
        var i = s.index(after: s.startIndex)
        let end = s.index(before: s.endIndex)
        while i < end {
            let c = s[i]
            if c == "'" || c == "\"" {
                var j = s.index(after: i)
                var value = ""
                while j < end, s[j] != c {
                    if s[j] == "\\" { j = s.index(after: j) }
                    if j < end { value.append(s[j]); j = s.index(after: j) }
                }
                guard j < end else { throw ParseError.badPins(raw) }
                tokens.append(value)
                i = s.index(after: j)
            } else if c == ":" || c == "," || c == " " {
                i = s.index(after: i)
            } else {
                throw ParseError.badPins(raw)
            }
        }
        guard tokens.count % 2 == 0 else { throw ParseError.badPins(raw) }
        var out: [String: String] = [:]
        for k in stride(from: 0, to: tokens.count, by: 2) { out[tokens[k]] = tokens[k + 1] }
        return out
    }
}

/// Parses `netsw log` (generated/switch.log): `<ISO-8601 with offset> <message>` per line.
public enum LogParser {
    public static func parse(_ text: String, keepLast limit: Int = 500) -> [LogEvent] {
        let lines = text.split(whereSeparator: \.isNewline)
        let start = max(0, lines.count - limit)
        var events: [LogEvent] = []
        for (n, raw) in lines.enumerated() where n >= start {
            if let e = parseLine(String(raw), line: n) { events.append(e) }
        }
        return events
    }

    public static func parseLine(_ raw: String, line: Int = 0) -> LogEvent? {
        guard let space = raw.firstIndex(of: " ") else { return nil }
        guard let date = parseDate(String(raw[..<space])) else { return nil }
        let message = String(raw[raw.index(after: space)...])
        return LogEvent(timestamp: date, message: message, kind: kind(of: message), line: line)
    }

    static func kind(of message: String) -> LogEvent.Kind {
        if message == "controller stopped" { return .stopped }
        if message.hasPrefix("started (") && message.hasSuffix(")") {
            return .started(String(message.dropFirst("started (".count).dropLast()))
        }
        // <dest> <from> -> <to> (<reason>)
        let parts = message.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        if parts.count == 5, parts[2] == "->", parts[4].hasPrefix("("), parts[4].hasSuffix(")"),
           !["TUN", "reload", "reloaded"].contains(String(parts[0])) {
            return .outletSwitch(dest: String(parts[0]), from: String(parts[1]), to: String(parts[3]),
                                 reason: String(parts[4].dropFirst().dropLast()))
        }
        return .other
    }

    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let lock = NSLock()

    public static func parseDate(_ s: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return formatter.date(from: s)
    }
}
