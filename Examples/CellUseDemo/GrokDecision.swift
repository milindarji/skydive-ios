import Foundation

/// One phone step chosen by Grok for the current screenshot.
enum GrokDecision: Equatable {
    case tap(x: Double, y: Double)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double)
    case type(String)
    case home
    case listen(reply: String)
    case stop

    static func parse(_ raw: String) throws -> GrokDecision {
        let json = try object(in: raw)
        let action = (json["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch action {
        case "tap":
            return .tap(x: try unit(json["x"], name: "x"), y: try unit(json["y"], name: "y"))
        case "swipe", "scroll_down", "scroll_up":
            if action == "scroll_down" { return .swipe(fromX: 0.5, fromY: 0.72, toX: 0.5, toY: 0.32) }
            if action == "scroll_up" { return .swipe(fromX: 0.5, fromY: 0.32, toX: 0.5, toY: 0.72) }
            return .swipe(
                fromX: try unit(json["fromX"] ?? json["from_x"], name: "fromX"),
                fromY: try unit(json["fromY"] ?? json["from_y"], name: "fromY"),
                toX: try unit(json["toX"] ?? json["to_x"], name: "toX"),
                toY: try unit(json["toY"] ?? json["to_y"], name: "toY")
            )
        case "type":
            let text = (json["text"] as? String) ?? ""
            guard !text.isEmpty, text.utf8.count <= 32, text.utf8.allSatisfy({ (32...126).contains($0) }) else {
                throw GrokDecisionError.invalid
            }
            return .type(text)
        case "home":
            return .home
        case "listen", "done", "wait":
            let reply = ((json["reply"] as? String) ?? (json["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .listen(reply: String(reply.prefix(180)))
        case "stop":
            return .stop
        default:
            throw GrokDecisionError.invalid
        }
    }

    private static func object(in raw: String) throws -> [String: Any] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let slice: String
        if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end {
            slice = String(trimmed[start...end])
        } else {
            throw GrokDecisionError.invalid
        }
        guard let data = slice.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GrokDecisionError.invalid
        }
        return json
    }

    private static func unit(_ value: Any?, name: String) throws -> Double {
        let number: Double?
        if let value = value as? Double { number = value }
        else if let value = value as? Int { number = Double(value) }
        else if let value = value as? NSNumber { number = value.doubleValue }
        else { number = nil }
        guard let number, number.isFinite, (0.02...0.98).contains(number) else {
            throw GrokDecisionError.invalid
        }
        _ = name
        return number
    }
}

enum GrokDecisionError: Error {
    case invalid
}
