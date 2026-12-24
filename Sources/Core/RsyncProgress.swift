import Foundation

/// A parsed line of `rsync --info=progress2` output.
///
/// progress2 reports the whole transfer rather than the current file, which is
/// what a user actually wants to see. rsync writes these with a carriage
/// return and no newline, so the reader has to split on \r as well as \n.
public struct RsyncProgress: Sendable, Equatable {
    public let bytes: Int64
    public let percent: Int
    /// As rsync formatted it, e.g. "12.34MB/s". Kept as text: it is for
    /// display only and reformatting it gains nothing.
    public let rate: String
    public let eta: String
    public let filesRemaining: Int?
    public let filesTotal: Int?

    public init(bytes: Int64, percent: Int, rate: String, eta: String,
                filesRemaining: Int?, filesTotal: Int?) {
        self.bytes = bytes
        self.percent = percent
        self.rate = rate
        self.eta = eta
        self.filesRemaining = filesRemaining
        self.filesTotal = filesTotal
    }

    /// Parse one progress line, or nil if the line is not one.
    ///
    /// Shape, with the trailing parenthesised part present only once rsync has
    /// started transferring:
    ///
    ///     1,234,567  45%   12.34MB/s    0:01:23 (xfr#12, to-chk=34/56)
    public static func parse(_ line: String) -> RsyncProgress? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        let fields = trimmed.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 4 else { return nil }

        // Field 0 is a byte count, which rsync groups with commas and may
        // suffix with B.
        var byteText = String(fields[0])
        if byteText.hasSuffix("B") { byteText.removeLast() }
        byteText = byteText.replacingOccurrences(of: ",", with: "")
        guard let bytes = Int64(byteText) else { return nil }

        guard fields[1].hasSuffix("%"),
              let percent = Int(fields[1].dropLast()) else { return nil }

        var remaining: Int?
        var total: Int?
        if let range = trimmed.range(of: "to-chk=") {
            let rest = trimmed[range.upperBound...]
            let digitsAndSlash = rest.prefix { $0.isNumber || $0 == "/" }
            let parts = digitsAndSlash.split(separator: "/")
            if parts.count == 2 {
                remaining = Int(parts[0])
                total = Int(parts[1])
            }
        }

        return RsyncProgress(bytes: bytes, percent: percent,
                             rate: String(fields[2]), eta: String(fields[3]),
                             filesRemaining: remaining, filesTotal: total)
    }

    /// Human-readable byte count, for the menu bar.
    public var formattedBytes: String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return String(format: unit == 0 ? "%.0f %@" : "%.1f %@", value, units[unit])
    }
}
