"""Black-box test for the Rust server: cargo build && python3 test_server.py"""
import json, os, socket, subprocess, tempfile, time, urllib.error, urllib.request

here = os.path.dirname(os.path.abspath(__file__))
binary = os.environ.get("GLINT_BIN", os.path.join(here, "target/debug/glint-server"))
with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
proc = subprocess.Popen([binary], env={**os.environ, "GLINT_TOKEN": "t0k", "DATA_DIR": tempfile.mkdtemp(), "PORT": str(port)},
                        stdout=subprocess.DEVNULL)
base = f"http://127.0.0.1:{port}"


def req(path, method="GET", data=None, **headers):
    try:
        with urllib.request.urlopen(urllib.request.Request(base + path, data, headers, method=method)) as r:
            return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, b"", e.headers


try:
    for _ in range(50):
        try:
            req("/"); break
        except OSError:
            time.sleep(0.05)
    auth = {"Authorization": "Bearer t0k"}
    assert req("/api/upload?ext=png", "PUT", b"x", Authorization="Bearer nope")[0] == 401
    assert req("/api/upload?ext=html", "PUT", b"x", **auth)[0] == 415
    code, body, _ = req("/api/upload?ext=png", "PUT", b"0123456789", **auth)
    assert code == 200, code
    out = json.loads(body)
    fid = out["id"]
    assert out["url"].endswith(f"/{fid}") and out["raw"].endswith(f"/{fid}.png")
    code, body, h = req(f"/{fid}")
    assert code == 200 and b"og:image" in body and h["Content-Type"].startswith("text/html")
    code, body, h = req(f"/{fid}.png")
    assert body == b"0123456789" and h["Content-Type"] == "image/png" and h["X-Content-Type-Options"] == "nosniff"
    code, body, h = req(f"/{fid}.png", Range="bytes=2-4")
    assert code == 206 and body == b"234" and h["Content-Range"] == "bytes 2-4/10", (code, body)
    assert req(f"/{fid}.png", Range="bytes=-3")[1] == b"789"
    assert req(f"/{fid}.png", Range="bytes=7-")[1] == b"789"
    assert req(f"/{fid}.png", Range="bytes=20-")[0] == 416
    assert req("/../etc/passwd")[0] == 404
    assert req(f"/{fid}.html")[0] == 404
    code, body, _ = req("/api/upload?ext=png", "PUT", b"x", Authorization="Bearer t0k", Host='evil"><script>')
    assert code == 200 and b"<script>" not in body
    assert req(f"/api/files/{fid}", "DELETE", Authorization="Bearer nope")[0] == 401
    assert req(f"/api/files/{fid}", "DELETE", **auth)[0] == 204
    assert req(f"/{fid}.png")[0] == 404
    assert req(f"/api/files/{fid}", "DELETE", **auth)[0] == 404
    for path in (b"?x", b"\xc3\xa9", b"*"):  # malformed request lines must not take a worker (or the server) down
        with socket.create_connection(("127.0.0.1", port), 2) as s:
            s.sendall(b"GET " + path + b" HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
            s.recv(100)
    assert req("/")[0] == 200
    print("server ok")
finally:
    proc.kill()
