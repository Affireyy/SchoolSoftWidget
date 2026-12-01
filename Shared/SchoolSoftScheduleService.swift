import Foundation

public struct SchoolSoftCredentials: Sendable {
    public var schoolURL: String
    public var username: String
    public var password: String

    public init(schoolURL: String, username: String, password: String) {
        self.schoolURL = schoolURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
    }

    /// Normalizes the school URL. This MUST include the school's own path
    /// segment, not just the bare SchoolSoft domain — e.g.
    /// "https://sms.schoolsoft.se/rytmus", not "https://sms.schoolsoft.se".
    public var normalizedURL: URL? {
        var str = schoolURL
        if !str.hasPrefix("http://") && !str.hasPrefix("https://") {
            str = "https://" + str
        }
        while str.hasSuffix("/") {
            str.removeLast()
        }
        return URL(string: str)
    }
}

public enum SchoolSoftServiceError: LocalizedError, Sendable {
    case notConfigured
    case invalidURL
    case authenticationFailed(String)
    case ssoRequired(String)
    case networkError(String)
    case parsingError(String)
    case noOrganizationFound

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Please enter your school URL, username, and password."
        case .invalidURL:
            return "The school URL provided is invalid. Include the school segment, e.g. https://sms.schoolsoft.se/rytmus."
        case .authenticationFailed(let reason):
            return "Authentication failed: \(reason)"
        case .ssoRequired(let school):
            return "\(school) returned a login page instead of API data. Double-check the School URL includes your school's path segment (e.g. /rytmus), and that \"Åtkomst från app\" is enabled on your SchoolSoft profile."
        case .networkError(let message):
            return "Network error: \(message)"
        case .parsingError(let message):
            return "Could not parse schedule: \(message)"
        case .noOrganizationFound:
            return "Login succeeded but SchoolSoft did not return a student/organization for this account."
        }
    }
}

public struct SyncSnapshot: Sendable {
    public var schedule: Schedule
    public var lunchMenu: LunchMenu?
    public var notifications: [SchoolNotification]?
}

public protocol SchoolSoftScheduleService: Sendable {
    func fetchSchedule(using credentials: SchoolSoftCredentials) async throws -> Schedule
    func fetchLunchMenu(using credentials: SchoolSoftCredentials) async throws -> LunchMenu
}

/// Live SchoolSoft client that communicates with the SchoolSoft mobile API endpoints.
///
/// Login, token exchange, and both the `/api/lessons/student/{orgId}` and
/// `/api/lunchmenus/student/{orgId}` endpoints have been confirmed against a
/// real account (Rytmus, via `sms.schoolsoft.se`) — the three-step
/// login -> token -> fetch flow works. The DTOs below decode the actual
/// field names observed in that live response, captured via the `#if DEBUG`
/// console prints in `retrieveLessons` / `retrieveLunch`.
public final class SchoolSoftClient: SchoolSoftScheduleService {
    private let urlSession: URLSession
    private let appVersion = "2.3.2"
    private let appOS = "ios"

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    public func fetchSchedule(using credentials: SchoolSoftCredentials) async throws -> Schedule {
        let session = try await authenticate(using: credentials)
        return try await retrieveLessons(baseURL: session.baseURL, token: session.token, orgId: session.orgId)
    }

    public func fetchLunchMenu(using credentials: SchoolSoftCredentials) async throws -> LunchMenu {
        let session = try await authenticate(using: credentials)
        return try await retrieveLunch(baseURL: session.baseURL, token: session.token, orgId: session.orgId)
    }

    /// Fetches everything in one login. Notifications and attendance use
    /// endpoints that are not confirmed for every school, so they fail soft.
    public func fetchSnapshot(using credentials: SchoolSoftCredentials) async throws -> SyncSnapshot {
        let session = try await authenticate(using: credentials)
        var schedule = try await retrieveLessons(baseURL: session.baseURL, token: session.token, orgId: session.orgId)
        let lunch = try? await retrieveLunch(baseURL: session.baseURL, token: session.token, orgId: session.orgId)
        var notifications: [SchoolNotification]?
        if let web = await openWebSession(session, credentials: credentials) {
            await applyAttendance(web, to: &schedule)
            notifications = await loadNewsDetails(web, Self.parseNews(web.startPage))
        }
        return SyncSnapshot(schedule: schedule, lunchMenu: lunch, notifications: notifications)
    }

    // MARK: - Notifications & attendance

    private func getJSON(_ session: AuthSession, path: String) async -> Any? {
        var request = URLRequest(url: session.baseURL.appendingPathComponent(path))
        request.httpMethod = "GET"
        request.setValue(session.token, forHTTPHeaderField: "token")
        request.setValue(appVersion, forHTTPHeaderField: "appversion")
        request.setValue(appOS, forHTTPHeaderField: "appos")
        guard let (data, response) = try? await perform(request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        #if DEBUG
        print("SchoolSoft /\(path) raw response:\n\(String(data: data, encoding: .utf8) ?? "")")
        #endif
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func array(from json: Any?) -> [[String: Any]]? {
        if let list = json as? [[String: Any]] { return list }
        if let dict = json as? [String: Any] {
            for value in dict.values { if let list = value as? [[String: Any]] { return list } }
        }
        return nil
    }

    private static func string(_ item: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = item[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func date(_ item: [String: Any], _ keys: [String]) -> Date? {
        for key in keys {
            if let ms = item[key] as? Double { return Date(timeIntervalSince1970: ms > 10_000_000_000 ? ms / 1000 : ms) }
            if let raw = item[key] as? String {
                if let iso = ISO8601DateFormatter().date(from: raw) { return iso }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                for format in ["yyyy-MM-dd HH:mm:ss.S", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
                    formatter.dateFormat = format
                    if let parsed = formatter.date(from: raw) { return parsed }
                }
            }
        }
        return nil
    }

    private static func noticePaths(orgId: Int, from: Int, to: Int) -> [String] {
        [
            "api/notices/student/\(orgId)/\(from)/\(to)/calendar,schoolcalendar,privatecalendar",
            "api/notices/student/\(orgId)/\(from)/\(to)/news,schoolnews",
            "api/news/student/\(orgId)",
            "api/notifications/student/\(orgId)"
        ]
    }

    /// Raw excerpts from the website pages used for attendance and news,
    /// for the in-app diagnostics screen.
    public func diagnose(using credentials: SchoolSoftCredentials) async -> String {
        do {
            let session = try await authenticate(using: credentials)
            var steps = ""
            guard let web = await openWebSession(session, credentials: credentials, log: { steps += $0 + "\n" }) else {
                return "Website sign-in failed:\n\(steps)"
            }
            var report = "SIGN-IN STEPS:\n\(steps)\nWEB BASE: \(web.base)\n\nFINAL URL: \(web.finalURL?.absoluteString.replacingOccurrences(of: session.token, with: "TOKEN") ?? "?")\nCOOKIES: \(web.session.configuration.httpCookieStorage?.cookies?.map(\.name).joined(separator: ", ") ?? "none")\n\nSTART PAGE (raw html):\n\(String(web.startPage.prefix(3000)))\n\nSTART PAGE (html, around news):\n"
            let lower = web.startPage.lowercased()
            if let range = lower.range(of: "nyhet") ?? lower.range(of: "news") {
                let start = web.startPage.index(range.lowerBound, offsetBy: -300, limitedBy: web.startPage.startIndex) ?? web.startPage.startIndex
                report += String(web.startPage[start...].prefix(2500))
            } else {
                report += "(no news section found)"
            }
            if let first = Self.parseNews(web.startPage).first, let url = newsDetailURL(web, id: first.id),
               let (data, _) = try? await web.session.data(from: url) {
                let page = Self.pageText(data)
                let body = page.range(of: "main content begin").map { String(page[$0.upperBound...]) } ?? page
                report += "\n\nNEWS DETAIL (html after main content begin, scripts removed):\n\(String(body.replacingOccurrences(of: "(?s)<script.*?</script>", with: "", options: .regularExpression).prefix(6000)))"
            }
            let schedule = try await retrieveLessons(baseURL: session.baseURL, token: session.token, orgId: session.orgId)
            let now = Date()
            if let past = schedule.lessons.last(where: { $0.end < now }) {
                let parts = past.id.components(separatedBy: "-w")
                if parts.count == 2, let id = Int(parts[0]), let week = Int(parts[1]) {
                    var components = URLComponents(url: web.base.appendingPathComponent("jsp/student/right_student_lesson_status_ajax.jsp"), resolvingAgainstBaseURL: false)
                    components?.queryItems = [URLQueryItem(name: "week", value: String(week)), URLQueryItem(name: "lesson", value: String(id)), URLQueryItem(name: "_", value: String(Int(now.timeIntervalSince1970 * 1000)))]
                    var detail = "bad url"
                    if let url = components?.url {
                        do {
                            let (data, response) = try await web.session.data(from: url)
                            detail = "\((response as? HTTPURLResponse)?.statusCode ?? -1) \(url.absoluteString)\n\(String(decoding: data.prefix(1500), as: UTF8.self))"
                        } catch { detail = "error: \(error.localizedDescription)" }
                    }
                    report += "\n\nLESSON STATUS \(past.subject) (\(id), week \(week)):\n\(detail)"
                }
            }
            return report
        } catch {
            return error.localizedDescription
        }
    }

    private func newsDetailURL(_ web: WebSession, id: String) -> URL? {
        var components = URLComponents(url: web.base.appendingPathComponent("jsp/student/right_student_news.jsp"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "requestid", value: id), URLQueryItem(name: "type", value: "1"), URLQueryItem(name: "action", value: "view")]
        return components?.url
    }

    /// Fetches each post's own page for the full text and the sent date.
    private func loadNewsDetails(_ web: WebSession, _ items: [SchoolNotification]) async -> [SchoolNotification] {
        await withTaskGroup(of: (Int, SchoolNotification).self) { group in
            for (index, item) in items.enumerated() {
                group.addTask {
                    var item = item
                    if let url = self.newsDetailURL(web, id: item.id),
                       let (data, response) = try? await web.session.data(from: url),
                       (response as? HTTPURLResponse)?.statusCode == 200 {
                        let detail = Self.parseNewsDetail(Self.pageText(data), title: item.title, otherTitles: items.map(\.title).filter { $0 != item.title })
                        item.fullText = detail.text
                        item.date = detail.date
                    }
                    return (index, item)
                }
            }
            var results: [(Int, SchoolNotification)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    static func parseNewsDetail(_ html: String, title: String, otherTitles: [String] = []) -> (text: String?, date: Date?) {
        var cleaned = html.replacingOccurrences(of: "(?i)<br\\s*/?>|</p>|</div>|</tr>", with: "\n", options: .regularExpression)
        for pattern in ["(?s)<script.*?</script>", "(?s)<style.*?</style>", "<[^>]+>"] {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        cleaned = decodeEntities(cleaned, keepNewlines: true)
        var text = cleaned
        // The page can contain several posts (or a list of them), so take the
        // occurrence of this title with the longest run before another post's title.
        var best = ""
        var searchStart = text.startIndex
        while let range = text.range(of: title, range: searchStart..<text.endIndex) {
            var segment = text[range.upperBound...]
            if let cut = otherTitles.compactMap({ segment.range(of: $0)?.lowerBound }).min() {
                segment = segment[..<cut]
            }
            if segment.count > best.count { best = String(segment) }
            searchStart = range.upperBound
        }
        if !best.isEmpty { text = best }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        var date: Date?
        if let match = text.range(of: #"\d{4}-\d{2}-\d{2}( \d{2}:\d{2})?"#, options: .regularExpression) {
            let raw = String(text[match])
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = raw.count > 10 ? "yyyy-MM-dd HH:mm" : "yyyy-MM-dd"
            date = formatter.date(from: raw)
            text.removeSubrange(match)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (text.isEmpty ? nil : text, date)
    }

    private static func decodeEntities(_ value: String, keepNewlines: Bool = false) -> String {
        let named = ["&nbsp;": " ", "&aring;": "å", "&auml;": "ä", "&ouml;": "ö", "&Aring;": "Å", "&Auml;": "Ä", "&Ouml;": "Ö",
                     "&eacute;": "é", "&hellip;": "…", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&amp;": "&"]
        var result = htmlDecoded(value)
        for (entity, replacement) in named { result = result.replacingOccurrences(of: entity, with: replacement) }
        if keepNewlines {
            return result.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s*\\n\\s*", with: "\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// News items on the student start page: a link to the full post with a
    /// bold heading and a short excerpt.
    private static func parseNews(_ html: String) -> [SchoolNotification] {
        let pattern = #"<a class="toplist-item" href="[^"]*requestid=(\d+)[^"]*">\s*<div class="list-top"></div>\s*<div class="heading_bold">(.*?)</div>\s*<div>(.*?)</div>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, range: range).compactMap { match in
            func group(_ i: Int) -> String? { Range(match.range(at: i), in: html).map { String(html[$0]) } }
            guard let id = group(1), let title = group(2) else { return nil }
            let excerpt = group(3).map { decodeEntities($0) }
            return SchoolNotification(id: id, title: decodeEntities(title), body: (excerpt?.isEmpty ?? true) ? nil : excerpt, date: nil)
        }
    }

    // MARK: - Web session (attendance, start page)

    /// The app API has no attendance or news endpoints. The mobile token can
    /// instead sign into the normal student website (`tokenLogin` from
    /// `api/user/get`), whose pages expose both.
    private struct WebSession {
        var session: URLSession
        var base: URL
        var startPage: String
        var finalURL: URL?
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func htmlDecoded(_ value: String) -> String {
        var result = value
        let pattern = "&#(x?)([0-9a-fA-F]+);"
        while let match = result.range(of: pattern, options: .regularExpression) {
            let token = String(result[match])
            let isHex = token.contains("x")
            let digits = token.dropFirst(isHex ? 3 : 2).dropLast()
            let scalar = UInt32(digits, radix: isHex ? 16 : 10).flatMap(UnicodeScalar.init)
            result.replaceSubrange(match, with: scalar.map { String(Character($0)) } ?? "")
        }
        return result.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
    }

    private static func inputValue(_ name: String, in html: String) -> String? {
        for tag in html.matches(of: /<input[^>]*>/) {
            let text = String(tag.output)
            guard text.contains("name=\"\(name)\"") else { continue }
            if let value = text.firstMatch(of: /value="([^"]*)"/) { return htmlDecoded(String(value.output.1)) }
        }
        return nil
    }

    /// Signs into the school website the same way the browser does: through
    /// the school's SAML single sign-on page (AcadeMedia/GrandID for Rytmus).
    private func openWebSession(_ session: AuthSession, credentials: SchoolSoftCredentials, log: ((String) -> Void)? = nil) async -> WebSession? {
        // The system cookie jar is used because a hand-made storage object
        // did not keep the sign-in provider's cookies between requests.
        let cookies = HTTPCookieStorage.shared
        cookies.cookies?.filter { $0.domain.contains("grandid") || $0.domain.contains("schoolsoft") }
            .forEach { cookies.deleteCookie($0) }
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = cookies
        configuration.httpCookieAcceptPolicy = .always
        configuration.httpShouldSetCookies = true
        let follow = URLSession(configuration: configuration)
        let manual = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        let base = session.baseURL

        func resolve(_ response: URLResponse, _ request: URL) -> URL? {
            guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") else { return nil }
            return URL(string: location, relativeTo: request)?.absoluteURL
        }

        do {
            _ = try await follow.data(from: base.appendingPathComponent("jsp/Login.jsp"))
            let samlURL = base.appendingPathComponent("samlLogin.jsp")
            let (_, r1) = try await manual.data(from: samlURL)
            guard let idpURL = resolve(r1, samlURL) else { log?("step 2: no redirect to the sign-in provider"); return nil }
            let (_, r2) = try await manual.data(from: idpURL)
            guard let loginURL = resolve(r2, idpURL) else { log?("step 3: no redirect (\(idpURL.host ?? "?"))"); return nil }
            let (_, r3) = try await follow.data(from: loginURL)
            let formURL = r3.url ?? loginURL
            log?("login form: \(formURL.host ?? "?")")

            var post = URLRequest(url: formURL)
            post.httpMethod = "POST"
            post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            post.httpBody = Self.formEncode(["fc": "", "idpPlugin": "true", "username": credentials.username, "password": credentials.password])
            let (loginBody, r4) = try await manual.data(for: post)
            guard let nextURL = resolve(r4, formURL) else {
                log?("step 5: sign-in rejected (status \((r4 as? HTTPURLResponse)?.statusCode ?? -1)); body: \(String(Self.plainText(String(decoding: loginBody, as: UTF8.self)).prefix(300)))")
                return nil
            }
            let (samlBody, _) = try await follow.data(from: nextURL)
            let samlHTML = String(decoding: samlBody, as: UTF8.self)
            guard let samlResponse = Self.inputValue("SAMLResponse", in: samlHTML),
                  let relayState = Self.inputValue("RelayState", in: samlHTML) else {
                log?("cookies: \((cookies.cookies ?? []).map { "\($0.name)@\($0.domain)" }.joined(separator: ", "))\nstep 6 url: \(nextURL.host ?? "?")\(nextURL.path)\nstep 6: no SAMLResponse in page: \(String(Self.plainText(samlHTML).prefix(300)))")
                return nil
            }
            var shib = URLRequest(url: URL(string: "https://\(base.host ?? "sms.schoolsoft.se")/Shibboleth.sso/SAML2/POST")!)
            shib.httpMethod = "POST"
            shib.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            shib.httpBody = Self.formEncode(["SAMLResponse": samlResponse, "RelayState": relayState])
            _ = try await manual.data(for: shib)
            _ = try await follow.data(from: samlURL)

            let startURL = base.appendingPathComponent("jsp/student/right_student_startpage.jsp")
            let (data, response) = try await follow.data(from: startURL)
            log?("start page: \((response as? HTTPURLResponse)?.statusCode ?? -1) \(response.url?.absoluteString ?? "")")
            return WebSession(session: follow, base: base, startPage: Self.pageText(data), finalURL: response.url)
        } catch {
            log?("error: \(error.localizedDescription)")
            return nil
        }
    }

    private static func plainText(_ html: String) -> String {
        var text = html
        for pattern in ["<script[\\s\\S]*?</script>", "<style[\\s\\S]*?</style>", "<[^>]+>"] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func attendance(fromStatusPage html: String) -> LessonAttendance? {
        // The status line sits between the lesson heading and "Lektionen ...".
        guard let headingEnd = html.range(of: "</span>") else { return nil }
        let text = plainText(String(html[headingEnd.upperBound...])).lowercased()
        let status = String(text.prefix(60))
        if status.contains("frånvar") || status.contains("ogiltig") || status.contains("skolk") { return .absent }
        if status.hasPrefix("sen") || status.contains("försen") { return .late }
        if status.hasPrefix("närvarande") { return .present }
        return nil
    }

    private func statusPage(_ web: WebSession, lessonId: Int, week: Int) async -> String? {
        var components = URLComponents(url: web.base.appendingPathComponent("jsp/student/right_student_lesson_status_ajax.jsp"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "week", value: String(week)),
            URLQueryItem(name: "lesson", value: String(lessonId)),
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970 * 1000)))
        ]
        guard let url = components?.url,
              let (data, response) = try? await web.session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return Self.pageText(data)
    }

    /// The website pages are ISO-8859-1, not UTF-8.
    private static func pageText(_ data: Data) -> String {
        String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }

    private func applyAttendance(_ web: WebSession, to schedule: inout Schedule) async {
        let now = Date()
        let targets: [(index: Int, lessonId: Int, week: Int)] = schedule.lessons.enumerated().compactMap { index, lesson in
            guard lesson.end < now, !lesson.isCancelled else { return nil }
            let parts = lesson.id.components(separatedBy: "-w")
            guard parts.count == 2, let lessonId = Int(parts[0]), let week = Int(parts[1]) else { return nil }
            return (index, lessonId, week)
        }
        let results = await withTaskGroup(of: (Int, LessonAttendance?).self) { group in
            for target in targets {
                group.addTask {
                    let page = await self.statusPage(web, lessonId: target.lessonId, week: target.week)
                    return (target.index, page.flatMap(Self.attendance(fromStatusPage:)))
                }
            }
            var collected: [(Int, LessonAttendance?)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        for (index, mark) in results { if let mark { schedule.lessons[index].attendance = mark } }
    }

    // MARK: - Shared login + token exchange

    private struct AuthSession {
        var baseURL: URL
        var token: String
        var orgId: Int
    }

    private func authenticate(using credentials: SchoolSoftCredentials) async throws -> AuthSession {
        guard let baseURL = credentials.normalizedURL else {
            throw SchoolSoftServiceError.invalidURL
        }

        guard !credentials.username.isEmpty && !credentials.password.isEmpty else {
            throw SchoolSoftServiceError.notConfigured
        }

        let loginResponse = try await login(baseURL: baseURL, credentials: credentials)
        guard let org = loginResponse.orgs.first else {
            throw SchoolSoftServiceError.noOrganizationFound
        }

        let token = try await fetchToken(baseURL: baseURL, appKey: loginResponse.appKey)

        return AuthSession(baseURL: baseURL, token: token, orgId: org.orgId)
    }

    private func login(baseURL: URL, credentials: SchoolSoftCredentials) async throws -> LoginResponse {
        let loginURL = baseURL.appendingPathComponent("rest/app/login")

        var request = URLRequest(url: loginURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(appVersion, forHTTPHeaderField: "appversion")
        request.setValue(appOS, forHTTPHeaderField: "appos")

        request.httpBody = Self.formEncode([
            "identification": credentials.username,
            "verification": credentials.password,
            "logintype": "4",
            "usertype": "1"
        ])

        let (data, response) = try await perform(request)

        if let httpResponse = response as? HTTPURLResponse {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                throw SchoolSoftServiceError.authenticationFailed("Incorrect username or password.")
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                if let str = String(data: data, encoding: .utf8), str.contains("<!DOCTYPE") || str.contains("<html") {
                    throw SchoolSoftServiceError.ssoRequired(baseURL.host ?? "Your school")
                }
                throw SchoolSoftServiceError.authenticationFailed("Server returned status code \(httpResponse.statusCode).")
            }
        }

        do {
            return try JSONDecoder().decode(LoginResponse.self, from: data)
        } catch {
            throw SchoolSoftServiceError.parsingError("Unexpected login response (\(error.localizedDescription)).")
        }
    }

    private func fetchToken(baseURL: URL, appKey: String) async throws -> String {
        let tokenURL = baseURL.appendingPathComponent("rest/app/token")

        var request = URLRequest(url: tokenURL)
        request.httpMethod = "GET"
        request.setValue(appKey, forHTTPHeaderField: "appkey")
        request.setValue(appVersion, forHTTPHeaderField: "appversion")
        request.setValue(appOS, forHTTPHeaderField: "appos")
        request.setValue("", forHTTPHeaderField: "deviceid")

        let (data, response) = try await perform(request)

        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw SchoolSoftServiceError.authenticationFailed("Could not obtain a session token (the app key may have been rejected).")
        }

        do {
            return try JSONDecoder().decode(TokenResponse.self, from: data).token
        } catch {
            throw SchoolSoftServiceError.parsingError("Unexpected token response (\(error.localizedDescription)).")
        }
    }

    // MARK: - Lessons

    private func retrieveLessons(baseURL: URL, token: String, orgId: Int) async throws -> Schedule {
        let scheduleURL = baseURL.appendingPathComponent("api/lessons/student/\(orgId)")

        var request = URLRequest(url: scheduleURL)
        request.httpMethod = "GET"
        request.setValue(token, forHTTPHeaderField: "token")
        request.setValue(appVersion, forHTTPHeaderField: "appversion")
        request.setValue(appOS, forHTTPHeaderField: "appos")

        let (data, response) = try await perform(request)

        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SchoolSoftServiceError.networkError("Failed to fetch schedule from SchoolSoft (status \(status)).")
        }

        #if DEBUG
        if let raw = String(data: data, encoding: .utf8) {
            print("SchoolSoft /api/lessons raw response:\n\(raw)")
        }
        #endif

        do {
            let dtoLessons = try JSONDecoder().decode([LessonDTO].self, from: data)

            var weekCalendar = Calendar(identifier: .iso8601)
            weekCalendar.timeZone = .current
            let today = Date()
            let weekOfYear = weekCalendar.component(.weekOfYear, from: today)
            guard let weekStart = weekCalendar.dateInterval(of: .weekOfYear, for: today)?.start else {
                throw SchoolSoftServiceError.parsingError("Could not determine the current week.")
            }

            let lessons = dtoLessons.compactMap {
                $0.lesson(forWeek: weekOfYear, weekStart: weekStart, calendar: weekCalendar)
            }
            return Schedule(lessons: lessons, lastUpdated: .now)
        } catch let error as SchoolSoftServiceError {
            throw error
        } catch {
            throw SchoolSoftServiceError.parsingError(
                "Lessons format unexpected (\(error.localizedDescription)). Check the Xcode console for the raw response printed above."
            )
        }
    }

    // MARK: - Lunch

    private func retrieveLunch(baseURL: URL, token: String, orgId: Int) async throws -> LunchMenu {
        let lunchURL = baseURL.appendingPathComponent("api/lunchmenus/student/\(orgId)")

        var request = URLRequest(url: lunchURL)
        request.httpMethod = "GET"
        request.setValue(token, forHTTPHeaderField: "token")
        request.setValue(appVersion, forHTTPHeaderField: "appversion")
        request.setValue(appOS, forHTTPHeaderField: "appos")

        let (data, response) = try await perform(request)

        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SchoolSoftServiceError.networkError("Failed to fetch lunch menu from SchoolSoft (status \(status)).")
        }

        #if DEBUG
        if let raw = String(data: data, encoding: .utf8) {
            print("SchoolSoft /api/lunchmenus raw response:\n\(raw)")
        }
        #endif

        do {
            var weekCalendar = Calendar(identifier: .iso8601)
            weekCalendar.timeZone = .current
            guard let thisWeekStart = weekCalendar.dateInterval(of: .weekOfYear, for: Date())?.start else {
                throw SchoolSoftServiceError.parsingError("Could not determine the current week.")
            }

            // Confirmed against a live response: a school with a
            // vegetarian option returns *two* of these objects for the
            // *same* week -- one per `dishCategoryName` ("Lunch" vs
            // "Vegetarisk") -- each with its own per-weekday dish text and
            // its own `dates` array giving the real calendar date for each
            // weekday. A school with just one menu sends a single object
            // (dishCategoryName absent). Decode defensively in case a
            // single-menu response isn't wrapped in an array at all.
            let weeks: [LunchWeekDTO]
            if let single = try? JSONDecoder().decode(LunchWeekDTO.self, from: data) {
                weeks = [single]
            } else {
                weeks = try JSONDecoder().decode([LunchWeekDTO].self, from: data)
            }

            // Merge same-date entries across DTOs into one LunchDay per
            // date, with both dish lists populated. `dates` (the real
            // calendar dates this DTO covers) is used when present, since
            // multiple DTOs for the same week means array position is NOT
            // a week offset -- a computed offset is only a fallback for a
            // DTO that omits `dates` entirely.
            var normalByDate: [Date: [String]] = [:]
            var vegetarianByDate: [Date: [String]] = [:]
            var order: [Date] = []

            for (index, week) in weeks.enumerated() {
                let fallbackWeekStart = weekCalendar.date(byAdding: .weekOfYear, value: index, to: thisWeekStart) ?? thisWeekStart
                for (date, dishes) in week.dayDishes(calendar: weekCalendar, fallbackWeekStart: fallbackWeekStart) {
                    let day = weekCalendar.startOfDay(for: date)
                    if !order.contains(day) { order.append(day) }
                    if week.isVegetarian {
                        vegetarianByDate[day, default: []].append(contentsOf: dishes)
                    } else {
                        normalByDate[day, default: []].append(contentsOf: dishes)
                    }
                }
            }

            let days = order.sorted().map { day in
                LunchDay(date: day, normalDishes: normalByDate[day] ?? [], vegetarianDishes: vegetarianByDate[day] ?? [])
            }

            return LunchMenu(days: days, lastUpdated: .now)
        } catch {
            throw SchoolSoftServiceError.parsingError(
                "Lunch menu format unexpected (\(error.localizedDescription)). Check the Xcode console for the raw response printed above."
            )
        }
    }

    // MARK: - Helpers

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await urlSession.data(for: request)
        } catch {
            throw SchoolSoftServiceError.networkError(error.localizedDescription)
        }
    }

    private static func formEncode(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let pairs = fields.map { key, value -> String in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }
        return pairs.joined(separator: "&").data(using: .utf8) ?? Data()
    }
}

/// Mock service for testing without connecting to live SchoolSoft servers.
public final class MockSchoolSoftService: SchoolSoftScheduleService {
    public init() {}

    public func fetchSchedule(using credentials: SchoolSoftCredentials) async throws -> Schedule {
        try await Task.sleep(nanoseconds: 300_000_000)
        return Schedule.sample
    }

    public func fetchLunchMenu(using credentials: SchoolSoftCredentials) async throws -> LunchMenu {
        try await Task.sleep(nanoseconds: 200_000_000)
        return LunchMenu.sample
    }
}

// MARK: - Login / token DTOs

private struct LoginResponse: Codable {
    var appKey: String
    var orgs: [Org]

    struct Org: Codable {
        var orgId: Int
    }
}

private struct TokenResponse: Codable {
    var token: String
    var expiryDate: String?
}

/// Data Transfer Object for one recurring timetable rule from
/// `/api/lessons/student/{orgId}`, confirmed against a live response.
///
/// Each entry is a recurring rule, not a single dated occurrence: it names
/// a weekday (`dayId`) and a time-of-day (`startTime`/`endTime`, both
/// stamped on the dummy date 1970-01-01), plus the set of actual ISO week
/// numbers it applies to (`weeksIntArray` / `periodWeeksIntArray` — SchoolSoft
/// already expands its internal bitmask into these arrays for you, no bit
/// math needed). `lesson(forWeek:weekStart:calendar:)` expands one rule into
/// a concrete `Lesson` only if it's active in the given week.
///
/// `dayId` is assumed to be 0 = Monday ... 4 = Friday based on the one
/// sample observed (dayId 0 for a Monday-looking entry) — this is NOT
/// officially confirmed. If lessons land on the wrong weekday in the
/// widget, this is the first thing to double-check (it may need to be
/// 1-based instead).
private struct LessonDTO: Codable {
    var id: Int?
    var subjectName: String?
    var roomName: String?
    var name: String?
    var dayId: Int?
    var startTime: String?
    var endTime: String?
    var length: Int?
    var excludeClass: Int?
    var weeksIntArray: [Int]?
    var periodWeeksIntArray: [Int]?
    var excludingWeeksIntArray: [Int]?

    func lesson(forWeek weekOfYear: Int, weekStart: Date, calendar: Calendar) -> Lesson? {
        guard (excludeClass ?? 0) == 0 else { return nil }

        let activeWeeks = Set(weeksIntArray ?? []).union(periodWeeksIntArray ?? [])
        guard !activeWeeks.isEmpty, activeWeeks.contains(weekOfYear) else { return nil }
        let isCancelled = excludingWeeksIntArray?.contains(weekOfYear) ?? false

        guard let dayId, (0...4).contains(dayId) else { return nil }
        guard let day = calendar.date(byAdding: .day, value: dayId, to: weekStart) else { return nil }
        guard let startDate = Self.timeOfDay(startTime, on: day) else { return nil }

        let endDate = Self.timeOfDay(endTime, on: day)
            ?? length.map { startDate.addingTimeInterval(TimeInterval($0 * 60)) }
            ?? startDate.addingTimeInterval(3600)

        let teacherName = name?.trimmingCharacters(in: .whitespaces)
        let lessonId = "\(id.map(String.init) ?? UUID().uuidString)-w\(weekOfYear)"

        return Lesson(
            id: lessonId,
            subject: subjectName ?? "Class",
            room: roomName,
            teacher: (teacherName?.isEmpty ?? true) ? nil : teacherName,
            start: startDate,
            end: endDate,
            isCancelled: isCancelled
        )
    }

    /// Parses a "1970-01-01 HH:mm:ss.S" style time-of-day string and
    /// re-anchors it onto the real calendar `day`.
    private static func timeOfDay(_ raw: String?, on day: Date) -> Date? {
        guard let raw else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = TimeZone(identifier: "UTC")
        let trimmed = raw.split(separator: ".").first.map(String.init) ?? raw
        guard let parsed = formatter.date(from: trimmed) else { return nil }

        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let components = utcCalendar.dateComponents([.hour, .minute, .second], from: parsed)

        let localCalendar = Calendar.current
        return localCalendar.date(
            bySettingHour: components.hour ?? 0,
            minute: components.minute ?? 0,
            second: components.second ?? 0,
            of: day
        )
    }
}

/// Data Transfer Object for one week's worth of lunch menus from
/// `/api/lunchmenus/student/{orgId}`, confirmed against a live response.
///
/// Each week is a single object with one string field per weekday (English
/// keys, Swedish dish text), e.g. `"monday": "Nötfärsbiff med kokt
/// potatis...\r\n"`. A day's value can contain multiple dishes separated
/// by "\r\n" (rare -- normally just one). Two other fields matter for
/// telling menus apart: `dishCategoryName` ("Lunch" / "Vegetarisk" in the
/// one live response seen so far -- a school with only one menu omits it),
/// and `dates`, the real ISO calendar dates (Mon...Sun) this particular
/// object's weekday fields apply to.
private struct LunchWeekDTO: Codable {
    var monday: String?
    var tuesday: String?
    var wednesday: String?
    var thursday: String?
    var friday: String?
    var dates: [String]?
    var dishCategoryName: String?

    var isVegetarian: Bool {
        dishCategoryName?.localizedCaseInsensitiveContains("veg") ?? false
    }

    private static let isoDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// One (date, dishes) pair per weekday this object has text for.
    /// Prefers this DTO's own `dates` (index 0 = Monday) over a computed
    /// offset from `fallbackWeekStart`, since a school can send multiple
    /// DTOs for the *same* week (one per `dishCategoryName`) rather than
    /// one per distinct future week -- `fallbackWeekStart` only applies
    /// when `dates` is missing entirely.
    func dayDishes(calendar: Calendar, fallbackWeekStart: Date) -> [(date: Date, dishes: [String])] {
        let weekdayTexts: [(offset: Int, text: String?)] = [
            (0, monday), (1, tuesday), (2, wednesday), (3, thursday), (4, friday)
        ]

        return weekdayTexts.compactMap { offset, text in
            guard let text else { return nil }
            let dishes = text
                .components(separatedBy: "\r\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !dishes.isEmpty else { return nil }

            let date: Date?
            if let isoDates = dates, offset < isoDates.count, let parsed = Self.isoDateFormatter.date(from: isoDates[offset]) {
                date = parsed
            } else {
                date = calendar.date(byAdding: .day, value: offset, to: fallbackWeekStart)
            }
            guard let date else { return nil }
            return (date, dishes)
        }
    }
}
