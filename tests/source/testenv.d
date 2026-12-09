/// Helpers for the httpbin-based integration tests.
///
/// Set HTTPBIN_URL to run them against a local go-httpbin instead of httpbin.org.
/// The two differ in JSON shapes, so read replies through these helpers.
module testenv;

import std.json;

/// URL for path on the httpbin instance from HTTPBIN_URL, or httpbin.org.
string httpbin(string path)
{
    import std.process : environment;
    import std.string : stripRight;
    return stripRight(environment.get("HTTPBIN_URL", "https://httpbin.org"), "/") ~ path;
}

/// Value of header name in a /headers or /anything reply, or null if absent.
string headerValue(string body, string name)
{
    JSONValue headers = parseJSON(body)["headers"];
    const(JSONValue) *v = name in headers.object;
    if (v == null)
        return null;
    // go-httpbin sends every value as an array
    return v.type == JSONType.array ? (*v)[0].str : v.str;
}

/// Cookie object from a /cookies reply, httpbin.org wraps it in "cookies" and go-httpbin does not.
JSONValue cookieObject(string body)
{
    JSONValue j = parseJSON(body);
    if (const(JSONValue) *c = "cookies" in j.object)
    {
        if (c.type == JSONType.object)
            return *c;
    }
    return j;
}
