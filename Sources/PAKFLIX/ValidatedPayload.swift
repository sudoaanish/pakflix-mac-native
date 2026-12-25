import Foundation
import CoreFoundation

/// Validate protocol boundaries before permissive display-model initializers.
enum ValidatedPayload {
    static func object(_ json: Any) throws -> [String: Any] {
        guard let object = json as? [String: Any] else { throw APIError.malformedResponse }
        return object
    }
    static func rows(_ json: Any, allowArray: Bool = false) throws -> [[String: Any]] {
        if allowArray, let rows = json as? [[String: Any]] { return rows }
        guard let rows = try object(json)["Items"] as? [[String: Any]] else { throw APIError.malformedResponse }
        return rows
    }
    static func media(_ json: [String: Any]) throws -> MediaItem {
        guard let id = json["Id"] as? String, !id.isEmpty,
              let type = json["Type"] as? String, !type.isEmpty else { throw APIError.malformedResponse }
        return MediaItem(json)
    }
    static func items(_ json: Any, allowArray: Bool = false) throws -> [MediaItem] {
        try rows(json, allowArray: allowArray).map(media)
    }
    static func page(_ json: Any) throws -> PagedItems {
        let object = try object(json)
        guard let number = object["TotalRecordCount"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
              number.doubleValue >= 0, number.doubleValue < Double(Int.max),
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { throw APIError.malformedResponse }
        let items = try items(json)
        guard number.intValue >= items.count else { throw APIError.malformedResponse }
        return PagedItems(items: items, total: number.intValue, returned: items.count)
    }
}
