module ddcurl.utils;

import core.stdc.string : memcpy;
import core.stdc.stdlib : malloc, realloc, free;
import ddcurl.libcurl;
import ddlogger;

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
    
    void resize(size_t newsize)
    {
        logTrace(".buffer=%s .cap=%u .len=%u newsize=%u", buffer, capacity, length, newsize);
        void *temp = realloc(buffer, newsize);
        if (temp == null)
            throw new Exception("Failed to allocate memory buffer");
        buffer = temp;
        capacity = newsize;
    }
    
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
curl_slist* makeHeaderList(string[string] headers)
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