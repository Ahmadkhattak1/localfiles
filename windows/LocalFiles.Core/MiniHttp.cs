using System.Net;
using System.Text;

namespace LocalFiles.Core;

/// A deliberately small HTTP/1.1 implementation: enough for the LocalFiles protocol,
/// with no admin rights or URL reservations needed (unlike HttpListener on Windows).
public sealed class HttpRequest
{
    public string Method { get; init; } = "";
    public string Path { get; init; } = "";
    public Dictionary<string, string> Query { get; init; } = new();
    public Dictionary<string, string> Headers { get; init; } = new(StringComparer.OrdinalIgnoreCase);
    public long ContentLength { get; init; } = -1;
    public IPAddress RemoteAddress { get; init; } = IPAddress.None;
    public Stream Body { get; init; } = Stream.Null;
    public bool KeepAlive { get; init; } = true;

    public string Q(string key) => Query.TryGetValue(key, out var v) ? v : "";

    public static async Task<HttpRequest?> ReadAsync(Stream s, IPAddress remote, CancellationToken ct)
    {
        var headerBytes = new List<byte>(1024);
        var one = new byte[1];
        // Read byte-by-byte until CRLFCRLF; headers are small and this keeps the body unbuffered.
        while (true)
        {
            int n = await s.ReadAsync(one, ct);
            if (n == 0) return null;
            headerBytes.Add(one[0]);
            int c = headerBytes.Count;
            if (c >= 4 && headerBytes[c - 4] == '\r' && headerBytes[c - 3] == '\n' && headerBytes[c - 2] == '\r' && headerBytes[c - 1] == '\n') break;
            if (c > 32 * 1024) throw new InvalidDataException("Headers too large");
        }
        var lines = Encoding.UTF8.GetString(headerBytes.ToArray()).Split("\r\n");
        var parts = lines[0].Split(' ');
        if (parts.Length < 3) throw new InvalidDataException("Bad request line");
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var l in lines.Skip(1))
        {
            int i = l.IndexOf(':');
            if (i > 0) headers[l[..i].Trim()] = l[(i + 1)..].Trim();
        }
        var target = parts[1];
        int qi = target.IndexOf('?');
        var path = Uri.UnescapeDataString(qi < 0 ? target : target[..qi]);
        var query = new Dictionary<string, string>();
        if (qi >= 0)
        {
            foreach (var kv in target[(qi + 1)..].Split('&', StringSplitOptions.RemoveEmptyEntries))
            {
                int e = kv.IndexOf('=');
                string k = Unescape(e < 0 ? kv : kv[..e]);
                string v = e < 0 ? "" : Unescape(kv[(e + 1)..]);
                query[k] = v;
            }
        }
        long len = headers.TryGetValue("Content-Length", out var cl) && long.TryParse(cl, out var l2) ? l2 : 0;
        if (headers.TryGetValue("Transfer-Encoding", out var te) && te.Contains("chunked", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Chunked request bodies are not supported");
        bool keepAlive = !(headers.TryGetValue("Connection", out var conn) && conn.Equals("close", StringComparison.OrdinalIgnoreCase))
                         && parts[2] != "HTTP/1.0";
        return new HttpRequest
        {
            Method = parts[0].ToUpperInvariant(),
            Path = path,
            Query = query,
            Headers = headers,
            ContentLength = len,
            RemoteAddress = remote,
            Body = new LimitedStream(s, len),
            KeepAlive = keepAlive,
        };
    }

    static string Unescape(string s) => Uri.UnescapeDataString(s.Replace('+', ' '));
}

public static class HttpResponse
{
    static string Reason(int code) => code switch
    {
        200 => "OK", 206 => "Partial Content", 400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found",
        409 => "Conflict", 413 => "Content Too Large", 415 => "Unsupported Media Type", 416 => "Range Not Satisfiable", 429 => "Too Many Requests", _ => "Internal Server Error",
    };

    public static async Task WriteHeadAsync(Stream s, int status, string contentType, long length,
        IEnumerable<KeyValuePair<string, string>>? extra = null, bool keepAlive = true, CancellationToken ct = default)
    {
        var sb = new StringBuilder();
        sb.Append($"HTTP/1.1 {status} {Reason(status)}\r\n");
        sb.Append($"Content-Type: {contentType}\r\n");
        sb.Append($"Content-Length: {length}\r\n");
        sb.Append("Cache-Control: no-store\r\n");
        sb.Append(keepAlive ? "Connection: keep-alive\r\n" : "Connection: close\r\n");
        if (extra != null) foreach (var kv in extra) sb.Append($"{kv.Key}: {kv.Value}\r\n");
        sb.Append("\r\n");
        await s.WriteAsync(Encoding.UTF8.GetBytes(sb.ToString()), ct);
    }

    public static async Task WriteJsonAsync(Stream s, int status, string json, bool keepAlive, CancellationToken ct = default)
    {
        var body = Encoding.UTF8.GetBytes(json);
        await WriteHeadAsync(s, status, "application/json; charset=utf-8", body.Length, null, keepAlive, ct);
        await s.WriteAsync(body, ct);
        await s.FlushAsync(ct);
    }
}

/// Exposes exactly [length] bytes of an underlying stream (the request body).
public sealed class LimitedStream(Stream inner, long length) : Stream
{
    long _remaining = Math.Max(0, length);
    public long Remaining => _remaining;
    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => false;
    public override long Length => length;
    public override long Position { get => length - _remaining; set => throw new NotSupportedException(); }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) => ReadAsync(buffer, offset, count).GetAwaiter().GetResult();
    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default)
    {
        if (_remaining <= 0) return 0;
        int want = (int)Math.Min(buffer.Length, _remaining);
        int n = await inner.ReadAsync(buffer[..want], ct);
        _remaining -= n;
        return n;
    }
    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken ct) =>
        ReadAsync(buffer.AsMemory(offset, count), ct).AsTask();
    /// Reads and discards whatever the handler didn't consume, so keep-alive stays in sync.
    public async Task DrainAsync(CancellationToken ct)
    {
        var buf = new byte[64 * 1024];
        while (_remaining > 0 && await ReadAsync(buf, ct) > 0) { }
    }
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
}

/// Buffers reads (so header parsing isn't a syscall per byte); writes go straight through.
public sealed class ReadBufferedStream(Stream inner, int size = 1 << 16) : Stream
{
    readonly byte[] _buf = new byte[size];
    int _pos, _len;
    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => true;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public override void Flush() => inner.Flush();
    public override Task FlushAsync(CancellationToken ct) => inner.FlushAsync(ct);
    public override int Read(byte[] buffer, int offset, int count) => ReadAsync(buffer.AsMemory(offset, count)).AsTask().GetAwaiter().GetResult();
    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default)
    {
        if (_pos == _len)
        {
            if (buffer.Length >= _buf.Length) return await inner.ReadAsync(buffer, ct);
            _pos = 0;
            _len = await inner.ReadAsync(_buf, ct);
            if (_len == 0) return 0;
        }
        int n = Math.Min(buffer.Length, _len - _pos);
        _buf.AsMemory(_pos, n).CopyTo(buffer);
        _pos += n;
        return n;
    }
    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken ct) => ReadAsync(buffer.AsMemory(offset, count), ct).AsTask();
    public override void Write(byte[] buffer, int offset, int count) => inner.Write(buffer, offset, count);
    public override ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken ct = default) => inner.WriteAsync(buffer, ct);
    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken ct) => inner.WriteAsync(buffer, offset, count, ct);
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
}
