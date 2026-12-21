import 'package:flutter_test/flutter_test.dart';
import 'package:harmonymusic/services/nav_parser.dart';

Map<String, dynamic> _tab(String browseId, String pageType) => {
      'tabRenderer': {
        'endpoint': {
          'browseEndpoint': {
            'browseId': browseId,
            'browseEndpointContextSupportedConfigs': {
              'browseEndpointContextMusicConfig': {'pageType': pageType}
            }
          }
        }
      }
    };

void main() {
  test('finds Lyrics/Related even with the new Comments tab in between', () {
    final renderer = <String, dynamic>{
      'tabs': [
        {'tabRenderer': {'title': 'Up next', 'content': {}}},
        _tab('MPLY1', 'MUSIC_PAGE_TYPE_TRACK_LYRICS'),
        {'tabRenderer': {'title': 'Comments', 'content': {}}},
        _tab('MPTR1', 'MUSIC_PAGE_TYPE_TRACK_RELATED'),
      ]
    };
    expect(getTabBrowseId(renderer, 1), 'MPLY1');
    expect(getTabBrowseId(renderer, 2), 'MPTR1');
  });

  test('unselectable or missing tabs give null', () {
    final renderer = <String, dynamic>{
      'tabs': [
        {'tabRenderer': {'title': 'Up next'}},
        {'tabRenderer': {'unselectable': true}},
      ]
    };
    expect(getTabBrowseId(renderer, 1), isNull);
    expect(getTabBrowseId(renderer, 2), isNull);
  });
}
