/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.fetch;

import std.algorithm : canFind, endsWith, max, min, startsWith;
import std.array : appender, join, split;
import std.ascii : isAlpha, isAlphaNum, isDigit, isHexDigit, isWhite;
import std.format : format;
import std.json : JSONType, JSONValue, toJSON;
import std.net.curl : CurlException, HTTP;
import std.regex : regex, replaceAll;
import std.socket : Address, AddressFamily, SocketException, getAddress;
import std.string : CaseSensitive, indexOf, lastIndexOf, strip, toLower;
import std.typecons : No;
import std.utf : encode, validate;
import core.time : dur;
import mbaete.mcp : saveLargeOutput, untrustedHeader;
import mbaete.tools : ToolContext, argOf;

/++
The fetch_url tool: GET one HTTP(S) URL and hand the body back as
markdown, text or raw HTML under the untrusted-content header. Every
request is validated first — scheme, then each address the host resolves
to — and redirects are followed by hand precisely so each hop is
validated too. The answer is decoded, checked for binary content, and
spilled to the runtime directory when it outgrows the output budget.
+/

/// Tool name as the model sees it.
enum fetchToolName = "fetch_url";
/// Raw download ceiling; the error line quotes one byte past it, the
/// amount the reference reads before giving up.
enum maxResponseBytes = 5 * 1024 * 1024;
/// maxResponseBytes expressed in megabytes.
enum maxResponseMegabytes = maxResponseBytes / (1024 * 1024);
/// Redirect hops allowed before the request is refused.
enum maxRedirectHops = 10;
/// Default, floor and ceiling of the timeout argument.
enum defaultTimeoutSeconds = 30;
/// Floor of the timeout argument, in seconds.
enum minTimeoutSeconds = 1;
/// Ceiling of the timeout argument, in seconds.
enum maxTimeoutSeconds = 120;
/// Connect budget: the reference leaves connect untimed, but a connect
/// that never answers would stall the whole session.
enum connectTimeoutSeconds = 10;
/// Bytes of the body inspected for the binary sniff.
enum nullScanBytes = 8192;
/// Longest entity name worth looking up before the ';' is a coincidence.
enum maxEntityName = 16;

/// Headers every request carries.
enum requestHeaderUserAgent = "User-Agent";
/// User-Agent value sent on every request.
enum requestUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    ~ "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
/// Header name carrying the Accept value.
enum requestHeaderAccept = "Accept";
/// Accept value sent on every request.
enum requestAccept = "text/markdown,text/html,text/plain,application/json,*/*;q=0.8";
/// Header name carrying the Accept-Language value.
enum requestHeaderAcceptLanguage = "Accept-Language";
/// Accept-Language value sent on every request.
enum requestAcceptLanguage = "en-US,en;q=0.9";
/// Response headers read back.
enum responseHeaderContentType = "content-type";
/// Redirect target header, followed hop by hop.
enum responseHeaderLocation = "location";

/// Hostnames whose own loopback answers are wanted; every other name
/// that resolves inside the network is refused.
private immutable string[] localhostNames = ["localhost", "127.0.0.1", "::1"];
/// Media types that are not text/* but still read as text.
private immutable string[] textMediaTypes = [
    "application/json", "application/xml", "application/xhtml+xml",
    "application/javascript", "application/ecmascript",
    "application/rss+xml", "application/atom+xml",
];
/// Media types whose markup is stripped or converted.
private immutable string[] markupMediaTypes = ["text/html", "application/xhtml+xml"];
/// Tags whose content is raw text until the matching close tag.
private immutable string[] cdataTags = ["script", "style"];
/// Tags that never show as text.
private immutable string[] skippedTags = ["script", "style", "noscript", "svg"];
/// Tags that force a line break before and after.
private immutable string[] blockTags = [
    "p", "div", "br", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr",
    "blockquote", "pre", "hr", "dt", "dd", "section", "article", "header",
    "footer", "nav", "main", "table", "thead", "tbody", "tfoot", "figure",
    "figcaption",
];
/// Said when markdown was asked for and the markup had to be handed
/// over as extracted text instead.
enum markdownFallbackNote =
    "[note: markdown rendering is not available here; extracted text follows]\n";

/// The three output formats the schema offers.
enum FetchFormat
{
    markdown,
    text,
    html,
}

/++
The fetch_url tool: validate the arguments the way the reference does
(format first, then url, then timeout), clamp the timeout to 1-120
seconds and fetch.
+/
string fetchTool(const(JSONValue) args, const(ToolContext) ctx)
{
    FetchFormat fmt = FetchFormat.markdown;
    if (auto p = argOf(args, "format"))
    {
        if (p.type != JSONType.string || !isFormat(p.str))
            return format("error: invalid format %s, must be 'markdown', 'text', or 'html'",
                reprOf(*p));
        fmt = parseFormat(p.str);
    }

    const u = argOf(args, "url");
    if (u is null || u.type != JSONType.string || u.str.length == 0)
        return "error: url must be a non-empty string";
    const url = u.str;

    long timeout = defaultTimeoutSeconds;
    if (auto t = argOf(args, "timeout"))
    {
        if (t.type == JSONType.integer)
            timeout = t.integer;
        else if (t.type == JSONType.float_)
        {
            // Python truncates the float, then clamps: a huge value is
            // the ceiling, a huge negative one the floor.
            const v = t.floating;
            timeout = v >= maxTimeoutSeconds ? maxTimeoutSeconds
                : v <= minTimeoutSeconds ? minTimeoutSeconds : cast(long) v;
        }
        else
            return format("error: timeout must be a number, got %s", typeNameOf(t.type));
        timeout = max(cast(long) minTimeoutSeconds, min(timeout, cast(long) maxTimeoutSeconds));
    }

    return fetch(url, fmt, timeout, ctx);
}

/// The formats `isFormat` accepts, in schema order.
private bool isFormat(const string name)
{
    return name == "markdown" || name == "text" || name == "html";
}

private FetchFormat parseFormat(const string name)
{
    if (name == "text")
        return FetchFormat.text;
    if (name == "html")
        return FetchFormat.html;
    return FetchFormat.markdown;
}

/// The Python repr the reference's error lines carry: strings in single
/// quotes, None/True/False spelled out, everything else as JSON.
private string reprOf(const JSONValue v)
{
    final switch (v.type)
    {
    case JSONType.string:
        return "'" ~ v.str ~ "'";
    case JSONType.null_:
        return "None";
    case JSONType.true_:
        return "True";
    case JSONType.false_:
        return "False";
    case JSONType.integer:
    case JSONType.uinteger:
    case JSONType.float_:
    case JSONType.array:
    case JSONType.object:
        return toJSON(v);
    }
}

/// The Python type name the reference prints for a wrong argument.
private string typeNameOf(const JSONType t)
{
    final switch (t)
    {
    case JSONType.string:
        return "str";
    case JSONType.integer:
    case JSONType.uinteger:
        return "int";
    case JSONType.float_:
        return "float";
    case JSONType.array:
        return "list";
    case JSONType.object:
        return "dict";
    case JSONType.true_:
    case JSONType.false_:
        return "bool";
    case JSONType.null_:
        return "NoneType";
    }
}

/++
Walk a URL to its final response: validate, request, follow at most
`maxRedirectHops` redirects (each validated again), then render the
answer under the untrusted header.
+/
private string fetch(const string url, const FetchFormat fmt, const long timeout,
    const(ToolContext) ctx)
{
    string current = url;
    HttpGet got;
    foreach (hop; 0 .. maxRedirectHops + 1)
    {
        const err = checkUrlSafety(current);
        if (err.length)
            return err;
        got = performGet(current, timeout);
        if (got.error.length)
            return got.error;
        if (got.status < 300)
            return render(got, url, fmt, ctx);
        if (got.status < 400 && got.hasLocation && redirectStatus(got.status))
        {
            current = resolveUrl(current, got.location);
            continue;
        }
        return format("error: HTTP %s — %s", got.status, got.reason);
    }
    return format("error: too many redirects (limit is %s)", maxRedirectHops);
}

/// The statuses a Location header is honoured for.
private bool redirectStatus(const long status)
{
    return status == 301 || status == 302 || status == 303 || status == 307 || status == 308;
}

// ---------- url parsing and safety ----------

/// The scheme before the first ':', lowercased; empty when the URL has
/// none (a leading digit rules it out, as it does for the reference).
private string schemeOf(const string url)
{
    if (!url.length || !isAlpha(url[0]))
        return "";
    size_t i = 0;
    while (i < url.length
        && (isAlphaNum(url[i]) || url[i] == '+' || url[i] == '-' || url[i] == '.'))
        ++i;
    if (i < url.length && url[i] == ':')
        return url[0 .. i].toLower;
    return "";
}

/// Index of the first character found in `set`, or -1.
private ptrdiff_t anyIndex(const(char)[] s, const string set)
{
    foreach (i, const c; s)
        if (set.canFind(c))
            return cast(ptrdiff_t) i;
    return -1;
}

/++
The host a URL names, lowercased and without userinfo or port — what a
URL parser's `hostname` yields. Empty when the URL never reaches an
authority (a missing `//`, or nothing at all).
+/
private string hostOf(const string url)
{
    const scheme = schemeOf(url);
    const(char)[] rest;
    if (scheme.length)
        rest = url[scheme.length + 1 .. $];
    else
        rest = url;
    if (!rest.startsWith("//"))
        return "";
    rest = rest[2 .. $];
    const end = anyIndex(rest, "/?#");
    const(char)[] authority;
    if (end < 0)
        authority = rest;
    else
        authority = rest[0 .. end];
    const(char)[] host = authority;
    const at = authority.lastIndexOf('@');
    if (at >= 0)
        host = authority[at + 1 .. $];
    if (host.startsWith("["))
    {
        const close = host.indexOf(']');
        return close < 2 ? "" : host[1 .. close].idup.toLower;
    }
    const colon = host.indexOf(':');
    if (colon >= 0)
        host = host[0 .. colon];
    return host.idup.toLower;
}

/++
Refuse a URL before it is requested: http or https only, a host that
parses, and every address it resolves to outside the network — except
the loopback answers a localhost name asks for. Empty means fetchable.
Shared with anything else that pulls a URL over http.
+/
string checkUrlSafety(const string url)
{
    const scheme = schemeOf(url);
    if (scheme != "http" && scheme != "https")
        return format("error: url scheme '%s' is not allowed, must be http or https", scheme);
    const host = hostOf(url);
    if (!host.length)
        return "error: could not parse hostname from url";

    Address[] addrs;
    try
        addrs = getAddress(host);
    catch (SocketException e)
        return format("error: could not resolve hostname '%s': %s", host, e.msg);

    const wantsLoopback = localhostNames.canFind(host);
    foreach (addr; addrs)
    {
        // Resolution hands back bare address references, so the family
        // picks the form to judge: a dotted quad, or the 16 address bytes.
        AddrVerdict verdict;
        if (addr.addressFamily == AddressFamily.INET)
        {
            auto octets = 0u;
            if (!parseV4(addr.toAddrString, octets))
                continue;
            verdict = classifyV4(octets);
        }
        else if (addr.addressFamily == AddressFamily.INET6)
            verdict = classifyV6(sockaddrAddressBytes(addr));
        else
            continue;
        if (verdict.blocked && !(wantsLoopback && verdict.loopback))
            return format(
                "error: url resolves to private/internal address (%s), blocked for security",
                addr.toAddrString);
    }
    return "";
}

/// The 16 address bytes of a sockaddr_in6, which begins 8 bytes in.
private ubyte[16] sockaddrAddressBytes(const Address addr) @trusted
{
    const bytes = cast(const(ubyte)*) addr.name;
    return bytes[8 .. 24];
}

/// How one resolved address is judged.
private struct AddrVerdict
{
    bool blocked;
    bool loopback;
}

/// The four octets of a dotted quad in host order.
private bool parseV4(const string dotted, out uint address)
{
    uint value;
    uint octet;
    int parts;
    bool haveDigit;
    foreach (const c; dotted)
    {
        if (c == '.')
        {
            if (!haveDigit || parts == 3)
                return false;
            value = (value << 8) | octet;
            octet = 0;
            haveDigit = false;
            ++parts;
        }
        else if (isDigit(c))
        {
            octet = octet * 10 + (c - '0');
            if (octet > 255)
                return false;
            haveDigit = true;
        }
        else
            return false;
    }
    if (!haveDigit || parts != 3)
        return false;
    address = (value << 8) | octet;
    return true;
}

/++
Judge an IPv4 address: loopback, the private and link-local blocks,
the documentation and benchmark ranges, carrier-grade NAT and everything
at or above multicast. Anything not listed here is treated as public.
+/
private AddrVerdict classifyV4(const uint address)
{
    AddrVerdict verdict;
    const b0 = address >> 24;
    const b1 = (address >> 16) & 0xFF;
    const b2 = (address >> 8) & 0xFF;
    verdict.loopback = b0 == 127;
    verdict.blocked = b0 == 0 // 0.0.0.0/8
        || b0 == 10 // 10/8
        || b0 == 100 && b1 >= 64 && b1 < 128 // 100.64/10 carrier-grade NAT
        || verdict.loopback // 127/8
        || b0 == 169 && b1 == 254 // 169.254/16 link-local
        || b0 == 172 && b1 >= 16 && b1 < 32 // 172.16/12
        || b0 == 192 && b1 == 0 // 192.0.0/24
        || b0 == 192 && b1 == 2 // 192.0.2/24 documentation
        || b0 == 192 && b1 == 168 // 192.168/16
        || b0 == 198 && (b1 & 0xFE) == 18 // 198.18/15 benchmark
        || b0 == 198 && b1 == 51 && b2 == 100 // 198.51.100/24 documentation
        || b0 == 203 && b1 == 0 && b2 == 113 // 203.0.113/24 documentation
        || b0 >= 224; // multicast, reserved, broadcast
    return verdict;
}

/++
Judge an IPv6 address. The forms that carry an IPv4 address — NAT64,
IPv4-mapped and the deprecated compatible form — are judged by that
address, so a public target behind them still passes and a private one
still does not.
+/
private AddrVerdict classifyV6(const ubyte[16] bytes)
{
    AddrVerdict verdict;
    bool leadingZero = true;
    foreach (i; 0 .. 15)
        if (bytes[i] != 0)
        {
            leadingZero = false;
            break;
        }
    if (leadingZero)
    {
        if (bytes[15] == 1)
        {
            verdict.loopback = true;
            verdict.blocked = true;
            return verdict;
        }
        if (bytes[15] == 0)
        {
            verdict.blocked = true; // the unspecified address
            return verdict;
        }
    }
    auto embedded = 0u;
    if (parseEmbeddedV4(bytes, embedded))
        return classifyV4(embedded);
    verdict.blocked = (bytes[0] & 0xFE) == 0xFC // fc00::/7 unique local
        || (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80) // fe80::/10 link-local
        || bytes[0] == 0xFF // multicast
        || bytes[0] == 0 // ::/8 reserved
        || (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D
            && bytes[3] == 0xB8); // 2001:db8::/32 documentation
    return verdict;
}

/// The IPv4 address a NAT64, IPv4-mapped or compatible address carries.
private bool parseEmbeddedV4(const ubyte[16] bytes, out uint address)
{
    bool tailZero = true;
    foreach (i; 4 .. 12)
        if (bytes[i] != 0)
        {
            tailZero = false;
            break;
        }
    const nat64 = bytes[0] == 0 && bytes[1] == 0x64 && bytes[2] == 0xFF
        && bytes[3] == 0x9B && tailZero;
    bool prefixZero = true;
    foreach (i; 0 .. 12)
        if (bytes[i] != 0)
        {
            prefixZero = false;
            break;
        }
    const mapped = prefixZero && bytes[10] == 0xFF && bytes[11] == 0xFF;
    const compatible = prefixZero && bytes[10] == 0 && bytes[11] == 0;
    if (!nat64 && !mapped && !compatible)
        return false;
    address = (cast(uint) bytes[12] << 24) | (cast(uint) bytes[13] << 16)
        | (cast(uint) bytes[14] << 8) | bytes[15];
    return true;
}

// ---------- the request ----------

/// What one request answered: an error line, or the status, headers and
/// body it carried.
private struct HttpGet
{
    /// Our `error: ...` line when the request itself failed.
    string error;
    long status;
    string reason;
    string contentType;
    string location;
    /// A Location header arrived; an empty one still redirects, to the
    /// URL it came from.
    bool hasLocation;
    char[] body;
    /// The body hit the ceiling and curl was told to stop reading.
    bool tooLarge;
}

private HttpGet performGet(const string url, const long timeout)
{
    HttpGet got;
    auto http = HTTP();
    http.method = HTTP.Method.get;
    // Redirects are walked by hand so every hop passes the safety check.
    http.maxRedirects = uint.max;
    http.connectTimeout = dur!"seconds"(connectTimeoutSeconds);
    http.operationTimeout = dur!"seconds"(timeout);
    http.addRequestHeader(requestHeaderUserAgent, requestUserAgent);
    http.addRequestHeader(requestHeaderAccept, requestAccept);
    http.addRequestHeader(requestHeaderAcceptLanguage, requestAcceptLanguage);
    http.onReceive = (ubyte[] chunk) {
        if (got.body.length + chunk.length > maxResponseBytes)
        {
            got.tooLarge = true;
            return cast(size_t) 0; // short write: curl aborts the transfer
        }
        got.body ~= cast(char[]) chunk;
        return chunk.length;
    };
    http.onReceiveHeader = (in char[] key, in char[] value) {
        const name = key.toLower;
        if (name == responseHeaderContentType)
            got.contentType = value.idup;
        else if (name == responseHeaderLocation)
        {
            got.location = value.idup;
            got.hasLocation = true;
        }
    };
    http.url = url;
    try
        http.perform();
    catch (CurlException e)
    {
        got.error = transportError(e.msg, url, timeout, got.tooLarge);
        return got;
    }
    catch (Exception e)
    {
        got.error = format("error: could not connect to %s: %s", hostOf(url), e.msg);
        return got;
    }
    got.status = http.statusLine.code;
    got.reason = http.statusLine.reason;
    return got;
}

/++
The error line for a request curl refused: an oversized body reads as
the reference's size line, a timeout as its timeout line, everything
else as a connect failure carrying the raw reason with Phobos' handle
pointer stripped off.
+/
private string transportError(const string message, const string url, const long timeout,
    const bool tooLarge)
{
    if (tooLarge)
        return format("error: response too large (%s bytes, limit is %sMB)",
            maxResponseBytes + 1, maxResponseMegabytes);
    const lower = message.toLower;
    if (lower.canFind("timeout") || lower.canFind("timed out"))
        return format("error: request timed out after %s seconds", timeout);
    return format("error: could not connect to %s: %s", hostOf(url), stripHandle(message));
}

/// Phobos appends the curl handle to its messages; it means nothing here.
private string stripHandle(const string message)
{
    const at = message.indexOf(" on handle ");
    return at < 0 ? message : message[0 .. at];
}

/++
Resolve a Location header against the URL it came from: absolute and
scheme-relative targets stand alone, root-relative ones keep the
authority, path-relative ones join the base directory, and dot segments
are removed on the way — the join rules the reference leans on.
+/
private string resolveUrl(const string base, const string location)
{
    if (!location.length)
        return base;
    if (location.startsWith("http://") || location.startsWith("https://"))
        return location;
    const scheme = schemeOf(base);
    string withoutFragment = base;
    const hash = withoutFragment.indexOf('#');
    if (hash >= 0)
        withoutFragment = withoutFragment[0 .. hash];
    if (location.startsWith("#"))
        return withoutFragment ~ location;
    string withoutQuery = withoutFragment;
    const query = withoutQuery.indexOf('?');
    if (query >= 0)
        withoutQuery = withoutQuery[0 .. query];
    if (location.startsWith("?"))
        return withoutQuery ~ location;
    if (location.startsWith("//"))
        return scheme ~ ":" ~ location;

    const afterScheme = scheme.length ? base[scheme.length + 1 .. $] : base;
    auto rest = afterScheme.startsWith("//") ? afterScheme[2 .. $] : afterScheme;
    const authorityEnd = anyIndex(rest, "/?#");
    const authority = authorityEnd < 0 ? rest : rest[0 .. authorityEnd];
    const basePath = authorityEnd < 0 ? "" : rest[authorityEnd .. $];

    string target = location;
    string suffix;
    const stop = anyIndex(target, "?#");
    if (stop >= 0)
    {
        suffix = target[stop .. $];
        target = target[0 .. stop];
    }
    const directoryEnd = basePath.lastIndexOf('/');
    const directory = directoryEnd < 0 ? "/" : basePath[0 .. directoryEnd + 1];
    const joined = target.startsWith("/")
        ? removeDotSegments(target)
        : removeDotSegments(directory ~ target);
    return scheme ~ "://" ~ authority ~ joined ~ suffix;
}

/// Dot-segment removal over an absolute path.
private string removeDotSegments(const string path)
{
    string[] kept;
    foreach (const segment; path.split("/"))
    {
        if (segment == ".")
            continue;
        if (segment == "..")
        {
            if (kept.length)
                kept.length -= 1;
            continue;
        }
        kept ~= segment;
    }
    return kept.join("/");
}

// ---------- the response ----------

/++
Turn a landed response into what the model sees: a refused media type,
an oversized body or a null byte each come back as their own error line,
the rest is decoded, converted, budgeted and labeled untrusted.
+/
private string render(const HttpGet got, const string origin, const FetchFormat fmt,
    const(ToolContext) ctx)
{
    const mime = mimeOf(got.contentType);
    if (mime.length && !mime.startsWith("text/") && !textMediaTypes.canFind(mime))
        return format("error: binary content (content-type: %s), cannot display as text", mime);
    if (got.tooLarge)
        return format("error: response too large (%s bytes, limit is %sMB)",
            maxResponseBytes + 1, maxResponseMegabytes);
    if (hasNullByte(got.body))
        return "error: binary content detected (null bytes found), cannot display as text";

    const body = decodeBody(got.body, charsetOf(got.contentType));
    const output = convert(body, mime, fmt);
    string shown = output;
    if (output.length > ctx.maxOutputBytes)
        shown = saveLargeOutput(output, ctx.baseDir, fetchToolName, false, origin);
    return untrustedHeader(fetchToolName, origin) ~ shown;
}

/// The media type a Content-Type header names, lowercased and without
/// its parameters.
private string mimeOf(const string contentType)
{
    const semi = contentType.indexOf(';');
    const value = semi < 0 ? contentType : contentType[0 .. semi];
    return value.strip.toLower;
}

/// The charset a Content-Type header declares, lowercased and unquoted.
private string charsetOf(const string contentType)
{
    const at = indexOf(contentType, "charset=", No.caseSensitive);
    if (at < 0)
        return "";
    auto value = contentType[at + "charset=".length .. $];
    const semi = value.indexOf(';');
    if (semi >= 0)
        value = value[0 .. semi];
    return value.strip("\"'").toLower;
}

/// The first bytes of the body, sniffed for a null.
private bool hasNullByte(const char[] body)
{
    const limit = body.length < nullScanBytes ? body.length : nullScanBytes;
    foreach (const c; body[0 .. limit])
        if (c == '\0')
            return true;
    return false;
}

/++
Decode the body the way the reference does: the declared charset when
it is one we know, else valid UTF-8, else latin-1, which never fails.
Charsets outside those two families land in the same fallback — there is
no iconv here.
+/
private string decodeBody(const char[] body, const string charset)
{
    if (charsetIsLatin1(charset))
        return latin1ToUtf8(body);
    try
    {
        validate(body);
        return body.idup;
    }
    catch (Exception)
    {
    }
    return latin1ToUtf8(body);
}

private bool charsetIsLatin1(const string charset)
{
    return charset == "latin-1" || charset == "latin1" || charset == "iso-8859-1"
        || charset == "iso8859-1" || charset == "iso_8859-1";
}

/// latin-1 bytes as UTF-8 text; every byte has a code point.
private string latin1ToUtf8(const char[] body)
{
    auto app = appender!string;
    foreach (const c; body)
    {
        const b = cast(ubyte) c;
        if (b < 0x80)
            app.put(c);
        else
        {
            app.put(cast(char)(0xC0 | (b >> 6)));
            app.put(cast(char)(0x80 | (b & 0x3F)));
        }
    }
    return app.data;
}

/++
Produce the requested format. Markup is stripped for `text`; for
`markdown` the markup is stripped too and the note up front says why
there is no markdown — the reference's converter has no counterpart
here. Everything that is not markup (markdown, plain text, JSON) is
handed over as it arrived.
+/
private string convert(const string body, const string mime, const FetchFormat fmt)
{
    if (fmt == FetchFormat.html)
        return body;
    const markup = markupMediaTypes.canFind(mime)
        || (!mime.length && looksLikeHtml(body));
    if (!markup)
        return body;
    const text = htmlToText(body);
    if (fmt == FetchFormat.text)
        return text;
    return markdownFallbackNote ~ text;
}

/// A body with no media type still reads as HTML when it opens like it.
private bool looksLikeHtml(const string body)
{
    const head = body.length < 512 ? body : body[0 .. 512];
    const lower = head.toLower;
    return lower.canFind("<!doctype html") || lower.canFind("<html")
        || lower.canFind("<head") || lower.canFind("<body");
}

// ---------- html to text ----------

/++
Extract readable text from HTML: skipped tags lose their content, block
tags become line breaks, entities decode, and runs of whitespace and
blank lines collapse the way the reference's extractor leaves them.
+/
private string htmlToText(const string html)
{
    auto text = appender!string;
    int skip;
    size_t i = 0;

    void opened(const string name)
    {
        if (skippedTags.canFind(name))
            ++skip;
        else if (skip == 0 && blockTags.canFind(name))
            text.put("\n");
    }

    void closed(const string name)
    {
        if (skippedTags.canFind(name))
        {
            if (skip > 0)
                --skip;
        }
        else if (skip == 0 && blockTags.canFind(name))
            text.put("\n");
    }

    while (i < html.length)
    {
        if (html[i] != '<')
        {
            const next = html[i .. $].indexOf('<');
            const end = next < 0 ? html.length : i + next;
            if (skip == 0)
                text.put(decodeEntities(html[i .. end]));
            i = end;
            continue;
        }
        if (html[i .. $].startsWith("<!--"))
        {
            const close = html[i .. $].indexOf("-->");
            i = close < 0 ? html.length : i + close + 3;
            continue;
        }
        const marker = i + 1 < html.length ? html[i + 1] : '\0';
        if (marker != '/' && marker != '!' && marker != '?' && !isAlpha(marker))
        {
            // a stray '<' belongs to the text
            if (skip == 0)
                text.put("<");
            ++i;
            continue;
        }
        // the tag runs to '>' with quotes honoured
        size_t j = i + 1;
        char quote = 0; // char.init is 0xFF, which is not "no quote"
        while (j < html.length)
        {
            const c = html[j];
            if (quote != 0)
            {
                if (c == quote)
                    quote = 0;
            }
            else if (c == '"' || c == '\'')
                quote = c;
            else if (c == '>')
                break;
            ++j;
        }
        if (j >= html.length)
            break; // an unterminated tag swallows the rest
        auto inner = html[i + 1 .. j];
        bool closing;
        if (inner.startsWith("/"))
        {
            closing = true;
            inner = inner[1 .. $];
        }
        bool selfClosing;
        if (inner.length > 1 && inner.endsWith("/"))
        {
            selfClosing = true;
            inner = inner[0 .. $ - 1];
        }
        const name = tagName(inner);
        if (closing)
            closed(name);
        else
        {
            opened(name);
            if (selfClosing)
                closed(name);
            else if (skip > 0 && cdataTags.canFind(name))
            {
                i = skipToClose(html, j + 1, name);
                continue;
            }
        }
        i = j + 1;
    }

    auto collapsed = replaceAll(text.data.idup, regex(`[^\S\n]+`), " ");
    collapsed = replaceAll(collapsed, regex(`\n{3,}`), "\n\n");
    return collapsed.strip();
}

/// The lowercased tag name: everything before the first blank.
private string tagName(const string inner)
{
    size_t i = 0;
    while (i < inner.length && !isWhite(inner[i]))
        ++i;
    return inner[0 .. i].toLower;
}

/// Index of the `</name` that ends a raw-text element, or the end.
private size_t skipToClose(const string html, size_t from, const string name)
{
    const at = indexOf(html[from .. $], "</" ~ name, No.caseSensitive);
    return at < 0 ? html.length : from + at;
}

/// Decode the named and numeric entities in one text run.
private string decodeEntities(const string text)
{
    if (!text.canFind('&'))
        return text.idup;
    auto app = appender!string;
    size_t i = 0;
    while (i < text.length)
    {
        const amp = text[i .. $].indexOf('&');
        if (amp < 0)
        {
            app.put(text[i .. $]);
            break;
        }
        app.put(text[i .. i + amp]);
        i += amp;
        const semi = text[i .. $].indexOf(';');
        string decoded;
        if (semi > 0 && semi <= maxEntityName + 1)
            decoded = entityValue(text[i + 1 .. i + semi]);
        if (decoded is null)
        {
            app.put("&");
            ++i;
        }
        else
        {
            app.put(decoded);
            i += semi + 1;
        }
    }
    return app.data.idup;
}

/++
The value of one entity: the handful of named references prose uses,
plus numeric ones. Unknown names stay literal, as the reference leaves
them.
+/
private string entityValue(const string name)
{
    if (name.startsWith("#"))
    {
        dchar code = 0; // dchar.init is 0xFFFF, not zero
        const digits = name[1 .. $];
        if (digits.startsWith("x") || digits.startsWith("X"))
        {
            foreach (const c; digits[1 .. $])
            {
                if (!isHexDigit(c))
                    return null;
                code = code * 16 + hexValue(c);
            }
        }
        else
        {
            foreach (const c; digits)
            {
                if (!isDigit(c))
                    return null;
                code = code * 10 + (c - '0');
            }
        }
        if (code == 0 || code > 0x10FFFF)
            return null;
        char[4] buffer;
        const length = encode(buffer, code);
        return buffer[0 .. length].idup;
    }
    switch (name)
    {
    case "amp":
        return "&";
    case "lt":
        return "<";
    case "gt":
        return ">";
    case "quot":
        return "\"";
    case "apos":
        return "'";
    case "nbsp":
        return "\u00A0";
    case "copy":
        return "©";
    case "reg":
        return "®";
    case "trade":
        return "™";
    case "hellip":
        return "…";
    case "mdash":
        return "—";
    case "ndash":
        return "–";
    case "lsquo":
        return "‘";
    case "rsquo":
        return "’";
    case "ldquo":
        return "“";
    case "rdquo":
        return "”";
    case "laquo":
        return "«";
    case "raquo":
        return "»";
    case "deg":
        return "°";
    case "middot":
        return "·";
    case "bull":
        return "•";
    case "times":
        return "×";
    case "divide":
        return "÷";
    default:
        return null;
    }
}

private uint hexValue(const char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    return c - 'A' + 10;
}

version (unittest)
{
    import std.json : parseJSON;

    @("resolveUrl joins a Location the way the reference does")
    unittest
    {
        const base = "http://h/a/b/c?x=1";
        assert(resolveUrl(base, "/z") == "http://h/z");
        assert(resolveUrl(base, "d/e") == "http://h/a/b/d/e");
        assert(resolveUrl(base, "../f") == "http://h/a/f");
        assert(resolveUrl(base, "g/../h") == "http://h/a/b/h");
        assert(resolveUrl(base, "//other/p") == "http://other/p");
        assert(resolveUrl(base, "https://q/r") == "https://q/r");
        assert(resolveUrl(base, "?q") == "http://h/a/b/c?q");
        assert(resolveUrl(base, "#f") == "http://h/a/b/c?x=1#f");
        assert(resolveUrl(base, "") == base);
    }

    @("checkUrlSafety refuses schemes and internal targets")
    unittest
    {
        assert(checkUrlSafety("ftp://example.com/x")
            == "error: url scheme 'ftp' is not allowed, must be http or https");
        assert(checkUrlSafety("notaurl")
            == "error: url scheme '' is not allowed, must be http or https");
        assert(checkUrlSafety("http:/single") == "error: could not parse hostname from url");

        // Targets inside the network never leave for one.
        assert(checkUrlSafety("http://192.168.1.10/x")
            == "error: url resolves to private/internal address (192.168.1.10), "
            ~ "blocked for security");
        assert(checkUrlSafety("http://10.0.0.1/").length);
        assert(checkUrlSafety("http://100.64.0.1/").length);
        assert(checkUrlSafety("http://169.254.169.254/latest/meta-data/").length);
        assert(checkUrlSafety("http://[fe80::1]/").length);
        assert(checkUrlSafety("http://[fd00::1]/").length);
        assert(checkUrlSafety("http://[2001:db8::1]/").length);
        assert(checkUrlSafety("http://[::ffff:192.168.1.1]/").length);
        assert(checkUrlSafety("http://[64:ff9b::c0a8:101]/").length);

        // A localhost name may reach loopback; a public one may not be blocked.
        assert(checkUrlSafety("http://127.0.0.1/") == "");
        assert(checkUrlSafety("http://[::1]/") == "");
        assert(checkUrlSafety("http://8.8.8.8/") == "");

        assert(checkUrlSafety("http://no.such.host.invalid/")
            .startsWith("error: could not resolve hostname 'no.such.host.invalid'"));
    }

    @("htmlToText keeps the text and drops markup, scripts and style")
    unittest
    {
        const html = "<html><body><h1>Title</h1><p>a &amp; b</p>"
            ~ "<p>two</p><script>var hidden = 1;</script>"
            ~ "<style>p { color: red; }</style>"
            ~ "<ul><li>one</li><li>two</li></ul>"
            ~ "<p>numeric &#65; &#x42; &unknown; done</p></body></html>";
        const text = htmlToText(html);
        assert(text.canFind("Title"), text);
        assert(text.canFind("a & b"), text);
        assert(!text.canFind("var hidden"), text);
        assert(!text.canFind("color: red"), text);
        assert(text.canFind("one"), text);
        assert(text.canFind("A B &unknown; done"), text);

        // a '<' inside an attribute value does not open a tag
        const odd = htmlToText(`<a title="<x>">y</a>`);
        assert(!odd.canFind("<x>"), odd);
        assert(odd.canFind("y"), odd);
    }

    @("decodeBody follows the charset, then utf-8, then latin-1")
    unittest
    {
        const utf8 = "café";
        assert(decodeBody(utf8, "utf-8") == utf8);
        assert(decodeBody(utf8, "") == utf8);
        // invalid utf-8 falls back to latin-1, byte for byte
        assert(decodeBody("a\xE9b", "") == "aéb");
        // a declared latin-1 charset wins over bytes that are valid utf-8
        assert(decodeBody(utf8, "iso-8859-1") == "cafÃ©");
    }

    @("fetch_url argument errors match the reference")
    unittest
    {
        ToolContext ctx;
        assert(fetchTool(parseJSON(`{}`), ctx) == "error: url must be a non-empty string");
        assert(fetchTool(parseJSON(`{"url": 5}`), ctx) == "error: url must be a non-empty string");
        assert(fetchTool(parseJSON(`{"url": "http://x", "format": "xml"}`), ctx)
            == "error: invalid format 'xml', must be 'markdown', 'text', or 'html'");
        assert(fetchTool(parseJSON(`{"url": "http://x", "format": 7}`), ctx)
            == "error: invalid format 7, must be 'markdown', 'text', or 'html'");
        assert(fetchTool(parseJSON(`{"url": "http://x", "timeout": "soon"}`), ctx)
            == "error: timeout must be a number, got str");
        assert(fetchTool(parseJSON(`{"url": "ftp://x/y"}`), ctx)
            == "error: url scheme 'ftp' is not allowed, must be http or https");
    }

    @("fetch_url walks redirects and reports each failure")
    unittest
    {
        import std.array : replicate;
        import std.file : tempDir;
        import std.socket : InternetAddress, Socket, TcpSocket;
        import core.thread : Thread;

        auto listener = new TcpSocket();
        listener.bind(new InternetAddress("127.0.0.1", 0));
        listener.listen(8);
        const port = (cast(InternetAddress) listener.localAddress).port;

        bool[1] stopping = [false];
        auto worker = new Thread({
            while (true)
            {
                Socket peer;
                try
                    peer = listener.accept();
                catch (Exception)
                    break;
                if (stopping[0])
                    break;
                scope (exit)
                    peer.close();
                char[] request;
                ptrdiff_t headerEnd = -1;
                while (headerEnd < 0)
                {
                    char[2048] chunk;
                    const n = peer.receive(chunk);
                    if (n <= 0)
                        break;
                    request ~= chunk[0 .. n];
                    headerEnd = indexOf(request.idup, "\r\n\r\n");
                }
                if (headerEnd < 0)
                    continue;
                const lineEnd = indexOf(request.idup, "\r\n");
                const requestLine = lineEnd < 0 ? "" : request[0 .. lineEnd].idup;
                const parts = requestLine.split(" ");
                const path = parts.length > 1 ? parts[1] : "/";

                string status = "HTTP/1.1 200 OK";
                string ctype = "text/html; charset=utf-8";
                string extra;
                string body;
                if (path == "/hop")
                {
                    status = "HTTP/1.1 302 Found";
                    extra = "Location: /page\r\n";
                }
                else if (path == "/page")
                    body = "<html><body><h1>Hi</h1><p>a &amp; b</p>"
                        ~ "<script>var hidden = 1;</script></body></html>";
                else if (path == "/404")
                {
                    status = "HTTP/1.1 404 Not Found";
                    ctype = "text/plain";
                    body = "nope";
                }
                else if (path == "/binary")
                {
                    ctype = "application/pdf";
                    body = "%PDF-1.4";
                }
                else if (path == "/big")
                {
                    ctype = "text/plain";
                    body = "A".replicate(maxResponseBytes + 1);
                }
                else if (path == "/nulls")
                {
                    ctype = "text/plain";
                    body = "ab\0cd";
                }
                else
                    body = "<html><body>plain</body></html>";

                const head = format(
                    "%s\r\nContent-Type: %s\r\nContent-Length: %s\r\n%s"
                    ~ "Connection: close\r\n\r\n",
                    status, ctype, body.length, extra);
                try
                    peer.send(head ~ body);
                catch (Exception)
                {
                }
            }
        });
        worker.start();

        void shutdown()
        {
            stopping[0] = true;
            try
            {
                auto wake = new TcpSocket();
                wake.connect(new InternetAddress("127.0.0.1", port));
                wake.close();
            }
            catch (Exception)
            {
            }
            worker.join();
            listener.close();
        }

        scope (exit)
            shutdown();

        ToolContext ctx;
        ctx.baseDir = tempDir();
        const base = format("http://127.0.0.1:%s", port);

        // The redirect is followed and the answer arrives labeled untrusted.
        const page = fetchTool(parseJSON(`{"url":"` ~ base ~ `/hop"}`), ctx);
        assert(page.startsWith(untrustedHeader("fetch_url", base ~ "/hop")), page);
        assert(page.canFind("a & b"), page);
        assert(!page.canFind("var hidden"), page);

        // The same page as extracted text, and as raw html.
        const text = fetchTool(parseJSON(`{"url":"` ~ base ~ `/page","format":"text"}`), ctx);
        assert(text.canFind("Hi"), text);
        assert(!text.canFind("<h1>"), text);
        const raw = fetchTool(parseJSON(`{"url":"` ~ base ~ `/page","format":"html"}`), ctx);
        assert(raw.canFind("<h1>Hi</h1>"), raw);

        assert(fetchTool(parseJSON(`{"url":"` ~ base ~ `/404"}`), ctx)
            == "error: HTTP 404 — Not Found");
        assert(fetchTool(parseJSON(`{"url":"` ~ base ~ `/binary"}`), ctx)
            == "error: binary content (content-type: application/pdf), cannot display as text");
        assert(fetchTool(parseJSON(`{"url":"` ~ base ~ `/big"}`), ctx)
            == "error: response too large (5242881 bytes, limit is 5MB)");
        assert(fetchTool(parseJSON(`{"url":"` ~ base ~ `/nulls"}`), ctx)
            == "error: binary content detected (null bytes found), cannot display as text");
    }
}
