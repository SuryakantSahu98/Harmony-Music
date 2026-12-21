import 'stream_service.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import '../utils/helper.dart';

/// Tiny localhost HTTP proxy that lets the audio player (mpv / ExoPlayer) play
/// YouTube audio URLs reliably.
///
/// YouTube's audio servers often reject (403) or throttle a single request for
/// the whole file, which is what players send. `youtube_explode_dart` itself
/// downloads these streams in ~10 MB ranges with a browser user agent, so this
/// proxy does exactly that: the player talks plain, seekable HTTP to
/// 127.0.0.1 and we fetch the real bytes from YouTube chunk by chunk.
class StreamProxy {
  StreamProxy._();
  static final StreamProxy instance = StreamProxy._();

  /// Same user agent as the VISIONOS client that produced the stream URLs.
  static const userAgent = StreamProvider.visionosUserAgent;

  /// Size of each upstream range request. The first one is small so playback
  /// starts quickly; later ones are bigger to need fewer requests.
  static const firstChunkSize = 512 * 1024;
  static const chunkSize = 4 * 1024 * 1024;

  /// If YouTube sends nothing for this long, give up on the request and retry
  /// (a silent stall used to leave the play button spinning forever).
  static const idleTimeout = Duration(seconds: 12);

  /// Start bytes of upcoming songs, fetched ahead of time by [prefetch] so the
  /// next song starts instantly. Keyed by upstream URL; only a few are kept.
  final Map<String, Uint8List> _headCache = {};
  static const _headCacheMax = 3;

  HttpServer? _server;
  Future<HttpServer>? _starting;
  final HttpClient _client = HttpClient()
    ..userAgent = userAgent
    ..connectionTimeout = const Duration(seconds: 15)
    ..autoUncompress = false;

  /// Only YouTube media servers get proxied; everything else (local files,
  /// other hosts) is returned untouched.
  ///
  /// Only links made for the ANDROID client go through the proxy (YouTube
  /// throttles those unless fetched in ranges). Links from VISIONOS and the
  /// other clients are played directly by the player, which keeps its own
  /// continuous buffer; chunking them through the proxy made playback stop
  /// after the first chunk.
  static bool shouldProxy(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.endsWith('googlevideo.com') &&
        uri.queryParameters['c'] == 'ANDROID';
  }

  /// Returns a localhost URL that plays [upstreamUrl] through the proxy.
  Future<String> proxify(String upstreamUrl) async {
    if (!shouldProxy(upstreamUrl)) return upstreamUrl;
    return urlFor(upstreamUrl);
  }

  /// Same as [proxify] but without the host check (used by tests).
  Future<String> urlFor(String upstreamUrl) async {
    final server = await _ensureStarted();
    final u = base64Url.encode(utf8.encode(upstreamUrl));
    return 'http://127.0.0.1:${server.port}/s?u=$u';
  }

  Future<HttpServer> _ensureStarted() {
    if (_server != null) return Future.value(_server!);
    return _starting ??= HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        .then((s) {
      _server = s;
      s.listen(_handle, onError: (e) => printERROR('StreamProxy: $e'));
      return s;
    });
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
    _starting = null;
  }

  // ---------------------------------------------------------------------------

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      final encoded = req.uri.queryParameters['u'];
      if (encoded == null) {
        res.statusCode = HttpStatus.badRequest;
        await res.close();
        return;
      }
      final upstream = Uri.parse(utf8.decode(base64Url.decode(encoded)));
      final total = int.tryParse(upstream.queryParameters['clen'] ?? '') ??
          await _probeLength(upstream);
      if (total == null || total <= 0) {
        res.statusCode = HttpStatus.badGateway;
        res.write('Could not determine stream length');
        await res.close();
        return;
      }

      // --- parse the player's Range header -------------------------------
      var start = 0;
      var end = total - 1;
      var partial = false;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
        if (m != null) {
          final a = m.group(1)!, b = m.group(2)!;
          if (a.isNotEmpty) {
            start = int.parse(a);
            if (b.isNotEmpty) end = int.parse(b).clamp(start, total - 1);
          } else if (b.isNotEmpty) {
            // suffix range: last N bytes
            start = (total - int.parse(b)).clamp(0, total - 1);
          }
          partial = true;
        }
      }
      if (start >= total) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        await res.close();
        return;
      }

      res.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
      res.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..set(HttpHeaders.contentTypeHeader,
            upstream.queryParameters['mime'] ?? 'audio/mp4')
        ..set(HttpHeaders.contentLengthHeader, end - start + 1);
      if (partial) {
        res.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
      }
      if (req.method == 'HEAD') {
        await res.close();
        return;
      }

      // --- stream the bytes chunk by chunk --------------------------------
      var pos = start;
      var clientGone = false;
      res.done.catchError((_) => clientGone = true).then((_) {
        clientGone = true;
      });

      // Serve what we prefetched first.
      final head = _headCache[upstream.toString()];
      if (head != null && pos < head.length) {
        final upto = (end + 1).clamp(pos, head.length);
        res.add(Uint8List.sublistView(head, pos, upto));
        pos = upto;
      }

      var first = pos == 0;
      while (pos <= end && !clientGone) {
        final size = first ? firstChunkSize : chunkSize;
        first = false;
        final to = (pos + size - 1).clamp(pos, end);
        final sent = await _streamChunk(upstream, pos, to, res, () => clientGone);
        if (sent <= 0) break;
        pos += sent;
      }
      await res.close();
    } catch (e) {
      printERROR('StreamProxy error: $e');
      try {
        await res.close();
      } catch (_) {}
    }
  }

  /// Downloads the first bytes of [upstreamUrl] into memory so that playing
  /// it later starts without waiting for the network.
  Future<void> prefetch(String upstreamUrl) async {
    if (!shouldProxy(upstreamUrl) || _headCache.containsKey(upstreamUrl)) {
      return;
    }
    try {
      final bytes =
          await _fetchChunk(Uri.parse(upstreamUrl), 0, firstChunkSize * 2 - 1);
      if (_headCache.length >= _headCacheMax) {
        _headCache.remove(_headCache.keys.first);
      }
      _headCache[upstreamUrl] = Uint8List.fromList(bytes);
      printINFO('StreamProxy: prefetched ${bytes.length} bytes');
    } catch (e) {
      printERROR('StreamProxy prefetch failed: $e');
    }
  }

  Uri _rangedUri(Uri upstream, int from, int to) {
    // For c=ANDROID URLs YouTube wants a Range header; for the others the
    // `range` query parameter (same rule as youtube_explode_dart).
    if (upstream.queryParameters['c'] == 'ANDROID') return upstream;
    return upstream.replace(queryParameters: {
      ...upstream.queryParameters,
      'range': '$from-$to',
    });
  }

  /// Streams bytes [from]..[to] straight to [res] as they arrive (instead of
  /// waiting for the whole chunk), retrying from where it stopped. Returns the
  /// number of bytes sent.
  Future<int> _streamChunk(Uri upstream, int from, int to, HttpResponse res,
      bool Function() clientGone) async {
    var sent = 0;
    Object? lastError;
    for (var attempt = 0; attempt < 4 && !clientGone(); attempt++) {
      final at = from + sent;
      if (at > to) break;
      try {
        final request = await _client
            .getUrl(_rangedUri(upstream, at, to))
            .timeout(idleTimeout);
        if (upstream.queryParameters['c'] == 'ANDROID') {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$at-$to');
        }
        final response = await request.close().timeout(idleTimeout);
        if (response.statusCode >= 400) {
          await response.drain().catchError((_) => null);
          throw HttpException('upstream HTTP ${response.statusCode}');
        }
        // Servers that ignore the range and send the whole file: skip ahead.
        var skip = (response.statusCode == 200 && at > 0) ? at : 0;
        final want = to - at + 1;
        var got = 0;
        await for (final data in response.timeout(idleTimeout)) {
          if (clientGone()) break;
          var piece = data;
          if (skip > 0) {
            if (piece.length <= skip) {
              skip -= piece.length;
              continue;
            }
            piece = piece.sublist(skip);
            skip = 0;
          }
          if (got + piece.length > want) piece = piece.sublist(0, want - got);
          res.add(piece);
          got += piece.length;
          if (got >= want) break;
        }
        sent += got;
        if (from + sent > to || clientGone()) return sent;
        if (got == 0) throw const HttpException('upstream sent no data');
      } catch (e) {
        lastError = e;
        printERROR('StreamProxy chunk retry ${attempt + 1}: $e');
        await Future.delayed(Duration(milliseconds: 300 * (attempt + 1)));
      }
    }
    if (sent == 0 && lastError != null && !clientGone()) throw lastError;
    return sent;
  }

  /// Fetches bytes [from]..[to] (inclusive) with retries.
  Future<List<int>> _fetchChunk(Uri upstream, int from, int to) async {
    Object? lastError;
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        // For c=ANDROID URLs YouTube wants a Range header; for the others the
        // `range` query parameter (same rule as youtube_explode_dart).
        final isAndroid = upstream.queryParameters['c'] == 'ANDROID';
        final uri = isAndroid
            ? upstream
            : upstream.replace(queryParameters: {
                ...upstream.queryParameters,
                'range': '$from-$to',
              });
        final request = await _client.getUrl(uri).timeout(idleTimeout);
        if (isAndroid) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-$to');
        }
        final response = await request.close().timeout(idleTimeout);
        if (response.statusCode >= 400) {
          await response.drain();
          throw HttpException('upstream HTTP ${response.statusCode}');
        }
        final builder = BytesBuilder(copy: false);
        await for (final data in response.timeout(idleTimeout)) {
          builder.add(data);
        }
        final bytes = builder.takeBytes();
        // Servers that ignore the range and send the whole file: slice it.
        if (response.statusCode == 200 && from > 0) {
          return bytes.sublist(from, (to + 1).clamp(0, bytes.length));
        }
        return bytes;
      } catch (e) {
        lastError = e;
        await Future.delayed(Duration(milliseconds: 300 * (attempt + 1)));
      }
    }
    throw lastError ?? const HttpException('chunk fetch failed');
  }

  Future<int?> _probeLength(Uri upstream) async {
    try {
      final request = await _client.getUrl(upstream).timeout(idleTimeout);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final response = await request.close().timeout(idleTimeout);
      await response.drain();
      final cr = response.headers.value(HttpHeaders.contentRangeHeader);
      final m = RegExp(r'/(\d+)$').firstMatch(cr ?? '');
      return m == null ? null : int.parse(m.group(1)!);
    } catch (_) {
      return null;
    }
  }
}
