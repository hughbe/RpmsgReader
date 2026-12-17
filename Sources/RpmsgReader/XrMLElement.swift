//
//  XrMLElement.swift
//  RpmsgReader
//

import Foundation

/// An element of a licence's XML, with its attributes, text and child elements.
///
/// Licences are written in XrML 1.2 ([MS-RMPR] 2.2.9), whose element names are in upper case, such as `BODY`,
/// `ISSUEDTIME` and `DISTRIBUTIONPOINT`.
public struct XrMLElement: Sendable, Hashable {
    /// The element's name.
    public var name: String
    /// The element's attributes, by name.
    public var attributes: [String: String]
    /// The text directly inside the element, outside its child elements, with entities and character references
    /// replaced.
    public var text: String
    /// The element's child elements, in order.
    public var children: [XrMLElement]

    public init(name: String, attributes: [String: String] = [:], text: String = "", children: [XrMLElement] = []) {
        self.name = name
        self.attributes = attributes
        self.text = text
        self.children = children
    }

    /// The first child element with this name.
    public subscript(name: String) -> XrMLElement? {
        return children.first { $0.name == name }
    }

    /// The child elements with this name.
    public func children(named name: String) -> [XrMLElement] {
        return children.filter { $0.name == name }
    }

    /// The element at a path of names separated by "/", below this element: `element(atPath: "WORK/METADATA/OWNER")`.
    /// Each step takes the first child with that name.
    public func element(atPath path: String) -> XrMLElement? {
        var current = self
        for name in path.split(separator: "/") {
            guard let next = current[String(name)] else {
                return nil
            }
            current = next
        }
        return current
    }

    /// The element's text without spaces and line breaks at either end, or nil if that leaves nothing.
    public var trimmedText: String? {
        let trimmed = XMLReader.trimmed(text)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Reads XML into elements. It reads elements, attributes, text, CDATA sections and character references, and skips
/// declarations, processing instructions, comments and document types. It doesn't check that the XML is well formed:
/// an end tag closes the element it names and any element inside it that is still open, and elements still open at
/// the end of the text are closed there.
///
/// It reads several top-level elements one after another, as a licence chain is stored.
enum XMLReader {
    static func elements(in text: String) -> [XrMLElement] {
        var text = text
        return text.withUTF8 { elements(in: $0) }
    }

    static func elements(in bytes: UnsafeBufferPointer<UInt8>) -> [XrMLElement] {
        var topLevel: [XrMLElement] = []
        var stack: [XrMLElement] = []
        var index = 0
        let count = bytes.count

        func close() {
            let element = stack.removeLast()
            if stack.isEmpty {
                topLevel.append(element)
            } else {
                stack[stack.count - 1].children.append(element)
            }
        }

        func hasPrefix(_ prefix: StaticString, at position: Int) -> Bool {
            let length = prefix.utf8CodeUnitCount
            guard position + length <= count else {
                return false
            }
            return memcmp(bytes.baseAddress! + position, prefix.utf8Start, length) == 0
        }

        /// The index just after the next occurrence of `terminator`, or the end of the text.
        func skip(past terminator: StaticString, from position: Int) -> Int {
            var position = position
            while position < count {
                if hasPrefix(terminator, at: position) {
                    return position + terminator.utf8CodeUnitCount
                }
                position += 1
            }
            return count
        }

        func isNameByte(_ byte: UInt8) -> Bool {
            return !(byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x2F || byte == 0x3E ||
                     byte == 0x3D || byte == 0x3C)
        }

        func isSpace(_ byte: UInt8) -> Bool {
            return byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }

        while index < count {
            guard bytes[index] == UInt8(ascii: "<") else {
                let start = index
                while index < count, bytes[index] != UInt8(ascii: "<") {
                    index += 1
                }
                if !stack.isEmpty {
                    stack[stack.count - 1].text += decode(UnsafeBufferPointer(rebasing: bytes[start..<index]))
                }
                continue
            }

            if hasPrefix("<!--", at: index) {
                index = skip(past: "-->", from: index + 4)
            } else if hasPrefix("<![CDATA[", at: index) {
                let start = index + 9
                index = skip(past: "]]>", from: start)
                let end = index == count && !hasPrefix("]]>", at: max(count - 3, 0)) ? count : index - 3
                if !stack.isEmpty, end > start {
                    stack[stack.count - 1].text += String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]), as: UTF8.self)
                }
            } else if hasPrefix("<?", at: index) {
                index = skip(past: "?>", from: index + 2)
            } else if hasPrefix("<!", at: index) {
                // A document type, which may have an internal subset in brackets.
                var depth = 0
                index += 2
                while index < count {
                    let byte = bytes[index]
                    index += 1
                    if byte == UInt8(ascii: "[") {
                        depth += 1
                    } else if byte == UInt8(ascii: "]") {
                        depth -= 1
                    } else if byte == UInt8(ascii: ">") && depth <= 0 {
                        break
                    }
                }
            } else if hasPrefix("</", at: index) {
                let start = index + 2
                index = start
                while index < count, isNameByte(bytes[index]) {
                    index += 1
                }
                let name = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<index]), as: UTF8.self)
                index = skip(past: ">", from: index)
                if let open = stack.lastIndex(where: { $0.name == name }) {
                    while stack.count > open {
                        close()
                    }
                }
            } else {
                // A start tag.
                let start = index + 1
                index = start
                while index < count, isNameByte(bytes[index]) {
                    index += 1
                }
                guard index > start else {
                    // A "<" that doesn't begin a tag is text.
                    if !stack.isEmpty {
                        stack[stack.count - 1].text += "<"
                    }
                    continue
                }
                var element = XrMLElement(name: String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<index]), as: UTF8.self))
                var isEmpty = false
                while index < count {
                    while index < count, isSpace(bytes[index]) {
                        index += 1
                    }
                    guard index < count else {
                        break
                    }
                    if bytes[index] == UInt8(ascii: ">") {
                        index += 1
                        break
                    }
                    if hasPrefix("/>", at: index) {
                        index += 2
                        isEmpty = true
                        break
                    }
                    let nameStart = index
                    while index < count, isNameByte(bytes[index]) {
                        index += 1
                    }
                    guard index > nameStart else {
                        // A stray byte, such as "/" not followed by ">".
                        index += 1
                        continue
                    }
                    let attributeName = String(decoding: UnsafeBufferPointer(rebasing: bytes[nameStart..<index]), as: UTF8.self)
                    while index < count, isSpace(bytes[index]) {
                        index += 1
                    }
                    var value = ""
                    if index < count, bytes[index] == UInt8(ascii: "=") {
                        index += 1
                        while index < count, isSpace(bytes[index]) {
                            index += 1
                        }
                        if index < count, bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'") {
                            let quote = bytes[index]
                            index += 1
                            let valueStart = index
                            while index < count, bytes[index] != quote {
                                index += 1
                            }
                            value = decode(UnsafeBufferPointer(rebasing: bytes[valueStart..<index]))
                            index = min(index + 1, count)
                        } else {
                            let valueStart = index
                            while index < count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: ">") {
                                index += 1
                            }
                            value = decode(UnsafeBufferPointer(rebasing: bytes[valueStart..<index]))
                        }
                    }
                    element.attributes[attributeName] = value
                }
                stack.append(element)
                if isEmpty {
                    close()
                }
            }
        }
        while !stack.isEmpty {
            close()
        }
        return topLevel
    }

    /// The text with the predefined entities (`&amp;`, `&lt;`, `&gt;`, `&quot;` and `&apos;`) and character references
    /// such as `&#233;` and `&#xE9;` replaced. Other references are kept as written.
    static func decode(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        guard bytes.contains(UInt8(ascii: "&")) else {
            return String(decoding: bytes, as: UTF8.self)
        }
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "&"), let end = bytes[index...].prefix(12).firstIndex(of: UInt8(ascii: ";")) else {
                result.append(byte)
                index += 1
                continue
            }
            let name = UnsafeBufferPointer(rebasing: bytes[(index + 1)..<end])
            if let replacement = entity(name) {
                result.append(contentsOf: replacement)
                index = end + 1
            } else {
                result.append(byte)
                index += 1
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func entity(_ name: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
        switch String(decoding: name, as: UTF8.self) {
        case "amp":
            return [UInt8(ascii: "&")]
        case "lt":
            return [UInt8(ascii: "<")]
        case "gt":
            return [UInt8(ascii: ">")]
        case "quot":
            return [UInt8(ascii: "\"")]
        case "apos":
            return [UInt8(ascii: "'")]
        case let reference where reference.hasPrefix("#"):
            let digits = reference.dropFirst()
            let value: UInt32?
            if digits.first == "x" || digits.first == "X" {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits)
            }
            guard let value, let scalar = Unicode.Scalar(value) else {
                return nil
            }
            return Array(String(Character(scalar)).utf8)
        default:
            return nil
        }
    }

    static func trimmed(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        func isSpace(_ byte: UInt8) -> Bool {
            return byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }
        while start < end, isSpace(utf8[start]) {
            start = utf8.index(after: start)
        }
        while end > start, isSpace(utf8[utf8.index(before: end)]) {
            end = utf8.index(before: end)
        }
        return String(text[start..<end])
    }
}
