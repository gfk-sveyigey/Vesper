"""Keep the Emby loopback fixture compatible with bodyless URLSession actions."""
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
import json
import threading
import unittest
from unittest.mock import patch
from urllib.parse import urlencode

import run_emby_checks


class EmbyHTTPFixtureTests(unittest.TestCase):
    def test_action_post_body_framing(self):
        target = '/proxy/emby/Users/user/PlayedItems/action-Movie'
        value = {'Played': True}
        body = json.dumps(value).encode()
        cases = [(None, b'', None), ('0', b'', None), (str(len(body)), body, value)]
        with patch.object(run_emby_checks, 'ACTION_REQUESTS', []) as requests:
            with ThreadingHTTPServer(('127.0.0.1', 0), run_emby_checks.Handler) as server:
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
                finally:
                    server.shutdown()
                    worker.join(timeout=5)
                    self.assertFalse(worker.is_alive())

    def test_series_detail_routes(self):
        user_path = '/proxy/emby/Users/user/Items/series'
        fields = 'AirDays,Studios,SeasonCount'
        guest_path = '/proxy/emby/Items?' + urlencode({'Ids': 'series', 'Limit': '1', 'Fields': fields})
        with patch.object(run_emby_checks, 'DETAIL_REQUESTS', []) as requests:
            with ThreadingHTTPServer(('127.0.0.1', 0), run_emby_checks.Handler) as server:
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
                finally:
                    server.shutdown()
                    worker.join(timeout=5)
                    self.assertFalse(worker.is_alive())
