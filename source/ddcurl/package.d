module ddcurl;

enum DDCURL_VERSION = "1.0.0";

public import ddcurl.http;
public import ddcurl.websocket;
public import ddcurl.libcurl : CurlException, curlHasProtocol,
    CURLWS_TEXT, CURLWS_BINARY, CURLWS_CLOSE, CURLWS_PING, CURLWS_PONG;
