import Foundation
import XCTest
@testable import RpmsgReader

final class RpmsgReaderTests: XCTestCase {
    func resource(_ name: String) throws -> Data {
        // Looks up the folder, not the file: a lookup in a subfolder crashes in Foundation on Linux with Swift 5.9.
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Resources", withExtension: nil)).appendingPathComponent("\(name)")
        return try Data(contentsOf: url)
    }

    func testReadsProtectedMessage() throws {
        let file = try RpmsgFile(data: resource("protected.rpmsg"))
        XCTAssertEqual(file.issues, [])
        XCTAssertEqual(file.compoundFile.warnings, [])
        XCTAssertEqual(file.contentLength, 16 * 1500 - 37)
        XCTAssertEqual(file.encryptedContentCount, 16 * 1500)
        XCTAssertEqual(try file.encryptedContent().count, 16 * 1500)
        XCTAssertEqual(try RpmsgFile.decompress(resource("protected.rpmsg")), try resource("protected.cfb"))

        let license = try XCTUnwrap(file.license)
        XCTAssertEqual(license.certificates.count, 2)
        XCTAssertEqual(license.certificates[1]["BODY"]?.attributes["type"], "Microsoft Client Licensor Certificate")
        XCTAssertEqual(license.certificates[1]["BODY"]?.text, "<not an element>")
        checkPublishingLicense(license)
    }

    func checkPublishingLicense(_ license: RightsLicense, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(license.publishingLicense["BODY"]?.attributes["type"], "Microsoft Rights Label", file: file, line: line)
        XCTAssertEqual(license.issuedTime, Date(timeIntervalSince1970: 1_793_714_700), file: file, line: line)
        XCTAssertEqual(license.owner, "alice@example.com", file: file, line: line)
        XCTAssertEqual(license.issuer, RightsPrincipal(type: "Group-Identity", id: "S-1-5-21-2127521184-1604012920-1887927527-1118",
                                                       idType: "Windows", name: "alice@example.com"), file: file, line: line)
        XCTAssertEqual(license.contentID, "{09D39708-1B2A-4C3D-8E4F-5A6B7C8D9E0F}", file: file, line: line)
        XCTAssertEqual(license.templateDescriptions, [
            RightsTemplateDescription(languageCode: 1033, name: "Example - Confidential",
                                      description: "Recipients can read this message but can't forward, print or copy it."),
            RightsTemplateDescription(languageCode: 1036, name: "Exemple - Confidentiel", description: "Les destinataires peuvent lire ce message."),
        ], file: file, line: line)
        XCTAssertEqual(license.templateDescription(languageCode: 1036)?.name, "Exemple - Confidentiel", file: file, line: line)
        XCTAssertEqual(license.templateDescription(languageCode: 2057)?.name, "Example - Confidential", file: file, line: line)
        XCTAssertEqual(license.licensingURL, URL(string: "https://rms.example.com/_wmcs/licensing"), file: file, line: line)
        XCTAssertEqual(license.extranetLicensingURL, URL(string: "https://rms.example.net/_wmcs/licensing"), file: file, line: line)
        XCTAssertEqual(license.referral?.name, "Alice Smith & Co", file: file, line: line)
        XCTAssertEqual(license.referral?.email, "alice@example.com", file: file, line: line)
        XCTAssertNil(license.referral?.url, file: file, line: line)
        XCTAssertEqual(license.distributionPoints.count, 3, file: file, line: line)
        XCTAssertEqual(license.publishingLicense.element(atPath: "BODY/AUTHENTICATEDDATA")?.attributes["id"], "Encrypted-Rights-Data", file: file, line: line)
    }

    func testReadsRawDeflateBlocksAndAnXMLDeclaration() throws {
        let file = try RpmsgFile(data: resource("raw-deflate.rpmsg"))
        XCTAssertEqual(file.issues, [])
        XCTAssertEqual(file.encryptedContentCount, 64)
        let license = try XCTUnwrap(file.license)
        XCTAssertEqual(license.certificates.count, 1)
        checkPublishingLicense(license)
    }

    func testReadsOneStreamCutIntoBlocks() throws {
        for name in ["one-stream.rpmsg", "one-stream-finished.rpmsg"] {
            let file = try RpmsgFile(data: resource(name))
            XCTAssertEqual(file.issues, [], name)
            XCTAssertEqual(try RpmsgFile.decompress(resource(name)), try resource("protected.cfb"), name)
            checkPublishingLicense(try XCTUnwrap(file.license))
        }
    }

    func testReadsTheLicenseProperty() throws {
        let license = try RightsLicense(rightsManagementLicense: resource("license-property.bin"))
        checkPublishingLicense(license)
    }

    func testDamagedFiles() throws {
        let data = try resource("protected.rpmsg")
        XCTAssertThrowsError(try RpmsgFile(data: Data())) { XCTAssertEqual($0 as? RpmsgError, .invalidPrefix) }
        XCTAssertThrowsError(try RpmsgFile(data: data.prefix(8))) { XCTAssertEqual($0 as? RpmsgError, .invalidBlockHeader(offset: 0)) }
        var badHeader = data
        badHeader[8] = 0
        XCTAssertThrowsError(try RpmsgFile(data: badHeader)) { XCTAssertEqual($0 as? RpmsgError, .invalidBlockHeader(offset: 0)) }
        var badFirstBlock = data
        badFirstBlock.replaceSubrange(20..<40, with: [UInt8](repeating: 0xFF, count: 20))
        XCTAssertThrowsError(try RpmsgFile(data: badFirstBlock)) {
            guard case .decompressionFailed? = $0 as? RpmsgError else {
                return XCTFail("\($0)")
            }
        }

        // A truncated file keeps the blocks before the damage. The compound file's directory and FAT are at the end, so
        // there's no compound file left to read.
        let (truncated, issues) = try RpmsgFile.decompressFile(data.prefix(data.count - 100))
        XCTAssertEqual(truncated.count % 4096, 0)
        XCTAssertEqual(issues.count, 1)
        XCTAssertTrue(issues[0].hasPrefix("Block "), issues[0])
        XCTAssertThrowsError(try RpmsgFile(data: data.prefix(data.count - 100))) {
            guard case .notACompoundFile? = $0 as? RpmsgError else {
                return XCTFail("\($0)")
            }
        }

        // Random damage throws or gives a file, but never crashes.
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var damaged = data
            for _ in 0..<Int.random(in: 1...8, using: &generator) {
                damaged[Int.random(in: 8..<damaged.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
            _ = try? RpmsgFile(data: damaged)
        }
    }

    func testFindsTheLicenseWithoutItsHeader() throws {
        let xml = Array(#"<XrML version="1.2"><BODY type="Microsoft Rights Label"><ISSUEDTIME>2026-01-02T03:04:05</ISSUEDTIME></BODY></XrML>"#.utf8)
        let (found, issue) = try RpmsgFile.licenseXML(Data([1, 2, 3] + xml + [0, 0, 0]))
        XCTAssertEqual(found, Data(xml))
        XCTAssertNotNil(issue)
        XCTAssertEqual(try RightsLicense(data: found).issuedTime, Date(timeIntervalSince1970: 1_767_323_045))
        XCTAssertThrowsError(try RpmsgFile.licenseXML(Data([1, 2, 3])))
    }

    func testReadsXML() {
        let elements = XMLReader.elements(in: """
        <?xml version="1.0"?><!DOCTYPE a [<!ENTITY x "y">]><!-- comment -->
        <A one="1" two='&lt;2&gt;' three=3>x &amp;&#65;&#x42;&unknown; <B/><C>c</C>tail</A>
        <D><E><F>unclosed</D><G attr>
        """)
        XCTAssertEqual(elements.map(\.name), ["A", "D", "G"])
        XCTAssertEqual(elements[0].attributes, ["one": "1", "two": "<2>", "three": "3"])
        XCTAssertEqual(elements[0].text, "x &AB&unknown; tail")
        XCTAssertEqual(elements[0].children.map(\.name), ["B", "C"])
        XCTAssertEqual(elements[0]["C"]?.text, "c")
        XCTAssertEqual(elements[1].element(atPath: "E/F")?.text, "unclosed")
        XCTAssertEqual(elements[2].attributes, ["attr": ""])
        XCTAssertEqual(XMLReader.elements(in: "<").count, 0)
        XCTAssertEqual(XMLReader.elements(in: "<a><![CDATA[x").first?.text, "x")
    }

    func testReadsAMicrosoft365License() throws {
        // As Microsoft 365 writes them: a service as the issuer, the invariant language (127), and the person to ask
        // for access as a "mailto:" URL with no name.
        let license = try RightsLicense(xml: """
        <?xml version="1.0"?><XrML version="1.2" xmlns=""><BODY type="Microsoft Rights Label" version="3.0">\
        <ISSUEDTIME>2026-03-04T05:06</ISSUEDTIME><DESCRIPTOR><OBJECT><ID type="MS-GUID">{1}</ID><NAME>LCID 127:NAME \
        Encrypt:DESCRIPTION Only recipients can read this message.;</NAME></OBJECT></DESCRIPTOR><ISSUER><OBJECT \
        type="Group-Identity"><ID type="Federation">EXO.service@example.com</ID><NAME>EXO.service@example.com</NAME>\
        </OBJECT></ISSUER><DISTRIBUTIONPOINT><OBJECT type="Referral-Info"><ID type="MS-GUID">{2}</ID><ADDRESS \
        type="URL">mailto:bob@example.com</ADDRESS></OBJECT></DISTRIBUTIONPOINT><WORK><OBJECT><ID type="MS-GUID">{3}\
        </ID></OBJECT><METADATA><OWNER><OBJECT><ID type="Federation"/><NAME>bob@example.com</NAME></OBJECT></OWNER>\
        </METADATA></WORK></BODY></XrML><XrML version="1.2"><BODY type="LICENSE"></BODY></XrML>
        """)
        XCTAssertEqual(license.certificates.count, 2)
        XCTAssertEqual(license.owner, "bob@example.com")
        XCTAssertEqual(license.issuer?.idType, "Federation")
        XCTAssertEqual(license.templateDescription(languageCode: 1033)?.name, "Encrypt")
        XCTAssertEqual(license.templateDescription()?.languageCode, 127)
        XCTAssertEqual(license.referral?.email, "bob@example.com")
        XCTAssertNil(license.referral?.url)
        XCTAssertNil(license.referral?.name)
    }

    func testTemplateDescriptions() {
        XCTAssertEqual(RightsTemplateDescription.parse("Do Not Forward"), [RightsTemplateDescription(languageCode: nil, name: "Do Not Forward", description: "")])
        XCTAssertEqual(RightsTemplateDescription.parse("LCID 1033:NAME A:DESCRIPTION b; c;LCID 1031:NAME D;"), [
            RightsTemplateDescription(languageCode: 1033, name: "A", description: "b; c"),
            RightsTemplateDescription(languageCode: 1031, name: "D", description: ""),
        ])
        XCTAssertEqual(RightsTemplateDescription.parse("  "), [])
    }

    func testDates() {
        XCTAssertEqual(RightsLicense.date("1970-01-01T00:00"), Date(timeIntervalSince1970: 0))
        XCTAssertEqual(RightsLicense.date("2000-02-29T12:30:15Z"), Date(timeIntervalSince1970: 951_827_415))
        XCTAssertNil(RightsLicense.date("2000-13-01T00:00"))
        XCTAssertNil(RightsLicense.date("yesterday"))
    }
}
