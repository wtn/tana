# Requests of Python's urllib, and of requests and httpx when they are
# installed, for the forms scenario of capture.rb.
#   python3 test/captures/tool/clients/forms.py http://127.0.0.1:47381
import sys
import urllib.parse
import urllib.request

base = sys.argv[1]
pairs = [("q", "café au lait"), ("tags[]", "a&b"), ("pct", "100%")]
name = 'résumé "final" \\ x.txt'


def run(label, call):
    try:
        call()
    except Exception as error:
        print(f"{label}: {error}")


def urllib_request(path, data=None, headers=None):
    request = urllib.request.Request(base + path, data=data, headers=headers or {})
    urllib.request.urlopen(request, timeout=10).read()


run("urllib get", lambda: urllib_request("/urllib/get?" + urllib.parse.urlencode(pairs)))
run("urllib urlencoded", lambda: urllib_request("/urllib/urlencoded", urllib.parse.urlencode(pairs).encode()))
run("urllib string", lambda: urllib_request("/urllib/string", b"hello"))
run("urllib cookie", lambda: urllib_request("/urllib/cookie", headers={"Cookie": 'sid=31d4d96e; theme="dark"'}))

try:
    import requests
except ImportError:
    print("requests: not installed")
else:
    print(f"requests {requests.__version__}")
    run("requests get", lambda: requests.get(base + "/requests/get", params=pairs, timeout=10))
    run("requests urlencoded", lambda: requests.post(base + "/requests/urlencoded", data=pairs, timeout=10))
    run("requests multipart", lambda: requests.post(
        base + "/requests/multipart", data={"title": "café"}, files={"upload": (name, b"file data\n", "text/plain")}, timeout=10))
    run("requests json", lambda: requests.post(base + "/requests/json", json={"a": 1}, timeout=10))
    run("requests cookie", lambda: requests.get(base + "/requests/cookie", cookies={"sid": "31d4d96e", "theme": '"dark"'}, timeout=10))

try:
    import httpx
except ImportError:
    print("httpx: not installed")
else:
    print(f"httpx {httpx.__version__}")
    run("httpx get", lambda: httpx.get(base + "/httpx/get", params=pairs, timeout=10))
    run("httpx urlencoded", lambda: httpx.post(base + "/httpx/urlencoded", data=dict(pairs), timeout=10))
    run("httpx multipart", lambda: httpx.post(
        base + "/httpx/multipart", data={"title": "café"}, files={"upload": (name, b"file data\n", "text/plain")}, timeout=10))
    run("httpx json", lambda: httpx.post(base + "/httpx/json", json={"a": 1}, timeout=10))
    run("httpx cookie", lambda: httpx.get(base + "/httpx/cookie", cookies={"sid": "31d4d96e", "theme": '"dark"'}, timeout=10))
