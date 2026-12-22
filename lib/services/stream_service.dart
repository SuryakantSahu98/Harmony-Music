import 'dart:convert';
import 'dart:io';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../utils/helper.dart';

class StreamProvider {
  final bool playable;
  final List<Audio>? audioFormats;
  final String statusMSG;
  StreamProvider(
      {required this.playable, this.audioFormats, this.statusMSG = ""});

  /// Apple Vision Pro YouTube client. Since Aug 2026 YouTube gates the other
  /// clients' audio links behind a proof-of-origin token (403); this one still
  /// needs neither that token nor signature solving. Values mirror yt-dlp's
  /// `visionos` client (also used by the bozmund Harmony fork). If playback
  /// starts failing again, re-check these against yt-dlp first.
  static const visionosUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/26.0 Safari/605.1.15';
  static const visionos = YoutubeApiClient({
    'context': {
      'client': {
        'clientName': 'VISIONOS',
        'clientVersion': '1.02',
        'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice17,1',
        'userAgent': visionosUserAgent,
        'osName': 'visionOS',
        'osVersion': '26.5.23O471',
        'hl': 'en',
      }
    },
  }, 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false');

  /// YouTube clients to try, in order. YouTube keeps blocking some of them
  /// (403 on the audio link), so we try each until one gives a usable link.
  /// These need no signature solving, which can't run on a phone.
  static final List<YoutubeApiClient> _clients = [
    visionos,
    YoutubeApiClient.androidVr,
    YoutubeApiClient.ios,
    YoutubeApiClient.androidMusic,
    YoutubeApiClient.mweb,
    YoutubeApiClient.androidSdkless,
  ];

  /// Index of the client that worked last time; tried first next time.
  static int _lastGoodClient = 0;

  /// Copy of [client] that identifies itself with [visitorData]. Without a
  /// visitor id YouTube answers "Sign in to confirm you're not a bot" (which
  /// youtube_explode reports as "unplayable") for almost every client.
  static YoutubeApiClient _withVisitor(
      YoutubeApiClient client, String? visitorData) {
    if (visitorData == null || visitorData.isEmpty) return client;
    final payload = jsonDecode(jsonEncode(client.payload));
    payload['context']['client']['visitorData'] = visitorData;
    return YoutubeApiClient(payload, client.apiUrl,
        headers: {...client.headers, 'X-Goog-Visitor-Id': visitorData});
  }

  /// Fresh visitor id from the YouTube home page, used when the caller has none.
  static Future<String?> _fetchVisitorData() async {
    try {
      final client = HttpClient()..userAgent = visionosUserAgent;
      final req = await client.getUrl(Uri.parse('https://www.youtube.com/'));
      req.headers.set(HttpHeaders.cookieHeader, 'CONSENT=YES+1');
      final res = await req.close();
      final html = await res.transform(utf8.decoder).join();
      client.close();
      return RegExp(r'"VISITOR_DATA":"([^"]+)"').firstMatch(html)?.group(1);
    } catch (e) {
      printERROR("Could not get visitor id: $e");
      return null;
    }
  }

  static Future<StreamManifest> _getManifestTryingClients(
      YoutubeExplode yt, String videoId, String? visitorData) async {
    visitorData ??= await _fetchVisitorData();
    printINFO("Visitor id for streams: ${visitorData == null ? "none" : "${visitorData.length} chars"}");
    final errors = <String>[];
    for (var n = 0; n < _clients.length; n++) {
      final i = (_lastGoodClient + n) % _clients.length;
      final client = _withVisitor(_clients[i], visitorData);
      final name = client.payload['context']['client']['clientName'];
      try {
        final res = await yt.videos.streamsClient.getManifest(videoId,
            ytClients: [client], requireWatchPage: false);
        if (res.audioOnly.isEmpty) {
          errors.add('$name: no audio');
          continue;
        }
        _lastGoodClient = i;
        printINFO("Stream for $videoId from client $name");
        return res;
      } on SocketException {
        rethrow;
      } catch (e) {
        printERROR("Client $name failed for $videoId: ${e.toString().replaceAll("\n", " ")}");
        errors.add('$name: ${e.toString().replaceAll('\n', ' ')}');
      }
    }
    throw YoutubeExplodeException(
        'All YouTube clients failed:\n${errors.join('\n')}');
  }

  /// Asks YouTube for the song's audio links as the Vision Pro app, directly
  /// (without youtube_explode). youtube_explode checks the *first* stream it
  /// gets, which for VISIONOS is a video stream that YouTube sometimes answers
  /// with 403, failing a song whose audio would play fine. Here only the
  /// audio link is checked. Returns null if this path did not work.
  static Future<StreamProvider?> _fetchVisionosDirect(
      String videoId, String? visitorData) async {
    final client = HttpClient()
      ..userAgent = visionosUserAgent
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final clientCtx = Map<String, dynamic>.from(
          visionos.payload['context']['client'] as Map);
      if (visitorData != null) clientCtx['visitorData'] = visitorData;
      final req = await client.postUrl(Uri.parse(
          'https://www.youtube.com/youtubei/v1/player?prettyPrint=false'));
      req.headers
        ..contentType = ContentType.json
        ..set('Origin', 'https://www.youtube.com');
      if (visitorData != null) req.headers.set('X-Goog-Visitor-Id', visitorData);
      req.write(jsonEncode({
        'context': {'client': clientCtx},
        'videoId': videoId,
        'contentCheckOk': true,
        'racyCheckOk': true,
      }));
      final res = await req.close().timeout(const Duration(seconds: 15));
      final body = await res.transform(utf8.decoder).join();
      final data = jsonDecode(body);
      final status = data['playabilityStatus']?['status'];
      if (status != 'OK') {
        printERROR("VISIONOS direct: $status "
            "${data['playabilityStatus']?['reason'] ?? ''}");
        return null;
      }
      final formats = (data['streamingData']?['adaptiveFormats'] as List?) ?? [];
      final durationMs = int.tryParse(
              '${data['streamingData']?['approxDurationMs'] ?? ''}') ??
          0;
      final audio = <Audio>[];
      for (final f in formats) {
        final mime = '${f['mimeType']}';
        if (!mime.startsWith('audio/') || f['url'] == null) continue;
        audio.add(Audio(
            itag: f['itag'],
            audioCodec: mime.contains('mp4a') ? Codec.mp4a : Codec.opus,
            bitrate: f['bitrate'] ?? 0,
            duration: int.tryParse('${f['approxDurationMs'] ?? ''}') ??
                durationMs,
            loudnessDb: (f['loudnessDb'] as num?)?.toDouble() ?? 0.0,
            url: f['url'],
            size: int.tryParse('${f['contentLength'] ?? ''}') ?? 0));
      }
      if (audio.isEmpty) return null;
      // Keep the original order rule (ascending itag) used by the getters.
      audio.sort((a, b) => a.itag.compareTo(b.itag));

      // Make sure YouTube really serves the audio before handing it over.
      final check = await client.getUrl(Uri.parse(audio.last.url));
      check.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
      final checkRes = await check.close().timeout(const Duration(seconds: 10));
      await checkRes.drain();
      if (checkRes.statusCode >= 400) {
        printERROR("VISIONOS direct: audio link answered ${checkRes.statusCode}");
        return null;
      }
      return StreamProvider(playable: true, statusMSG: "OK", audioFormats: audio);
    } catch (e) {
      printERROR("VISIONOS direct failed: $e");
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<StreamProvider> fetch(String videoId,
      {String? visitorData}) async {
    // Main path: Vision Pro client, audio links only, up to 2 tries.
    visitorData ??= await _fetchVisitorData();
    for (var attempt = 0; attempt < 3; attempt++) {
      final direct = await _fetchVisionosDirect(videoId, visitorData);
      if (direct != null) return direct;
      // YouTube's bot check is hit-and-miss; a fresh visitor id usually passes.
      visitorData = await _fetchVisitorData() ?? visitorData;
    }

    // Fallback: youtube_explode with every client.
    final yt = YoutubeExplode(httpClient: _NoConsentCookieClient());

    try {
      final res = await _getManifestTryingClients(yt, videoId, visitorData);
      final audio = res.audioOnly;
      return StreamProvider(
          playable: true,
          statusMSG: "OK",
          audioFormats: audio
              .map((e) => Audio(
                  itag: e.tag,
                  audioCodec:
                      e.audioCodec.contains('mp') ? Codec.mp4a : Codec.opus,
                  bitrate: e.bitrate.bitsPerSecond,
                  duration: 0, // not provided by youtube_explode_dart >= 3
                  loudnessDb: -5.0, // neutral: no volume change
                  url: e.url.toString(),
                  size: e.size.totalBytes))
              .toList());
    } catch (e) {
      printERROR("Stream fetch failed for $videoId: $e");
      if (e is SocketException) {
        return StreamProvider(
          playable: false,
          statusMSG: "networkError",
        );
      } else if (e is VideoUnplayableException) {
        return StreamProvider(
          playable: false,
          statusMSG: e.message.isNotEmpty ? e.message : "Song is unplayable",
        );
      } else if (e is VideoRequiresPurchaseException) {
        return StreamProvider(
          playable: false,
          statusMSG: "Song requires purchase",
        );
      } else if (e is VideoUnavailableException) {
        return StreamProvider(
          playable: false,
          statusMSG: "Song is unavailable",
        );
      } else if (e is YoutubeExplodeException) {
        return StreamProvider(
          playable: false,
          statusMSG: e.message,
        );
      } else {
        return StreamProvider(
          playable: false,
          statusMSG: "Unknown error occurred",
        );
      }
    } finally {
      yt.close();
    }
  }

  Audio? get highestQualityAudio =>
      audioFormats?.lastWhere((item) => item.itag == 251 || item.itag == 140,
          orElse: () => audioFormats!.first);

  Audio? get highestBitrateMp4aAudio =>
      audioFormats?.lastWhere((item) => item.itag == 140 || item.itag == 139,
          orElse: () => audioFormats!.first);

  Audio? get highestBitrateOpusAudio =>
      audioFormats?.lastWhere((item) => item.itag == 251 || item.itag == 250,
          orElse: () => audioFormats!.first);

  Audio? get lowQualityAudio =>
      audioFormats?.lastWhere((item) => item.itag == 249 || item.itag == 139,
          orElse: () => audioFormats!.first);

  Map<String, dynamic> get hmStreamingData {
    return {
      "playable": playable,
      "statusMSG": statusMSG,
      "lowQualityAudio": lowQualityAudio?.toJson(),
      "highQualityAudio": highestQualityAudio?.toJson()
    };
  }
}

class Audio {
  final int itag;
  final Codec audioCodec;
  final int bitrate;
  final int duration;
  final int size;
  final double loudnessDb;
  final String url;
  Audio(
      {required this.itag,
      required this.audioCodec,
      required this.bitrate,
      required this.duration,
      required this.loudnessDb,
      required this.url,
      required this.size});

  Map<String, dynamic> toJson() => {
        "itag": itag,
        "audioCodec": audioCodec.toString(),
        "bitrate": bitrate,
        "loudnessDb": loudnessDb,
        "url": url,
        "approxDurationMs": duration,
        "size": size
      };

  factory Audio.fromJson(json) => Audio(
      audioCodec: (json["audioCodec"] as String).contains("mp4a")
          ? Codec.mp4a
          : Codec.opus,
      itag: json['itag'],
      duration: json["approxDurationMs"] ?? 0,
      bitrate: json["bitrate"] ?? 0,
      loudnessDb: (json['loudnessDb'])?.toDouble() ?? 0.0,
      url: json['url'],
      size: json["size"] ?? 0);
}

enum Codec { mp4a, opus }

/// youtube_explode sends a `CONSENT=YES+cb` cookie on every request. Together
/// with a visitor id that cookie makes YouTube answer "Sign in to confirm
/// you're not a bot" (checked live, Dec 2026), so leave it out.
class _NoConsentCookieClient extends YoutubeHttpClient {
  static final Map<String, String> _headers = Map.of(
      YoutubeHttpClient.defaultHeaders)
    ..remove('cookie');

  @override
  Map<String, String> get headers => _headers;
}
