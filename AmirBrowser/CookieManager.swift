import Foundation
import WebKit

/// Reads and writes the cookies of the page you are on, like the Cookie-Editor
/// extension: export them as a header string to copy, share or save, and
/// import them from pasted text or a file. Works on your own cookies in this
/// browser's own store.
///
/// An imported cookie goes where the site keeps it. A site's own cookies are
/// mostly on its whole domain (".instagram.com"): one set on the page's host
/// alone ("www.instagram.com") would sit next to the site's of the same name,
/// the page would send both, and a site that finds two sessions, or two
/// csrftokens, sends the browser round in redirects without end ("too many
/// HTTP redirects"), as long as the second cookie stays. So an import
/// replaces the site's cookies, a header string's cookies go on the site's
/// whole domain, and any other cookie of an imported one's name it would be
/// sent with goes first.
@MainActor
enum CookieManager {
    /// The host whose cookies the page uses.
    static func host(of url: URL?) -> String? {
        url?.host?.lowercased()
    }

    /// The cookies the current page sends, as the `Cookie:` header string
    /// "name=value; name2=value2". Only the cookies for this site.
    static func exportHeaderString(from webView: WKWebView) async -> String {
        guard let host = host(of: webView.url) else { return "" }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        return cookies
            .filter { matches(host: host, cookieDomain: $0.domain) }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }

    /// Reads the cookies in `text` (a header string, Set-Cookie lines, a
    /// cookies.txt file or JSON: see CookieText) and sets them for the
    /// current page: when there are some for its site, the site's cookies go
    /// first, so the site finds the session brought in and nothing left of
    /// another. Returns how many were set, or nil if the text has none or
    /// there is no page to set them on.
    @discardableResult
    static func importCookies(_ text: String, into webView: WKWebView) async -> Int? {
        guard let url = webView.url, let host = host(of: url) else { return nil }
        let now = Date()
        let site = CookieSites.siteKey(host)
        let isSecure = url.scheme == "https"
        let made = CookieText.parse(text, now: now).compactMap {
            cookie(from: $0, host: host, site: site, pageIsSecure: isSecure, now: now)
        }
        guard !made.isEmpty else { return nil }

        let store = webView.configuration.websiteDataStore.httpCookieStore
        let forPage = made.contains { matches(host: host, cookieDomain: $0.domain) }
        for old in await store.allCookies() {
            let isSite = forPage && matches(host: host, cookieDomain: old.domain)
            if isSite || made.contains(where: { $0.name == old.name && overlap($0.domain, old.domain) }) {
                await store.deleteCookie(old)
            }
        }
        for cookie in made {
            await store.setCookie(cookie)
        }
        return made.count
    }

    /// Deletes every cookie the current page sends, which also gets a site
    /// out of a redirect loop that cookies of the same name on two domains
    /// sent it into. Returns how many went.
    @discardableResult
    static func deleteSiteCookies(of webView: WKWebView) async -> Int {
        guard let host = host(of: webView.url) else { return 0 }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let doomed = await store.allCookies().filter { matches(host: host, cookieDomain: $0.domain) }
        for cookie in doomed {
            await store.deleteCookie(cookie)
        }
        return doomed.count
    }

    /// The cookie to set for `item` on a page of `host`: on its own domain,
    /// or, when the text doesn't say (a header string), on the page's whole
    /// site (`site`); a host-only one on the page's host. Nil for one that
    /// has gone already, or can't be a cookie.
    private static func cookie(from item: CookieText.Item, host: String, site: String, pageIsSecure: Bool, now: Date) -> HTTPCookie? {
        if !item.session, let expires = item.expires, expires <= now { return nil }
        if item.value.contains(where: { $0 == ";" || $0 == "\r" || $0 == "\n" }) { return nil }
        let prefixedHost = item.name.hasPrefix("__Host-")
        var hostOnly = item.hostOnly || prefixedHost
        var domain = item.domain ?? (hostOnly ? host : site)
        if isIP(domain) || !domain.contains(".") {
            hostOnly = true
            if item.domain == nil { domain = host }
        }
        let path = prefixedHost ? "/" : (item.path.hasPrefix("/") ? item.path : "/")
        let secure = (item.secure ?? pageIsSecure) || prefixedHost || item.name.hasPrefix("__Secure-") || item.sameSite == "None"
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: item.name,
            .value: item.value,
            // A leading dot: the domain and its subdomains; none: the host alone.
            .domain: hostOnly ? domain : "." + domain,
            .path: path,
        ]
        if secure {
            properties[.secure] = "TRUE"
        }
        if item.httpOnly {
            properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
        }
        if item.session {
            properties[.discard] = "TRUE"
        } else {
            // Kept as a site keeps its session, and no longer than a browser keeps one.
            let longest = now.addingTimeInterval(CookieText.defaultLife)
            properties[.expires] = min(item.expires ?? longest, longest)
        }
        switch item.sameSite {
        case "Lax": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
        case "Strict": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
        default: break
        }
        return HTTPCookie(properties: properties)
    }

    /// True when a cookie's domain covers `host`. A leading dot means it also
    /// covers subdomains.
    private static func matches(host: String, cookieDomain: String) -> Bool {
        let domain = bare(cookieDomain)
        if cookieDomain.hasPrefix(".") {
            return host == domain || host.hasSuffix("." + domain)
        }
        return host == domain
    }

    /// Whether two cookies' domains reach a host in common: the same one, or
    /// one within the other.
    private static func overlap(_ one: String, _ other: String) -> Bool {
        let a = bare(one)
        let b = bare(other)
        return a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }

    private static func bare(_ domain: String) -> String {
        var name = domain.lowercased()
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        return name
    }

    private static func isIP(_ host: String) -> Bool {
        host.contains(":") || host.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) != nil
    }
}

/// Cookies as people have them: a header string ("name=value; name2=value2",
/// as Noor exports a site's), Set-Cookie lines, a cookies.txt file
/// (Netscape's, as Noor for iPhone, Android and Windows, curl, yt-dlp and
/// the "cookies.txt" extensions write it), or JSON (Noor's, Cookie-Editor's,
/// EditThisCookie's).
enum CookieText {
    /// A cookie as the text has it.
    struct Item: Equatable {
        var name: String
        var value: String
        /// Its domain, without a leading dot; nil when the text doesn't say
        /// (a header string, a Set-Cookie line without Domain): the page's.
        var domain: String? = nil
        /// Only for its host, not the subdomains: with no domain, the page's
        /// host; otherwise the page's whole site.
        var hostOnly = false
        var path = "/"
        /// Nil when the text doesn't say: secure on an https:// page.
        var secure: Bool? = nil
        var httpOnly = false
        /// When it goes; nil when the text doesn't say: in `defaultLife`.
        var expires: Date? = nil
        /// Kept only while the app runs.
        var session = false
        /// "Lax", "Strict" or "None"; nil: the browser's default.
        var sameSite: String? = nil
    }

    /// What a header string's cookie is kept for: 400 days, the most a
    /// browser keeps one, as a site keeps its session.
    static let defaultLife: TimeInterval = 400 * 24 * 60 * 60

    private static let attributes: Set<String> = ["domain", "path", "expires", "max-age", "secure", "httponly", "samesite", "priority", "partitioned", "version", "comment"]

    /// The cookies in `text`, whatever its form.
    static func parse(_ text: String, now: Date) -> [Item] {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\u{FEFF}") {
            trimmed.removeFirst()
        }
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{"), let items = json(trimmed) {
            return items
        }
        let lines = trimmed.components(separatedBy: .newlines)
        let netscape = lines.compactMap(netscapeLine)
        if !netscape.isEmpty {
            return netscape
        }
        return lines.flatMap { headerLine($0, now: now) }
    }

    // MARK: - Forms

    /// A JSON array of cookies, or an object holding one ("cookies") or
    /// being one; nil if `text` isn't JSON.
    private static func json(_ text: String) -> [Item]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let list: [Any]
        if let array = object as? [Any] {
            list = array
        } else if let dictionary = object as? [String: Any] {
            list = dictionary["cookies"] as? [Any] ?? [dictionary]
        } else {
            return nil
        }
        return list.compactMap { entry -> Item? in
            guard let item = entry as? [String: Any],
                  let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespaces), isToken(name) else { return nil }
            let rawDomain = ((item["domain"] as? String) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            let domain = bareDomain(rawDomain)
            let hostOnly: Bool
            if domain == nil {
                hostOnly = false
            } else if let flag = item["hostOnly"] as? Bool {
                hostOnly = flag
            } else {
                hostOnly = !rawDomain.hasPrefix(".")
            }
            let session = item["session"] as? Bool ?? false
            let expires = session ? nil : expiry(of: item)
            let saysNoEnd = ["expirationDate", "expires", "expiry"].contains { item[$0] is NSNull }
            let path = (item["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "/"
            return Item(
                name: name,
                value: (item["value"] as? String) ?? "",
                domain: domain,
                hostOnly: hostOnly,
                path: path,
                secure: item["secure"] as? Bool,
                httpOnly: item["httpOnly"] as? Bool ?? false,
                expires: expires,
                session: session || (expires == nil && domain != nil && saysNoEnd),
                sameSite: sameSite((item["sameSite"] as? String) ?? "")
            )
        }
    }

    private static func expiry(of item: [String: Any]) -> Date? {
        for key in ["expirationDate", "expires", "expiry", "expiresDate"] {
            guard let raw = item[key], !(raw is NSNull) else { continue }
            if let number = raw as? Double {
                return seconds(number)
            }
            if let text = raw as? String {
                if let number = Double(text.trimmingCharacters(in: .whitespaces)) {
                    return seconds(number)
                }
                if let date = date(text) {
                    return date
                }
            }
        }
        return nil
    }

    /// A date from a number of seconds, or of milliseconds (a value too big
    /// for seconds); nil for none (0 or less).
    private static func seconds(_ number: Double) -> Date? {
        let value = number > 100_000_000_000 ? number / 1000 : number
        return value > 0 ? Date(timeIntervalSince1970: value.rounded(.down)) : nil
    }

    /// A line of a cookies.txt file: domain, whether its subdomains get it,
    /// path, secure, expiry (0: while the app runs), name, value, separated
    /// by tabs (or, copied where tabs were lost, by spaces); an HttpOnly
    /// one's domain starts with "#HttpOnly_".
    private static func netscapeLine(_ line: String) -> Item? {
        var rest = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        var httpOnly = false
        if rest.hasPrefix("#HttpOnly_") {
            httpOnly = true
            rest.removeFirst("#HttpOnly_".count)
        } else if rest.trimmingCharacters(in: .whitespaces).isEmpty || rest.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            return nil
        }
        var fields = rest.components(separatedBy: "\t")
        var joiner = "\t"
        if fields.count < 7 {
            fields = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            joiner = " "
        }
        guard fields.count >= 7 else { return nil }
        let isFlag = { (text: String) in text.uppercased() == "TRUE" || text.uppercased() == "FALSE" }
        let flag = { (text: String) in text.uppercased() == "TRUE" }
        guard isFlag(fields[1]), isFlag(fields[3]), let expiry = Double(fields[4]) else { return nil }
        let name = fields[5]
        guard isToken(name), let domain = bareDomain(fields[0].trimmingCharacters(in: .whitespaces).lowercased()) else { return nil }
        let expires = seconds(expiry)
        return Item(
            name: name,
            value: fields[6...].joined(separator: joiner),
            domain: domain,
            hostOnly: !flag(fields[1]),
            path: fields[2].isEmpty ? "/" : fields[2],
            secure: flag(fields[3]),
            httpOnly: httpOnly,
            expires: expires,
            session: expires == nil
        )
    }

    /// A line of a header string ("name=value; name2=value2", maybe after
    /// "Cookie:"), or a Set-Cookie line ("name=value; Domain=…; Path=/;
    /// Secure", maybe after "Set-Cookie:"), told apart by its attributes.
    private static func headerLine(_ line: String, now: Date) -> [Item] {
        var rest = line.trimmingCharacters(in: .whitespaces)
        if let range = rest.range(of: #"^(set-)?cookie\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
            rest.removeSubrange(range)
        }
        guard !rest.isEmpty, !rest.hasPrefix("#") else { return [] }
        let parts = rest.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = parts.first else { return [] }
        let isSetCookie = parts.dropFirst().contains { attributes.contains(key(of: $0)) }
        if !isSetCookie {
            return parts.compactMap { part in pair(part).map { Item(name: $0.name, value: $0.value) } }
        }
        guard let parsed = pair(first) else { return [] }
        var item = Item(name: parsed.name, value: parsed.value)
        var maxAge: Date?
        var expires: Date?
        for attribute in parts.dropFirst() {
            let text = attribute.firstIndex(of: "=").map { String(attribute[attribute.index(after: $0)...]).trimmingCharacters(in: .whitespaces) } ?? ""
            switch key(of: attribute) {
            case "domain": item.domain = bareDomain(text.lowercased())
            case "path": item.path = text.isEmpty ? "/" : text
            case "max-age": if let age = Double(text) { maxAge = now.addingTimeInterval(age) }
            case "expires": expires = date(text)
            case "secure": item.secure = true
            case "httponly": item.httpOnly = true
            case "samesite": item.sameSite = sameSite(text)
            default: break
            }
        }
        // Without Domain, a Set-Cookie line's cookie is its host's alone.
        item.hostOnly = item.domain == nil
        // Max-Age wins over Expires; Max-Age=0 or a past date: gone already.
        item.expires = maxAge ?? expires
        item.session = item.expires == nil
        return [item]
    }

    // MARK: - Parts

    private static func key(of attribute: String) -> String {
        String(attribute.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// "name=value" as a name (a cookie name's characters only) and a value.
    private static func pair(_ text: String) -> (name: String, value: String)? {
        guard let equals = text.firstIndex(of: "="), equals != text.startIndex else { return nil }
        let name = text[..<equals].trimmingCharacters(in: .whitespaces)
        guard isToken(name) else { return nil }
        return (name, text[text.index(after: equals)...].trimmingCharacters(in: .whitespaces))
    }

    /// Whether `name` has only the characters a cookie name may have.
    private static func isToken(_ name: String) -> Bool {
        !name.isEmpty && name.range(of: #"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$"#, options: .regularExpression) != nil
    }

    /// A domain without its leading dots and trailing dot, if it looks like a
    /// host name or an address.
    private static func bareDomain(_ text: String) -> String? {
        var name = text
        while name.hasPrefix(".") { name.removeFirst() }
        while name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.range(of: #"^[a-z0-9_:\[\]]([a-z0-9_.:\[\]-]*[a-z0-9_\]])?$"#, options: .regularExpression) != nil else { return nil }
        return name
    }

    private static func sameSite(_ text: String) -> String? {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "none", "no_restriction": return "None"
        case "lax": return "Lax"
        case "strict": return "Strict"
        default: return nil
        }
    }

    /// A date as cookies and files write it: RFC 1123 ("Wed, 21 Oct 2026
    /// 07:28:00 GMT", also with dashes), or ISO 8601.
    private static func date(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: trimmed) {
            return date
        }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) {
            return date
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        let spaced = trimmed.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEE, dd MMM yy HH:mm:ss zzz", "EEEE, dd MMM yy HH:mm:ss zzz"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: spaced) {
                return date
            }
        }
        return nil
    }
}
