/// Integration tests for HTTPClient.connectSocket sharing the client's settings.
module wscookies;

import std.algorithm.searching : canFind;
import ddcurl;
import localserver;

/// A cookie set over HTTP is sent with the WebSocket handshake.
unittest
{
    import std.stdio : stderr;
    if (curlHasProtocol("ws") == false)
    {
        stderr.writeln("wscookies: skipped, libcurl lacks ws support");
        return;
    }

    LocalServer server = new LocalServer([
        "HTTP/1.1 200 OK\r\nSet-Cookie: sid=42\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        // Refuse the upgrade, only the handshake request matters
        "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    ]);
    scope HTTPClient client = new HTTPClient();
    client.enableCookies().setBaseUrl(server.url()).addHeader("X-Ddcurl", "ws");

    HTTPResponse r = client.get("/login");
    assert(r.code == 200);

    bool threw;
    try client.connectSocket(server.url("ws") ~ "/socket");
    catch (CurlException) threw = true;
    assert(threw, "403 upgrade should fail");

    string[] reqs = server.finish();
    assert(reqs.length == 2);
    assert(reqs[1].canFind("GET /socket "), "Wrong handshake path");
    assert(reqs[1].canFind("Cookie: sid=42"), "Cookie not shared with the WebSocket");
    assert(reqs[1].canFind("X-Ddcurl: ws"), "Client header missing from handshake");
}
