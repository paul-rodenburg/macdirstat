"""A small S3, Azure and WebDAV server for EngineChecks. It checks each signature with its own code and only listens on this Mac."""
import base64, hashlib, hmac, sys, urllib.parse as url
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from xml.sax.saxutils import escape

FILES = {"photos/a b+c.jpg": 1000, "photos/é/日本 & co.txt": 20, "docs/x.pdf": 300, "docs/empty/": 0, "top.bin": 5, "a//b": 1}
KEY = base64.b64encode(b"test key").decode()
busy = {"left": 2}


def mac(key, text):
    return hmac.new(key, text.encode(), hashlib.sha256).digest()


class Server(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_): pass

    def answer(self, status, body="", headers=()):
        data = body.encode()
        self.send_response(status)
        for name, value in headers: self.send_header(name, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path, _, text = self.path.partition("?")
        query = dict(url.parse_qsl(text, keep_blank_values=True))
        if path == "/moved": return self.answer(301, headers=[("Location", "http://127.0.0.1:1/")])
        if "x-ms-date" in self.headers: return self.azure(path, query)
        self.s3(path, text, query)

    def s3(self, path, text, query):
        auth = self.headers.get("Authorization", "")
        fields = dict(part.strip().split("=", 1) for part in auth.partition(" ")[2].split(","))
        day, region = fields["Credential"].split("/")[1:3]
        names = fields["SignedHeaders"].split(";")
        canonical = "\n".join(["GET", path, "&".join(sorted(text.split("&"))), "".join(f"{n}:{self.headers[n]}\n" for n in names), ";".join(names), hashlib.sha256(b"").hexdigest()])
        message = "\n".join(["AWS4-HMAC-SHA256", self.headers["x-amz-date"], f"{day}/{region}/s3/aws4_request", hashlib.sha256(canonical.encode()).hexdigest()])
        key = b"AWS4secret/+"
        for part in (day, region, "s3", "aws4_request"): key = mac(key, part)
        if mac(key, message).hex() != fields["Signature"]: return self.answer(403, "<Error><Code>SignatureDoesNotMatch</Code><Message>No</Message></Error>")
        if path != "/bucket": return self.answer(404, "<Error><Code>NoSuchBucket</Code></Error>")
        # The first answers of a busy server.
        if busy["left"]: busy["left"] -= 1; return self.answer(503)
        names = sorted(n for n in FILES if n.startswith(query.get("prefix", "")))
        start = int(query.get("continuation-token", "0 /+=").split()[0])
        page, more = names[start:start + 2], start + 2 < len(names)
        items = "".join(f"<Contents><Key>{url.quote_plus(n, safe='/')}</Key><LastModified>2024-05-06T07:08:09.000Z</LastModified><Size>{FILES[n]}</Size></Contents>" for n in page)
        token = f"<NextContinuationToken>{start + 2} /+=</NextContinuationToken>" if more else ""
        self.answer(200, f'<?xml version="1.0"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><IsTruncated>{str(more).lower()}</IsTruncated>{token}{items}</ListBucketResult>')

    def azure(self, path, query):
        text = "GET" + "\n" * 12 + f"x-ms-date:{self.headers['x-ms-date']}\nx-ms-version:{self.headers['x-ms-version']}\n/account{path}" + "".join(f"\n{k}:{query[k]}" for k in sorted(query))
        wanted = "SharedKey account:" + base64.b64encode(mac(base64.b64decode(KEY), text)).decode()
        if query.get("sig") != "a+b" and self.headers.get("Authorization") != wanted: return self.answer(403, "<Error><Code>AuthenticationFailed</Code></Error>")
        names = sorted(n for n in FILES if n.startswith(query.get("prefix", "")))
        start = int(query.get("marker", "0"))
        items = "".join(f"<Blob><Name>{escape(n)}</Name><Properties><Last-Modified>Mon, 06 May 2024 07:08:09 GMT</Last-Modified><Content-Length>{FILES[n]}</Content-Length></Properties></Blob>" for n in names[start:start + 4])
        marker = str(start + 4) if start + 4 < len(names) else ""
        self.answer(200, f'\ufeff<?xml version="1.0" encoding="utf-8"?><EnumerationResults><Blobs>{items}</Blobs><NextMarker>{marker}</NextMarker></EnumerationResults>')

    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Authorization") != "Basic " + base64.b64encode(b"me:pass").decode():
            return self.answer(401, headers=[("WWW-Authenticate", 'Basic realm="test"')])
        folder = url.unquote(self.path).removeprefix("/dav/")
        if folder == "docs/": return self.answer(403)
        found = {}
        for name, size in FILES.items():
            if "//" in name or not name.startswith(folder) or name == folder: continue
            first, slash, _ = name[len(folder):].partition("/")
            found[folder + first + slash] = None if slash else size
        found[folder] = None
        items = "".join("<D:response><D:href>" + ("http://127.0.0.1" if size else "") + "/dav/" + url.quote(name) + "</D:href><D:propstat><D:prop>" +
                        ("<D:resourcetype><D:collection/></D:resourcetype>" if size is None else f"<D:resourcetype/><D:getcontentlength>{size}</D:getcontentlength>") +
                        "<D:getlastmodified>Mon, 06 May 2024 07:08:09 GMT</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>" for name, size in found.items())
        self.answer(207, f'<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">{items}</D:multistatus>')


server = ThreadingHTTPServer(("127.0.0.1", 0), Server)
print(server.server_port, flush=True)
# Ends together with the test that started it.
import threading
threading.Thread(target=server.serve_forever, daemon=True).start()
sys.stdin.read()
