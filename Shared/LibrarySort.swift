import Foundation

enum LibrarySort: String, CaseIterable, Identifiable {
    case name = "Name", recentlyAdded = "Recently added"
    var id: String { rawValue }
    var serverSort: String { self == .recentlyAdded ? "DateCreated" : "SortName" }
    var serverDirection: String { self == .recentlyAdded ? "Descending" : "Ascending" }
    func ordered(_ items: [MusicItem]) -> [MusicItem] {
        let dated = items.map { (item: $0, date: $0.libraryAddedDate ?? .distantPast) }
        return dated.sorted {
            if self == .recentlyAdded && $0.date != $1.date { return $0.date > $1.date }
            let names = $0.item.name.localizedStandardCompare($1.item.name)
            return names == .orderedSame ? $0.item.id < $1.item.id : names == .orderedAscending
        }.map(\.item)
    }
}

private enum LibraryDates {
    static let lock = NSLock()
    static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    static let standard = ISO8601DateFormatter()
    static func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        lock.lock(); defer { lock.unlock() }
        let date = fractional.date(from: text) ?? standard.date(from: text)
        return date.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }
}

extension MusicItem {
    var libraryAddedDate: Date? { LibraryDates.parse(dateLastMediaAdded) ?? LibraryDates.parse(dateCreated) }
}
