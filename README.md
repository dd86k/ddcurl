High-level HTTP/WebSocket client for D using libcurl, imitating .NET HTTPClient.

- One persistent curl handle per client, connections are reused
- Base URL, default headers, user agent, redirects, compression
- Form, multipart, and raw bodies
- Cookies in memory or in a jar file, shared with WebSockets
- Total, connect, and stall timeouts (30 s total by default)
- WebSockets with poll-based receive and idle timeouts
- Detailed errors through `CurlException`

# Install

```sh
dub add ddcurl
```

Or in `dub.sdl`:

```sdl
dependency "ddcurl" version="~>1.0"
```

| Configuration | Notes |
|---|---|
| `dynamic` (default) | Loads libcurl at runtime with ddloader |
| `static` | Links against libcurl (`curl` on POSIX, `libcurl-x64`/`libcurl-arm64` on Windows) |

To link statically:

```sdl
subConfiguration "ddcurl" "static"
```

# Usage

## HTTP

```d
import ddcurl;
import std.stdio : writeln;

void main()
{
    HTTPClient client = new HTTPClient();
    scope (exit) client.close();

    client
        .setBaseUrl("https://api.example.com/v1")
        .setUserAgent("myapp/1.0")
        .addHeader("Authorization", "Bearer token")
        .setConnectTimeout(5_000)  // ms
        .setStallTimeout(30);      // abort after 30 s under 1 B/s

    // Relative paths join onto the base URL, full URLs replace it
    HTTPResponse r = client.get("users/42");
    if (r.code != 200)
        throw new Exception("unexpected status");
    writeln(r.text);
    writeln(r.headers.get("content-type"));

    // URL-encoded form
    HTTPPostData form = new HTTPPostData();
    form.add("name", "dd");
    form.add("age", 30);
    client.post("users", form.toString());

    // JSON or any other raw body
    client.addHeader("Content-Type", "application/json");
    client.put("users/42", `{"name":"dd"}`);
    client.removeHeader("Content-Type");

    // Multipart
    ubyte[] png = [0x89, 'P', 'N', 'G'];
    client.postMultipart("avatar",
        new MultipartForm()
            .addField("user", "42")
            .addFile("file", "me.png", "image/png", png));
}
```

`get`, `post`, `put`, `patch`, `del`, `head`, and `options` all return an
`HTTPResponse`. A non-2xx status is not an error, check `code`.
Transport failures throw `CurlException`:

```d
try client.get("http://ddcurl.invalid/");
catch (CurlException ex)
    writeln(ex.msg); // Could not resolve host: ddcurl.invalid (code: 6)
```

## Cookies

```d
client.enableCookies();           // in memory
client.setCookieJar("cookies.txt"); // or persisted, written on close()
client.flushCookies();            // write the jar now
```

## WebSocket

From an `HTTPClient`, which reuses its base URL, headers, timeouts, and cookies:

```d
WebSocket ws = client.connectSocket("wss://echo.example.com/");
```

Or standalone:

```d
WebSocket ws = new WebSocketClient()
    .addHeader("Authorization", "Bearer token")
    .setConnectTimeout(5_000)
    .connect("wss://echo.example.com/");
```

Then:

```d
ws.setPollTimeout(10_000);
ws.send("hello");

while (ws.active())
{
    WebSocketMessage msg = ws.receive();
    final switch (msg.status)
    {
    case WebSocketStatus.data:
        writeln(cast(string)msg.data);
        break;
    case WebSocketStatus.timedOut: // idle, partial frames are kept
        ws.send(null, CURLWS_PING);
        break;
    case WebSocketStatus.closed:
        writeln("closed: ", msg.closeCode);
        return;
    }
}
```

`WebSocket` is not copyable and closes on scope exit.

NOTE: `HTTPClient` and `WebSocket` are not thread-safe, use one per thread.

# libcurl

WebSocket support needs libcurl 8.11 or later, or an older build with WebSocket
support enabled (experimental since 7.86). Check that `ws` and `wss` appear
under `Protocols:` in `curl --version`.

# Tests

```sh
dub test                    # unittests
dub test :tests             # integration tests, needs network
dub test :tests -c static
```

Integration tests use httpbin.org and echo.websocket.org by default. Set
`HTTPBIN_URL` to use a local [go-httpbin](https://github.com/mccutchen/go-httpbin)
instead, as CI does:

```sh
go-httpbin -port 8080 &
HTTPBIN_URL=http://127.0.0.1:8080 dub test :tests
```

# License

ISC
