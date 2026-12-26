//! Glint self-hosted share server.
//!
//!   PUT    /api/upload?ext=png   (Authorization: Bearer $GLINT_TOKEN, body = file) -> {"id","url","raw"}
//!   DELETE /api/files/<id>       (Authorization: Bearer $GLINT_TOKEN)              -> 204
//!   GET    /<id>                 share page (viewer with link-preview tags)
//!   GET    /<id>.<ext>           raw file (supports Range, so videos seek in browsers)

use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::{env, thread};
use tiny_http::{Header, Method, Request, Response, ResponseBox, Server, StatusCode};

// Allowlist only: never serve user-uploaded HTML/SVG from our origin.
const TYPES: &[(&str, &str)] = &[
    ("png", "image/png"),
    ("jpg", "image/jpeg"),
    ("gif", "image/gif"),
    ("mp4", "video/mp4"),
    ("mov", "video/quicktime"),
];

struct Cfg {
    data: PathBuf,
    token: String,
    public: String,
    max: u64,
}

fn main() {
    let token = env::var("GLINT_TOKEN").unwrap_or_default();
    if token.is_empty() {
        eprintln!("Set GLINT_TOKEN");
        std::process::exit(1);
    }
    let cfg = Arc::new(Cfg {
        data: env::var("DATA_DIR").unwrap_or_else(|_| "./data".into()).into(),
        token,
        public: env::var("PUBLIC_URL").unwrap_or_default().trim_end_matches('/').into(),
        max: env::var("MAX_MB").ok().and_then(|s| s.parse().ok()).unwrap_or(1024u64) * 1024 * 1024,
    });
    fs::create_dir_all(&cfg.data).expect("can't create DATA_DIR");
    let port = env::var("PORT").unwrap_or_else(|_| "8080".into());
    let server = Arc::new(Server::http(format!("0.0.0.0:{port}")).expect("can't bind"));
    println!("glint listening on :{port}, storing in {}", cfg.data.display());

    // ponytail: fixed pool of 16 blocking workers; a slow upload holds one. Plenty for personal use.
    let workers: Vec<_> = (0..16)
        .map(|_| {
            let (server, cfg) = (server.clone(), cfg.clone());
            thread::spawn(move || {
                for req in server.incoming_requests() {
                    handle(&cfg, req);
                }
            })
        })
        .collect();
    workers.into_iter().for_each(|w| w.join().unwrap());
}

fn handle(c: &Cfg, mut req: Request) {
    let url = req.url().to_string();
    let (path, query) = url.split_once('?').unwrap_or((&url, ""));
    let res = match (req.method().clone(), path) {
        (Method::Get | Method::Head, "/") => text(200, "glint ok\n"),
        (Method::Put, "/api/upload") => upload(c, &mut req, query),
        (Method::Delete, p) if p.starts_with("/api/files/") => delete(c, &req, &p["/api/files/".len()..]),
        // The request line is untrusted: the path may be empty or not start with "/".
        (Method::Get | Method::Head, p) => get(c, &req, p.strip_prefix('/').unwrap_or("")),
        _ => text(405, "method not allowed\n"),
    };
    let _ = req.respond(res);
}

fn upload(c: &Cfg, req: &mut Request, query: &str) -> ResponseBox {
    if !authorized(c, req) {
        return text(401, "unauthorized\n");
    }
    let ext = query.split('&').find_map(|kv| kv.strip_prefix("ext=")).unwrap_or("").to_ascii_lowercase();
    if mime(&ext).is_none() {
        return text(415, "unsupported type\n");
    }
    let len = req.body_length().unwrap_or(0) as u64;
    if len == 0 || len > c.max {
        return text(413, "empty or too large\n");
    }
    let id = new_id();
    let path = c.data.join(format!("{id}.{ext}"));
    let part = c.data.join(format!("{id}.{ext}.part"));
    let written = File::create(&part).and_then(|mut f| io::copy(&mut req.as_reader().take(len), &mut f));
    if written.ok() != Some(len) || fs::rename(&part, &path).is_err() {
        let _ = fs::remove_file(&part); // client hung up mid-upload
        return text(400, "upload incomplete\n");
    }
    let base = base(c, req);
    let body = format!(r#"{{"id":"{id}","url":"{base}/{id}","raw":"{base}/{id}.{ext}"}}"#);
    with_type(Response::from_data(body).with_status_code(200), "application/json")
}

fn delete(c: &Cfg, req: &Request, id: &str) -> ResponseBox {
    if !authorized(c, req) {
        return text(401, "unauthorized\n");
    }
    let removed = valid_id(id) && TYPES.iter().any(|(e, _)| fs::remove_file(c.data.join(format!("{id}.{e}"))).is_ok());
    if removed { Response::empty(204).boxed() } else { text(404, "not found\n") }
}

fn get(c: &Cfg, req: &Request, name: &str) -> ResponseBox {
    let (id, ext) = match name.split_once('.') {
        Some((id, ext)) => (id, Some(ext)),
        None => (name, None),
    };
    if !valid_id(id) {
        return text(404, "not found\n");
    }
    match ext {
        None => match TYPES.iter().find(|(e, _)| c.data.join(format!("{id}.{e}")).exists()) {
            Some((e, m)) => with_type(Response::from_data(page(&format!("{}/{id}.{e}", base(c, req)), m)), "text/html; charset=utf-8"),
            None => text(404, "not found\n"),
        },
        Some(e) => match mime(e) {
            Some(m) => serve(&c.data.join(format!("{id}.{e}")), m, header(req, "Range")),
            None => text(404, "not found\n"),
        },
    }
}

fn serve(file: &Path, mime: &str, range: Option<String>) -> ResponseBox {
    let Ok(mut f) = File::open(file) else { return text(404, "not found\n") };
    let size = f.metadata().map(|m| m.len()).unwrap_or(0);
    let (mut start, mut end, mut status) = (0, size.saturating_sub(1), 200);
    if let Some((a, b)) = range.as_deref().and_then(|r| r.strip_prefix("bytes=")).and_then(|r| r.split_once('-')) {
        let parsed = match (a.parse::<u64>(), b.parse::<u64>()) {
            (Ok(s), Ok(e)) => Some((s, e.min(end))),
            (Ok(s), Err(_)) if b.is_empty() => Some((s, end)),
            (Err(_), Ok(n)) if a.is_empty() => Some((size.saturating_sub(n), end)),
            _ => None,
        };
        if let Some((s, e)) = parsed {
            if s > e || s >= size || (a.is_empty() && b == "0") {
                return Response::empty(416).with_header(h("Content-Range", &format!("bytes */{size}"))).boxed();
            }
            (start, end, status) = (s, e, 206);
        }
    }
    let len = if size == 0 { 0 } else { end - start + 1 };
    if f.seek(SeekFrom::Start(start)).is_err() {
        return text(500, "seek failed\n");
    }
    let mut headers = vec![
        h("Content-Type", mime),
        h("Accept-Ranges", "bytes"),
        h("Cache-Control", "public, max-age=31536000, immutable"),
        h("X-Content-Type-Options", "nosniff"),
    ];
    if status == 206 {
        headers.push(h("Content-Range", &format!("bytes {start}-{end}/{size}")));
    }
    Response::new(StatusCode(status), headers, f.take(len), Some(len as usize), None).boxed()
}

fn page(raw: &str, mime: &str) -> String {
    let raw = escape(raw);
    let (media, meta) = if mime.starts_with("video") {
        (
            format!(r#"<video src="{raw}" controls autoplay muted loop playsinline></video>"#),
            format!(r#"<meta property="og:video" content="{raw}"><meta property="og:video:type" content="{mime}">"#),
        )
    } else {
        (
            format!(r#"<img src="{raw}" alt="">"#),
            format!(r#"<meta property="og:image" content="{raw}"><meta name="twitter:card" content="summary_large_image">"#),
        )
    };
    format!(
        r#"<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Glint</title>{meta}
<style>body{{margin:0;min-height:100vh;display:grid;place-items:center;background:#16161a;font:14px -apple-system,system-ui,sans-serif}}
img,video{{max-width:96vw;max-height:88vh;border-radius:8px;box-shadow:0 10px 40px #0008}}
a{{position:fixed;top:16px;right:16px;color:#ddd;background:#ffffff1a;padding:8px 14px;border-radius:8px;text-decoration:none}}</style>
</head><body>{media}<a href="{raw}" download>Download</a></body></html>"#
    )
}

// --- helpers ---

fn base(c: &Cfg, req: &Request) -> String {
    if !c.public.is_empty() {
        return c.public.clone();
    }
    // The Host header ends up in JSON and HTML, so only accept plain host[:port] characters.
    let host = header(req, "Host")
        .filter(|h| !h.is_empty() && h.bytes().all(|b| b.is_ascii_alphanumeric() || b".-:[]".contains(&b)))
        .unwrap_or_else(|| "localhost".into());
    format!("http://{host}")
}

fn authorized(c: &Cfg, req: &Request) -> bool {
    let want = format!("Bearer {}", c.token);
    let got = header(req, "Authorization").unwrap_or_default();
    // constant-time compare
    got.len() == want.len() && got.bytes().zip(want.bytes()).fold(0, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn header(req: &Request, name: &'static str) -> Option<String> {
    req.headers().iter().find(|h| h.field.equiv(name)).map(|h| h.value.as_str().to_string())
}

fn mime(ext: &str) -> Option<&'static str> {
    TYPES.iter().find(|(e, _)| *e == ext).map(|(_, m)| *m)
}

fn valid_id(id: &str) -> bool {
    (6..=16).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// 48 random bits -> 8 url-safe chars.
fn new_id() -> String {
    let mut b = [0u8; 6];
    File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).expect("no /dev/urandom");
    let n = b.iter().fold(0u64, |acc, &x| acc << 8 | x as u64);
    const A: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    (0..8).map(|i| A[((n >> (42 - 6 * i)) & 63) as usize] as char).collect()
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;").replace('\'', "&#39;")
}

fn h(name: &str, value: &str) -> Header {
    Header::from_bytes(name.as_bytes(), value.as_bytes()).unwrap()
}

fn with_type<R: Read + Send + 'static>(r: Response<R>, ctype: &str) -> ResponseBox {
    r.with_header(h("Content-Type", ctype)).boxed()
}

fn text(code: u16, body: &str) -> ResponseBox {
    with_type(Response::from_data(body.as_bytes().to_vec()).with_status_code(code), "text/plain; charset=utf-8")
}
