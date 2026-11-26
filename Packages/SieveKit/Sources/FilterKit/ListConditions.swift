/// Each list gets a fresh stack so an unterminated branch cannot affect the next one.
struct ListConditions {
    private struct Branch {
        let parentActive: Bool
        let condition: Bool
        var inElse = false

        var isActive: Bool { parentActive && (condition != inElse) }
    }

    private var branches: [Branch] = []

    var isActive: Bool { branches.last?.isActive ?? true }

    mutating func apply(_ line: String) {
        let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        switch fields.first {
        case "!#if":
            var expression = ListConditionExpression(rest: fields.dropFirst().first ?? "")
            branches.append(Branch(parentActive: isActive, condition: expression.evaluate()))
        case "!#else":
            if let index = branches.indices.last { branches[index].inElse = true }
        case "!#endif":
            _ = branches.popLast()
        default:
            break
        }
    }
}

private struct ListConditionExpression {
    var rest: Substring

    mutating func evaluate() -> Bool {
        guard let value = parseOr(depth: 0) else { return false }
        return value && rest.allSatisfy(\.isWhitespace)
    }

    private mutating func parseOr(depth: Int) -> Bool? {
        guard var value = parseAnd(depth: depth) else { return nil }
        while consume("||") {
            guard let next = parseAnd(depth: depth) else { return nil }
            value = value || next
        }
        return value
    }

    private mutating func parseAnd(depth: Int) -> Bool? {
        guard var value = parseTerm(depth: depth) else { return nil }
        while consume("&&") {
            guard let next = parseTerm(depth: depth) else { return nil }
            value = value && next
        }
        return value
    }

    private mutating func parseTerm(depth: Int) -> Bool? {
        // Bound recursion on filter lists supplied by publishers or users.
        guard depth < 64 else { return nil }
        var negate = false
        while consume("!") { negate.toggle() }
        let value: Bool
        if consume("(") {
            guard let nested = parseOr(depth: depth + 1), consume(")") else { return nil }
            value = nested
        } else {
            let token = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            guard !token.isEmpty else { return nil }
            rest = rest.dropFirst(token.count)
            value = token == "env_mobile" || token == "env_safari"
        }
        return value != negate
    }

    private mutating func consume(_ token: String) -> Bool {
        rest = rest.drop(while: \.isWhitespace)
        guard rest.hasPrefix(token) else { return false }
        rest = rest.dropFirst(token.count)
        return true
    }
}
