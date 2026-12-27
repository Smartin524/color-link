import XCTest
@testable import ColorLinkCore

final class MediaDateTests: XCTestCase {
    private func item(_ dates: String) throws -> MediaItem {
        let json = """
        {"id":1,"kind":"image","name":"photo.jpg","mime":"image/jpeg","size":42,\(dates)}
        """
        return try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
    }

    func testOriginalCacheSeparatesPhones() throws {
        let photo = try item(#""modified":1700000000"#)
        let a = OriginalCache.location(photo, deviceID: "A")
        let b = OriginalCache.location(photo, deviceID: "B")
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.lastPathComponent, photo.name)
    }

    func testMigrationUsesCaptureDateRatherThanImportDate() throws {
        let photo = try item(#""taken":1600000000,"modified":1700000000,"added":1800000000"#)
        XCTAssertEqual(photo.capturedDate.timeIntervalSince1970, 1600000000)
        XCTAssertEqual(photo.added, 1800000000)
    }

    func testLegacyMetadataUsesOriginalModificationDate() throws {
        let photo = try item(#""modified":1600000000,"added":1800000000"#)
        XCTAssertNil(photo.taken)
        XCTAssertEqual(photo.capturedDate.timeIntervalSince1970, 1600000000)
    }

    func testMissingOrZeroDatesFallBackSafely() throws {
        XCTAssertEqual(try item(#""taken":0,"modified":0,"added":1800000000"#).capturedDate.timeIntervalSince1970, 1800000000)
        XCTAssertEqual(try item(#""modified":0"#).capturedDate.timeIntervalSince1970, 0)
    }

    func testProtocolMetadataVersionDecodesWithoutBreakingOldServer() throws {
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(MediaPage.self, from: Data(#"{"total":0,"items":[]}"#.utf8)).metadataVersion)
        XCTAssertEqual(try decoder.decode(MediaPage.self, from: Data(#"{"total":0,"items":[],"metadataVersion":1}"#.utf8)).metadataVersion, 1)
    }
}

final class DisplayRuleTests: XCTestCase {
    func testNewestFirstUsesCaptureThenModifiedThenID() throws {
        func item(_ id: Int, _ dates: String) throws -> MediaItem {
            try JSONDecoder().decode(MediaItem.self, from: Data(
                #"{"id":\#(id),"kind":"image","name":"p","mime":"image/jpeg","size":1,\#(dates)}"#.utf8))
        }
        let items = [
            try item(1, #""taken":100,"modified":900,"added":900"#), // 刚存进来的旧图
            try item(2, #""modified":500,"added":950"#),
            try item(3, #""taken":500,"modified":1"#),
            try item(4, #""taken":800,"modified":1"#),
        ]
        XCTAssertEqual(items.newestFirst().map(\.id), [4, 3, 2, 1])
    }

    func testShortPhoneName() {
        XCTAssertEqual(shortPhoneName("OPPO Find X9 Ultra 卫星通信版"), "Find X9 Ultra")
        XCTAssertEqual(shortPhoneName("oppo Find X8 Ultra"), "Find X8 Ultra")
        XCTAssertEqual(shortPhoneName("Pixel 12"), "Pixel 12")
        XCTAssertEqual(shortPhoneName("OPPO"), "OPPO")
    }
}
