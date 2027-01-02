"""Compile the real Swift Emby client and exercise it against a local HTTP server."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, parse_qs
import json
import os
import subprocess
import tempfile
import threading
import traceback
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[2]

EVENTS = []
MEDIA = {'Id': 'v2', 'Name': 'Version 2', 'RunTimeTicks': 6000000000, 'Container': 'mkv',
         'Path': '/library/Movie/movie-v2.mkv', 'Size': 7340032000, 'Bitrate': 48000000,
         'SupportsDirectPlay': True, 'SupportsDirectStream': True, 'SupportsTranscoding': True,
         'MediaStreams': [{'Type': 'Subtitle', 'IsExternal': True, 'Index': 2, 'Codec': 'srt',
                           'DisplayTitle': '中文', 'Language': 'chi', 'IsHearingImpaired': True,
                           'IsForced': False, 'DeliveryMethod': 'External', 'Path': '/subs/movie.zh.srt'},
                          {'Type': 'Audio', 'Index': 1, 'Codec': 'eac3', 'Profile': 'Atmos',
                           'Language': 'eng', 'DisplayTitle': 'English - EAC3 - 5.1', 'Channels': 6,
                           'ChannelLayout': '5.1', 'SampleRate': 48000, 'BitDepth': 24, 'BitRate': 768000,
                           'IsDefault': True}]}
ITEM = {'Id': 'movie', 'Name': 'Movie', 'Type': 'Movie', 'RunTimeTicks': 6000000000,
        'UserData': {'PlaybackPositionTicks': 300000000}, 'Overview': 'A movie',
        'ImageTags': {'Primary': 'movie-primary-tag'},
        'SeriesId': 'series', 'SeriesPrimaryImageTag': 'series-tag',
        'MediaSources': [dict(MEDIA, Id='v1', Name='Version 1', Container='mp4'), MEDIA]}
SERIES = {'Id': 'series', 'Name': 'Series', 'Type': 'Series', 'IsFolder': True,
          'DateCreated': '2026-11-18T01:58:30Z', 'PremiereDate': '2024-03-01',
          'Genres': ['Drama', 'Mystery'], 'Status': 'Continuing', 'OfficialRating': 'TV-14',
          'AirDays': ['Monday'], 'AirTime': '20:00', 'OriginalTitle': 'Original Series',
          'Studios': [{'Name': 'Example Network'}], 'Tags': ['investigation'],
          'ProductionLocations': ['Japan'], 'SeasonCount': 2, 'CommunityRating': 8.4,
          'ImageTags': {'Primary': 'cover', 'Logo': 'logo'}}
SERIES_DETAIL = dict(SERIES, Overview='Series synopsis',
                     People=[{'Id': 'actor', 'Name': 'Actor', 'Role': 'Detective', 'PrimaryImageTag': 'actor-tag'},
                             {'Name': 'Director & Writer', 'Type': 'Director'}],
                     ProviderIds={'IMDb': 'tt12345', 'Douban': '54321'})
EPISODE = {'Id': 'episode', 'Name': 'Episode', 'Type': 'Episode', 'SeriesId': 'series'}

EPISODE_USER_DATA = {'PlaybackPositionTicks': 300000000, 'Played': False, 'IsFavorite': True}
EPISODE_PLAYED_OPERATIONS = []
ACTION_REQUESTS = []
DETAIL_REQUESTS = []
ARTWORK_REQUESTS = []
RAW_ROUTE_REQUESTS = []


class FixtureServer(ThreadingHTTPServer):
    def __init__(self, *args, **kwargs):
        self.handler_errors = []
        super().__init__(*args, **kwargs)

    def handle_error(self, request, client_address):
        self.handler_errors.append(traceback.format_exc())
        super().handle_error(request, client_address)

    def require_no_handler_errors(self):
        assert not self.handler_errors, '\n'.join(self.handler_errors)

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def parse_request(self):
        if not super().parse_request():
            return False
        # Record before dispatch, path filtering, body parsing or assertions, even for unsupported methods.
        self.raw_request = {'id': str(uuid4()), 'method': self.command, 'path': self.path,
                            'headers': dict(self.headers), 'body': None, 'status': None, 'location': None}
        RAW_ROUTE_REQUESTS.append(self.raw_request)
        self.raw_body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        self.raw_request['body'] = self.raw_body
        return True

    def send_response(self, code, message=None):
        if hasattr(self, 'raw_request'):
            self.raw_request['status'] = code
        super().send_response(code, message)

    def send_header(self, keyword, value):
        if keyword.lower() == 'location' and hasattr(self, 'raw_request'):
            self.raw_request['location'] = value
        super().send_header(keyword, value)

    def do_GET(self):
        path = urlsplit(self.path)
        if path.path.startswith('/proxy/emby/Redirect/'):
            kind = path.path.rsplit('/', 1)[1]
            location = {'allowed': '/proxy/emby/Echo?term=redirect-allowed',
                        'prefix': '/outside/redirect-sink',
                        'host': f'http://localhost:{self.server.server_port}/proxy/emby/Echo?term=redirect-forbidden',
                        'query': '/proxy/emby/Echo?api_key=untrusted-redirect'}.get(kind)
            assert location is not None
            self.send_response(302); self.send_header('Location', location); self.end_headers(); return
        if path.path == '/outside/redirect-sink':
            self.respond({'unexpected': 'cross-prefix'}); return
        if '/Images/' in path.path or path.path.endswith('/Images'):
            ARTWORK_REQUESTS.append(path.path)
        if '/Images/' in path.path:
            assert self.headers.get('User-Agent') == 'CustomVesper/2.0'
            assert self.headers.get('Accept') == 'image/*,*/*;q=0.8'
            assert self.headers.get('Authorization', '').startswith('Emby UserId="user"')
            assert self.headers.get('X-Emby-Token') == 'secret'
            assert 'api_key' not in parse_qs(path.query)
        if path.path == '/proxy/emby/System/Ext/ServerDomains':
            self.respond({'ok': True, 'data': [
                {'name': 'Primary', 'url': f'http://127.0.0.1:{self.server.server_port}/proxy'},
                {'name': 'Backup B', 'url': 'https://backup-b.example.com'},
                {'name': 'Duplicate', 'url': 'https://backup-b.example.com/emby'},
                {'name': 'Backup A', 'url': 'https://backup-a.example.com'},
            ]}); return
        if path.path.startswith('/proxy/emby/Users/user/Items/action-'):
            self.respond({'UserData': {'Played': False, 'IsFavorite': True, 'PlaybackPositionTicks': 123}}); return
        if path.path == '/proxy/emby/':
            self.respond({'Id': 'test-server'}); return
        if path.path.startswith('/proxy/emby/Status/'):
            self.send_response(int(path.path.rsplit('/', 1)[1])); self.end_headers(); return
        if path.path.endswith('/Images'):
            item_id = path.path.split('/')[-2]
            images = {
                'movie': [{'ImageType': 'Thumb', 'ImageIndex': 0, 'Width': 1600, 'Height': 900},
                          {'ImageType': 'Primary', 'ImageIndex': 0, 'Width': 600, 'Height': 900},
                          {'ImageType': 'Primary', 'ImageIndex': 1, 'Width': 1600, 'Height': 900}],
                'ratio-neutral': [{'ImageType': 'Primary', 'ImageIndex': 0, 'Width': 600, 'Height': 900},
                                  {'ImageType': 'Primary', 'ImageIndex': 1, 'Width': 1600, 'Height': 900}],
                'library': [{'ImageType': 'Thumb', 'ImageIndex': 0, 'Width': 1600, 'Height': 900},
                            {'ImageType': 'Primary', 'ImageIndex': 0, 'Width': 600, 'Height': 900},
                            {'ImageType': 'Primary', 'ImageIndex': 1, 'Width': 1600, 'Height': 900}],
                'series': [{'ImageType': 'Logo', 'ImageIndex': 0, 'Width': 800, 'Height': 200},
                           {'ImageType': 'Primary', 'ImageIndex': 0, 'Width': 600, 'Height': 900}],
                'no-logo': [{'ImageType': 'Primary', 'ImageIndex': 0, 'Width': 600, 'Height': 900}],
                'episode': [{'ImageType': 'Thumb', 'ImageIndex': 0, 'Width': 1600, 'Height': 900}],
                'next-season': []
            }
            self.respond(images.get(item_id, [])); return
        if path.path == '/proxy/emby/Items/movie/Images/Primary/0':
            assert self.headers.get('User-Agent') == 'CustomVesper/2.0'
            assert self.headers.get('Accept') == 'image/*,*/*;q=0.8'
            assert self.headers.get('Authorization', '').startswith('Emby UserId="user"')
            assert self.headers.get('X-Emby-Token') == 'secret'
            self.respond({'image': 'movie-primary'}); return
        if path.path == '/proxy/emby/Items/movie/Images/Primary':
            assert parse_qs(path.query)['tag'] == ['movie-primary-tag']
            self.respond({'image': 'movie-default-primary'}); return
        if path.path == '/proxy/emby/Items/movie/Images/Primary/1':
            self.respond({'image': 'movie-primary-landscape'}); return
        if path.path == '/proxy/emby/Items/ratio-neutral/Images/Primary/0':
            self.respond({'image': 'ratio-neutral-portrait'}); return
        if path.path == '/proxy/emby/Items/ratio-neutral/Images/Primary/1':
            self.respond({'image': 'ratio-neutral-landscape'}); return
        if path.path == '/proxy/emby/Items/library/Images/Primary':
            self.respond({'image': 'library-default-primary'}); return
        if path.path == '/proxy/emby/Items/library/Images/Primary/1':
            self.respond({'image': 'library-primary-landscape'}); return
        if path.path == '/proxy/emby/Items/library/Images/Primary/0':
            self.respond({'image': 'library-primary-portrait'}); return
        if path.path == '/proxy/emby/Items/library/Images/Thumb/0':
            self.respond({'image': 'library-thumb-landscape'}); return
        if path.path == '/proxy/emby/Items/movie/Images/Thumb/0':
            self.respond({'image': 'movie-thumb'}); return
        if path.path in ('/proxy/emby/Items/episode/Images/Thumb',
                         '/proxy/emby/Items/episode/Images/Thumb/0'):
            if path.path.endswith('/Thumb'):
                assert parse_qs(path.query)['tag'] == ['episode-thumb']
            self.respond({'image': 'episode-thumb'}); return
        if path.path in ('/proxy/emby/Items/episode/Images/Primary',
                         '/proxy/emby/Items/episode/Images/Primary/0'):
            self.respond({'image': 'episode-primary'}); return
        if path.path == '/proxy/emby/Items/primary-only/Images/Primary':
            self.respond({'image': 'episode-primary-only'}); return
        if path.path in ('/proxy/emby/Items/primary-only/Images/Thumb',
                         '/proxy/emby/Items/next-season/Images/Thumb',
                         '/proxy/emby/Items/next-season/Images/Primary',
                         '/proxy/emby/Items/next-season/Images/Thumb/0',
                         '/proxy/emby/Items/next-season/Images/Primary/0',
                         '/proxy/emby/Items/ratio-neutral/Images/Primary'):
            # Explicit misses exercise Thumb -> Primary and default -> indexed fallbacks.
            self.send_response(404); self.end_headers(); return
        if path.path == '/proxy/emby/Items/series/Images/Primary/0':
            self.respond({'image': 'series'}); return
        if path.path == '/proxy/emby/Items/series/Images/Logo':
            assert parse_qs(path.query)['tag'] == ['logo']
            self.respond({'image': 'default-logo'}); return
        if path.path == '/proxy/emby/Items/series/Images/Logo/0':
            assert self.headers.get('X-Emby-Token') == 'secret'
            self.respond({'image': 'logo'}); return
        if path.path == '/proxy/emby/Items/series/RemoteImages':
            query = parse_qs(path.query)
            assert query['Type'] == ['Primary'] and query['IncludeAllLanguages'] == ['true']
            self.respond({'Images': [
                {'Url': 'https://images.example/titled.jpg', 'Width': 600, 'Height': 900, 'Language': 'en'},
                {'Url': 'https://images.example/wide.jpg', 'Width': 900, 'Height': 600, 'Language': None},
                {'Url': 'https://images.example/textless.jpg', 'Width': 600, 'Height': 900, 'Language': None}
            ]}); return
        if path.path == '/proxy/emby/Array':
            self.respond([{'Id': '1'}]); return
        if path.path == '/proxy/emby/Users/user/Views':
            assert parse_qs(path.query).get('IncludeExternalContent') == ['false']
            self.respond({'Items': [
                {'Id': 'library', 'Name': 'Movies', 'Type': 'CollectionFolder', 'IsFolder': True},
                {'Id': 'sets', 'Name': 'Sets', 'Type': 'CollectionFolder', 'CollectionType': 'boxsets', 'IsFolder': True},
                {'Id': 'lists', 'Name': 'Lists', 'Type': 'CollectionFolder', 'CollectionType': 'playlists', 'IsFolder': True}
            ]}); return
        if path.path == '/proxy/emby/Users/user/Items':
            query = parse_qs(path.query)
            if 'SearchTerm' in query:
                assert query['Recursive'] == ['true'] and 'ParentId' not in query
                assert query['EnableTotalRecordCount'] == ['true']
                assert set(query['IncludeItemTypes'][0].split(',')) == {'Movie', 'Series', 'Episode', 'Video', 'MusicVideo', 'Trailer'}
                if query['SearchTerm'] == ['invalid-response']:
                    self.respond({'Unexpected': []}); return
                assert query['SearchTerm'] == ['晚风 & café /?']
                assert query['Limit'] == ['2']
                if query['StartIndex'] == ['0']:
                    self.respond({'Items': [ITEM, {'Id': 'book', 'Name': 'Book', 'Type': 'Book'}], 'TotalRecordCount': 3}); return
                assert query['StartIndex'] == ['2']
                self.respond({'Items': [SERIES], 'TotalRecordCount': 3}); return
            if 'PersonIds' in query or 'Person' in query:
                assert 'ParentId' not in query and 'Filters' not in query
                assert query['Recursive'] == ['true'] and query['Limit'] == ['21']
                assert query['SortBy'] == ['DateCreated'] and query['SortOrder'] == ['Descending']
                assert set(query['IncludeItemTypes'][0].split(',')) == {'Movie', 'Series', 'Video', 'MusicVideo', 'Trailer'}
                if 'PersonIds' in query:
                    assert query['PersonIds'] == ['actor'] and 'Person' not in query
                    assert query['StartIndex'] == ['21']
                    self.respond({'Items': [ITEM, SERIES]}); return
                assert query['Person'] == ['Director & Writer'] and query['StartIndex'] == ['0']
                self.respond({'Items': [SERIES]}); return
            if query.get('Filters') == ['IsFavorite']:
                assert 'ParentId' not in query and query['Recursive'] == ['true']
                assert query['StartIndex'] == ['21'] and query['Limit'] == ['21']
                assert 'Episode' in query['IncludeItemTypes'][0].split(',')
                self.respond({'Items': [ITEM, SERIES, EPISODE]}); return
            if query['Limit'] in (['10'], ['20']) or query.get('ParentId') == ['library'] and query['Limit'] == ['21']:
                assert set(query['IncludeItemTypes'][0].split(',')) == {'Movie', 'Series', 'Video', 'MusicVideo', 'Trailer'}
            if query['Limit'] == ['10']:
                assert 'ParentId' not in query
                assert query['StartIndex'] == ['0'] and query['Recursive'] == ['true']
                assert query['SortBy'] == ['DateCreated'] and query['SortOrder'] == ['Descending']
                self.respond({'Items': [dict(ITEM, Id=f'featured-{i}') for i in range(9)] + [SERIES]}); return
            if query['Limit'] == ['20']:
                assert query['ParentId'] == ['library']
                assert query['StartIndex'] == ['0'] and query['Recursive'] == ['true']
                assert query['SortBy'] == ['DateCreated'] and query['SortOrder'] == ['Descending']
                self.respond({'Items': [dict(ITEM, Id=f'movie-{i}', DateCreated=f'2026-11-18T01:{59-i:02d}:00.0000000Z') for i in range(19)] + [SERIES]}); return
            if query['Limit'] == ['21']:
                assert query['Recursive'] == ['true']
                if query['ParentId'] == ['library']:
                    assert query['StartIndex'] == ['21']
                    self.respond({'Items': [ITEM, SERIES]}); return
                assert query['ParentId'] == ['series'] and query['StartIndex'] == ['0']
                assert query['IncludeItemTypes'] == ['Episode']
                self.respond({'Items': [EPISODE]}); return
            assert query['StartIndex'] == ['100']
            self.respond({'Items': [ITEM, {'Id': 'book', 'Name': 'Book', 'Type': 'Book'}]}); return
        if path.path == '/proxy/emby/Users/user/Items/movie':
            self.respond(ITEM); return
        if path.path == '/proxy/emby/Items':
            query = parse_qs(path.query)
            assert query['Ids'] == ['series'] and query['Limit'] == ['1']
            fields = set(query['Fields'][0].split(','))
            assert {'AirDays', 'Studios', 'SeasonCount'} <= fields
            DETAIL_REQUESTS.append((path.path, query))
            self.respond({'Items': [SERIES_DETAIL]}); return
        if path.path == '/proxy/emby/Users/user/Items/series':
            # The user-item endpoint returns one BaseItemDto without a Fields selector.
            assert not path.query
            DETAIL_REQUESTS.append((path.path, {}))
            self.respond(SERIES_DETAIL); return
        if path.path == '/proxy/emby/Shows/series/Episodes':
            query = parse_qs(path.query)
            assert query['UserId'] == ['user'] and query['EnableUserData'] == ['true']
            assert 'MediaStreams' in query['Fields'][0]
            next_season = dict(EPISODE, Id='next-season', ParentIndexNumber=2, IndexNumber=1,
                               UserData={'Played': True})
            next_season.pop('Name')
            next_season.pop('SeriesId')
            first_season = dict(EPISODE, ParentIndexNumber=1, IndexNumber=2, Overview='Episode synopsis',
                                ImageTags={'Thumb': 'episode-thumb'}, UserData={'Played': False, 'PlaybackPositionTicks': 300000000},
                                MediaStreams=[{'Type': 'Video', 'Width': 3840, 'Height': 2160, 'VideoRangeType': 'DOVI'},
                                              {'Type': 'Audio', 'DisplayTitle': 'Dolby Atmos'}])
            if query['StartIndex'] == ['0']:
                self.respond({'Items': [next_season], 'TotalRecordCount': 2}); return
            assert query['StartIndex'] == ['1']
            self.respond({'Items': [first_season], 'TotalRecordCount': 2}); return
        if path.path == '/proxy/emby/Items/series/Similar':
            self.respond({'Items': [SERIES, ITEM, EPISODE, ITEM]}); return
        if path.path == '/proxy/emby/Users/user/Items/episode':
            self.respond(dict(EPISODE, UserData=EPISODE_USER_DATA)); return
        if path.path == '/proxy/emby/Events':
            self.respond({'Items': EVENTS}); return
        assert path.path == '/proxy/emby/Echo', path.path
        self.respond({'ua': self.headers.get('User-Agent'), 'token': self.headers.get('X-Emby-Token'),
                      'extra': self.headers.get('X-Test'), 'identity': self.headers.get('Authorization'),
                      'term': parse_qs(path.query).get('term', [''])[0]})

    def do_POST(self):
        if '/action-' in self.path:
            # URLSession may explicitly frame a bodyless action with Content-Length: 0.
            payload = json.loads(self.raw_body) if self.raw_body else None
            ACTION_REQUESTS.append(('POST', self.path, payload))
            self.send_response(204); self.end_headers(); return
        if self.path == '/proxy/emby/Empty':
            self.send_response(204); self.end_headers(); return
        if self.path == '/proxy/emby/Users/user/PlayedItems/episode':
            EPISODE_PLAYED_OPERATIONS.append(('POST', self.path))
            self.send_response(204); self.end_headers(); return
        payload = json.loads(self.raw_body)
        if self.path == '/proxy/emby/Items/movie/PlaybackInfo':
            assert payload['UserId'] == 'user'
            media = dict(MEDIA)
            if not payload['EnableDirectPlay']:
                media['TranscodingUrl'] = '/emby/Videos/movie/master.m3u8?StartTimeTicks=' + str(payload['StartTimeTicks'])
            else:
                assert payload['MediaSourceId'] == 'v2'
                media['DirectStreamUrl'] = '/emby/Videos/movie/stream?static=true&MediaSourceId=v2'
            self.respond({'PlaySessionId': 'server-session', 'MediaSources': [media]}); return
        if self.path == '/proxy/emby/Users/AuthenticateByName':
            assert payload == {'Username': 'alice', 'Pw': 'pw'}
            self.respond({'AccessToken': 'issued-token'}); return
        if '/Sessions/Playing' in self.path:
            EVENTS.append({'path': self.path.removeprefix('/proxy/emby/'), 'body': payload})
            self.send_response(204); self.end_headers(); return
        self.respond(payload)

    def do_DELETE(self):
        if '/action-' in self.path:
            ACTION_REQUESTS.append(('DELETE', self.path, None))
            self.send_response(204); self.end_headers(); return
        if urlsplit(self.path).path == '/proxy/emby/Videos/ActiveEncodings':
            EVENTS.append({'method': 'DELETE', 'query': parse_qs(urlsplit(self.path).query)})
        elif urlsplit(self.path).path == '/proxy/emby/Users/user/PlayedItems/episode':
            EPISODE_PLAYED_OPERATIONS.append(('DELETE', self.path))
        else:
            assert urlsplit(self.path).path == '/proxy/emby/Empty' 
        self.send_response(204); self.end_headers()

    def respond(self, value):
        data = json.dumps(value).encode()
        self.send_response(200); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)

def main():
    server = FixtureServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory(prefix='vesper-emby-checks-') as temp:
            binary = str(Path(temp) / 'checks')
            subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '6', '-strict-concurrency=complete',
                            str(ROOT / 'Vesper/Infrastructure/Theme/VesperLocalization.swift'),
                            str(ROOT / 'Vesper/Infrastructure/Sources/EmbyAPIClient.swift'),
                            str(ROOT / 'Vesper/Infrastructure/Sources/Models/MediaModels.swift'),
                            str(ROOT / 'Vesper/Infrastructure/Sources/SourceIdentity.swift'),
                            str(ROOT / 'Tests/EmbyAPIClientChecks.swift'), '-o', binary], check=True)
            subprocess.run([binary, 'http://127.0.0.1:' + str(server.server_port)], check=True)
            server.require_no_handler_errors()
            # Compile the real repository and session. Extract only value contracts
            # from their iOS files; platform/keychain implementations are not tested here.
            models = """
enum AppCacheStore {
    static func scope(for source: MediaSource) -> String {
        MediaSourceCacheIdentity.scope(for: source)
    }
}
@MainActor enum AppLog {
    static var runtimeEntries: [String] = []
}
"""
            source = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackDriverModels.swift').read_text()
            models += source[source.index('public struct EngineTrack'):source.index('public struct EngineDiagnosticMetric')]
            models += source[source.index('public struct EngineExternalSubtitle'):source.index('/// Value-only state')]
            source = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
            models += source[source.index('struct TranscodedPlaybackResource'):source.index('/// The UI talks')]
            models += "\n@MainActor final class EmbyAccountStore { static let shared = EmbyAccountStore(); func client(for source: MediaSource) throws -> EmbyAPIClient { fatalError(\"Test must inject client\") } }\n"
            models += '\n@MainActor enum PlaybackCore {\n'
            models += source[source.index('    private static func trackLabel('):source.index('    private func poll(')]
            models += '}\n'
            contracts = Path(temp) / 'Models.swift'; contracts.write_text('import Foundation\n' + models)
            units = [str(ROOT / 'Vesper/Infrastructure/Theme/VesperLocalization.swift'),
                            str(ROOT / 'Vesper/Infrastructure/Sources/EmbyAPIClient.swift'), str(contracts)]
            preferences = ROOT / 'Vesper/Infrastructure/Playback/SeriesPlaybackPreferences.swift'
            (Path(temp) / 'Preferences.swift').write_text('#if canImport(CryptoKit)\n' + preferences.read_text() + '\n#endif\n')
            units.append(str(Path(temp) / 'Preferences.swift'))
            for name in [
                'Sources/Models/MediaModels.swift',
                'Sources/SourceIdentity.swift',
                'Services/TraktSourceTasks.swift',
                'Sources/Contracts/MediaSourceContracts.swift',
                'Sources/Contracts/SeriesCatalogService.swift',
                'Sources/Adapters/Emby/EmbyMediaModels.swift',
                'Sources/Adapters/Emby/EmbySkipMarkers.swift',
                'Sources/Adapters/Emby/EmbyVersionMatcher.swift',
                'Sources/EmbyIntegration.swift',
                'Playback/Models/PlaybackModels.swift',
                'Playback/EmbyPlaybackSession.swift',
            ]:
                unit = Path(temp) / Path(name).name
                unit.write_text('#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n' +
                                (ROOT / 'Vesper/Infrastructure' / name).read_text())
                units.append(str(unit))
            subprocess.run([os.environ.get('SWIFTC', 'swiftc'), '-swift-version', '6', '-strict-concurrency=complete',
                            *units, str(ROOT / 'Tests/EmbyRepositoryChecks.swift'), '-o', binary], check=True)
            subprocess.run([binary, 'http://127.0.0.1:' + str(server.server_port)], check=True)
            server.require_no_handler_errors()
        assert not any('/outside/redirect-sink' in r['path'] or 'redirect-forbidden' in r['path'] or 'api_key=untrusted-redirect' in r['path'] for r in RAW_ROUTE_REQUESTS)
        allowed = [r for r in RAW_ROUTE_REQUESTS if 'term=redirect-allowed' in r['path']]
        assert len(allowed) == 1 and allowed[0]['method'] == 'GET' and allowed[0]['headers'].get('X-Emby-Token') == 'secret +&token'
        assert len(ACTION_REQUESTS) == 15
        for kind in ['Movie', 'Series', 'Episode']:
            item = 'action-' + kind
            base = '/proxy/emby/Users/user/'
            assert ('POST', base + 'PlayedItems/' + item, None) in ACTION_REQUESTS
            assert ('DELETE', base + 'PlayedItems/' + item, None) in ACTION_REQUESTS
            assert ('POST', base + 'FavoriteItems/' + item, None) in ACTION_REQUESTS
            assert ('DELETE', base + 'FavoriteItems/' + item, None) in ACTION_REQUESTS
            assert ACTION_REQUESTS.count(('DELETE', base + 'PlayedItems/' + item, None)) == 2
            assert not any('/UserData' in path for _, path, _ in ACTION_REQUESTS)
        assert [method for method, _ in EPISODE_PLAYED_OPERATIONS] == ['POST', 'DELETE', 'DELETE']
        assert [path for path, _ in DETAIL_REQUESTS] == [
            '/proxy/emby/Users/user/Items/series', '/proxy/emby/Items'
        ]
        assert ARTWORK_REQUESTS == [
            '/proxy/emby/Items/library/Images/Primary',
            '/proxy/emby/Items/series/Images/Logo',
            '/proxy/emby/Items/episode/Images/Thumb',
            '/proxy/emby/Items/primary-only/Images/Thumb',
            '/proxy/emby/Items/primary-only/Images/Primary',
            '/proxy/emby/Items/next-season/Images/Thumb',
            '/proxy/emby/Items/next-season/Images/Primary',
            '/proxy/emby/Items/movie/Images/Primary',
            '/proxy/emby/Items/movie/Images/Primary',
            '/proxy/emby/Items/ratio-neutral/Images/Primary',
            '/proxy/emby/Items/ratio-neutral/Images',
            '/proxy/emby/Items/ratio-neutral/Images/Primary/0',
        ], ARTWORK_REQUESTS
        print('EMBY_HTTP_CONTRACTS api=passed repository_session=passed actions=15 detail_routes=2 artwork_requests=12 handler_errors=0')
    finally:
        server.shutdown()
        server.server_close()


if __name__ == '__main__':
    main()
