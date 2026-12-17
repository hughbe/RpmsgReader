//
//  RightsLicense.swift
//  RpmsgReader
//

import Foundation
import Inflate

/// The publishing licence of rights-protected content ([MS-RMPR] 2.2.9.7), which says who protected it, when, with
/// which rights template, and which server gives out the keys to read it.
///
/// The licence is XrML. Its `BODY` is readable without a key, apart from the rights themselves, which are encrypted
/// for the licensing server in `AUTHENTICATEDDATA`. A licence is often stored with the certificates that issued it,
/// one `XrML` element after another, and `certificates` has each of them.
public struct RightsLicense: Sendable, Hashable {
    /// The licence's XML, as stored.
    public var xml: String
    /// Each top-level `XrML` element in `xml`. The publishing licence usually comes first.
    public var certificates: [XrMLElement]

    /// Reads a licence's XML. Throws if it has no `XrML` element.
    public init(xml: String) throws {
        self.xml = xml
        certificates = XMLReader.elements(in: xml).filter { $0.name == "XrML" }
        guard !certificates.isEmpty else {
            throw RpmsgError.noLicense
        }
    }

    /// Reads a licence stored as UTF-8, or as UTF-16 with a byte order mark.
    public init(data: Data) throws {
        try self.init(xml: RightsLicense.text(data))
    }

    /// Reads the licence in the value of an Outlook message's `PidNameRightsManagementLicense` property
    /// ([MS-OXORMMS] 2.2.1.2), which Outlook keeps so it can show who protected a message before opening it.
    ///
    /// Pass the first value of the property, which holds zlib data. Decompressed, it is a 4-byte count of UTF-16 code
    /// units followed by the licence in UTF-16. Data in the block format of an .rpmsg file is read too.
    public init(rightsManagementLicense value: Data) throws {
        let decompressed: Data
        if value.count >= 4, value.prefix(4).elementsEqual([0xA0, 0x0F, 0x00, 0x00]) {
            decompressed = try RpmsgFile.decompressBlocks(value).data
        } else if value.starts(with: RpmsgFile.prefix) {
            decompressed = try RpmsgFile.decompress(value)
        } else {
            do {
                decompressed = try Inflate.zlib(value)
            } catch {
                throw RpmsgError.decompressionFailed(String(describing: error))
            }
        }

        guard decompressed.count >= 4 else {
            throw RpmsgError.noLicense
        }
        let length = decompressed.prefix(4).enumerated().reduce(0) { $0 | Int($1.element) << ($1.offset * 8) }
        if length > 0, 4 + length * 2 <= decompressed.count {
            let utf16 = decompressed.dropFirst(4).prefix(length * 2)
            try self.init(xml: String(decoding: utf16.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)).map(UInt16.init(littleEndian:)) }, as: UTF16.self))
        } else {
            try self.init(data: decompressed)
        }
    }

    static func text(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) {
            return String(decoding: data.dropFirst(2).withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)).map(UInt16.init(littleEndian:)) }, as: UTF16.self)
        }
        if data.starts(with: [0xFE, 0xFF]) {
            return String(decoding: data.dropFirst(2).withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)).map(UInt16.init(bigEndian:)) }, as: UTF16.self)
        }
        let bytes = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - The publishing licence

    /// The publishing licence: the first certificate whose `BODY` has the type "Microsoft Rights Label", or the first
    /// certificate if none has.
    public var publishingLicense: XrMLElement {
        return certificates.first { $0["BODY"]?.attributes["type"] == "Microsoft Rights Label" } ?? certificates[0]
    }

    private var body: XrMLElement? {
        return publishingLicense["BODY"]
    }

    /// When the content was protected, from `ISSUEDTIME`, which is in UTC.
    public var issuedTime: Date? {
        return body?["ISSUEDTIME"]?.trimmedText.flatMap(RightsLicense.date)
    }

    /// The person who protected the content, from the `OWNER` in `WORK`'s `METADATA`. This is usually an email address.
    public var owner: String? {
        return body?.element(atPath: "WORK/METADATA/OWNER/OBJECT/NAME")?.trimmedText
    }

    /// Who issued the licence, from `ISSUER`. This is the person who protected the content, as their organization's
    /// server knows them, or a service that protected it for them: for a message encrypted by Microsoft 365, the
    /// Exchange Online service. `owner` is the person.
    public var issuer: RightsPrincipal? {
        return body?.element(atPath: "ISSUER/OBJECT").map(RightsPrincipal.init)
    }

    /// The ID of the protected content, from `WORK`.
    public var contentID: String? {
        return body?.element(atPath: "WORK/OBJECT/ID")?.trimmedText
    }

    /// The names and descriptions of the rights template the content was protected with, in each language the licence
    /// gives, from `DESCRIPTOR`. Empty if the content was protected with rights chosen for it rather than a template.
    public var templateDescriptions: [RightsTemplateDescription] {
        guard let name = body?.element(atPath: "DESCRIPTOR/OBJECT/NAME")?.text else {
            return []
        }
        return RightsTemplateDescription.parse(name)
    }

    /// The template's name and description in a language, by its Windows language code (LCID), such as 1033 for
    /// English (United States). If the licence has none in that language, the first it has.
    public func templateDescription(languageCode: Int? = nil) -> RightsTemplateDescription? {
        let descriptions = templateDescriptions
        return descriptions.first { $0.languageCode == languageCode } ?? descriptions.first
    }

    /// Where a program gets a licence to read the content, and the person to ask for access, from each
    /// `DISTRIBUTIONPOINT`.
    public var distributionPoints: [RightsDistributionPoint] {
        return body?.children(named: "DISTRIBUTIONPOINT").compactMap { $0["OBJECT"].map(RightsDistributionPoint.init) } ?? []
    }

    /// The address of the licensing server inside the organization that protected the content.
    public var licensingURL: URL? {
        return distributionPoint(type: "License-Acquisition-URL")?.url
    }

    /// The address of the licensing server for people outside the organization.
    public var extranetLicensingURL: URL? {
        return distributionPoint(type: "Extranet-License-Acquisition-URL")?.url
    }

    /// The person to ask for access to the content, from the `DISTRIBUTIONPOINT` of type "Referral-Info". Its `email`
    /// is their email address. It may have no name.
    public var referral: RightsDistributionPoint? {
        return distributionPoint(type: "Referral-Info")
    }

    private func distributionPoint(type: String) -> RightsDistributionPoint? {
        return distributionPoints.first { $0.type == type }
    }

    /// Reads "YYYY-MM-DDTHH:MM", with or without seconds and a "Z", as UTC.
    static func date(_ text: String) -> Date? {
        let digits = Array(text.utf8)
        func number(_ start: Int, _ length: Int) -> Int? {
            guard start + length <= digits.count else {
                return nil
            }
            var value = 0
            for byte in digits[start..<(start + length)] {
                let digit = byte &- 0x30
                guard digit < 10 else {
                    return nil
                }
                value = value * 10 + Int(digit)
            }
            return value
        }
        guard digits.count >= 16, digits[4] == UInt8(ascii: "-"), digits[7] == UInt8(ascii: "-"),
              digits[10] == UInt8(ascii: "T") || digits[10] == UInt8(ascii: " "), digits[13] == UInt8(ascii: ":"),
              let year = number(0, 4), let month = number(5, 2), let day = number(8, 2), let hour = number(11, 2),
              let minute = number(14, 2), (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60 else {
            return nil
        }
        var second = 0
        if digits.count >= 19, digits[16] == UInt8(ascii: ":") {
            guard let value = number(17, 2), value <= 60 else {
                return nil
            }
            second = value
        }

        // Days since 1970-01-01 in the proleptic Gregorian calendar (Howard Hinnant's days_from_civil).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        return Date(timeIntervalSince1970: TimeInterval(days * 86_400 + hour * 3_600 + minute * 60 + second))
    }
}

/// A person, group or server named in a licence: an `OBJECT` element with an `ID`, `NAME` and `ADDRESS`.
public struct RightsPrincipal: Sendable, Hashable {
    /// The object's type, such as "Group-Identity" for a person or group, or "MS-DRM-Server" for a licensing server.
    public var type: String?
    /// The object's ID, such as a Windows security identifier ("S-1-5-21-…") or a GUID.
    public var id: String?
    /// The kind of ID, such as "Windows", "Federation", "Passport" or "MS-GUID".
    public var idType: String?
    /// The object's name. For a person, this is usually their email address.
    public var name: String?
    /// The object's address, such as a server's URL.
    public var address: String?

    public init(type: String? = nil, id: String? = nil, idType: String? = nil, name: String? = nil, address: String? = nil) {
        self.type = type
        self.id = id
        self.idType = idType
        self.name = name
        self.address = address
    }

    init(_ object: XrMLElement) {
        type = object.attributes["type"]
        id = object["ID"]?.trimmedText
        idType = object["ID"]?.attributes["type"]
        name = object["NAME"]?.trimmedText
        address = object["ADDRESS"]?.trimmedText
    }
}

/// A `DISTRIBUTIONPOINT` in a licence ([MS-RMPR] 2.2.9.7.3): a licensing server, or the person to ask for access.
public struct RightsDistributionPoint: Sendable, Hashable {
    /// "License-Acquisition-URL" for the licensing server inside the organization, "Extranet-License-Acquisition-URL"
    /// for the server for people outside it, or "Referral-Info" for the person to ask for access.
    public var type: String?
    /// "DRM Server Cluster" for a server, or the person's name for "Referral-Info".
    public var name: String?
    /// The server's URL, or the person's email address for "Referral-Info".
    public var address: String?
    /// The kind of address: "URL" or "email_alias".
    public var addressType: String?

    public init(type: String? = nil, name: String? = nil, address: String? = nil, addressType: String? = nil) {
        self.type = type
        self.name = name
        self.address = address
        self.addressType = addressType
    }

    init(_ object: XrMLElement) {
        type = object.attributes["type"]
        name = object["NAME"]?.trimmedText
        address = object["ADDRESS"]?.trimmedText
        addressType = object["ADDRESS"]?.attributes["type"]
    }

    /// The address as a URL, if it is a web address. Nil for an email address, which Microsoft 365 writes as a "mailto:"
    /// URL.
    public var url: URL? {
        guard let address, addressType?.caseInsensitiveCompare("email_alias") != .orderedSame,
              !address.lowercased().hasPrefix("mailto:") else {
            return nil
        }
        return URL(string: address)
    }

    /// The address as an email address, without a "mailto:" prefix, if it is one.
    public var email: String? {
        guard let address else {
            return nil
        }
        if address.lowercased().hasPrefix("mailto:") {
            return String(address.dropFirst(7))
        }
        return addressType?.caseInsensitiveCompare("email_alias") == .orderedSame || address.contains("@") && !address.contains("/") ? address : nil
    }
}

/// The name and description of a rights template in one language ([MS-RMPR] 2.2.9.7.1).
public struct RightsTemplateDescription: Sendable, Hashable {
    /// The Windows language code (LCID) of the language, such as 1033 for English (United States).
    public var languageCode: Int?
    /// The template's name, such as "Confidential".
    public var name: String
    /// What the template lets people do, such as "Recipients can read this message but can't forward it".
    public var description: String

    public init(languageCode: Int?, name: String, description: String) {
        self.languageCode = languageCode
        self.name = name
        self.description = description
    }

    /// Reads the text of a `DESCRIPTOR`'s `NAME`: one or more of "LCID nnnn:NAME name:DESCRIPTION description;".
    /// Text that isn't in this form is read as a name with no description.
    static func parse(_ text: String) -> [RightsTemplateDescription] {
        let text = XMLReader.trimmed(text)
        guard !text.isEmpty else {
            return []
        }
        guard text.hasPrefix("LCID ") else {
            return [RightsTemplateDescription(languageCode: nil, name: text, description: "")]
        }

        // Each entry starts with "LCID ", at the start or after a ";". A description can itself contain ";".
        var entries: [Substring] = []
        var start = text.startIndex
        var searchFrom = text.index(after: start)
        while let range = text.range(of: ";LCID ", range: searchFrom..<text.endIndex) {
            entries.append(text[start..<range.lowerBound])
            start = text.index(after: range.lowerBound)
            searchFrom = range.upperBound
        }
        entries.append(text[start...])

        return entries.compactMap { entry in
            var entry = entry.dropFirst(5)
            if entry.hasSuffix(";") {
                entry = entry.dropLast()
            }
            guard let nameRange = entry.range(of: ":NAME ") else {
                return nil
            }
            let code = Int(entry[..<nameRange.lowerBound].trimmingCharacters(in: .whitespaces))
            let rest = entry[nameRange.upperBound...]
            if let descriptionRange = rest.range(of: ":DESCRIPTION ") {
                return RightsTemplateDescription(languageCode: code, name: String(rest[..<descriptionRange.lowerBound]),
                                                 description: String(rest[descriptionRange.upperBound...]))
            }
            return RightsTemplateDescription(languageCode: code, name: String(rest), description: "")
        }
    }
}
