/// Integration tests for response handling, using file:// URLs.
module response;

import ddcurl.http;

/// A response body must survive later requests on the same client.
unittest
{
    import std.file : tempDir, write, remove;
    import std.path : buildPath;
    import std.array : replicate;

    string big   = buildPath(tempDir, "ddcurl_test_big.txt");
    string small = buildPath(tempDir, "ddcurl_test_small.txt");
    // Larger than MemoryBuffer.INITCAP so reset() reallocates
    string bigText = replicate("A", 4000);
    write(big, bigText);
    write(small, "short");
    scope (exit)
    {
        remove(big);
        remove(small);
    }

    scope HTTPClient client = new HTTPClient();
    HTTPResponse r1 = client.get("file://" ~ big);
    HTTPResponse r2 = client.get("file://" ~ small);

    assert(r2.text == "short");
    assert(r1.text == bigText, "First response body was overwritten");
}
