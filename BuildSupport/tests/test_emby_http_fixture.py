"""Exercise Emby fixture request and response contracts over loopback HTTP."""
from http.client import HTTPConnection
import json
import threading
import unittest
from unittest.mock import patch
from urllib.parse import urlencode

import run_emby_checks


class EmbyHTTPFixtureTests(unittest.TestCase):
    def test_raw_ledger_records_delete_before_action_filter(self):
        self.check_raw_ledger('DELETE', '/proxy/emby/Users/user/PlayedItems/action-Movie', b'', 204)

    def test_raw_ledger_records_get_and_post_body(self):
        self.check_raw_ledger('GET', '/proxy/emby/Echo?term=raw', b'', 200)
        self.check_raw_ledger('POST', '/proxy/emby/Users/user/PlayedItems/action-Movie', b'{"Played": true}', 204)

    def test_raw_ledger_records_unsupported_methods(self):
        for method in ['HEAD', 'PUT', 'PATCH', 'OPTIONS']:
            with self.subTest(method=method):
                self.check_raw_ledger(method, '/outside/redirect-sink?token=synthetic', b'raw', 501)

    def test_raw_ledger_records_redirect_location(self):
        self.check_raw_ledger('GET', '/proxy/emby/Redirect/prefix', b'', 302, '/outside/redirect-sink')

    def check_raw_ledger(self, method, target, body, status, location=None):
        headers = {'X-Emby-Token': 'synthetic-token', 'X-Proxy-Sentinel': 'synthetic-proxy'}
        with patch.object(run_emby_checks, 'RAW_ROUTE_REQUESTS', []) as ledger:
            with patch.object(run_emby_checks, 'ACTION_REQUESTS', []) as actions:
                with run_emby_checks.FixtureServer(('127.0.0.1', 0), run_emby_checks.Handler) as server:
                    worker = threading.Thread(target=server.serve_forever, daemon=True)
                    worker.start()
                    try:
                        connection = HTTPConnection('127.0.0.1', server.server_port, timeout=5)
                        try:
                            connection.request(method, target, body=body, headers=headers)
                            response = connection.getresponse()
                            self.assertEqual(response.status, status)
                            response.read()
                        finally:
                            connection.close()
                        server.require_no_handler_errors()
                        self.assertEqual(len(ledger), 1)
                        raw = ledger[0]
                        self.assertEqual((raw['method'], raw['path'], raw['body']), (method, target, body))
                        self.assertEqual((raw['status'], raw['location']), (status, location))
                        self.assertTrue(raw['id'])
                        for key, value in headers.items():
                            self.assertEqual(raw['headers'][key], value)
                        if method == 'DELETE':
                            self.assertEqual(actions, [('DELETE', target, None)])
                    finally:
                        server.shutdown()
                        worker.join(timeout=5)
                        self.assertFalse(worker.is_alive())

    def test_action_post_body_framing(self):
        target = '/proxy/emby/Users/user/PlayedItems/action-Movie'
        value = {'Played': True}
        body = json.dumps(value).encode()
        cases = [(None, b'', None), ('0', b'', None), (str(len(body)), body, value)]
        with patch.object(run_emby_checks, 'ACTION_REQUESTS', []) as requests:
            with run_emby_checks.FixtureServer(('127.0.0.1', 0), run_emby_checks.Handler) as server:
                worker = threading.Thread(target=server.serve_forever, daemon=True)
                worker.start()
                try:
                    for length, payload, expected in cases:
                        with self.subTest(content_length=length):
                            connection = HTTPConnection('127.0.0.1', server.server_port, timeout=5)
                            try:
                                connection.putrequest('POST', target)
                                if length is not None:
                                    connection.putheader('Content-Length', length)
                                connection.endheaders(payload)
                                response = connection.getresponse()
                                self.assertEqual(response.status, 204)
                                self.assertEqual(response.read(), b'')
                            finally:
                                connection.close()
                            self.assertEqual(requests[-1], ('POST', target, expected))
                    self.assertEqual(len(requests), len(cases))
                    server.require_no_handler_errors()
                finally:
                    server.shutdown()
                    worker.join(timeout=5)
                    self.assertFalse(worker.is_alive())

    def test_series_detail_routes(self):
        user_path = '/proxy/emby/Users/user/Items/series'
        fields = 'AirDays,Studios,SeasonCount'
        guest_path = '/proxy/emby/Items?' + urlencode({'Ids': 'series', 'Limit': '1', 'Fields': fields})
        with patch.object(run_emby_checks, 'DETAIL_REQUESTS', []) as requests:
            with run_emby_checks.FixtureServer(('127.0.0.1', 0), run_emby_checks.Handler) as server:
                worker = threading.Thread(target=server.serve_forever, daemon=True)
                worker.start()
                try:
                    for target, list_response in [(user_path, False), (guest_path, True)]:
                        with self.subTest(path=target):
                            connection = HTTPConnection('127.0.0.1', server.server_port, timeout=5)
                            try:
                                connection.request('GET', target)
                                response = connection.getresponse()
                                self.assertEqual(response.status, 200)
                                value = json.loads(response.read())
                            finally:
                                connection.close()
                            item = value['Items'][0] if list_response else value
                            self.assertEqual(item['AirDays'], ['Monday'])
                            self.assertEqual(item['Studios'], [{'Name': 'Example Network'}])
                            self.assertEqual(item['SeasonCount'], 2)
                    self.assertEqual(requests, [(user_path, {}), ('/proxy/emby/Items',
                                     {'Ids': ['series'], 'Limit': ['1'], 'Fields': [fields]})])
                    server.require_no_handler_errors()
                finally:
                    server.shutdown()
                    worker.join(timeout=5)
                    self.assertFalse(worker.is_alive())

    def test_artwork_default_and_indexed_routes(self):
        prefix = '/proxy/emby/Items/'
        cases = [
            ('episode/Images/Thumb?tag=episode-thumb', 200, 'episode-thumb'),
            ('episode/Images/Thumb/0', 200, 'episode-thumb'),
            ('episode/Images/Primary', 200, 'episode-primary'),
            ('primary-only/Images/Thumb', 404, None),
            ('primary-only/Images/Primary', 200, 'episode-primary-only'),
            ('next-season/Images/Thumb', 404, None),
            ('next-season/Images/Primary', 404, None),
            ('ratio-neutral/Images/Primary', 404, None),
            ('ratio-neutral/Images/Primary/0', 200, 'ratio-neutral-portrait'),
        ]
        headers = {'User-Agent': 'CustomVesper/2.0', 'Accept': 'image/*,*/*;q=0.8',
                   'Authorization': 'Emby UserId="user"', 'X-Emby-Token': 'secret'}
        with patch.object(run_emby_checks, 'ARTWORK_REQUESTS', []) as requests:
            with run_emby_checks.FixtureServer(('127.0.0.1', 0), run_emby_checks.Handler) as server:
                worker = threading.Thread(target=server.serve_forever, daemon=True)
                worker.start()
                try:
                    for path, status, marker in cases:
                        with self.subTest(path=path):
                            connection = HTTPConnection('127.0.0.1', server.server_port, timeout=5)
                            try:
                                connection.request('GET', prefix + path, headers=headers)
                                response = connection.getresponse()
                                self.assertEqual(response.status, status)
                                body = response.read()
                            finally:
                                connection.close()
                            if marker is None:
                                self.assertEqual(body, b'')
                            else:
                                self.assertEqual(json.loads(body), {'image': marker})
                    self.assertEqual(requests, [prefix + path.split('?')[0] for path, _, _ in cases])
                    server.require_no_handler_errors()
                finally:
                    server.shutdown()
                    worker.join(timeout=5)
                    self.assertFalse(worker.is_alive())
