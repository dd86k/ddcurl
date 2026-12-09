/// Integration tests for request header handling.
/// Requires httpbin, see testenv.
module headers;

import ddcurl.http;
import std.json;
import testenv;

/// Removing a header on a reused handle must not re-send it.
///
/// Regression: addAllHeaders returned early on an empty header set without
/// touching CURLOPT_HTTPHEADER. Because the handle is persistent and send()
/// frees the previous request's slist, the option was left dangling and the
/// next header-less request re-transmitted the previous request's headers.
unittest
{
    scope auto client = new HTTPClient();
    client.setMaxRedirects(5);

    // First request carries a custom header.
    client.addHeader("X-Ddcurl-Test", "present");
    HTTPResponse r1 = client.get(httpbin("/headers"));
    assert(r1.code == 200, "Expected 200 for first request");

    assert(headerValue(r1.text, "X-Ddcurl-Test") == "present", "Custom header missing on first request");

    // Remove it, then reuse the same handle for a header-less request.
    client.removeHeader("X-Ddcurl-Test");
    HTTPResponse r2 = client.get(httpbin("/headers"));
    assert(r2.code == 200, "Expected 200 for second request");

    assert(headerValue(r2.text, "X-Ddcurl-Test") is null,
        "Removed header must not be re-sent from the freed slist");
}

/// Headers longer than 256 bytes must be sent intact (long bearer tokens).
unittest
{
    import std.array : replicate;

    string token = replicate("x", 1000);
    scope auto client = new HTTPClient();
    client.addHeader("X-Ddcurl-Long", token);

    HTTPResponse r = client.get(httpbin("/headers"));
    assert(r.code == 200);
    assert(headerValue(r.text, "X-Ddcurl-Long") == token,
        "Long header value mismatch");
}

/// A failed request must not leak its method into the next one.
unittest
{
    scope auto client = new HTTPClient();
    client.setMaxRedirects(5);

    foreach (string method; ["PUT", "PATCH", "DELETE", "OPTIONS", "HEAD"])
    {
        // .invalid never resolves (RFC 2606)
        bool threw;
        try switch (method)
        {
        case "PUT":     client.put("http://ddcurl.invalid/", "x"); break;
        case "PATCH":   client.patch("http://ddcurl.invalid/", "x"); break;
        case "DELETE":  client.del("http://ddcurl.invalid/"); break;
        case "OPTIONS": client.options("http://ddcurl.invalid/"); break;
        case "HEAD":    client.head("http://ddcurl.invalid/"); break;
        default: assert(0);
        }
        catch (Exception) threw = true;
        assert(threw, method ~ " to .invalid should fail");

        HTTPResponse r = client.get(httpbin("/anything"));
        assert(r.code == 200);
        assert(r.text.length, "GET after failed " ~ method ~ " has no body");
        assert(parseJSON(r.text)["method"].str == "GET",
            "GET after failed " ~ method ~ " used the wrong method");
    }
}

/// Response headers: repeated fields kept, names matched without case, redirect hops dropped.
unittest
{
    HTTPClient client = new HTTPClient();
    scope (exit) client.close();
    
    HTTPResponse r1 = client.get(httpbin("/response-headers?X-Dup=a&X-Dup=b"));
    assert(r1.code == 200);
    assert(r1.headers.getAll("x-dup") == [ "a", "b" ], "Repeated header lost");
    assert(r1.headers["X-DUP"] == "a");
    assert(r1.headers.get("content-type") != null, "Lookup should ignore case");
    assert(("Nope" in r1.headers) == null);
    
    // Hop 1 is a 302 with Location, the final 200 has none
    HTTPResponse r2 = client.get(httpbin("/redirect/1"));
    assert(r2.code == 200);
    assert(("Location" in r2.headers) == null, "Redirect hop headers leaked");
    assert(r2.headers.getAll("Content-Type").length == 1, "Headers from several hops");
}
