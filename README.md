# GradesKit: Grades.com reviews for Swift

A small Swift package for the [Grades.com](https://www.grades.com) Reviews API. Read the customer reviews of your businesses from Google and other review sites, get review totals, write suggested replies, and send review request emails when a job is done.

Works on iOS 15+, macOS 12+, tvOS 15+, watchOS 8+ and Linux. No dependencies.

## Install

In Xcode: File > Add Package Dependencies, then enter `https://github.com/smart-sites/grades-swift.git`.

Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/smart-sites/grades-swift.git", from: "0.1.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "GradesKit", package: "grades-swift")]),
]
```

## Get an API key

Create a key in Grades.com at my.grades.com > Reviews MCP (<https://my.grades.com/connect>).

The key can read your reviews and send review requests, so keep it on a server you control (for example a Vapor or Hummingbird backend, or a script). Do not ship it inside an app that you hand to customers.

## Use

```swift
import GradesKit

let grades = try GradesClient(apiKey: ProcessInfo.processInfo.environment["GRADES_API_KEY"] ?? "")

// The businesses (locations) the key can reach.
let businesses = try await grades.listBusinesses()
let company = businesses[0].id

// Reviews that still need a reply, newest first.
let page = try await grades.searchReviews(ReviewQuery(company: company, needsReply: true, limit: 10))
for review in page.reviews {
    print(review.site ?? "", review.rating ?? 0, review.text ?? "")
}
// More pages: pass page.nextCursor as `cursor`.

// Totals for a period: count, average rating, per star, per review site, unanswered.
let summary = try await grades.reviewSummary(company: company, from: "2026-11-01", to: "2026-11-30")

// A suggested reply in the voice the business set in Grades.com. Nothing is posted.
let draft = try await grades.draftReply(company: company, review: page.reviews[0].id)

// After a job is done: email the customer a review request.
let result = try await grades.sendReviewRequest(
    company: company,
    email: "sam@example.com",
    name: "Sam",
    externalRef: "JOB-1042"   // the same reference never sends twice
)
```

`sendReviewRequest` sends a real email. Call it only when a person decided to send it to that customer. Ask every customer the same way: never pick only happy customers, and never offer anything in return for a review.

## Errors

Every call throws `GradesError`. Its `message` is safe to show to a user and never contains the API key:

- `.invalidInput`: an argument was not valid; nothing was sent
- `.api(status:message:)`: Grades.com answered with an error, such as 401 (bad key) or 429 (too many requests, with the wait time)
- `.network`: Grades.com could not be reached or took too long
- `.unreadableResponse`: the answer could not be read

## Tests

```sh
swift test
```

The tests answer every request with a mock `URLProtocol`; nothing reaches the network. They run on macOS and Linux in GitHub Actions.

## Links

- Grades.com: <https://www.grades.com>
- Reviews API reference: <https://app.grades.com/openapi.json>
- Reviews MCP server: <https://github.com/smart-sites/grades-reviews-mcp>

## License

MIT
