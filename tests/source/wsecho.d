/// Integration tests for WebSocket round trips against an echo service.
module wsecho;

import ddcurl;
import testenv;

/// Text sent to an echo service comes back unchanged. Requires ws support, see testenv.
unittest
{
    import std.stdio : stderr;
    if (curlHasProtocol("ws") == false)
    {
        stderr.writeln("wsecho: skipped, libcurl lacks ws support");
        return;
    }

    static immutable string text = "ddcurl echo";
    WebSocket ws = new WebSocketClient().connect(wsEcho());
    ws.setPollTimeout(5_000);
    ws.send(text);

    // echo.websocket.org greets first, skip frames until ours
    bool echoed;
    foreach (int i; 0..4)
    {
        WebSocketMessage msg = ws.receive();
        assert(msg.status == WebSocketStatus.data, "No echo before close or timeout");
        if (cast(string)msg.data == text)
        {
            echoed = true;
            break;
        }
    }
    assert(echoed, "Echo never arrived");
}
