import XCTest
@testable import GradesKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Answers every request from the test's handler. Nothing reaches the network.
final class MockURLProtocol: URLProtocol {
    struct Captured {
        let request: URLRequest
        let body: Data?
    }

    static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
    static var captured: [Captured] = []
    static var failWith: URLError?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        MockURLProtocol.captured.append(Captured(request: request, body: Self.readBody(request)))
        if let error = MockURLProtocol.failWith {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let handler = MockURLProtocol.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, headers, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    /// URLSession moves the body into a stream before it reaches a URLProtocol.
    static func readBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class GradesClientTests: XCTestCase {
    let company = "4b2551e3-0000-4000-8000-000000000001"
    let review = "4b2551e3-0000-4000-8000-000000000002"
    var grades: GradesClient!

    override func setUpWithError() throws {
        MockURLProtocol.handler = nil
        MockURLProtocol.captured = []
        MockURLProtocol.failWith = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        grades = try GradesClient(apiKey: "test-key", session: URLSession(configuration: config))
    }

    func respond(_ json: String, status: Int = 200, headers: [String: String] = [:]) {
        MockURLProtocol.handler = { _ in
            (status, headers.merging(["Content-Type": "application/json"]) { a, _ in a }, Data(json.utf8))
        }
    }

    var last: MockURLProtocol.Captured { MockURLProtocol.captured.last! }

    func bodyJSON() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(last.body)) as? [String: Any])
    }

    func expectError(_ expected: GradesError, file: StaticString = #filePath, line: UInt = #line,
                     _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as GradesError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    // MARK: - Setup

    func testRejectsMissingKey() {
        XCTAssertThrowsError(try GradesClient(apiKey: "  ")) { error in
            XCTAssertEqual((error as? GradesError)?.message,
                           "Add a valid Grades.com API key. Create one at https://my.grades.com/connect.")
        }
        XCTAssertThrowsError(try GradesClient(apiKey: "has space"))
    }

    func testRejectsPlainHTTPBaseURL() {
        XCTAssertThrowsError(try GradesClient(apiKey: "k", baseURL: URL(string: "http://example.com/api")!))
    }

    // MARK: - listBusinesses

    func testListBusinesses() async throws {
        respond(#"{"data":[{"uuid":"\#(company)","name":"Acme Dental","location_nickname":"Downtown","address":{"city":"Paramus"},"website":"https://acme.example"},{"name":"no id"}]}"#)
        let businesses = try await grades.listBusinesses()
        XCTAssertEqual(businesses, [Business(id: company, name: "Acme Dental", location: "Downtown",
                                             city: "Paramus", website: "https://acme.example")])
        XCTAssertEqual(last.request.httpMethod, "GET")
        XCTAssertEqual(last.request.url?.absoluteString, "https://app.grades.com/api/v1/companies")
        XCTAssertEqual(last.request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertEqual(last.request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(last.request.value(forHTTPHeaderField: "User-Agent"), "GradesKit/0.1.0")
    }

    // MARK: - searchReviews

    func testSearchReviewsSendsFiltersAndMapsRows() async throws {
        respond(#"""
        {"data":[{"uuid":"\#(review)","source_name":"Google","rating":4,"recommendation":null,"author":"Sam","text":"Great visit","text_notice":null,"published_at":"2026-12-01T10:00:00Z","external_url":"https://g.example/r","response_text":null,"needs_reply":true}],
         "meta":{"next_cursor":"abc"}}
        """#)
        let page = try await grades.searchReviews(ReviewQuery(
            company: company.uppercased(), text: " fast+friendly ", needsReply: true, minRating: 1, maxRating: 3,
            publishedFrom: "2026-11-01", publishedTo: "2026-11-30", limit: 10, cursor: "c1"))

        XCTAssertEqual(page.nextCursor, "abc")
        XCTAssertEqual(page.reviews.count, 1)
        let first = page.reviews[0]
        XCTAssertEqual(first.id, review)
        XCTAssertEqual(first.site, "Google")
        XCTAssertEqual(first.rating, 4)
        XCTAssertEqual(first.text, "Great visit")
        XCTAssertEqual(first.needsReply, true)
        XCTAssertNil(first.reply)

        let url = try XCTUnwrap(last.request.url)
        XCTAssertEqual(url.path, "/api/v1/companies/\(company)/reviews")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query, [
            "s": "fast+friendly", "needs_reply": "true", "min_rating": "1", "max_rating": "3",
            "published_from": "2026-11-01", "published_to": "2026-11-30", "limit": "10", "cursor": "c1",
        ])
        XCTAssertTrue(url.absoluteString.contains("s=fast%2Bfriendly"))
    }

    func testSearchReviewsEmptyCursorMeansLastPage() async throws {
        respond(#"{"data":[],"meta":{"next_cursor":""}}"#)
        let page = try await grades.searchReviews(ReviewQuery(company: company))
        XCTAssertEqual(page.reviews, [])
        XCTAssertNil(page.nextCursor)
        XCTAssertTrue(last.request.url!.absoluteString.hasSuffix("/reviews?limit=25"))
    }

    func testSearchReviewsChecksInputBeforeSending() async {
        await expectError(.invalidInput("Business ID must be an ID such as 4b2551e3-0000-4000-8000-000000000000.")) {
            _ = try await self.grades.searchReviews(ReviewQuery(company: "../admin"))
        }
        await expectError(.invalidInput("Lowest rating must be a whole number from 1 to 5.")) {
            _ = try await self.grades.searchReviews(ReviewQuery(company: self.company, minRating: 0))
        }
        await expectError(.invalidInput("From date must be a date such as 2026-12-01.")) {
            _ = try await self.grades.searchReviews(ReviewQuery(company: self.company, publishedFrom: "2026-02-30"))
        }
        await expectError(.invalidInput("How many must be a whole number from 1 to 100.")) {
            _ = try await self.grades.searchReviews(ReviewQuery(company: self.company, limit: 101))
        }
        XCTAssertTrue(MockURLProtocol.captured.isEmpty)
    }

    // MARK: - reviewSummary

    func testReviewSummary() async throws {
        respond(#"{"data":{"total":12,"average_rating":4.6,"unanswered":3,"by_rating":{"5":9,"4":1,"3":1,"2":0,"1":1},"by_platform":[{"platform":"google","name":"Google","count":10}]}}"#)
        let summary = try await grades.reviewSummary(company: company, from: "2026-11-01", to: "2026-11-30")
        XCTAssertEqual(summary.total, 12)
        XCTAssertEqual(summary.averageRating, 4.6)
        XCTAssertEqual(summary.unanswered, 3)
        XCTAssertEqual(summary.byRating["5"], 9)
        XCTAssertEqual(summary.byPlatform, [.init(platform: "google", name: "Google", count: 10)])
        XCTAssertEqual(last.request.url?.query, "from=2026-11-01&to=2026-11-30")
    }

    func testReviewSummaryRejectsReversedPeriod() async {
        await expectError(.invalidInput("The first day must be before the last day.")) {
            _ = try await self.grades.reviewSummary(company: self.company, from: "2026-12-02", to: "2026-12-01")
        }
    }

    // MARK: - draftReply

    func testDraftReplyPostsInstructions() async throws {
        respond(#"{"data":{"draft":"Thank you, Sam!","needs_review":false,"remaining_this_month":41}}"#)
        let draft = try await grades.draftReply(company: company, review: review, instructions: "Mention parking")
        XCTAssertEqual(draft, ReplyDraft(draft: "Thank you, Sam!", needsReview: false, remainingThisMonth: 41))
        XCTAssertEqual(last.request.httpMethod, "POST")
        XCTAssertEqual(last.request.url?.path, "/api/v1/companies/\(company)/reviews/\(review)/reply-draft")
        XCTAssertEqual(last.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(try bodyJSON()["instructions"] as? String, "Mention parking")
    }

    func testDraftReplyWithoutDraftIsAnError() async {
        respond(#"{"data":{"draft":""}}"#)
        await expectError(.network("The draft is not ready yet. Please try again in a minute.")) {
            _ = try await self.grades.draftReply(company: self.company, review: self.review)
        }
    }

    func testDraftReplyLimitsInstructions() async {
        await expectError(.invalidInput("Instructions can have at most 1,000 characters.")) {
            _ = try await self.grades.draftReply(company: self.company, review: self.review,
                                                 instructions: String(repeating: "a", count: 1001))
        }
    }

    // MARK: - sendReviewRequest

    func testSendReviewRequestEmailOnly() async throws {
        respond(#"{"data":{"id":"rr_1","status":"scheduled","held_message":null},"meta":{"existing":false}}"#, status: 201)
        let result = try await grades.sendReviewRequest(company: company, email: " sam@example.com ", name: "Sam",
                                                        externalRef: "JOB-42", delayMinutes: 60)
        XCTAssertEqual(result, ReviewRequestResult(requestID: "rr_1", status: "scheduled", existing: false, note: nil))
        XCTAssertEqual(last.request.url?.path, "/api/v1/companies/\(company)/review-requests")
        let body = try bodyJSON()
        XCTAssertEqual(body["channels"] as? [String], ["email"])
        XCTAssertEqual(body["external_ref"] as? String, "JOB-42")
        XCTAssertEqual(body["delay_minutes"] as? Int, 60)
        let contact = try XCTUnwrap(body["contact"] as? [String: Any])
        XCTAssertEqual(contact["email"] as? String, "sam@example.com")
        XCTAssertEqual(contact["name"] as? String, "Sam")
    }

    func testSendReviewRequestReportsExisting() async throws {
        respond(#"{"data":{"id":"rr_1","status":"sent"},"meta":{"existing":true}}"#)
        let result = try await grades.sendReviewRequest(company: company, email: "sam@example.com", externalRef: "JOB-42")
        XCTAssertTrue(result.existing)
        XCTAssertNil(try bodyJSON()["delay_minutes"])
    }

    func testSendReviewRequestChecksEmail() async {
        await expectError(.invalidInput("Enter the customer's email address.")) {
            _ = try await self.grades.sendReviewRequest(company: self.company, email: "not an email")
        }
        await expectError(.invalidInput("Wait (minutes) must be a whole number from 0 to 43200.")) {
            _ = try await self.grades.sendReviewRequest(company: self.company, email: "a@b.co", delayMinutes: 50000)
        }
        XCTAssertTrue(MockURLProtocol.captured.isEmpty)
    }

    // MARK: - Errors

    func testAPIErrorUsesDetail() async {
        respond(#"{"title":"Forbidden","detail":"This key cannot reach that business."}"#, status: 403)
        await expectError(.api(status: 403, message: "This key cannot reach that business.")) {
            _ = try await self.grades.listBusinesses()
        }
    }

    func testRateLimitAddsRetryAfter() async {
        respond("{}", status: 429, headers: ["Retry-After": "30"])
        await expectError(.api(status: 429, message: "Too many requests. Try again in 30 seconds.")) {
            _ = try await self.grades.listBusinesses()
        }
    }

    func testUnauthorizedPointsToKeyPage() async {
        respond("not json", status: 401)
        await expectError(.api(status: 401,
                               message: "Add a valid Grades.com API key. Create one at https://my.grades.com/connect.")) {
            _ = try await self.grades.listBusinesses()
        }
    }

    func testSuccessWithoutJSONIsUnreadable() async {
        respond("<html>", status: 200)
        await expectError(.unreadableResponse) { _ = try await self.grades.listBusinesses() }
    }

    func testNetworkFailureMessageHasNoKey() async {
        MockURLProtocol.failWith = URLError(.notConnectedToInternet)
        do {
            _ = try await grades.listBusinesses()
            XCTFail("expected an error")
        } catch let error as GradesError {
            XCTAssertEqual(error, .network("Could not reach Grades.com. Please try again."))
            XCTAssertFalse(error.message.contains("test-key"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}
