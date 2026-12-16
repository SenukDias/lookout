"""In-process connection checks. No HTTP server or DNS lookup needed."""
import unittest
import mock, mock_spool


class Connection(unittest.TestCase):
    def setUp(self):
        mock.configure([])

    def request(self, action='status', **fields):
        op = 'adguard_connection'
        clean, why = mock_spool.validate(op, dict(fields, action=action))
        if why: return {'error': why}
        return mock.write(op, clean)[1]

    def connect(self, url='http://localhost:3000/', user='admin', password='secret'):
        return self.request('connect', url=url, user=user, password=password)

    def blocked(self):
        self.assertNotIn('adguard', mock.adstate())
        self.assertEqual(mock.write('adguard_install', {})[0], 400)

    def test_link(self):
        self.assertEqual(self.request()['state'], 'absent')
        before = mock.adstate()
        linked = self.connect(user='', password='')
        self.assertEqual(linked['state'], 'connected')
        self.blocked()
        self.assertEqual(self.connect('https://dns.lan', password='wrong'), {'error': 'adguard_auth'})
        self.assertEqual(self.connect('https://untrusted.lan'), {'error': 'adguard_tls'})
        self.assertEqual(self.request(), linked)
        self.assertEqual(self.connect('https://offline.lan')['state'], 'connected')
        self.assertEqual(self.request()['state'], 'unavailable')
        self.blocked()
        new = self.connect('https://192.168.1.5:8443')
        self.assertEqual(new['url'], 'https://192.168.1.5:8443')
        self.assertNotIn('secret', repr((new, mock.OPT)))
        self.assertEqual(self.request('disconnect')['state'], 'absent')
        self.assertEqual(mock.adstate()['adguard'], before['adguard'])

    def test_recovery(self):
        mock.configure(['--adguard-interrupted'])
        self.assertEqual(self.request(), {'ok': True, 'state': 'interrupted', 'retry': True})
        self.assertEqual(self.connect('https://expired.lan')['state'], 'connected')
        self.assertEqual(self.request()['reason'], 'adguard_auth')
        for error in ['adguard_auth', 'adguard_auth', 'adguard_wait']:
            self.assertEqual(self.connect(password='wrong'), {'error': error})
        self.assertEqual(self.connect(), {'error': 'adguard_wait'})

    def test_modes(self):
        mock.configure(['--adguard'])
        self.assertEqual(self.request()['state'], 'detected')
        self.blocked()
        self.assertEqual(self.connect()['state'], 'connected')
        self.assertEqual(self.request('disconnect')['state'], 'detected')
        for flag, state in [('--adguard-mine', 'managed'), ('--ap', 'unsupported')]:
            mock.configure([flag])
            self.assertEqual(self.request()['state'], state)
            self.assertEqual(self.connect(), {'error': 'adguard_unsupported'})

    def test_validation(self):
        invalid = {'error': 'adguard_invalid'}
        for url in ['http://localhost', 'http://192.168.1.1:80', 'https://8.8.8.8', 'https://dns.lan:65536',
                    'https://dns.lan/path', 'https://dns.lan?', 'https://dns.lan#', 'https://u:p@dns.lan']:
            self.assertEqual(self.connect(url), invalid, url)
        for user, password in [('', 'p'), ('u', ''), ('u:', 'p'), ('é'*65, 'p'), ('u', 'é'*257), ('u', 'p\n')]:
            self.assertEqual(self.connect(user=user, password=password), invalid)
        self.assertEqual(self.request('connect', url='https://dns.lan'), invalid)
        self.assertEqual(self.connect('https://dns.lan', '', ''), invalid)
        self.assertEqual(self.request()['state'], 'absent')


if __name__ == '__main__':
    unittest.main()
