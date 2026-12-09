/// High-level implementation of a HTTP client using libcurl.
module ddcurl.http;

import core.stdc.config : c_long;
import std.outbuffer;
import std.uri;
import std.string;
import std.algorithm.searching : startsWith;
import std.json;
import std.conv : to;
import std.concurrency;
import ddcurl.libcurl;
import ddcurl.utils;
import ddlogger;
public import ddcurl.websocket : WebSocket;
import ddcurl.websocket : openWebSocket;

immutable
{
    string httpHeaderAuthorization = "Authorization";
}

//
// Basic HTTP client using libcurl
//

/// Builder for an application/x-www-form-urlencoded body, names and values are percent-encoded.
class HTTPPostData
{
    this()
    {
        buffer = new OutBuffer();
    }
    
    /// Add a text field.
    void add(string name, string value)
    {
        if (buffer.offset) buffer.write('&');
        buffer.write(encodeComponent(name));
        buffer.write('=');
        buffer.write(encodeComponent(value));
    }
    /// Add an unsigned integer field.
    void add(string name, ulong value)
    {
        add(name, value.to!string);
    }
    /// Add an integer field.
    void add(string name, int value)
    {
        add(name, value.to!string);
    }

    /// Encoded body.
    override
    string toString() const
    {
        return (cast(const(char)[])buffer.toBytes()).idup;
    }
    
private:
    OutBuffer buffer;
}

/// One part of a multipart/form-data body.
struct MimePart
{
    string name;          /// Form field name.
    string value;         /// Text fields: field value.
    const(ubyte)[] data;  /// File fields: file content.
    string filename;      /// File fields: remote filename. Null means text field.
    string contentType;   /// File fields: MIME type (e.g. "image/png").
}

/// Builder for a multipart/form-data request body.
///
/// Used with HTTPClient.postMultipart.
class MultipartForm
{
    /// Add a text field.
    /// Params:
    ///   name = Form field name.
    ///   value = Field value.
    typeof(this) addField(string name, string value)
    {
        MimePart part;
        part.name = name;
        part.value = value;
        parts ~= part;
        return this;
    }

    /// Add a file field.
    /// Params:
    ///   name = Form field name.
    ///   filename = Remote filename sent in the part header.
    ///   contentType = MIME type of the content (e.g. "image/png").
    ///   data = File content.
    typeof(this) addFile(string name, string filename, string contentType, const(ubyte)[] data)
    {
        MimePart part;
        part.name = name;
        part.filename = filename;
        part.contentType = contentType;
        part.data = data;
        parts ~= part;
        return this;
    }

package:
    MimePart[] parts;
}

/// Response header fields of the final response, in arrival order, names matched without regard to case.
struct HTTPHeaders
{
    /// One header field.
    struct Field
    {
        string name;  /// Name as sent by the server.
        string value; /// Value, surrounding whitespace removed.
    }
    
    /// Value of the first field called name, or null.
    string get(string name) const
    {
        foreach (ref const(Field) f; fields)
        {
            if (icmp(f.name, name) == 0)
                return f.value;
        }
        return null;
    }
    
    /// Values of every field called name in order, for repeated fields like Set-Cookie.
    string[] getAll(string name) const
    {
        string[] values;
        foreach (ref const(Field) f; fields)
        {
            if (icmp(f.name, name) == 0)
                values ~= f.value;
        }
        return values;
    }
    
    /// Pointer to the first value of name, or null.
    const(string)* opBinaryRight(string op : "in")(string name) const
    {
        foreach (ref const(Field) f; fields)
        {
            if (icmp(f.name, name) == 0)
                return &f.value;
        }
        return null;
    }
    
    /// First value of name, throws RangeError if missing.
    string opIndex(string name, string _file = __FILE__, size_t _line = __LINE__) const
    {
        import core.exception : RangeError;
        const(string) *value = name in this;
        if (value == null)
            throw new RangeError(_file, _line);
        return *value;
    }
    
    /// Iterate over name and value of each field in arrival order.
    int opApply(scope int delegate(string name, string value) dg) const
    {
        foreach (ref const(Field) f; fields)
        {
            int r = dg(f.name, f.value);
            if (r)
                return r;
        }
        return 0;
    }
    
    /// Number of fields, repeated names counted each time.
    size_t length() const
    {
        return fields.length;
    }
    
package:
    Field[] fields;
    
    /// Drop fields of an earlier response, like a redirect or 100 Continue.
    void clear()
    {
        // Not reused, an earlier HTTPResponse may still hold the array
        fields = null;
    }
}

struct HTTPResponse
{
    int code;
    string text;
    HTTPHeaders headers; /// Response headers of the final response.

    /// Response body as raw bytes. The body is stored as-is; this is a
    /// reinterpreting slice for binary responses (images, archives, etc.).
    const(ubyte)[] bytes() const
    {
        return cast(const(ubyte)[])text;
    }
}

class HTTPClient
{
    this()
    {
        curlLoad(); // Depends on libcurl
    }

    ~this()
    {
        close();
    }

    /// Clean up the persistent curl handle and write cookies to the jar file.
    void close()
    {
        if (curl)
        {
            curl_easy_cleanup(curl);
            curl = null;
        }
        // After the handle, which still reads it to write the jar
        if (cookieShare)
        {
            curl_share_cleanup(cookieShare);
            cookieShare = null;
        }
    }
    
    /// Set CURL's verbose flag.
    /// Params: verbose = When enabled, CURL outputs information via stderr.
    typeof(this) setVerbose(bool verbose)
    {
        config.verbose = cast(c_long)verbose;
        return this;
    }
    
    /// Set a base URL that will be used in all future requests.
    /// Params:
    ///   base = Prefix, including protocol and domain
    typeof(this) setBaseUrl(string base)
    {
        baseUrl = base;
        return this;
    }
    
    /// Set the user-agent string that will be used in all future requests.
    /// Params:
    ///   agent = User agent string.
    typeof(this) setUserAgent(string agent)
    {
        config.userAgent = agent;
        return this;
    }
    
    /// Add header to all future requests.
    /// Params:
    ///   name = Field name.
    ///   value = Value.
    typeof(this) addHeader(string name, string value)
    {
        config.headers[name] = value;
        return this;
    }
    // remove default header
    /// Remove header from all future requests.
    /// Params:
    ///   name = Field name.
    typeof(this) removeHeader(string name)
    {
        config.headers.remove(name);
        return this;
    }
    
    /// Set peer verification option.
    /// Params:
    ///   v = True to perform peer verification.
    typeof(this) setVerifyPeers(bool v)
    {
        config.verifyPeers = cast(c_long)v;
        return this;
    }
    
    /// Set the maximum amount of redirections allowed.
    /// Params:
    ///   n = Number of redirections. -1 being infinite.
    typeof(this) setMaxRedirects(int n)
    {
        curlMaxRedirects = n;
        return this;
    }
    
    /// Set the timeout for a whole request, connection and transfer included.
    /// Params:
    ///   ms = Timeout in milliseconds, 0 for none. Default is 30 seconds.
    typeof(this) setTimeout(long ms)
    {
        config.timeoutMs = cast(c_long)ms;
        return this;
    }
    
    /// Set the timeout for the connection phase alone, DNS and TLS handshake included.
    /// Params:
    ///   ms = Timeout in milliseconds, 0 for curl's default of 300 seconds.
    typeof(this) setConnectTimeout(long ms)
    {
        config.connectTimeoutMs = cast(c_long)ms;
        return this;
    }
    
    /// Abort a transfer that stays under minBytesPerSecond for seconds, off by default.
    ///
    /// Unlike setTimeout this does not limit slow but steady downloads, pair it
    /// with setTimeout(0) for large transfers.
    /// Params:
    ///   seconds = Stall duration before aborting, 0 to disable.
    ///   minBytesPerSecond = Average speed under which the transfer counts as stalled.
    typeof(this) setStallTimeout(long seconds, long minBytesPerSecond = 1)
    {
        config.lowSpeedTime = cast(c_long)seconds;
        config.lowSpeedLimit = seconds ? cast(c_long)minBytesPerSecond : 0;
        return this;
    }
    
    /// Enable or disable transparent content compression.
    ///
    /// Enabled by default: requests advertise every content encoding this
    /// libcurl build supports (gzip, deflate, and depending on the build,
    /// br and zstd) and libcurl decompresses the body before it reaches
    /// HTTPResponse.text.
    ///
    /// Note that the response Content-Encoding and Content-Length headers
    /// still describe the compressed body, while text and bytes hold the
    /// decompressed one. Disable this if the raw body is wanted.
    ///
    /// Setting an Accept-Encoding header manually with addHeader takes
    /// precedence and leaves the body compressed, since libcurl only
    /// decodes what it advertised itself.
    /// Params:
    ///   enabled = True to accept and decompress compressed responses.
    typeof(this) setAcceptEncoding(bool enabled)
    {
        // "" asks libcurl for everything it supports, null disables it
        acceptEncoding = enabled ? "" : null;
        return this;
    }

    /// Enable in-memory cookie handling.
    ///
    /// Cookies received via Set-Cookie headers are stored and sent on
    /// subsequent requests. Cookies are not persisted to disk.
    typeof(this) enableCookies()
    {
        config.cookieFile = "";
        return this;
    }

    /// Set a cookie jar file for persistent cookies.
    ///
    /// Cookies are read from the file at the start and written back on close.
    /// Also enables in-memory cookie handling for the session.
    /// Params:
    ///   path = File path. The file is created if it does not exist.
    typeof(this) setCookieJar(string path)
    {
        config.cookieFile = path;
        cookieJar = path;
        return this;
    }
    
    /// Write the in-memory cookies to the cookie jar file immediately,
    /// without tearing down the connection.
    ///
    /// Requires a cookie jar to have been set via setCookieJar. Does
    /// nothing if no handle exists yet or no jar is configured.
    /// Returns: true on success, false if there was nothing to flush.
    bool flushCookies()
    {
        if (curl is null || cookieJar is null)
            return false;
        // "FLUSH" tells libcurl to write all known cookies to the
        // file set with CURLOPT_COOKIEJAR.
        curl_set_option(curl, CURLOPT_COOKIELIST, cast(char*)"FLUSH".ptr);
        return true;
    }
    
    /// Get the value set of a previously set header field name.
    /// Params:
    ///   name = Header field name.
    /// Returns: String pointer. If null, header entry does not exist.
    string* getHeader(string name)
    {
        return name in config.headers;
    }
    
    /// Perform a GET request.
    /// Params:
    ///   path = Full or postfix URL path.
    /// Returns: HTTP response.
    HTTPResponse get(string path = null) // TODO: get parameters
    {
        string canon = canonicalPath(path);

        logDebugging("GET %s", canon);
        
        prepareHandle();
        
        return send(canon);
    }

    /// Perform a POST request.
    ///
    /// Best used with HTTPPostData to help with encoding POST HTML forms.
    /// Params:
    ///   path = Full or postfix URL path.
    ///   payload = Payload. Can be empty.
    /// Returns: HTTP response.
    HTTPResponse post(string path = null, string payload = null)
    {
        string canon = canonicalPath(path);

        logDebugging("POST %s (%u bytes)", canon, payload.length);

        prepareHandle();

        // Set POST option
        curl_set_option(curl, CURLOPT_POST, 1);
        
        // Now specify the POST data
        if (payload)
        {
            // NOTE: Documentation say that for -1 (default), strlen is used.
            //       But the example does strlen() for CURLOPT_POSTFIELDSIZE.
            //       The example for CURLOPT_POSTFIELDSIZE_LARGE does not.
            //       Let's trust the doc and assume it's same to do this.
            curl_set_option(curl, CURLOPT_POSTFIELDSIZE, payload.length);
            curl_set_option(curl, CURLOPT_POSTFIELDS,    payload.ptr);
        }
        else // Empty payload
        {
            curl_set_option(curl, CURLOPT_POSTFIELDSIZE, 0);
        }
        
        return send(canon);
    }
    
    /// Perform a POST request with a multipart/form-data body.
    ///
    /// libcurl generates the boundary and Content-Type header itself.
    /// Params:
    ///   path = Full or postfix URL path.
    ///   form = Multipart form body.
    /// Returns: HTTP response.
    HTTPResponse postMultipart(string path, MultipartForm form)
    {
        // Dynamic binding loads mime functions optionally; they may be null
        // (mime API is available since libcurl 7.56)
        version (DynamicBinding)
        {
            if (curl_mime_init == null)
                throw new Exception("Multipart is unavailable");
        }

        string canon = canonicalPath(path);

        logDebugging("POST %s (multipart, %u parts)", canon, form.parts.length);

        prepareHandle();

        curl_mime *mime = curl_mime_init(curl);
        if (mime == null)
            throw new CurlException("curl_mime_init returned null");
        scope (exit)
        {
            // Detach the body from the handle before freeing it so a later
            // request cannot reference freed memory
            curl_set_option(curl, CURLOPT_MIMEPOST, cast(void*)null);
            curl_mime_free(mime);
        }

        foreach (ref MimePart p; form.parts)
        {
            curl_mimepart *part = curl_mime_addpart(mime);
            if (part == null)
                throw new CurlException("curl_mime_addpart returned null");

            CURLcode mcode = curl_mime_name(part, p.name.toStringz());
            if (mcode)
                throw new CurlException(mcode);

            if (p.filename) // File field
            {
                // curl_mime_data copies the content
                mcode = curl_mime_data(part, cast(const(char)*)p.data.ptr, p.data.length);
                if (mcode)
                    throw new CurlException(mcode);
                mcode = curl_mime_filename(part, p.filename.toStringz());
                if (mcode)
                    throw new CurlException(mcode);
                if (p.contentType)
                {
                    mcode = curl_mime_type(part, p.contentType.toStringz());
                    if (mcode)
                        throw new CurlException(mcode);
                }
            }
            else // Text field
            {
                mcode = curl_mime_data(part,
                    p.value.length ? p.value.ptr : "".ptr, p.value.length);
                if (mcode)
                    throw new CurlException(mcode);
            }
        }

        // CURLOPT_MIMEPOST implies POST
        curl_set_option(curl, CURLOPT_MIMEPOST, mime);

        return send(canon);
    }
    
    /// Perform a PUT request.
    /// Params:
    ///   path = Full or postfix URL path.
    ///   payload = Payload. Can be empty.
    /// Returns: HTTP response.
    HTTPResponse put(string path = null, string payload = null)
    {
        string canon = canonicalPath(path);

        logDebugging("PUT %s (%u bytes)", canon, payload.length);

        prepareHandle();

        curl_set_option(curl, CURLOPT_CUSTOMREQUEST, "PUT".ptr);

        if (payload)
        {
            curl_set_option(curl, CURLOPT_POSTFIELDSIZE, payload.length);
            curl_set_option(curl, CURLOPT_POSTFIELDS,    payload.ptr);
        }
        else
        {
            curl_set_option(curl, CURLOPT_POSTFIELDSIZE, 0);
        }

        return send(canon);
    }

    /// Perform a PATCH request.
    /// Params:
    ///   path = Full or postfix URL path.
    ///   payload = Payload. Can be empty.
    /// Returns: HTTP response.
    HTTPResponse patch(string path = null, string payload = null)
    {
        string canon = canonicalPath(path);

        logDebugging("PATCH %s (%u bytes)", canon, payload.length);

        prepareHandle();

        curl_set_option(curl, CURLOPT_CUSTOMREQUEST, "PATCH".ptr);

        if (payload)
        {
            curl_set_option(curl, CURLOPT_POSTFIELDSIZE, payload.length);
            curl_set_option(curl, CURLOPT_POSTFIELDS,    payload.ptr);
        }
        else
        {
            curl_set_option(curl, CURLOPT_POSTFIELDSIZE, 0);
        }

        return send(canon);
    }

    /// Perform a DELETE request.
    /// Params:
    ///   path = Full or postfix URL path.
    /// Returns: HTTP response.
    HTTPResponse del(string path = null)
    {
        string canon = canonicalPath(path);

        logDebugging("DELETE %s", canon);

        prepareHandle();

        curl_set_option(curl, CURLOPT_CUSTOMREQUEST, "DELETE".ptr);

        return send(canon);
    }

    /// Perform a HEAD request.
    /// Params:
    ///   path = Full or postfix URL path.
    /// Returns: HTTP response (text will be empty, only code is meaningful).
    HTTPResponse head(string path = null)
    {
        string canon = canonicalPath(path);

        logDebugging("HEAD %s", canon);

        prepareHandle();

        curl_set_option(curl, CURLOPT_NOBODY, 1);

        return send(canon);
    }

    /// Perform an OPTIONS request.
    /// Params:
    ///   path = Full or postfix URL path.
    /// Returns: HTTP response.
    HTTPResponse options(string path = null)
    {
        string canon = canonicalPath(path);

        logDebugging("OPTIONS %s", canon);

        prepareHandle();

        curl_set_option(curl, CURLOPT_CUSTOMREQUEST, "OPTIONS".ptr);

        return send(canon);
    }

    // perform a post request with an associative array payload
    /*
    HTTPResponse post(string path, ...)
    {
        import core.vararg;
        
        size_t argcount = _arguments.length;
        if (argcount == 0)
            return post(path, null);
        if (argcount % 2)
            throw new Exception("Odd count of arguments");
        
        scope HTTPPostData payload = new HTTPPostData();
        
    Larg:
        string field = va_arg!string(_argptr);
        string value = va_arg!string(_argptr);
        payload.add(field, value);
        if (argcount - 2 > 0)
        {
            argcount -= 2;
            goto Larg;
        }
        
        return post(path, payload.toString());
    }
    */
    
    /// Connect to a WebSocket with this client's base URL, headers, timeouts, and cookies.
    ///
    /// Protocols: ws://, wss://
    /// Returns: WebSocket connection, independent from this client once open.
    WebSocket connectSocket(string url)
    {
        CURLSH *share = config.cookieFile !is null ? cookieStore() : null;
        return openWebSocket(canonicalPath(url), config, share);
    }
    
private:
    CURL *curl;
    string baseUrl;
    ConnectOptions config;
    
    // Cookie support
    string cookieJar;  // null = disabled, path = write cookies on cleanup
    CURLSH *cookieShare; // created on first use, see cookieStore
    
    char[CURL_ERROR_SIZE] error_buffer;

    c_long curlMaxRedirects = 5;
    string acceptEncoding = ""; // null = disabled, "" = every supported encoding
    MemoryBuffer memorybuf;
    HTTPHeaders respHeaders; // Collected during send()
    
    /// Create the persistent handle if needed and clear method options left by the last request.
    void prepareHandle()
    {
        if (curl == null)
        {
            curl = curl_easy_init();
            if (curl == null)
                throw new CurlException("curl_easy_init returned null");
        }
        
        // NOTE: Order matters. NOBODY=0 turns HEAD back into GET,
        //       then POST=0 does the same for POST.
        curl_set_option(curl, CURLOPT_NOBODY, 0);
        curl_set_option(curl, CURLOPT_POST, 0);
        curl_set_option(curl, CURLOPT_CUSTOMREQUEST, cast(const(char)*)null);
    }
    
    /// Cookie store shared by the handle and WebSockets of this client, created on first call.
    CURLSH* cookieStore()
    {
        if (cookieShare)
            return cookieShare;
        cookieShare = curl_share_init();
        if (cookieShare == null)
            throw new CurlException("curl_share_init failed");
        if (curl_share_setopt(cookieShare, CURLSHOPT_SHARE, CURL_LOCK_DATA_COOKIE))
        {
            curl_share_cleanup(cookieShare);
            cookieShare = null;
            throw new CurlException("curl_share_setopt failed");
        }
        return cookieShare;
    }
    
    /// Full URL for suffix joined to the base URL, throws if both are empty.
    string canonicalPath(string suffix)
    {
        string url = joinUrl(baseUrl, suffix);
        if (url.length == 0)
            throw new Exception("Path is empty and BaseURL is unset");
        return url;
    }
    
    // Check if a request header was set, regardless of its casing
    bool hasHeader(string name)
    {
        foreach (string key, string value; config.headers)
        {
            if (icmp(key, name) == 0)
                return true;
        }
        return false;
    }
    
    /// Set the request headers on handle and return the list. Caller frees it.
    curl_slist* addAllHeaders(CURL *handle)
    {
        curl_slist *list = makeHeaderList(config.headers);
        scope (failure) curl_slist_free_all(list);
        curl_set_option(handle, CURLOPT_HTTPHEADER, list);
        return list;
    }
    
    HTTPResponse send(string path)
    {
        assert(curl);
        assert(path);
        
        logTrace("handle=%s path=%s", curl, path);
        
        // Set options
        curl_set_option(curl, CURLOPT_URL, path.toStringz());
        curl_set_option(curl, CURLOPT_TCP_KEEPALIVE, 1); // forgot what this fixes
        curl_set_option(curl, CURLOPT_FOLLOWLOCATION, cast(c_long)(curlMaxRedirects != 0));
        curl_set_option(curl, CURLOPT_MAXREDIRS, curlMaxRedirects);
        curl_set_option(curl, CURLOPT_ERRORBUFFER, error_buffer.ptr);
        
        // Set read function with user pointer
        curl_set_option(curl, CURLOPT_WRITEFUNCTION, &readResponse);
        curl_set_option(curl, CURLOPT_WRITEDATA, this);

        // Capture response headers
        curl_set_option(curl, CURLOPT_HEADERFUNCTION, &readHeader);
        curl_set_option(curl, CURLOPT_HEADERDATA, this);
        
        // Content compression. A caller-supplied Accept-Encoding header wins
        // over this option in libcurl, and libcurl refuses to decode what it
        // did not advertise itself, so leave the option off in that case
        // instead of handing back a body we claim is decompressed.
        curl_set_option(curl, CURLOPT_ACCEPT_ENCODING,
            acceptEncoding !is null && hasHeader("Accept-Encoding") == false ?
                acceptEncoding.toStringz() : cast(const(char)*)null);
        
        // Cookie handling, the share must be set before applyOptions loads the file
        if (config.cookieFile !is null)
            curl_set_option(curl, CURLOPT_SHARE, cast(void*)cookieStore());
        applyOptions(curl, config);
        if (cookieJar !is null)
            curl_set_option(curl, CURLOPT_COOKIEJAR, cookieJar.toStringz());
        
        // Detach before freeing so the handle never holds a freed list
        curl_slist *curl_headers = addAllHeaders(curl);
        scope (exit)
        {
            cast(void)curl_easy_setopt(curl, CURLOPT_HTTPHEADER, cast(void*)null);
            curl_slist_free_all(curl_headers);
        }
        
        // Perform request
        memorybuf.reset();
        respHeaders.clear();
        CURLcode code = curl_easy_perform(curl);
        if (code)
            throw new CurlException(code);
        
        // Get response code
        c_long response_code;
        code = curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &response_code);
        if (code)
            throw new CurlException(code);
        
        // Copy the body, memorybuf is reused by the next request
        return HTTPResponse(
            cast(int)response_code,
            memorybuf.toString().idup,
            respHeaders,
        );
    }
}

// "[...] this callback gets called many times and each invoke delivers"
// "another chunk of data. ptr points to the delivered data, and the size"
// "of that data is nmemb; size is always 1."
// Observed: nmemb is always 1, size varies.
private
extern (C) // ABI issues otherwise
size_t readResponse(void *ptr, size_t size, size_t nmemb, void *userdata)
{
    logTrace("ptr=%s size=%u nmemb=%u userdata=%s", ptr, size, nmemb, userdata);
    assert(userdata, "userdata null");
    if (ptr == null || size == 0 || nmemb == 0)
        return 0;
    size_t realsize = size * nmemb;
    HTTPClient client = cast(HTTPClient)userdata;
    client.memorybuf.append(ptr, realsize);
    return realsize;
}

/// Collect one response header line into the client, a status line starts a new response.
private
extern (C)
size_t readHeader(void *ptr, size_t size, size_t nmemb, void *userdata)
{
    if (ptr == null || size == 0 || nmemb == 0)
        return 0;
    
    size_t realsize = size * nmemb;
    HTTPClient client = cast(HTTPClient)userdata;
    
    const(char)[] line = stripRight((cast(const(char)*)ptr)[0 .. realsize]);
    
    // Status line of each hop (redirect, 100 Continue, proxy CONNECT)
    if (line.startsWith("HTTP/"))
    {
        client.respHeaders.clear();
        return realsize;
    }
    
    ptrdiff_t colon = indexOf(line, ':');
    if (colon <= 0)
        return realsize;
    
    client.respHeaders.fields ~= HTTPHeaders.Field(
        line[0 .. colon].idup,
        strip(line[colon + 1 .. $]).idup);
    return realsize;
}
