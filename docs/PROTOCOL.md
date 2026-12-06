# LocalFiles protocol v2

Every LocalFiles app (macOS, iOS, Windows, Android) implements this, so any device can talk to any other.
v2 replaces v1 (plain HTTP). A v2 device does not talk to a v1 device.

Words used below: the **server** is the device that shares folders; the **client** is the device browsing it.
Every app is both.

## 1. Device identity

- Each install has a random **device id** (UUID string, generated once and stored).
- Each install generates one **TLS certificate** on first run and keeps it forever:
  - key: ECDSA P-256; signature: ecdsa-with-SHA256; X.509 v3
  - subject and issuer: `CN=<device id>`, `O=LocalFiles`; serial: 16 random bytes (positive); validity: now − 1 day to now + 20 years
  - no extensions are required (clients never validate the chain, only the fingerprint)
- **Fingerprint** = lowercase hex SHA-256 of the certificate's DER bytes (64 chars).

## 2. Discovery

- Sharing devices announce Bonjour/mDNS service type **`_localfiles._tcp`** with TXT records
  `id=<device id>`, `fp=<fingerprint>`, `v=2`.
- The server listens on TCP port **47862**, or any free port if that one is taken (the mDNS record carries the real port).
- Fallbacks: add a device by `host[:port]`, or scan every address of the local /24 subnets on port 47862 calling `/api/info`.
- Clients ignore services whose TXT `v` is missing or below 2.

## 3. Transport: TLS

- Every connection is TLS 1.2 or 1.3, using the device certificate. There is no plain-HTTP port.
- HTTP/1.1 over TLS, keep-alive allowed. Request bodies must have a `Content-Length` (no chunked request bodies).
- Clients do **not** check the certificate chain or host name. They check the fingerprint:
  - For a **trusted** server (section 5) the fingerprint must equal the pinned one, else the client refuses
    and tells the user "This device's identity changed".
  - Otherwise the client accepts any certificate, remembers the fingerprint it saw on this connection,
    and binds it into the PIN proof (section 4). That makes a relayed PIN proof fail for a man in the middle.
- Clients must use the fingerprint of the certificate actually presented on the TLS connection, never the one
  from mDNS or `/api/info`.

## 4. PIN sign-in

```
GET  /api/challenge                → {nonce}                      (valid 2 minutes, single use)
POST /api/auth  {nonce, proof, clientId, clientName, remember}
                                   → {token, deviceKey?}
```

- `proof = lowercase hex( HMAC-SHA256( key = UTF-8(PIN), msg = UTF-8("lf2|" + nonce + "|" + serverFingerprint) ) )`
- If `remember` is true the server also returns `deviceKey` (32 random bytes, lowercase hex) and adds the
  client to its **trusted devices** list `{clientId, clientName, deviceKey, addedAt, lastSeen}`.
- 5 wrong proofs from one address → HTTP 429 for 30 s, doubling with each further failure (max 1 hour).
- Changing the PIN signs out every PIN session (tokens) but does not remove trusted devices.

## 5. Trusted devices (PIN once)

The client stores, per server device id: `{fingerprint, deviceKey}`. Next time it signs in without a PIN:

```
GET  /api/challenge                → {nonce}
POST /api/auth/device {nonce, clientId, proof}
                                   → {token}        or 401 if not trusted any more
```

- `proof = lowercase hex( HMAC-SHA256( key = UTF-8(deviceKey hex string), msg = UTF-8("lf2-device|" + nonce + "|" + serverFingerprint) ) )`
- On 401 the client forgets the key and asks for the PIN again.
- The server UI lists trusted devices and can remove one (its tokens die at once) or all.

## 6. Requests

Authenticated requests send `Authorization: Bearer <token>`. Tokens die when the server stops, its PIN changes,
or (for device sign-ins) the device is removed. Missing/invalid token → 401.

JSON responses use UTF-8. Errors are `{"error": "message"}` with a 4xx/5xx status.

`root` is a shared-folder id from `/api/roots`. `path` is relative to that folder, `/`-separated, no leading slash,
empty for the folder itself. `.` and `..` segments → 400. Anything that resolves outside the root (through a
symlink, junction or alias) → 403.

`Entry = {name, path, dir: bool, size: int (bytes), mtime: int (ms since epoch) | null}`

| Method | Path | Auth | Request | Response |
|---|---|---|---|---|
| GET | `/api/info` | no | | `{app:"localfiles", protocol:2, id, name, platform, fingerprint, features:[...]}` |
| GET | `/api/challenge` | no | | `{nonce}` |
| POST | `/api/auth` | no | see 4 | `{token, deviceKey?}` |
| POST | `/api/auth/device` | no | see 5 | `{token}` |
| POST | `/api/logout` | yes | | `{ok:true}` |
| GET | `/api/roots` | yes | | `{roots:[{id, name, readOnly}], clipboard: bool}` |
| GET | `/api/list?root&path` | yes | | `{entries:[Entry]}` |
| GET | `/api/search?root&path&q[&limit]` | yes | | `{results:[Entry], truncated}` |
| GET | `/api/manifest?root&path` | yes | | `{entries:[Entry], truncated}` (recursive, see 9) |
| GET/HEAD | `/api/file?root&path` | yes | `Range` optional | file bytes (see 7) |
| GET | `/api/thumb?root&path&size` | yes | | `image/jpeg` (see 10) |
| PUT | `/api/upload?root&path&name` | yes | raw bytes | `{name, path}` (small files, see 8) |
| POST | `/api/upload/start` | yes | JSON, see 8 | `{id, offset}` |
| PUT | `/api/upload/chunk?id&offset` | yes | raw bytes | `{offset, done, name?, path?}` |
| GET | `/api/upload/status?id` | yes | | `{offset, size}` |
| POST | `/api/mkdir?root&path&name` | yes | | `{path}`, 409 if it exists |
| POST | `/api/delete?root&path` | yes | | `{ok:true}` (see 9) |
| GET | `/api/clipboard` | yes | | `{text, updatedAt}` (see 11) |
| POST | `/api/clipboard` | yes | `{text}` | `{ok:true}` |

`features` lists what this server supports from: `resume`, `thumb`, `clipboard`, `delete`, `manifest`.
All v2 apps on all platforms should support all of them; a client hides a feature the server doesn't list.

### Read-only and per-folder sharing

- The user picks which folders to share; each one is a root. Nothing outside a root is reachable.
- Each root has `readOnly`. Upload, mkdir and delete in a read-only root → 403 `"This folder is read-only"`.

## 7. Downloads: resume and parallel

- `/api/file` responses carry `Content-Length`, `Accept-Ranges: bytes`, `Last-Modified` and
  `ETag: "<size>-<mtime ms>"`.
- `Range: bytes=<start>-` or `bytes=<start>-<end>` (a single range) → 206 with `Content-Range: bytes start-end/size`.
  An unsatisfiable range → 416 with `Content-Range: bytes */size`.
- `If-Range: <etag>` with a stale ETag → full 200 response (the file changed; start over).
- HEAD returns the same headers without a body.
- Resume: the client downloads into `<name>.lfpart`, remembers the ETag, and on retry sends
  `Range: bytes=<bytes it has>-` and `If-Range`. On 200 it truncates and starts over.
- Parallel: clients may open up to 4 connections to one server and transfer up to 4 files at once.
  Servers must handle at least 8 concurrent connections.

## 8. Uploads: resumable

Small files (≤ 8 MB) may use the single `PUT /api/upload` (never overwrites; a clash becomes `name (1).ext`).

Larger files use an upload session:

```
POST /api/upload/start   {root, path, name, size, mtime?, overwrite?}   → {id, offset: 0}
PUT  /api/upload/chunk?id=<id>&offset=<n>    body = next bytes          → {offset, done, name?, path?}
GET  /api/upload/status?id=<id>                                         → {offset, size}
```

- The server writes into a temporary file outside the shared folder until the upload finishes, then moves it
  into place. Without `overwrite`, a clash gets `name (1).ext`; with `overwrite: true` it replaces the file.
  If `mtime` (ms) is given the server sets the file's modification time to it.
- A chunk whose `offset` is not the server's current offset → 409 `{error, offset}`; the client continues from that offset.
- Chunks are at most 64 MB; clients use 8 MB.
- When `offset == size` the response has `done: true` with the final `name` and `path`.
- Unknown or expired id → 404; the client starts again. Sessions expire after 24 hours without a chunk.
- A read-only root → 403 on `start`.

## 9. Folder sync

Sync is driven by the client. A sync pair is a local folder plus a server `root`/`path`.

- `GET /api/manifest?root&path` lists every file and folder under `path` recursively (paths relative to the root),
  skipping hidden names (starting with `.`), `node_modules`, and `*.lfpart`. It stops at 100,000 entries
  (`truncated: true`; the client then refuses to sync that folder).
- `POST /api/delete?root&path` moves the file or folder to the server's recycle bin / Trash where the platform has
  one, else deletes it. Refused (400) for the root itself and (403) for read-only roots.
- Client algorithm, every 30 seconds and on demand, while both devices are reachable:
  1. Read the local tree and the remote manifest, and the saved state from the last sync
     (`path → {size, mtime}` as it was on both sides when they last matched).
  2. For each path:
     - same on both sides (dir, or same size and mtime within 2 s) → record it, nothing to do
     - changed only locally → upload with `overwrite: true` and `mtime`
     - changed only remotely → download, then set the local mtime to the remote one
     - new on one side only → copy it to the other side
     - deleted on one side and unchanged on the other since last sync → delete on the other side
       (remote: `/api/delete`; local: recycle bin / Trash)
     - changed on both sides → keep both: the remote copy is downloaded as
       `name (conflict <server name> <yyyy-mm-dd hhmm>).ext`, then both are uploaded/recorded
  3. Save the new state only for paths that finished.
- Nothing is ever deleted on the first sync of a pair (no saved state yet); it only merges.
- Quick sync (right-click a folder › "Sync with LocalFiles"): the client signs in (the server must trust it,
  so sync can run without a PIN), takes the server's first root that isn't read-only, creates
  `LocalFiles Sync/<local folder name>` in it with `/api/mkdir` (409 = already there, reuse it), and adds a
  sync pair for that path. Nothing changes on the wire.

## 10. Thumbnails and previews

- `GET /api/thumb?root&path&size=<px>` returns a JPEG no larger than `size`×`size` (default 256, max 1024)
  for images, videos (a frame near the start) and PDFs (first page), where the platform can render it.
  Otherwise 415. Clients cache thumbs by `root|path|etag`.
- Full previews use `/api/file` (with `Range`, so video can stream and seek).

## 11. Clipboard

- `GET /api/clipboard` returns the server's current clipboard text (empty if it holds no text).
  `POST /api/clipboard {text}` puts text on the server's clipboard. Text only, at most 1 MB.
- Off by default. The server user turns on "Share clipboard"; while off both calls → 403 and
  `/api/roots` returns `clipboard: false`.
- iOS can only read and write the clipboard while the app is in front; when it can't, it returns 409
  `"Open LocalFiles on the iPhone to use its clipboard"`.
- Instant clipboard: while "Share clipboard" is on, an app watches its own clipboard and, as soon as the text
  changes, `POST`s it to every device it is connected to (see "Staying connected") whose last `/api/roots`
  said `clipboard: true`. To avoid ping-pong it never sends text it just received through `POST /api/clipboard`.
  iOS doesn't send automatically (reading the clipboard shows a paste prompt there); it only receives.

### Staying connected

- An app stays signed in to every discovered device that trusts it (it has a `deviceKey` for it), and to any
  device the user has open. It checks in every 15 s with `GET /api/roots` (which also refreshes the
  `clipboard` flag) and signs in again on 401 or when the device's address/port changes.
- A server shows a client as connected while it has made a signed-in request in the last 45 s.
  Apps show each device as "Connected" (this app is signed in to it), "Connected to this device" (it is
  signed in here), or both.

## 12. Platforms

`platform` is one of `macos`, `ios`, `windows`, `android`, `linux`.

## 13. Search

Search matches file and folder names case-insensitively, breadth-first, skipping hidden folders and `node_modules`,
and stops at `limit` (default 300) results or 10 seconds (`truncated: true`).
