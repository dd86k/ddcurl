module postdata;

import ddcurl.http;

// Form fields are percent-encoded
unittest
{
    HTTPPostData data = new HTTPPostData();
    data.add("a b", "x&y=z+1%");
    data.add("n", 42);
    data.add("u", ulong.max);
    data.add("utf", "é");
    assert(data.toString() == "a%20b=x%26y%3Dz%2B1%25&n=42&u=18446744073709551615&utf=%C3%A9",
        data.toString());
}
