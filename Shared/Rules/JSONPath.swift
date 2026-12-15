import Foundation

public enum JSONPathError: Error, Equatable {
    case invalidPath(String)
    case unsupportedSyntax(String)
    case notAnObjectOrArray
    case indexOutOfRange
    case notFound
    case invalidJSON
}

/// Minimal JSONPath subset for rewrite rules: `$.a.b`, `$.a[0].b`, `$['key']`.
/// Only set and delete are supported.
public enum JSONPath {
    public enum Component: Equatable {
        case key(String)
        case index(Int)
    }

    public static func parse(_ path: String) throws -> [Component] {
        let chars = Array(path)
        guard chars.first == "$" else { throw JSONPathError.invalidPath(path) }
        var index = 1
        var components: [Component] = []
        while index < chars.count {
            let char = chars[index]
            if char == "." {
                index += 1
                guard index < chars.count else { throw JSONPathError.invalidPath(path) }
                let start = index
                while index < chars.count, chars[index] != ".", chars[index] != "[" {
                    index += 1
                }
                guard index > start else { throw JSONPathError.invalidPath(path) }
                components.append(.key(String(chars[start..<index])))
            } else if char == "[" {
                index += 1
                guard index < chars.count else { throw JSONPathError.invalidPath(path) }
                if chars[index] == "'" || chars[index] == "\"" {
                    let quote = chars[index]
                    index += 1
                    var key = ""
                    var closed = false
                    while index < chars.count {
                        let current = chars[index]
                        if current == "\\", index + 1 < chars.count {
                            key.append(chars[index + 1])
                            index += 2
                            continue
                        }
                        if current == quote {
                            closed = true
                            index += 1
                            break
                        }
                        key.append(current)
                        index += 1
                    }
                    guard closed, index < chars.count, chars[index] == "]" else {
                        throw JSONPathError.invalidPath(path)
                    }
                    index += 1
                    components.append(.key(key))
                } else {
                    let start = index
                    while index < chars.count, chars[index].isNumber {
                        index += 1
                    }
                    guard index > start, index < chars.count, chars[index] == "]" else {
                        throw JSONPathError.unsupportedSyntax(path)
                    }
                    guard let value = Int(String(chars[start..<index])) else {
                        throw JSONPathError.unsupportedSyntax(path)
                    }
                    index += 1
                    components.append(.index(value))
                }
            } else {
                throw JSONPathError.unsupportedSyntax(path)
            }
        }
        return components
    }

    public static func set(_ root: Any, at path: String, value: Any) throws -> Any {
        let components = try parse(path)
        guard !components.isEmpty else { return value }
        return try setRecursive(root, components: components[...], value: value)
    }

    public static func delete(_ root: Any, at path: String) throws -> Any {
        let components = try parse(path)
        guard !components.isEmpty else { throw JSONPathError.invalidPath(path) }
        return try deleteRecursive(root, components: components[...])
    }

    private static func setRecursive(_ current: Any, components: ArraySlice<Component>, value: Any) throws -> Any {
        guard let component = components.first else { return value }
        let rest = components.dropFirst()
        switch component {
        case .key(let key):
            guard var dictionary = current as? [String: Any] else {
                throw JSONPathError.notAnObjectOrArray
            }
            let child: Any
            if rest.isEmpty {
                dictionary[key] = value
            } else {
                let existing = dictionary[key] ?? [String: Any]()
                child = try setRecursive(existing, components: rest, value: value)
                dictionary[key] = child
            }
            return dictionary
        case .index(let index):
            guard var array = current as? [Any] else {
                throw JSONPathError.notAnObjectOrArray
            }
            guard index >= 0, index < array.count else {
                throw JSONPathError.indexOutOfRange
            }
            if rest.isEmpty {
                array[index] = value
            } else {
                array[index] = try setRecursive(array[index], components: rest, value: value)
            }
            return array
        }
    }

    private static func deleteRecursive(_ current: Any, components: ArraySlice<Component>) throws -> Any {
        guard let component = components.first else { return current }
        let rest = components.dropFirst()
        switch component {
        case .key(let key):
            guard var dictionary = current as? [String: Any] else {
                throw JSONPathError.notAnObjectOrArray
            }
            guard dictionary[key] != nil else { throw JSONPathError.notFound }
            if rest.isEmpty {
                dictionary.removeValue(forKey: key)
            } else {
                dictionary[key] = try deleteRecursive(dictionary[key]!, components: rest)
            }
            return dictionary
        case .index(let index):
            guard var array = current as? [Any] else {
                throw JSONPathError.notAnObjectOrArray
            }
            guard index >= 0, index < array.count else {
                throw JSONPathError.indexOutOfRange
            }
            if rest.isEmpty {
                array.remove(at: index)
            } else {
                array[index] = try deleteRecursive(array[index], components: rest)
            }
            return array
        }
    }
}

public enum JSONValue {
    /// Parses a rule's string value as JSON when possible, otherwise as text.
    public static func parse(_ raw: String) -> Any {
        if let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return object
        }
        return raw
    }
}
