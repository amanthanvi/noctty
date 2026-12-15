//! The feed chosen by the user owns the entire request chain. A mirror
//! cannot send even a metadata request to a public host through a redirect.
const std = @import("std");
const Feed = @This();

const github_api = "api.github.com";
const github_release_path = "/repos/amanthanvi/noctty/releases/";
const github_releases = "https://" ++ github_api ++ github_release_path;
pub const github = github_releases ++ "latest";

url: []const u8,
/// Borrowed from the delivery channel retained by the worker.
cancelled: ?*const std.atomic.Value(bool) = null,

pub fn checkCancelled(self: Feed) !void {
    if (self.cancelled) |flag| if (flag.load(.acquire)) return error.UpdateCancelled;
}

/// Feed URLs and release pages are persisted in update-state.json. Signed
/// query strings are only appropriate on transient asset and redirect URLs.
pub fn isValidFeedUrl(url: []const u8) bool {
    const uri = validateHttpsUrl(url) catch return false;
    return uri.query == null;
}

pub fn validateHttpsUrl(url: []const u8) !std.Uri {
    return (try parseHttpsUrl(url)).uri;
}

const HttpsUrl = struct {
    uri: std.Uri,
    host: []const u8,
    ipv6: ?std.Io.net.Ip6Address,

    fn sameOrigin(a: HttpsUrl, b: HttpsUrl) bool {
        if ((a.uri.port orelse 443) != (b.uri.port orelse 443)) return false;
        if (a.ipv6) |address| return address.eql(b.ipv6 orelse return false);
        return std.ascii.eqlIgnoreCase(a.host, b.host);
    }
};

fn parseHttpsUrl(url: []const u8) !HttpsUrl {
    // Keep the URI parser, WinHTTP's NUL-terminated strings, and the system
    // browser in agreement about the authority. Require an ASCII URI (use
    // punycode for international hosts and percent-encode path bytes).
    if (url.len > 8192 or !std.ascii.startsWithIgnoreCase(url, "https://")) return error.InvalidUpdateUrl;
    for (url, 0..) |byte, i| {
        if (byte <= ' ' or byte >= 0x7f or byte == '\\' or byte == '"') return error.InvalidUpdateUrl;
        if (byte == '%' and (i + 2 >= url.len or !std.ascii.isHex(url[i + 1]) or !std.ascii.isHex(url[i + 2]))) return error.InvalidUpdateUrl;
    }
    const uri = std.Uri.parse(url) catch return error.InvalidUpdateUrl;
    if (uri.user != null or uri.password != null or uri.fragment != null or uri.port == 0) return error.InvalidUpdateUrl;
    const host = (uri.host orelse return error.InvalidUpdateUrl).percent_encoded;
    if (host.len == 0) return error.InvalidUpdateUrl;
    var ipv6: ?std.Io.net.Ip6Address = null;
    if (host[0] == '[') {
        const literal = host[1 .. host.len - 1];
        ipv6 = std.Io.net.Ip6Address.parse(literal, 0) catch return error.InvalidUpdateUrl;
        // Zig 0.17 also accepts :: with eight explicit groups. Compression
        // must replace at least one group, and a dotted IPv4 tail uses two.
        if (std.mem.indexOf(u8, literal, "::") != null) {
            var groups: usize = 0;
            var parts = std.mem.tokenizeScalar(u8, literal, ':');
            while (parts.next()) |part| {
                groups += 1;
                if (std.mem.indexOfScalar(u8, part, '.') != null) groups += 1;
            }
            if (groups >= 8) return error.InvalidUpdateUrl;
        }
    } else {
        // Internal mirrors may use underscores. Keep the standard label,
        // length and hyphen checks, but pass the original name to WinHTTP
        // and compare that same spelling when authorizing requests.
        var buf: [std.Io.net.HostName.max_len]u8 = undefined;
        if (host.len > buf.len) return error.InvalidUpdateUrl;
        const name = buf[0..host.len];
        for (name, host) |*out, c| out.* = if (c == '_') 'a' else c;
        std.Io.net.HostName.validate(name) catch return error.InvalidUpdateUrl;
    }
    const tail = url["https://".len + host.len ..];
    const suffix = tail[0 .. std.mem.indexOfAny(u8, tail, "/?#") orelse tail.len];
    if (uri.port != null) {
        if (suffix.len < 2 or suffix[0] != ':') return error.InvalidUpdateUrl;
        for (suffix[1..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidUpdateUrl;
    } else if (suffix.len != 0) return error.InvalidUpdateUrl;
    return .{ .uri = uri, .host = host, .ipv6 = ipv6 };
}

const GitHubEndpoint = union(enum) { latest, tag: []const u8 };

/// The release acceptance harness selects an exact official tag. No
/// other repository or arbitrary API path inherits GitHub's CDN access.
fn githubEndpoint(url: HttpsUrl) ?GitHubEndpoint {
    if ((url.uri.port orelse 443) != 443 or url.uri.query != null or
        !std.ascii.eqlIgnoreCase(url.host, github_api)) return null;
    const path = url.uri.path.percent_encoded;
    if (std.mem.eql(u8, path, github_release_path ++ "latest")) return .latest;
    const prefix = github_release_path ++ "tags/v";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const text = path[prefix.len..];
    // SemanticVersion.parse alone also accepts numeric separators.
    for (text) |c| if (c != '.' and !std.ascii.isDigit(c)) return null;
    _ = std.SemanticVersion.parse(text) catch return null;
    return .{ .tag = text };
}

pub fn githubTagVersion(self: Feed) ?[]const u8 {
    const endpoint = githubEndpoint(parseHttpsUrl(self.url) catch return null) orelse return null;
    return switch (endpoint) {
        .latest => null,
        .tag => |tag| tag,
    };
}

pub fn isProjectGitHub(self: Feed) bool {
    return githubEndpoint(parseHttpsUrl(self.url) catch return false) != null;
}

pub fn target(self: Feed, url: []const u8) !std.Uri {
    const destination = try parseHttpsUrl(url);
    const origin = try parseHttpsUrl(self.url);
    if (githubEndpoint(origin) != null) {
        // Release metadata, the page and its assets, then GitHub's CDN.
        if ((destination.uri.port orelse 443) == 443) {
            for ([_][]const u8{
                github_api,                      "github.com",                            "release-assets.githubusercontent.com",
                "objects.githubusercontent.com", "github-releases.githubusercontent.com",
            }) |allowed| {
                if (std.ascii.eqlIgnoreCase(destination.host, allowed)) return destination.uri;
            }
        }
    } else if (origin.sameOrigin(destination)) return destination.uri;
    return error.UpdateOriginMismatch;
}

pub fn checkPage(self: Feed, url: []const u8) !void {
    const uri = try self.target(url);
    if (uri.query != null) return error.InvalidUpdateUrl;
}

test "update feed rejects ambiguous authorities and secrets before making a request" {
    for ([_][]const u8{
        "http://mirror/latest",                  "https:///latest",                    "https://user@mirror/latest",
        "https://user:password@mirror/",         "https://mirror/latest?token=secret", "https://mirror/#fragment",
        "https://mirror\\@elsewhere/",           "https://mirror/a b",                 "https://mirror/\x00extra",
        "https://mir%72or/",                     "https://mirror:0/",                  "https://mirror:+443/",
        "https://mirror:4_43/",                  "https://[::1]evil/latest",           "https://[::1]evil:443/",
        "https://mirror/%",                      "https://mirror/\"",                  "https://[2001:db8::0:0:0:0:0:1]:8443/",
        "https://[::0:0:0:0:0:ffff:192.0.2.1]/",
    }) |bad| try std.testing.expect(!isValidFeedUrl(bad));
    try std.testing.expect(isValidFeedUrl("https://[::1]:8443/updates/latest"));
    try std.testing.expect(isValidFeedUrl("https://mirror/releases%20here"));
}

test "update requests stay on the mirror origin, including the effective port" {
    const mirror: Feed = .{ .url = "https://MIRROR.internal/updates/latest" };
    _ = try mirror.target("https://mirror.internal:443/asset?signature=transient");
    try std.testing.expectError(error.InvalidUpdateUrl, mirror.checkPage("https://mirror.internal/page?token=x"));
    for ([_][]const u8{
        "https://mirror.internal:8443/",                 "https://mirror.internal.example/",
        "https://github.com/",                           github,
        "https://release-assets.githubusercontent.com/",
    }) |other| try std.testing.expectError(error.UpdateOriginMismatch, mirror.target(other));
    const tagged: Feed = .{ .url = github_releases ++ "tags/v1.3.137" };
    try std.testing.expectEqualStrings("1.3.137", tagged.githubTagVersion().?);
    _ = try tagged.target("https://release-assets.githubusercontent.com/artifact");
    for ([_][]const u8{
        github_releases ++ "tags/v1.3.137/other",
        github_releases ++ "tags/v1.3.137-pre",
        github_releases ++ "tags/v1.3.1_37",
        "https://api.github.com/repos/other/repo/releases/latest",
    }) |url| {
        const other: Feed = .{ .url = url };
        try std.testing.expectError(error.UpdateOriginMismatch, other.target("https://github.com/"));
    }
    const public: Feed = .{ .url = github };
    _ = try public.target(github);
    _ = try public.target("https://github.com/amanthanvi/noctty/releases");
    _ = try public.target("https://release-assets.githubusercontent.com/asset?sig=abc");
    try std.testing.expectError(error.UpdateOriginMismatch, public.target("https://github.com.attacker.invalid/"));
    try std.testing.expectError(error.UpdateOriginMismatch, public.target("https://github.com:8443/"));
}

test "mirror host names preserve underscores without widening the origin" {
    const mirror: Feed = .{ .url = "https://releases_local.internal/latest" };
    try std.testing.expect(isValidFeedUrl(mirror.url));
    const uri = try mirror.target("https://RELEASES_local.internal:443/asset");
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    try std.testing.expectEqualStrings("RELEASES_local.internal", try uri.host.?.toRaw(&buffer));
    try std.testing.expectError(error.UpdateOriginMismatch, mirror.target("https://releases-local.internal/"));
    try std.testing.expectError(error.UpdateOriginMismatch, mirror.target("https://releases_local.internal.example/"));
    for ([_][]const u8{
        "https://releases_local..internal/",
        "https://releases_local-.internal/",
        "https://-releases_local.internal/",
        "https://releases%5flocal.internal/",
        "https://releases_local.internal@github.com/",
        "https://releases_local.internal:4_43/",
        "https://" ++ &@as([62]u8, @splat('a')) ++ "_b.internal/",
    }) |bad| try std.testing.expect(!isValidFeedUrl(bad));
}

test "IPv6 mirror origins compare the address and effective port" {
    const mirror: Feed = .{ .url = "https://[2001:db8::1]:8443/latest" };
    try mirror.checkPage("https://[2001:0DB8:0:0:0:0:0:0001]:8443/page");
    try std.testing.expectError(error.UpdateOriginMismatch, mirror.target("https://[2001:db8::1]/asset"));
    try std.testing.expectError(error.UpdateOriginMismatch, mirror.target("https://[2001:db8::2]:8443/asset"));
    const mapped: Feed = .{ .url = "https://[::ffff:192.0.2.1]/latest" };
    _ = try mapped.target("https://[::ffff:c000:201]:443/asset");
    try std.testing.expectError(error.UpdateOriginMismatch, mapped.target("https://192.0.2.1/asset"));
    for ([_][]const u8{
        "https://[2001:db8::1%25eth0]:8443/",
        "https://[2001:db8::1]x:8443/",
        "https://[2001:db8::1]:+8443/",
        "https://[2001:db8::1:2::3]:8443/",
    }) |bad| try std.testing.expect(!isValidFeedUrl(bad));
}

test "only exact project release endpoints on the official HTTPS origin allow GitHub assets" {
    const releases = "HTTPS://API.GitHub.COM:443/repos/amanthanvi/noctty/releases/";
    for ([_][]const u8{ releases ++ "latest", releases ++ "tags/v1.3.137" }, 0..) |url, index| {
        const feed: Feed = .{ .url = url };
        try std.testing.expect(feed.isProjectGitHub());
        if (index == 0) {
            try std.testing.expect(feed.githubTagVersion() == null);
        } else {
            try std.testing.expectEqualStrings("1.3.137", feed.githubTagVersion().?);
        }
        try feed.checkPage("https://github.com/amanthanvi/noctty/releases");
        _ = try feed.target("https://release-assets.githubusercontent.com/asset?sig=abc");
        try std.testing.expectError(error.UpdateOriginMismatch, feed.target("https://github.com:8443/"));
        try std.testing.expectError(error.UpdateOriginMismatch, feed.target("https://github.com.example/"));
    }
    for ([_][]const u8{
        "https://api.github.com:8443/repos/amanthanvi/noctty/releases/latest",
        "https://api.github.com.example/repos/amanthanvi/noctty/releases/latest",
        "https://api_github.com/repos/amanthanvi/noctty/releases/latest",
        "https://api.github.com/repos/other/noctty/releases/latest",
        "https://api.github.com/repos/amanthanvi/noctty-other/releases/tags/v1.3.137",
        "https://api.github.com/repos/amanthanvi/Noctty/releases/latest",
        releases ++ "Latest",
        releases ++ "%6catest",
        releases ++ "latest/",
        releases ++ "latest?extra",
        releases ++ "tags/v1.3.137?",
        releases ++ "tags/v1.3.137+build",
        releases ++ "tags/v1.3.137/../latest",
    }) |url| {
        const feed: Feed = .{ .url = url };
        try std.testing.expect(!feed.isProjectGitHub());
        try std.testing.expect(feed.githubTagVersion() == null);
        try std.testing.expectError(error.UpdateOriginMismatch, feed.target("https://github.com/"));
    }
    for ([_][]const u8{
        "https://evil@api.github.com/repos/amanthanvi/noctty/releases/latest",
        "https://api.github.com:+443/repos/amanthanvi/noctty/releases/latest",
        "https://api.github.com:4_43/repos/amanthanvi/noctty/releases/tags/v1.3.137",
        "https://api%2egithub.com/repos/amanthanvi/noctty/releases/latest",
        releases ++ "tags/v1.3.137#fragment",
    }) |url| {
        const feed: Feed = .{ .url = url };
        try std.testing.expect(!feed.isProjectGitHub());
        try std.testing.expect(feed.githubTagVersion() == null);
        try std.testing.expectError(error.InvalidUpdateUrl, feed.target("https://github.com/"));
    }
}
