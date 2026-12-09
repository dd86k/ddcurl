/// High-level implementation of a WebSocket using libcurl.
module ddcurl.websocket;

import core.stdc.stdlib : malloc, realloc, free;
import core.stdc.string : strerror;
import core.stdc.errno  : errno, EINTR;
import core.stdc.config : c_long;
import core.time : MonoTime, msecs;
import std.string;
import ddcurl.libcurl;
import ddcurl.utils;
import ddlogger;

// NOTE: WebSocket struct allows to make multiple connections using a single WSClient

/// Thrown when a poll lapses with no data ready while sending. Receiving reports
/// an idle timeout as an ordinary WebSocketMessage status instead (see
/// WebSocket.receive), but send has no tristate return, so a stalled send still
/// surfaces here. It subclasses CurlException so existing broad handlers keep
/// working.
class WebSocketTimeoutException : CurlException
{
    this(string message, string _file = __FILE__, size_t _line = __LINE__)
    {
        super(message, _file, _line);
    }
}

/// Outcome of a WebSocket.receive call.
enum WebSocketStatus
{
    /// A frame was received; its bytes are in WebSocketMessage.data.
    data,
    /// The connection was closed by the peer (or already closed locally).
    closed,
    /// The poll timed out before the frame completed. This is an ordinary idle
    /// condition: any bytes already received are retained and resumed on the
    /// next receive call, so pace a heartbeat and call receive again.
    timedOut,
}

/// Result of a WebSocket.receive call.
struct WebSocketMessage
{
    /// Received bytes, owned by the caller. Non-null only when status is WebSocketStatus.data.
    ubyte[] data;
    /// Why receive returned.
    WebSocketStatus status;
    /// RFC 6455 close status code, set only when status is
    /// WebSocketStatus.closed and the peer sent a 2-byte code in the CLOSE
    /// frame payload. Zero when the peer closed without a code.
    ushort closeCode;

    /// Returns: true when a frame was received.
    bool ok() const
    {
        return status == WebSocketStatus.data;
    }
}

private
enum // Bitflag for WebSocket
{
    WEBSOCKET_ACTIVE = 1,
}

version (Windows)
{
    // WSAPoll was added to druntime's winsock2 bindings recently;
    // older versions may not have it, so we define our own.
    private import core.sys.windows.winsock2 : SOCKET;
    private struct ws_pollfd { SOCKET fd; short events; short revents; }
    private enum short WS_POLLIN = 0x0300, WS_POLLOUT = 0x0010,
        WS_POLLERR = 0x0001, WS_POLLHUP = 0x0002, WS_POLLNVAL = 0x0004;
    pragma(lib, "ws2_32");
    private extern (Windows) int WSAPoll(ws_pollfd* fdArray, uint fds, int timeout) @nogc;
}

/// Represents an active WebSocket connection.
struct WebSocket
{
    /// Invoke constructor with an active CURL pointer instance.
    ///
    /// Usually, HTTPClient should have created one for you using HTTPClient.connectSocket,
    /// but in the case that HTTPClient doesn't cover a use-case, you're free to initiate
    /// a WebSocket instance here.
    this(CURL *handle,
        curl_slist *headers = null,
        size_t bufferSize = 4 * 1024)
    {
        if (handle == null)
            throw new Exception("Invalid cURL handle");
        
        // Allocate buffer for receiving data
        buffer = malloc(bufferSize);
        if (buffer == null)
            throw new Exception(cast(string)fromStringz( strerror(errno) ));
        bufsize = bufferSize;
        
        curl = handle;
        curl_headers = headers;
        status = WEBSOCKET_ACTIVE;

        // Get the underlying socket fd for poll()
        sockfd = getSocket();
    }
    
    ~this()
    {
        close();
    }
    
    @disable this(this);
    
    /// Receive data.
    /// Returns: A WebSocketMessage whose status indicates whether a frame was
    /// received, the connection closed, or the poll timed out while idle.
    WebSocketMessage receive()
    {
        assert(curl,    "curl==null");
        assert(buffer,  "buffer==null");
        assert(bufsize, "bufsize==0");

        if (curl == null)
            return WebSocketMessage(null, WebSocketStatus.closed);

        // recvTotal persists across calls: a frame interrupted by an idle
        // timeout is held and resumed on the next receive() instead of lost.
        size_t rdsize = void;
        // One deadline for the whole call rather than a fresh poll per wake:
        // a peer that PINGs more often than the timeout would otherwise keep
        // receive() from ever returning, and the caller from ever sending.
        MonoTime deadline = MonoTime.currTime + msecs(pollTimeout);
        bool woke;
    Lread:
        size_t bufleft = bufsize - recvTotal;
        CURLcode code = curl_ws_recv(curl, buffer + recvTotal, bufleft, &rdsize, &curl_frame);
        if (curl_frame)
        {
            with (curl_frame)
            logTrace("curl_ws_recv: code=%d curl_ws_frame { age=%d flags=%x offset=%d left=%d len=%u }",
                code, age, flags, offset, bytesleft, len);

            // Closing
            if (curl_frame.flags & CURLWS_CLOSE)
            {
                // The CLOSE payload, if present, starts with a 2-byte
                // big-endian status code (RFC 6455 5.5.1). A code-less close
                // leaves closeCode at zero.
                ushort closeCode;
                if (rdsize >= 2)
                {
                    ubyte *p = cast(ubyte*)buffer + recvTotal;
                    closeCode = cast(ushort)((p[0] << 8) | p[1]);
                }
                close();
                return WebSocketMessage(null, WebSocketStatus.closed, closeCode);
            }
        }

        switch (code) {
        case CURLE_OK:
            // libcurl answers PINGs itself; neither they nor PONGs are messages.
            if (curl_frame && curl_frame.flags & (CURLWS_PING | CURLWS_PONG))
                goto Lread;
            break;
        case CURLE_AGAIN:
            // Readable but no frame: a control frame libcurl kept to itself,
            // TLS housekeeping, or a partial record.
            if (woke)
                logTrace("curl_ws_recv: woke without a frame");
            long left = (deadline - MonoTime.currTime).total!"msecs";
            if (left <= 0 || pollSocket(POLLIN, cast(int)left) == false)
                return WebSocketMessage(null, WebSocketStatus.timedOut);
            woke = true;
            goto Lread;
        default:
            throw new CurlException(code);
        }

        recvTotal += rdsize;
        logTrace("Frame: %u / %u bytes", recvTotal, bufsize);

        // Incomplete frame
        if (curl_frame.bytesleft > 0)
        {
            // BUG: long type promotion with recvTotal + curl_frame.bytesleft
            //      On 32-bit targets, because curl_off_t is aliased to long,
            //      a type promotion is attempted to from size_t (uint) recvTotal.
            //      Safety check:
            //      - Assumes curl_frame.bytesleft > 0 (positive integer) for cast
            //      - Explicit cast forces a rule
            //      Unchecked:
            //      - If curl_frame.bytesleft >= uint.max (other problems by then)
            size_t left = cast(size_t)curl_frame.bytesleft;
            
            if (recvTotal + left >= bufsize)
            {
                size_t newsize = recvTotal + left;
                void *temp = realloc(buffer, newsize);
                if (temp == null)
                    throw new CurlException("realloc failed");
                buffer = temp;
                bufsize = newsize;
            }

            goto Lread;
        }

        // Complete frame, copied since buffer is reused by the next receive
        ubyte[] data = (cast(ubyte*)buffer)[0..recvTotal].dup;
        recvTotal = 0;
        return WebSocketMessage(data, WebSocketStatus.data);
    }
    
    /// Send text data (CURLWS_TEXT).
    /// Params: data = Text buffer.
    /// Returns: Number of sent bytes.
    size_t send(const(char)[] data)
    {
        return send(cast(ubyte[])data, CURLWS_TEXT);
    }
    
    /// Send binary data (CURLWS_BINARY).
    /// Params: data = Byte buffer.
    /// Returns: Number of sent bytes.
    size_t send(ubyte[] data)
    {
        return send(data, CURLWS_BINARY);
    }
    
    /// Send data.
    ///
    /// Note that flags contain either CURLWS_TEXT, CURLWS_BINARY,
    /// CURLWS_CLOSE, CURLWS_PING, or CURLWS_PONG.
    /// Params:
    ///   data = Byte buffer.
    ///   flags = Flags to curl_ws_send.
    /// Returns: Number of sent bytes.
    size_t send(ubyte[] data, int flags)
    {
        if (curl == null)
            return 0;
        
        // Same as close(), never hand curl a null buffer
        const(void) *ptr = data.length ? cast(const(void)*)data.ptr : "".ptr;
        size_t sendsize;
    Lsend:
        CURLcode code = curl_ws_send(curl, ptr, data.length, &sendsize, 0, flags);
        switch (code) {
        case CURLE_OK: break;
        case CURLE_AGAIN:
            if (pollSocket(POLLOUT, pollTimeout) == false)
                throw new WebSocketTimeoutException("WebSocket send timed out");
            goto Lsend;
        default:
            throw new CurlException(code);
        }
        return sendsize;
    }
    
    /// Set the poll timeout in milliseconds.
    /// Params: ms = Timeout in milliseconds. Default is 10 seconds.
    void setPollTimeout(int ms)
    {
        pollTimeout = ms;
    }

    /// Close the WebSocket connection.
    ///
    /// This sends CURLWS_CLOSE and frees up the buffers
    void close()
    {
        if (curl == null)
            return;
        
        status = 0;
        
        // Send close notification
        size_t sent = void;
        // The example uses "" instead of null, best avoid trouble.
        // Avoid using the CURLcode being returned, we're closing shop, anyway.
        cast(void)curl_ws_send(curl, "".ptr, 0, &sent, 0, CURLWS_CLOSE);
        
        // Free buffer
        if (buffer) free(buffer);
        buffer  = null;
        bufsize = 0;
        recvTotal = 0;
        
        // Cleanup headers
        if (curl_headers)
            curl_slist_free_all(curl_headers);
        
        // Cleanup
        if (curl)
            curl_easy_cleanup(curl);
        curl = null;
    }
    
    /// Check if connection is still active.
    /// Returns: true if connection active
    bool active()
    {
        return status > 0;
    }
    
private:
    CURL *curl;
    curl_slist *curl_headers;
    curl_ws_frame *curl_frame;
    
    void *buffer;
    size_t bufsize;
    size_t recvTotal; // Bytes of the in-progress frame; persists across receive() calls
    int status;
    curl_socket_t sockfd = CURL_SOCKET_BAD;
    int pollTimeout = 10_000;
    
    version (Windows)
    {
        alias pollfd  = ws_pollfd;
        alias POLLIN  = WS_POLLIN;
        alias POLLOUT = WS_POLLOUT;
        alias POLLERR = WS_POLLERR;
        alias POLLHUP = WS_POLLHUP;
        alias POLLNVAL = WS_POLLNVAL;
        alias syspoll = WSAPoll;
    }
    else
    {
        import core.sys.posix.poll : pollfd, poll, POLLIN, POLLOUT, POLLERR, POLLHUP, POLLNVAL;
        alias syspoll = poll;
    }
    
    /// Underlying socket of the connection, for poll.
    curl_socket_t getSocket()
    {
        // NOTE: Must be curl_socket_t, curl writes an int on POSIX
        curl_socket_t sockfd = CURL_SOCKET_BAD;
        CURLcode code = curl_easy_getinfo(curl, CURLINFO_ACTIVESOCKET, &sockfd);
        if (code)
            throw new CurlException(code);
        if (sockfd == CURL_SOCKET_BAD)
            throw new CurlException("No active socket");
        return sockfd;
    }
    
    /// Wait up to timeout ms for events (POLLIN or POLLOUT), true if ready, false on timeout.
    bool pollSocket(short events, int timeout)
    {
        pollfd pfd;
        pfd.fd = sockfd;
        pfd.events = events;

    Lpoll:
        int ret = syspoll(&pfd, 1, timeout);
        if (ret < 0)
        {
            // D stops the world with signals, so a GC on another thread
            // interrupts a blocking poll(). EINTR is not a failure.
            version (Posix) if (errno == EINTR) goto Lpoll;
            throw new Exception(cast(string)fromStringz( strerror(errno) ));
        }
        if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))
            throw new CurlException("WebSocket poll error");
        return ret > 0;
    }
}

/// Open a WebSocket at url with opts, borrowing share only for the handshake.
///
/// NOTE: share has no lock callbacks, so the handshake must run on the
///       thread that owns share. The handle drops it afterwards, so the
///       socket may outlive share or move to another thread.
package
WebSocket openWebSocket(string url, ref const(ConnectOptions) opts, CURLSH *share = null)
{
    assert(url);

    // Dynamic binding loads ws functions optionally, they may be null
    version (DynamicBinding)
    {
        if (curl_ws_recv == null || curl_ws_send == null)
            throw new Exception("WebSockets are unavailable");
    }

    // A WebSocket needs its own handle in CONNECT_ONLY mode
    CURL *curl = curl_easy_init();
    if (curl == null)
        throw new CurlException("curl_easy_init failed");
    scope (failure) curl_easy_cleanup(curl);

    curl_set_option(curl, CURLOPT_URL, url.toStringz());
    curl_set_option(curl, CURLOPT_CONNECT_ONLY, 2); // WS style
    if (share)
        curl_set_option(curl, CURLOPT_SHARE, cast(void*)share);
    applyOptions(curl, opts);

    curl_slist *curl_headers = makeHeaderList(opts.headers);
    scope (failure) curl_slist_free_all(curl_headers);
    if (curl_headers)
        curl_set_option(curl, CURLOPT_HTTPHEADER, curl_headers);

    // Perform HTTP call, curl manages the upgrade
    CURLcode code = curl_easy_perform(curl);
    if (code)
        throw new CurlException(code, curl);

    if (share)
        curl_set_option(curl, CURLOPT_SHARE, cast(void*)null);

    return WebSocket(curl, curl_headers);
}

/// Standalone WebSocket opener, use HTTPClient.connectSocket to reuse a client's settings and cookies.
class WebSocketClient
{
    this()
    {
        curlLoad(); // Depends on libcurl
    }
    
    /// Add header to all future connections.
    typeof(this) addHeader(string name, string value)
    {
        options.headers[name] = value;
        return this;
    }
    
    /// Set the User-Agent of the handshake.
    typeof(this) setUserAgent(string agent)
    {
        options.userAgent = agent;
        return this;
    }
    
    /// Set peer verification option.
    typeof(this) setVerifyPeers(bool v)
    {
        options.verifyPeers = cast(c_long)v;
        return this;
    }
    
    /// Set CURL's verbose flag.
    typeof(this) setVerbose(bool v)
    {
        options.verbose = cast(c_long)v;
        return this;
    }
    
    /// Set the handshake timeout in milliseconds, 0 for none. Default is 30 seconds.
    typeof(this) setTimeout(long ms)
    {
        options.timeoutMs = cast(c_long)ms;
        return this;
    }
    
    /// Set the connection phase timeout in milliseconds, 0 for curl's default.
    typeof(this) setConnectTimeout(long ms)
    {
        options.connectTimeoutMs = cast(c_long)ms;
        return this;
    }
    
    /// Connect to a WebSocket.
    ///
    /// Protocols: ws://, wss://
    /// Returns: WebSocket connection.
    WebSocket connect(string url)
    {
        return openWebSocket(url, options);
    }
    
private:
    ConnectOptions options;
}

version (none)
unittest
{
    static immutable string wsurl = "wss://echo.websocket.org"; // echos whatever sent
    WebSocketClient wsclient = new WebSocketClient();
    WebSocket ws = wsclient.connect(wsurl);
    
    writeln("ws init: ", cast(string)ws.receive().data);

    writeln("ws sending: ", "test hello");
    ws.send("test hello");

    Thread.sleep(1.seconds);

    writeln("ws receiving: ", cast(string)ws.receive().data);
    ws.close();
}
