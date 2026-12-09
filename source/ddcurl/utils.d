module ddcurl.utils;

import core.stdc.string : memcpy;
import core.stdc.stdlib : realloc, free;
import core.stdc.config : c_long;
import ddcurl.libcurl;
import ddlogger;

/// Growable malloc buffer that collects a response body.
package
struct MemoryBuffer
{
    /// Initial capacity, if not yet resized.
    enum INITCAP = 2048;
    void *buffer;
    size_t capacity;
    size_t length;
    
    ~this()
    {
        close();
    }
    
    /// Empty the buffer, shrinking it back to INITCAP if it grew past it.
    void reset()
    {
        // Help long-lived sessions (e.g., client services).
        // When a client previously receives a much larger response than
        // the initial capacity, it'd be nice to resize the buffer, in hopes
        // that some memory might be reclaimed later.
        // Plus, there's no point in unconditionally resizing the buffer,
        // since most (API) replies are rather short.
        if (length > INITCAP) resize(INITCAP);
        length = 0;
    }
    
    /// Append size bytes from data, growing as needed.
    void append(void *data, size_t size)
    {
        logTrace("data=%s size=%u", data, size);
        
        if (data == null)
            throw new Exception("data pointer null");
        if (size == 0)
            return;
        
        // If the current capacity cannot hold the new size,
        // resize it to the current length+size. Otherwise,
        // even when the capacity is zero, it will be allocated
        // to size (for the first allocation).
        if (length + size > capacity)
        {
            size_t newcap = length + size;
            assert(newcap >= size, "new capacity cannot hold size"); // overflow
            resize(newcap);
        }
        
        memcpy(buffer + length, data, size);
        length += size;
    }
    
    /// Set the capacity to newsize bytes.
    void resize(size_t newsize)
    {
        logTrace(".buffer=%s .cap=%u .len=%u newsize=%u", buffer, capacity, length, newsize);
        void *temp = realloc(buffer, newsize);
        if (temp == null)
            throw new Exception("Failed to allocate memory buffer");
        buffer = temp;
        capacity = newsize;
    }
    
    /// Free the buffer.
    void close()
    {
        if (buffer) free(buffer);
        buffer = null;
    }
    
    /// Buffer contents, only valid until the next reset, append, or close.
    const(char)[] toString() const
    {
        return (cast(const(char)*)buffer)[0..length];
    }
}

/// Build a curl header list from name/value pairs, or null if empty. Caller frees it.
package
curl_slist* makeHeaderList(const(string[string]) headers)
{
    curl_slist *list;
    foreach (string name, string value; headers)
    {
        // curl copies the string
        curl_slist *temp = curl_slist_append(list, (name ~ ": " ~ value ~ '\0').ptr);
        if (temp == null)
        {
            curl_slist_free_all(list);
            throw new CurlException("curl_slist_append failed");
        }
        list = temp;
    }
    return list;
}

/// Transport settings shared by HTTP requests and WebSocket connections.
package
struct ConnectOptions
{
    string userAgent;           /// User-Agent value, null to send none
    string[string] headers;     /// Extra request headers
    string cookieFile;          /// null = disabled, "" = in-memory only, path = file
    c_long verbose;             /// Print curl's trace to stderr
    c_long verifyPeers = 1;     /// Verify the TLS peer and host name
    c_long timeoutMs = 30_000;  /// Whole request, 0 for none
    c_long connectTimeoutMs;    /// Connection phase only, 0 for curl's default
    c_long lowSpeedLimit;       /// Bytes per second, 0 disables the stall check
    c_long lowSpeedTime;        /// Seconds under lowSpeedLimit before aborting
}

/// Apply opts to handle, except headers since their list outlives this call.
package
void applyOptions(CURL *handle, ref const(ConnectOptions) opts)
{
    import std.string : toStringz;

    curl_set_option(handle, CURLOPT_VERBOSE, opts.verbose);
    curl_set_option(handle, CURLOPT_SSL_VERIFYPEER, opts.verifyPeers);
    curl_set_option(handle, CURLOPT_SSL_VERIFYHOST, opts.verifyPeers);
    curl_set_option(handle, CURLOPT_TIMEOUT_MS, opts.timeoutMs);
    curl_set_option(handle, CURLOPT_CONNECTTIMEOUT_MS, opts.connectTimeoutMs);
    curl_set_option(handle, CURLOPT_LOW_SPEED_LIMIT, opts.lowSpeedLimit);
    curl_set_option(handle, CURLOPT_LOW_SPEED_TIME, opts.lowSpeedTime);
    curl_set_option(handle, CURLOPT_USERAGENT,
        opts.userAgent ? opts.userAgent.toStringz() : cast(const(char)*)null);
    if (opts.cookieFile !is null)
        curl_set_option(handle, CURLOPT_COOKIEFILE, opts.cookieFile.toStringz());
}

/// Join base and path with exactly one slash between them, path wins if it has a scheme or base is empty.
package
string joinUrl(string base, string path)
{
    import std.string : indexOf, stripLeft, stripRight;
    
    if (path.length == 0)
        return base;
    if (base.length == 0 || indexOf(path, "://") >= 0)
        return path;
    // Query or fragment attach directly
    if (path[0] == '?' || path[0] == '#')
        return base ~ path;
    return stripRight(base, "/") ~ '/' ~ stripLeft(path, "/");
}
unittest
{
    assert(joinUrl("https://x/api",  "users")    == "https://x/api/users");
    assert(joinUrl("https://x/api/", "/users")   == "https://x/api/users");
    assert(joinUrl("https://x/api/", "users")    == "https://x/api/users");
    assert(joinUrl("https://x/api",  "/users/")  == "https://x/api/users/");
    assert(joinUrl("https://x/api",  "?q=1")     == "https://x/api?q=1");
    assert(joinUrl("https://x/api",  "https://y/z") == "https://y/z");
    assert(joinUrl("https://x/api",  null)       == "https://x/api");
    assert(joinUrl(null,             "https://y") == "https://y");
}
// Initial append
unittest
{
    static immutable ubyte[3] data = [ 1, 2, 3 ];
    MemoryBuffer mem;
    mem.append(cast(void*)data.ptr, data.length);
    mem.append(cast(void*)data.ptr, data.length);
    assert(mem.length == 6);
    assert(mem.capacity >= 6);
    assert(mem.buffer);
    ubyte *p = cast(ubyte*)mem.buffer;
    assert(p[0] == 1);
    assert(p[1] == 2);
    assert(p[2] == 3);
    assert(p[3] == 1);
    assert(p[4] == 2);
    assert(p[5] == 3);
}
// Test errors
unittest
{
    MemoryBuffer mem;
    // Test null pointer
    try
    {
        mem.append(null, 0);
        assert(0); // should throw before reaching
    }
    catch (Exception ex) {}
    
    // Test zero size
    try
    {
        mem.append(cast(void*)0x123456, 0); // should just return
    }
    catch (Exception ex) {}
}
// Test realloc
unittest
{
    ubyte[] data = new ubyte[157];
    data[] = 0;
    
    enum INIT = 60;
    
    MemoryBuffer mem;
    mem.resize(INIT);
    mem.append(cast(void*)data.ptr, data.length);
    
    assert(mem.capacity > 60);
    assert(mem.length == data.length);
}