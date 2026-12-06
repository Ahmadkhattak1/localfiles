# LocalFiles protocol v1

Every LocalFiles app (macOS, iOS, Windows, and later Android) implements this, so any device can talk to any other.

## Discovery

- Devices that share announce a Bonjour/mDNS service of type **`_localfiles._tcp`** with a TXT record `id=<device id>`.
- The server listens on TCP port **47862**, or any free port if that one is taken (the mDNS record carries the real port).
- Fallbacks: add a device by `host[:port]`, or scan every address of the local /24 subnets on port 47862 calling `/api/info`.

## HTTP API

Plain HTTP/1.1. Request bodies must have a `Content-Length` (no chunked uploads). JSON responses; errors are
`{"error": "message"}` with a 4xx/5xx status.

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| GET | `/api/info` | no | | `{app:"localfiles", protocol:1, id, name, platform}` |
| GET | `/api/challenge` | no | | `{nonce}` (valid 2 minutes, single use) |
| POST | `/api/auth` | no | `{nonce, proof, clientName}` | `{token}` |
| GET | `/api/roots` | yes | | `{roots:[{id,name}], allowUploads}` |
| GET | `/api/list?root&path` | yes | | `{entries:[Entry]}` |
| GET | `/api/search?root&path&q[&limit]` | yes | | `{results:[Entry], truncated}` |
| GET | `/api/file?root&path` | yes | | file bytes, `Content-Length` set |
| PUT | `/api/upload?root&path&name` | yes | raw bytes | `{name, path}` (never overwrites: `name (1).ext`) |
| POST | `/api/mkdir?root&path&name` | yes | | `{path}`, 409 if it exists |
| POST | `/api/logout` | yes | | `{ok:true}` |

- `proof = lowercase hex(HMAC-SHA256(key = UTF-8 PIN, message = UTF-8 nonce))`.
- Authenticated requests send `Authorization: Bearer <token>`. Tokens die when the server stops or its PIN changes.
- 5 wrong PINs from one address → HTTP 429 for 30 s, growing with further failures.
- `path` is relative to the shared root, `/`-separated, no leading slash. `.`/`..` segments are rejected (400);
  anything resolving outside the root (e.g. through a symlink) is refused (403).
- `Entry = {name, path, dir: bool, size: int (bytes), mtime: int (ms since epoch) | null}`.
- Search matches file and folder names case-insensitively, breadth-first, skipping hidden folders and `node_modules`,
  and stops at `limit` (default 300) results or 10 seconds (`truncated: true`).
- Platforms: `macos`, `ios`, `windows`, `android`, `linux`.
