import XCTest
@testable import ScrollStitchCore

final class ProductInformationTests: XCTestCase {
    func testOfflineDocumentWorksWithoutPublicLinks() throws {
        let data = Data(#"{"schemaVersion":1,"policyVersion":"2026-10-17","effectiveDate":"2026-10-17","sections":[{"title":"本机处理","body":"素材保存在本机。"}]}"#.utf8)
        let info = try ProductInformation.decode(data)
        XCTAssertEqual(info.sections.first?.title, "本机处理")
        XCTAssertNil(info.supportLink)
        XCTAssertNil(info.privacyLink)
        XCTAssertNil(info.appFilingNumber)
        XCTAssertNil(info.filingLookupLink)
    }
    func testFutureAndCorruptDocumentsFailClosed() {
        for json in [#"{"schemaVersion":2,"policyVersion":"2","effectiveDate":"2026-10-17","sections":[{"title":"a","body":"b"}],"supportURL":"https://apple.com/support"}"#,
                     #"{"schemaVersion":1,"policyVersion":"1","effectiveDate":"2026-10-17","sections":[]}"#, "invalid"] {
            XCTAssertThrowsError(try ProductInformation.decode(Data(json.utf8)))
        }
    }
    func testExternalLinksOnlyAllowNonPlaceholderHTTPS() {
        for text in ["http://apple.com", "javascript:alert(1)", "file:///tmp/a", "https://user:pass@apple.com", "https://127.0.0.1", "https://[::1]", "https://app.local", "https://example.com/privacy", "https://foo.example.org", "https://apple.com:8443", " https://apple.com", "https://apple.com\n", "https://apple.com\\@local"] {
            XCTAssertNil(ProductInformation.safeHTTPS(text), text)
        }
        XCTAssertEqual(ProductInformation.safeHTTPS("https://www.apple.com/legal/privacy/")?.host, "www.apple.com")
    }
    func testOfflineEmailSupportRejectsInjectedActions() throws {
        for email in ["limingjian.yy@gmail.com", "a@b.com?bcc=other@host.com", "a@b.com\nBcc:other@host.com", "a@b.com\n", "a@b.com\r\n", "javascript:alert(1)"] {
            let object: [String: Any] = ["schemaVersion":1, "policyVersion":"2026-10-27", "effectiveDate":"2026-10-27",
                "sections":[["title":"支持", "body":"邮件支持"]], "supportEmail":email]
            let info = try ProductInformation.decode(JSONSerialization.data(withJSONObject: object))
            if email == "limingjian.yy@gmail.com" {
                XCTAssertEqual(info.supportEmailLink?.absoluteString, "mailto:" + email)
            } else { XCTAssertNil(info.supportEmailLink) }
        }
    }

    func testAppFilingNumberIncludesFixedOfficialLookupLink() throws {
        for number in ["京ICP备2026086522号-1A", "京ICP备2026000000号-1A", "京ICP备2026000000-1A"] {
            let object: [String: Any] = [
                "schemaVersion": 1, "policyVersion": "2026-11-29", "effectiveDate": "2026-11-29",
                "sections": [["title": "应用信息", "body": "在本机处理图片。"]],
                "filingNumber": number
            ]
            let info = try ProductInformation.decode(JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(info.appFilingNumber, number)
            XCTAssertEqual(info.filingLookupLink?.absoluteString, "https://beian.miit.gov.cn/")
        }
    }

    func testNullAndInvalidAppFilingNumbersStayHidden() throws {
        let values: [Any] = [
            NSNull(), "", "待备案", "京ICP备2026000000号-1", "京ICP备2026000000号-1a",
            " 京ICP备2026000000号-1A", "京ICP备2026000000号-1A\n",
            "京ICP备202600000000000000000号-1A", "https://beian.miit.gov.cn/"
        ]
        for value in values {
            let object: [String: Any] = [
                "schemaVersion": 1, "policyVersion": "2026-11-29", "effectiveDate": "2026-11-29",
                "sections": [["title": "应用信息", "body": "在本机处理图片。"]],
                "filingNumber": value
            ]
            let info = try ProductInformation.decode(JSONSerialization.data(withJSONObject: object))
            XCTAssertNil(info.appFilingNumber, String(describing: value))
            XCTAssertNil(info.filingLookupLink, String(describing: value))
            XCTAssertEqual(info.sections.first?.title, "应用信息")
        }
    }
}
