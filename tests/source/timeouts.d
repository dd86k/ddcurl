/// Integration tests for connection and stall timeouts.
module timeouts;

import core.time : MonoTime, Duration, seconds;
import ddcurl;
import ddcurl.libcurl : CURLcode, CURLE_OPERATION_TIMEDOUT;
import localserver;

/// Connect timeout fires on an unreachable host. Requires a network that drops 10.255.255.1.
unittest
{
    scope HTTPClient client = new HTTPClient();
    client.setTimeout(0).setConnectTimeout(500);

    MonoTime start = MonoTime.currTime;
    CURLcode code;
    try client.get("http://10.255.255.1/");
    catch (CurlException ex) code = ex.code;
    Duration took = MonoTime.currTime - start;

    assert(code == CURLE_OPERATION_TIMEDOUT, "Expected a timeout");
    assert(took < 3.seconds, "Connect timeout ignored");
}

/// Stall timeout aborts a silent peer even with no total timeout.
unittest
{
    LocalServer server = new LocalServer([ null ]);
    scope HTTPClient client = new HTTPClient();
    client.setTimeout(0).setStallTimeout(1);

    MonoTime start = MonoTime.currTime;
    CURLcode code;
    try client.get(server.url());
    catch (CurlException ex) code = ex.code;
    Duration took = MonoTime.currTime - start;
    client.close();
    server.finish();

    assert(code == CURLE_OPERATION_TIMEDOUT, "Expected a stall abort");
    assert(took < 4.seconds, "Stall timeout ignored");
}
