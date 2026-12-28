import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A client for the Grades.com Reviews API.
///
/// Reads the reviews of the businesses an API key can reach, returns review totals, writes
/// suggested replies (nothing is saved or posted) and sends review request emails.
///
/// ```swift
/// let grades = try GradesClient(apiKey: key)
/// let businesses = try await grades.listBusinesses()
/// let page = try await grades.searchReviews(ReviewQuery(company: businesses[0].id, needsReply: true))
/// ```
///
/// Create an API key in my.grades.com > Reviews MCP (https://my.grades.com/connect). Keep it on a
/// server you control: an app binary is not a safe place for a secret key.
public final class GradesClient: @unchecked Sendable {
    public static let defaultBaseURL = URL(string: "https://app.grades.com/api/v1")!
    public static let version = "0.1.0"

    private let apiKey: String
    private let baseURL: URL
    private let session: URLSession
    private let timeout: TimeInterval

    /// - Parameters:
    ///   - apiKey: A Grades.com API key.
    ///   - session: The URL session to use. Tests pass one with a mock `URLProtocol`.
    ///   - baseURL: The API address. Must be https.
    ///   - timeout: Seconds to wait for an answer.
    public init(
        apiKey: String,
        session: URLSession = .shared,
        baseURL: URL = GradesClient.defaultBaseURL,
        timeout: TimeInterval = 60
    ) throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.unicodeScalars.allSatisfy({ $0.isASCII && !$0.properties.isWhitespace }) else {
            throw GradesError.invalidInput("Add a valid Grades.com API key. Create one at https://my.grades.com/connect.")
        }
        guard baseURL.scheme == "https", baseURL.host != nil else {
            throw GradesError.invalidInput("The Grades.com API address must start with https://.")
        }
        self.apiKey = key
        self.baseURL = baseURL
        self.session = session
        self.timeout = timeout
    }

    // MARK: - Reviews

    /// The businesses (locations) the API key can reach. Read-only.
    public func listBusinesses() async throws -> [Business] {
        let result = try await call("GET", "/companies")
        return rows(result["data"]).compactMap { row in
            guard let id = string(row["uuid"]) else { return nil }
            let address = row["address"] as? [String: Any]
            return Business(
                id: id,
                name: string(row["name"]),
                location: string(row["location_nickname"]),
                city: string(address?["city"]),
                website: string(row["website"])
            )
        }
    }

    /// Customer reviews of one business, newest first. Read-only.
    public func searchReviews(_ query: ReviewQuery) async throws -> ReviewPage {
        let company = try Self.uuid(query.company, label: "Business ID")
        var params: [(String, String)] = []
        if let text = query.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            params.append(("s", String(text.prefix(100))))
        }
        if query.needsReply { params.append(("needs_reply", "true")) }
        if let min = query.minRating { params.append(("min_rating", String(try Self.range(min, 1, 5, "Lowest rating")))) }
        if let max = query.maxRating { params.append(("max_rating", String(try Self.range(max, 1, 5, "Highest rating")))) }
        if let from = try Self.date(query.publishedFrom, label: "From date") { params.append(("published_from", from)) }
        if let to = try Self.date(query.publishedTo, label: "To date") { params.append(("published_to", to)) }
        params.append(("limit", String(try Self.range(query.limit, 1, 100, "How many"))))
        if let cursor = query.cursor?.trimmingCharacters(in: .whitespacesAndNewlines), !cursor.isEmpty {
            params.append(("cursor", cursor))
        }

        let result = try await call("GET", "/companies/\(company)/reviews", query: params)
        let reviews: [Review] = rows(result["data"]).compactMap { row in
            guard let id = string(row["uuid"]) else { return nil }
            return Review(
                id: id,
                site: string(row["source_name"]),
                rating: number(row["rating"]),
                recommendation: recommendation(row["recommendation"]),
                author: string(row["author"]),
                text: string(row["text"]),
                note: string(row["text_notice"]),
                publishedAt: string(row["published_at"]),
                url: string(row["external_url"]),
                reply: string(row["response_text"]),
                needsReply: bool(row["needs_reply"])
            )
        }
        let meta = result["meta"] as? [String: Any]
        let next = string(meta?["next_cursor"])
        return ReviewPage(reviews: reviews, nextCursor: (next?.isEmpty ?? true) ? nil : next)
    }

    /// Review totals of one business for a period of up to 366 days. Read-only.
    ///
    /// - Parameters:
    ///   - from: First day, YYYY-MM-DD.
    ///   - to: Last day (included), YYYY-MM-DD.
    public func reviewSummary(company: String, from: String, to: String) async throws -> ReviewSummary {
        let id = try Self.uuid(company, label: "Business ID")
        guard let first = try Self.date(from, label: "First day"), let last = try Self.date(to, label: "Last day") else {
            throw GradesError.invalidInput("Enter the first and the last day, such as 2026-12-01.")
        }
        guard first <= last else { throw GradesError.invalidInput("The first day must be before the last day.") }

        let result = try await call("GET", "/companies/\(id)/stats/period", query: [("from", first), ("to", last)])
        let data = result["data"] as? [String: Any] ?? [:]
        var byRating: [String: Int] = [:]
        for (star, count) in data["by_rating"] as? [String: Any] ?? [:] {
            byRating[star] = number(count).map { Int($0) } ?? 0
        }
        let platforms = rows(data["by_platform"]).map { row in
            ReviewSummary.Platform(
                platform: string(row["platform"]),
                name: string(row["name"]),
                count: number(row["count"]).map { Int($0) } ?? 0
            )
        }
        return ReviewSummary(
            total: number(data["total"]).map { Int($0) } ?? 0,
            averageRating: number(data["average_rating"]),
            unanswered: number(data["unanswered"]).map { Int($0) },
            byRating: byRating,
            byPlatform: platforms
        )
    }

    /// A suggested reply to one review, in the voice the business set in Grades.com.
    ///
    /// Only returns text: nothing is saved or posted anywhere. Each call uses one AI draft of the
    /// plan's monthly allowance.
    public func draftReply(company: String, review: String, instructions: String? = nil) async throws -> ReplyDraft {
        let companyID = try Self.uuid(company, label: "Business ID")
        let reviewID = try Self.uuid(review, label: "Review ID")
        let wishes = instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard wishes.count <= 1000 else {
            throw GradesError.invalidInput("Instructions can have at most 1,000 characters.")
        }
        let result = try await call(
            "POST", "/companies/\(companyID)/reviews/\(reviewID)/reply-draft",
            body: wishes.isEmpty ? [:] : ["instructions": wishes]
        )
        let data = result["data"] as? [String: Any] ?? [:]
        guard let draft = string(data["draft"]), !draft.isEmpty else {
            throw GradesError.network("The draft is not ready yet. Please try again in a minute.")
        }
        return ReplyDraft(
            draft: draft,
            needsReview: bool(data["needs_review"]) ?? false,
            remainingThisMonth: number(data["remaining_this_month"]).map { Int($0) }
        )
    }

    /// Emails one real customer a request to leave a review, with the business's Grades.com campaign.
    ///
    /// This sends a real email. Call it only after a person confirmed sending to this customer. Ask
    /// every customer the same way: never pick only happy customers and never offer anything in
    /// return for a review.
    ///
    /// - Parameters:
    ///   - externalRef: A stable reference such as an order or job number. The same reference never sends twice.
    ///   - delayMinutes: Minutes to wait before sending, 0 to 43200 (30 days).
    public func sendReviewRequest(
        company: String,
        email: String,
        name: String? = nil,
        externalRef: String? = nil,
        delayMinutes: Int? = nil
    ) async throws -> ReviewRequestResult {
        let id = try Self.uuid(company, label: "Business ID")
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.filter({ $0 == "@" }).count == 1, !address.contains(where: { $0.isWhitespace }),
              address.count <= 254 else {
            throw GradesError.invalidInput("Enter the customer's email address.")
        }
        var contact: [String: Any] = ["email": address]
        if let customer = name?.trimmingCharacters(in: .whitespacesAndNewlines), !customer.isEmpty {
            contact["name"] = String(customer.prefix(255))
        }
        // Email only: a text message needs the customer's recorded consent, which this library cannot check.
        var body: [String: Any] = ["contact": contact, "channels": ["email"]]
        if let ref = externalRef?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
            guard ref.count <= 100 else { throw GradesError.invalidInput("Reference can have at most 100 characters.") }
            body["external_ref"] = ref
        }
        if let delay = delayMinutes {
            let minutes = try Self.range(delay, 0, 43200, "Wait (minutes)")
            if minutes > 0 { body["delay_minutes"] = minutes }
        }

        let result = try await call("POST", "/companies/\(id)/review-requests", body: body)
        let data = result["data"] as? [String: Any] ?? [:]
        let meta = result["meta"] as? [String: Any]
        return ReviewRequestResult(
            requestID: string(data["id"]),
            status: string(data["status"]),
            existing: bool(meta?["existing"]) ?? false,
            note: string(data["held_message"])
        )
    }

    // MARK: - HTTP

    private func call(
        _ method: String,
        _ path: String,
        query: [(String, String)] = [],
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(String(path.dropFirst())),
                                             resolvingAgainstBaseURL: false) else {
            throw GradesError.invalidInput("The request address is not valid.")
        }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
            // URLComponents leaves "+" as is, which servers read as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw GradesError.invalidInput("The request address is not valid.") }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("GradesKit/\(Self.version)", forHTTPHeaderField: "User-Agent")
        if let body = body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await send(request)
        let status = response.statusCode
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        if (200..<300).contains(status) {
            guard let json = json else { throw GradesError.unreadableResponse }
            return json
        }

        var detail = String((string(json?["detail"]) ?? string(json?["title"]) ?? "").prefix(500))
        if status == 429 {
            if detail.isEmpty { detail = "Too many requests." }
            if let wait = header(response, "Retry-After"), !wait.isEmpty,
               wait.allSatisfy(\.isNumber) {
                detail += " Try again in \(wait) seconds."
            }
        }
        if status == 401 && detail.isEmpty {
            detail = "Add a valid Grades.com API key. Create one at https://my.grades.com/connect."
        }
        throw GradesError.api(status: status, message: detail.isEmpty ? "The request did not work." : detail)
    }

    /// Callback-based so it runs on every Foundation, including Linux.
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error = error as? URLError, error.code == .timedOut {
                    continuation.resume(throwing: GradesError.network("Grades.com took too long to answer. Please try again."))
                } else if error != nil {
                    continuation.resume(throwing: GradesError.network("Could not reach Grades.com. Please try again."))
                } else if let response = response as? HTTPURLResponse {
                    continuation.resume(returning: (data ?? Data(), response))
                } else {
                    continuation.resume(throwing: GradesError.unreadableResponse)
                }
            }
            task.resume()
        }
    }

    // MARK: - Checks

    static func uuid(_ value: String, label: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = UUID(uuidString: text) else {
            throw GradesError.invalidInput("\(label) must be an ID such as 4b2551e3-0000-4000-8000-000000000000.")
        }
        return parsed.uuidString.lowercased()
    }

    static func date(_ value: String?, label: String) throws -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), day >= 1 else {
            throw GradesError.invalidInput("\(label) must be a date such as 2026-12-01.")
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let components = DateComponents(year: year, month: month)
        guard let first = calendar.date(from: components),
              let days = calendar.range(of: .day, in: .month, for: first), days.contains(day) else {
            throw GradesError.invalidInput("\(label) must be a date such as 2026-12-01.")
        }
        return text
    }

    static func range(_ value: Int, _ low: Int, _ high: Int, _ label: String) throws -> Int {
        guard (low...high).contains(value) else {
            throw GradesError.invalidInput("\(label) must be a whole number from \(low) to \(high).")
        }
        return value
    }
}

// MARK: - Lenient JSON reading

private func header(_ response: HTTPURLResponse, _ name: String) -> String? {
    for (key, value) in response.allHeaderFields {
        if let key = key as? String, key.caseInsensitiveCompare(name) == .orderedSame {
            return value as? String
        }
    }
    return nil
}

private func rows(_ value: Any?) -> [[String: Any]] {
    (value as? [Any] ?? []).compactMap { $0 as? [String: Any] }
}

private func string(_ value: Any?) -> String? {
    if let text = value as? String { return text }
    if let number = value as? Int { return String(number) }
    return nil
}

private func number(_ value: Any?) -> Double? {
    if let number = value as? Int { return Double(number) }
    if let number = value as? Double { return number }
    if let number = value as? NSNumber { return number.doubleValue }
    if let text = value as? String { return Double(text) }
    return nil
}

private func bool(_ value: Any?) -> Bool? {
    if let flag = value as? Bool { return flag }
    if let number = value as? NSNumber { return number.boolValue }
    return nil
}

private func recommendation(_ value: Any?) -> String? {
    if let text = value as? String { return text }
    if let flag = value as? Bool { return flag ? "recommended" : "not_recommended" }
    return nil
}
