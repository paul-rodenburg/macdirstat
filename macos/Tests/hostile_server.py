"""A server for StressChecks that answers with endless lists, items from other folders and impossible values. It only listens on this Mac."""
import sys, threading, urllib.parse as url
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Server(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_): pass

    def answer(self, status, body):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path, _, text = self.path.partition("?")
        query = dict(url.parse_qsl(text, keep_blank_values=True))
        name, azure = path.strip("/"), "x-ms-date" in self.headers
        if name == "garbage": return self.answer(200, "<html>\0 not a list")
        if name == "empty": return self.answer(200, "")
        if name == "short": return self.answer(403, "<Error><Code>" + "x" * 5000)
        items, token = [("ok", "5")], ""
        if name == "loop":
            # Two pages that keep pointing to each other.
            token = "b" if query.get("continuation-token", query.get("marker")) == "a" else "a"
        if name == "outside": items = [("other/file", "5"), ("file", "5"), ("", "5"), ("/", "0"), ("in/file", "5"), ("in", "5")]
        if name == "sizes": items = [("a", "9223372036854775807"), ("b", "9223372036854775807"), ("c", "-7"), ("d", "99999999999999999999999"), ("e", "x"), ("f", "")]
        if azure:
            rows = "".join(f"<Blob><Name>{n}</Name><Properties><Content-Length>{s}</Content-Length></Properties></Blob>" for n, s in items)
            return self.answer(200, f"<EnumerationResults><Blobs>{rows}</Blobs><NextMarker>{token}</NextMarker></EnumerationResults>")
        rows = "".join(f"<Contents><Key>{n}</Key><Size>{s}</Size></Contents>" for n, s in items)
        self.answer(200, f"<ListBucketResult><IsTruncated>{'true' if token else 'false'}</IsTruncated><NextContinuationToken>{token}</NextContinuationToken>{rows}</ListBucketResult>")

    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        folder = url.unquote(self.path)
        if folder.startswith("/cycle/"): names = [folder, folder + "again/", folder + "file"]
        else: names = [folder, folder + "\u0301first", folder + "ok", "/elsewhere/file", "/", folder + "a/b", "../x"]
        rows = "".join(f"<D:response><D:href>{url.quote(n)}</D:href><D:propstat><D:prop>" + ("<D:resourcetype><D:collection/></D:resourcetype>" if n.endswith("/") else "<D:getcontentlength>5</D:getcontentlength>")
                       + "</D:prop></D:propstat></D:response>" for n in names)
        self.answer(207, f'<D:multistatus xmlns:D="DAV:">{rows}</D:multistatus>')


server = ThreadingHTTPServer(("127.0.0.1", 0), Server)
print(server.server_port, flush=True)
# Ends together with the test that started it.
threading.Thread(target=server.serve_forever, daemon=True).start()
sys.stdin.read()
