import Foundation

/// A flattened reading of Plex's `<MediaContainer>`.
///
/// Plex nests `Video`/`Track` > `Media` > `Part`, and a single item can carry
/// several Parts (multiple files, or multiple versions of one file). We keep
/// every path, because matching an unmatched item needs any one of them to
/// line up with the other server.
public struct MediaContainerParser {
    public struct RawItem {
        var attributes: [String: String] = [:]
        var files: [String] = []
    }

    public var directories: [[String: String]] = []
    public var rawItems: [RawItem] = []

    public static func parse(_ data: Data) -> MediaContainerParser {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        var out = MediaContainerParser()
        out.directories = delegate.directories
        out.rawItems = delegate.items
        return out
    }

    /// Turn the raw attribute bags into `Item`s, dropping anything with no
    /// identity we could match on.
    public func items(defaultSectionKey: String) -> [Item] {
        rawItems.compactMap { raw in
            guard let ratingKey = raw.attributes["ratingKey"] else { return nil }
            let guid = raw.attributes["guid"]
            // An item with neither a guid nor a file cannot be matched to the
            // other server at all, so it is not worth carrying.
            guard guid != nil || !raw.files.isEmpty else { return nil }
            return Item(
                ratingKey: ratingKey,
                guid: guid,
                title: raw.attributes["title"] ?? "(untitled)",
                sectionKey: raw.attributes["librarySectionID"] ?? defaultSectionKey,
                duration: raw.attributes["duration"].flatMap(Int.init),
                files: raw.files,
                state: WatchState(
                    viewCount: raw.attributes["viewCount"].flatMap(Int.init) ?? 0,
                    viewOffset: raw.attributes["viewOffset"].flatMap(Int.init),
                    lastViewedAt: raw.attributes["lastViewedAt"].flatMap(Int.init),
                    userRating: raw.attributes["userRating"].flatMap(Double.init)
                )
            )
        }
    }

    /// Everything in the container that has a rating key, whether Plex wrote
    /// it as a playable item or as a folder-like `Directory` (shows, seasons,
    /// albums).
    public func datedEntries() -> [DatedEntry] {
        let bags = directories.map { ($0, [String]()) } + rawItems.map { ($0.attributes, $0.files) }
        return bags.compactMap { attributes, files in
            guard let ratingKey = attributes["ratingKey"] else { return nil }
            return DatedEntry(ratingKey: ratingKey, guid: attributes["guid"],
                              title: attributes["title"] ?? "(untitled)",
                              addedAt: attributes["addedAt"].flatMap(Int.init),
                              files: files)
        }
    }

    /// Every entry with its raw attributes, for comparing descriptive fields.
    public func libraryEntries() -> [LibraryEntry] {
        (directories.map { LibraryEntry(attributes: $0) }
         + rawItems.map { LibraryEntry(attributes: $0.attributes, files: $0.files) })
            .filter { $0.attributes["ratingKey"] != nil }
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var directories: [[String: String]] = []
        var items: [RawItem] = []
        private var current: RawItem?

        func parser(_ parser: XMLParser, didStartElement element: String,
                    namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            switch element {
            case "Directory":
                directories.append(attributes)
            case "Video", "Track", "Episode", "Movie":
                current = RawItem(attributes: attributes)
            case "Part":
                if let file = attributes["file"] { current?.files.append(file) }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String,
                    namespaceURI: String?, qualifiedName: String?) {
            switch element {
            case "Video", "Track", "Episode", "Movie":
                if let item = current { items.append(item) }
                current = nil
            default:
                break
            }
        }
    }
}

/// One item read in full: its attributes and the tags hung beneath it.
public enum MetadataDetailParser {
    public static let tagKinds = ["Genre", "Style", "Mood", "Collection", "Label", "Country"]

    public static func parse(_ data: Data) -> (attributes: [String: String], tags: [String: [String]])? {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        guard let attributes = delegate.attributes else { return nil }
        return (attributes, delegate.tags)
    }

    /// Which image in a list of posters or backgrounds is the chosen one, by
    /// the name Plex gives it. Images from the same source carry the same
    /// name on any server, which is what lets two servers be compared
    /// without downloading either image.
    public static func selectedImage(_ data: Data) -> String? {
        let delegate = PhotoDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.selected
    }

    private final class PhotoDelegate: NSObject, XMLParserDelegate {
        var selected: String?
        func parser(_ parser: XMLParser, didStartElement element: String,
                    namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            if element == "Photo", attributes["selected"] == "1", selected == nil {
                selected = attributes["ratingKey"]
            }
        }
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var attributes: [String: String]?
        var tags: [String: [String]] = [:]
        private var depth = 0

        func parser(_ parser: XMLParser, didStartElement element: String,
                    namespaceURI: String?, qualifiedName: String?,
                    attributes found: [String: String] = [:]) {
            depth += 1
            if depth == 2 && attributes == nil {
                attributes = found
            } else if depth == 3, MetadataDetailParser.tagKinds.contains(element),
                      let tag = found["tag"] {
                tags[element.lowercased(), default: []].append(tag)
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String,
                    namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
        }
    }
}
