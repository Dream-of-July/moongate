using System.Net;
using System.Net.Http.Headers;
using Moongate.Core;

namespace MoongateCore.Tests;

public class PageSnifferNetworkTests
{
    [Fact]
    public async Task DeclaredOversizePage_IsRejectedBeforeReadingBody()
    {
        using var body = new CountingStream(16 * 1024 * 1024);
        var sniffer = new PageSniffer(new ResponseHandler(_ => Page(body, "text/html", knownLength: true)));

        var error = await Assert.ThrowsAsync<MoongateException>(
            () => sniffer.SniffAsync(new Uri("https://example.test/page")));

        Assert.Equal(MoongateErrorKind.SniffFailed, error.Kind);
        Assert.Equal(0, body.BytesRead);
    }

    [Fact]
    public async Task MediaResponse_IsRejectedBeforeReadingBody()
    {
        using var body = new CountingStream(1024 * 1024);
        var sniffer = new PageSniffer(new ResponseHandler(_ => Page(body, "video/mp4", knownLength: true)));

        await Assert.ThrowsAsync<MoongateException>(
            () => sniffer.SniffAsync(new Uri("https://example.test/page")));

        Assert.Equal(0, body.BytesRead);
    }

    [Fact]
    public async Task UnknownLengthPage_StopsReadingAtSizeBudget()
    {
        using var body = new CountingStream(16 * 1024 * 1024);
        var sniffer = new PageSniffer(new ResponseHandler(_ => Page(body, "text/html", knownLength: false)));

        await Assert.ThrowsAsync<MoongateException>(
            () => sniffer.SniffAsync(new Uri("https://example.test/page")));

        Assert.InRange(body.BytesRead, 8 * 1024 * 1024, 8 * 1024 * 1024 + 81920);
    }

    [Theory]
    [InlineData("https://receiver.invalid/public/page", null)]
    [InlineData("https://origin.example.test/public/page", null)]
    [InlineData("http://origin.example.test/private/page", "path_only=fixture")]
    public async Task Redirect_RebuildsScopedCookiesAndResolvesRelativeMedia(string target, string? expectedCookie)
    {
        var jar = Path.Combine(Path.GetTempPath(), $"moongate-network-{Guid.NewGuid():N}.txt");
        try
        {
            File.WriteAllText(jar, "# Netscape HTTP Cookie File\n"
                + "origin.example.test\tFALSE\t/private\tFALSE\t0\tpath_only\tfixture\n"
                + "origin.example.test\tFALSE\t/private\tTRUE\t0\tsecure_only\tfixture\n");
            var requests = new List<(Uri Url, string? Cookie)>();
            var sniffer = new PageSniffer(new ResponseHandler(request =>
            {
                requests.Add((request.RequestUri!, request.Headers.TryGetValues("Cookie", out var values)
                    ? string.Join("; ", values) : null));
                if (requests.Count == 1)
                {
                    var redirect = new HttpResponseMessage(HttpStatusCode.Found);
                    redirect.Headers.Location = new Uri(target);
                    return redirect;
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("<video src='clip.mp4'></video>",
                        System.Text.Encoding.UTF8, "text/html"),
                };
            }), jar);

            var candidates = await sniffer.SniffAsync(new Uri("https://origin.example.test/private/start"));

            Assert.Equal(2, requests.Count);
            Assert.Equal("path_only=fixture; secure_only=fixture", requests[0].Cookie);
            Assert.Equal(expectedCookie, requests[1].Cookie);
            Assert.Equal(new Uri(new Uri(target), "clip.mp4").ToString(), Assert.Single(candidates).Url);
        }
        finally { File.Delete(jar); }
    }

    [Fact]
    public async Task RedirectLoop_IsBounded()
    {
        var count = 0;
        var sniffer = new PageSniffer(new ResponseHandler(_ =>
        {
            count++;
            var response = new HttpResponseMessage(HttpStatusCode.Found);
            response.Headers.Location = new Uri("/again", UriKind.Relative);
            return response;
        }));

        await Assert.ThrowsAsync<MoongateException>(
            () => sniffer.SniffAsync(new Uri("https://example.test/again")));

        Assert.InRange(count, 2, 20);
    }

    [Fact]
    public async Task ManyEmbeds_BoundTitleConcurrencyAndPreserveCandidateOrder()
    {
        var active = 0;
        var peak = 0;
        var ids = Enumerable.Range(0, 32).Select(i => i.ToString("D11")).ToArray();
        var sniffer = new PageSniffer
        {
            FetchYouTubeTitleHook = async (id, ct) =>
            {
                var running = Interlocked.Increment(ref active);
                int observed;
                do { observed = Volatile.Read(ref peak); }
                while (running > observed && Interlocked.CompareExchange(ref peak, running, observed) != observed);
                try { await Task.Delay(10, ct); return "Title " + id; }
                finally { Interlocked.Decrement(ref active); }
            },
        };
        var html = string.Join("\n", ids.Select(id => $"<iframe src='https://www.youtube.com/embed/{id}'></iframe>"));

        var candidates = await sniffer.ExtractCandidatesAsync(html, new Uri("https://example.test/page"));

        Assert.InRange(peak, 1, 4);
        Assert.Equal(ids.Select(id => "https://www.youtube.com/watch?v=" + id), candidates.Select(c => c.Url));
        Assert.Equal(ids.Select(id => "Title " + id), candidates.Select(c => c.Title));
    }

    [Fact]
    public async Task TitleDeadline_KeepsCandidatesWithoutWaitingForEverySlowEmbed()
    {
        var started = 0;
        var sniffer = new PageSniffer(null, null, TimeSpan.FromMilliseconds(30))
        {
            FetchYouTubeTitleHook = async (_, ct) =>
            {
                Interlocked.Increment(ref started);
                await Task.Delay(200, ct);
                return "Slow title";
            },
        };
        var ids = Enumerable.Range(0, 24).Select(i => i.ToString("D11")).ToArray();
        var html = string.Join("\n", ids.Select(id => $"<iframe src='https://www.youtube.com/embed/{id}'></iframe>"));
        var start = System.Diagnostics.Stopwatch.StartNew();

        var candidates = await sniffer.ExtractCandidatesAsync(html, new Uri("https://example.test/page"));

        Assert.True(start.Elapsed < TimeSpan.FromMilliseconds(500));
        Assert.Equal(ids.Select(id => "https://www.youtube.com/watch?v=" + id), candidates.Select(c => c.Url));
        Assert.DoesNotContain(candidates, c => c.Title == "Slow title");
        Assert.InRange(started, 1, 4);
    }

    private static HttpResponseMessage Page(CountingStream body, string mime, bool knownLength)
    {
        var content = new CountingContent(body, knownLength);
        content.Headers.ContentType = new MediaTypeHeaderValue(mime);
        return new HttpResponseMessage(HttpStatusCode.OK) { Content = content };
    }

    private sealed class ResponseHandler(Func<HttpRequestMessage, HttpResponseMessage> response) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
            => Task.FromResult(response(request));
    }

    private sealed class CountingContent(CountingStream body, bool knownLength) : HttpContent
    {
        protected override bool TryComputeLength(out long length)
        {
            length = body.TotalLength;
            return knownLength;
        }
        protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context)
            => body.CopyToAsync(stream);
        protected override Task<Stream> CreateContentReadStreamAsync() => Task.FromResult<Stream>(body);
        protected override void Dispose(bool disposing) { if (disposing) body.Dispose(); base.Dispose(disposing); }
    }

    private sealed class CountingStream(long length) : Stream
    {
        public long BytesRead { get; private set; }
        public long TotalLength => length;
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => BytesRead; set => throw new NotSupportedException(); }
        public override int Read(byte[] buffer, int offset, int count)
        {
            var received = (int)Math.Min(count, length - BytesRead);
            buffer.AsSpan(offset, received).Fill((byte)' ');
            BytesRead += received;
            return received;
        }
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken ct = default)
        {
            ct.ThrowIfCancellationRequested();
            var received = (int)Math.Min(buffer.Length, length - BytesRead);
            buffer.Span[..received].Fill((byte)' ');
            BytesRead += received;
            return ValueTask.FromResult(received);
        }
        public override void Flush() => throw new NotSupportedException();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }
}
