/// One-shot local TCP server for tests that need to control the peer.
module localserver;

import core.thread : Thread;
import core.time : seconds;
import std.socket;

/// Listener on 127.0.0.1 that answers each connection with the next reply and records requests.
class LocalServer
{
    /// Start listening and serve one connection per reply, a null reply holds the connection open.
    this(string[] replies)
    {
        listener = new TcpSocket();
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        listener.listen(4);
        this.replies = replies;
        worker = new Thread(&serve);
        worker.start();
    }

    /// Base URL with the given scheme, like "http://127.0.0.1:1234".
    string url(string scheme = "http")
    {
        import std.conv : text;
        return text(scheme, "://127.0.0.1:", (cast(InternetAddress)listener.localAddress).port);
    }

    /// Wait for the server thread and return the requests it read, in order.
    string[] finish()
    {
        worker.join();
        listener.close();
        return requests;
    }

private:
    TcpSocket listener;
    Thread worker;
    string[] replies;
    string[] requests;

    /// Read each request head, then send its reply or stall until the client gives up.
    void serve()
    {
        foreach (string reply; replies)
        {
            Socket conn = listener.accept();
            scope (exit) conn.close();
            conn.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 5.seconds);
            requests ~= readHead(conn);
            if (reply is null)
            {
                // Hold until the client closes
                char[64] sink = void;
                while (conn.receive(sink) > 0) {}
                continue;
            }
            conn.send(reply);
        }
    }

    /// Request line and headers up to the blank line.
    static string readHead(Socket conn)
    {
        import std.string : indexOf;
        char[1024] chunk = void;
        string head;
        while (indexOf(head, "\r\n\r\n") < 0)
        {
            ptrdiff_t n = conn.receive(chunk);
            if (n <= 0)
                break;
            head ~= chunk[0..n];
        }
        return head;
    }
}
