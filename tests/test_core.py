"""Offline tests: MySQL client (against a fake server), XML editing and guard logic.
Run: python -m unittest discover -s tests -v
"""
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import types
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'addon', 'service.sharedlibrary', 'resources', 'lib'))

# Minimal Kodi stubs so modules that import xbmc* can be loaded.
for name in ('xbmc', 'xbmcaddon', 'xbmcgui', 'xbmcvfs'):
    sys.modules.setdefault(name, types.ModuleType(name))
sys.modules['xbmc'].LOGINFO = 1
sys.modules['xbmc'].LOGWARNING = 2
sys.modules['xbmc'].LOGERROR = 3
class _Monitor(object):
    aborting = False      # set by a test: Kodi stopping the service (closing, or updating the add-on)

    def abortRequested(self):
        return _Monitor.aborting

    def waitForAbort(self, timeout=0):
        return _Monitor.aborting


sys.modules['xbmc'].Monitor = _Monitor
sys.modules['xbmcvfs'].translatePath = lambda p: p


class _Addon(object):
    def getAddonInfo(self, key):
        return {'id': 'service.sharedlibrary', 'version': '0', 'profile': tempfile.mkdtemp()}.get(key, '')

    def getSetting(self, key):
        return ''


sys.modules['xbmcaddon'].Addon = _Addon

from sharedlib import mysql, server, xmlfiles  # noqa: E402
from sharedlib.discovery import candidate_dirs  # noqa: E402


# ---------------------------------------------------------------- fake server
def _lenenc(b):
    if len(b) < 251:
        return bytes([len(b)]) + b
    return b'\xfc' + struct.pack('<H', len(b)) + b


class FakeMySQL(threading.Thread):
    SALT = b'abcdefgh' + b'ijklmnopqrst'

    def __init__(self, password, auth_switch=False):
        threading.Thread.__init__(self, daemon=True)
        self.password = password
        self.auth_switch = auth_switch
        self.sock = socket.socket()
        self.sock.bind(('127.0.0.1', 0))
        self.sock.listen(1)
        self.port = self.sock.getsockname()[1]
        self.queries = []

    def send(self, conn, seq, payload):
        conn.sendall(struct.pack('<I', len(payload))[:3] + bytes([seq]) + payload)

    def recv(self, conn):
        hdr = b''
        while len(hdr) < 4:
            hdr += conn.recv(4 - len(hdr))
        n = hdr[0] | hdr[1] << 8 | hdr[2] << 16
        data = b''
        while len(data) < n:
            data += conn.recv(n - len(data))
        return hdr[3], data

    def ok(self, conn, seq, status=2):
        self.send(conn, seq, b'\x00\x00\x00' + struct.pack('<HH', status, 0))

    def resultset(self, conn, seq, cols, rows, more=False):
        self.send(conn, seq, bytes([len(cols)])); seq += 1
        for c in cols:
            self.send(conn, seq, _lenenc(b'def') + _lenenc(b'') * 3 + _lenenc(c.encode()) + _lenenc(c.encode()) +
                      b'\x0c\x21\x00\x00\x00\x00\x00\xfd\x00\x00\x00\x00\x00'); seq += 1
        self.send(conn, seq, b'\xfe\x00\x00\x02\x00'); seq += 1
        for r in rows:
            self.send(conn, seq, b''.join(b'\xfb' if v is None else _lenenc(v.encode()) for v in r)); seq += 1
        status = 0x0002 | (0x0008 if more else 0)
        self.send(conn, seq, b'\xfe\x00\x00' + struct.pack('<H', status)); seq += 1
        return seq

    def run(self):
        conn, _ = self.sock.accept()
        caps = 0x0200 | 0x8000 | 0x80000
        hs = (b'\x0a' + b'10.11.0-MariaDB-fake\x00' + struct.pack('<I', 7) + self.SALT[:8] + b'\x00' +
              struct.pack('<H', caps & 0xffff) + b'\x2d' + struct.pack('<H', 2) + struct.pack('<H', caps >> 16) +
              bytes([21]) + b'\x00' * 10 + self.SALT[8:] + b'\x00' + b'mysql_native_password\x00')
        self.send(conn, 0, hs)
        seq, resp = self.recv(conn)
        pos = 32
        end = resp.index(b'\x00', pos)
        user = resp[pos:end].decode()
        pos = end + 1
        alen = resp[pos]
        auth = resp[pos + 1:pos + 1 + alen]
        salt = self.SALT
        if self.auth_switch:
            salt = b'ZYXWVUTSRQPONMLKJIHG'
            self.send(conn, seq + 1, b'\xfe' + b'mysql_native_password\x00' + salt + b'\x00')
            seq, auth = self.recv(conn)
        if user != 'kodi' or auth != mysql.scramble_native(self.password, salt):
            self.send(conn, seq + 1, b'\xff' + struct.pack('<H', 1045) + b'#28000' + b'Access denied')
            conn.close()
            return
        self.ok(conn, seq + 1)
        while True:
            try:
                seq, pkt = self.recv(conn)
            except Exception:
                return
            if pkt[:1] == b'\x01':
                conn.close()
                return
            q = pkt[1:].decode()
            self.queries.append(q)
            if q.startswith('SELECT'):
                self.resultset(conn, 1, ['a', 'b'], [['1', None], ['x' * 300, "it's"]])
            elif q.startswith('CALL'):
                s = self.resultset(conn, 1, ['r'], [['ok']], more=True)
                self.ok(conn, s)
            elif q.startswith('FAIL'):
                self.send(conn, 1, b'\xff' + struct.pack('<H', 1644) + b'#45000' + b'mass delete blocked')
            else:
                self.ok(conn, 1)


class MySQLClientTests(unittest.TestCase):
    def _connect(self, **kw):
        srv = FakeMySQL('s3cret', **kw)
        srv.start()
        return srv, mysql.Connection('127.0.0.1', srv.port, 'kodi', 's3cret', timeout=3)

    def test_select_and_types(self):
        srv, c = self._connect()
        with c:
            rows = c.query('SELECT a, b')
        self.assertEqual(rows[0], {'a': '1', 'b': None})
        self.assertEqual(rows[1]['a'], 'x' * 300)       # length > 250 uses 0xfc length prefix
        self.assertEqual(rows[1]['b'], "it's")

    def test_call_multi_results(self):
        srv, c = self._connect()
        with c:
            self.assertEqual(c.query('CALL p()'), [{'r': 'ok'}])
            self.assertEqual(c.query('DO 1'), [])        # connection still in sync afterwards

    def test_error(self):
        srv, c = self._connect()
        with c:
            with self.assertRaises(mysql.MySQLError) as ctx:
                c.query('FAIL')
            self.assertEqual(ctx.exception.code, 1644)
            self.assertEqual(ctx.exception.sqlstate, '45000')
            self.assertEqual(c.query('DO 1'), [])

    def test_auth_switch(self):
        srv, c = self._connect(auth_switch=True)
        with c:
            self.assertEqual(len(c.query('SELECT 1')), 2)

    def test_wrong_password(self):
        srv = FakeMySQL('other')
        srv.start()
        with self.assertRaises(mysql.MySQLError) as ctx:
            mysql.Connection('127.0.0.1', srv.port, 'kodi', 's3cret', timeout=3)
        self.assertEqual(ctx.exception.code, 1045)

    def test_escape(self):
        self.assertEqual(mysql.format_query('a=%s b=%s c=%s', ("O'Brien\\", None, 5)),
                         "a='O\\'Brien\\\\' b=NULL c=5")
        self.assertEqual(mysql.format_query("LIKE 'x%%'", ()), "LIKE 'x%'")


# ---------------------------------------------------------------- xml files
class XmlTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.adv = os.path.join(self.dir, 'advancedsettings.xml')
        self.src = os.path.join(self.dir, 'sources.xml')

    def test_apply_keeps_other_settings_and_backs_up(self):
        with open(self.adv, 'w') as f:
            f.write('<advancedsettings><cache><memorysize>1</memorysize></cache>'
                    '<videolibrary><hideemptyseries>true</hideemptyseries></videolibrary></advancedsettings>')
        backup = xmlfiles.apply_videodatabase(self.adv, '192.168.1.10', 3306, 'kodi', 'p&w<d')
        self.assertTrue(os.path.exists(backup))
        vdb = xmlfiles.read_videodatabase(self.adv)
        self.assertEqual(vdb['host'], '192.168.1.10')
        self.assertEqual(vdb['pass'], 'p&w<d')
        text = open(self.adv).read()
        self.assertIn('<memorysize>1</memorysize>', text)
        self.assertIn('<hideemptyseries>true</hideemptyseries>', text)
        self.assertIn('<cleanonupdate>false</cleanonupdate>', text)
        xmlfiles.remove_videodatabase(self.adv)
        self.assertIsNone(xmlfiles.read_videodatabase(self.adv))
        self.assertIn('<memorysize>1</memorysize>', open(self.adv).read())

    def test_broken_file_is_never_touched(self):
        with open(self.adv, 'w') as f:
            f.write('<advancedsettings><oops></advancedsettings>')
        with self.assertRaises(xmlfiles.XmlFileError):
            xmlfiles.apply_videodatabase(self.adv, 'h', 1, 'u', 'p')
        self.assertEqual(open(self.adv).read(), '<advancedsettings><oops></advancedsettings>')

    def test_backup_works_where_chmod_is_refused(self):
        # Android app storage: copying data works, copying times/permissions raises PermissionError.
        import shutil
        with open(self.adv, 'w') as f:
            f.write('<advancedsettings><loglevel>1</loglevel></advancedsettings>')
        orig_copystat, orig_copymode = shutil.copystat, shutil.copymode

        def refuse(*a, **k):
            raise PermissionError(13, 'Permission denied')
        shutil.copystat = shutil.copymode = refuse
        try:
            backup = xmlfiles.apply_videodatabase(self.adv, 'h', 3306, 'u', 'p')
        finally:
            shutil.copystat, shutil.copymode = orig_copystat, orig_copymode
        with open(backup) as f:
            self.assertIn('<loglevel>1</loglevel>', f.read())
        self.assertEqual(xmlfiles.read_videodatabase(self.adv)['host'], 'h')

    def test_new_file(self):
        xmlfiles.apply_videodatabase(self.adv, 'h', 3306, 'u', 'p')
        self.assertEqual(xmlfiles.read_videodatabase(self.adv)['type'], 'mysql')

    def test_sources_only_added(self):
        with open(self.src, 'w') as f:
            f.write('<sources><video><default pathversion="1"/><source><name>Movies</name>'
                    '<path pathversion="1">nfs://PC/Media/Movies/</path></source></video></sources>')
        n, _ = xmlfiles.add_video_sources(self.src, [{'name': 'Movies', 'path': 'nfs://pc/Media/Movies'},
                                                     {'name': 'Movies', 'path': 'nfs://pc/Media/TV/'}])
        self.assertEqual(n, 1)
        got = xmlfiles.read_video_sources(self.src)
        self.assertEqual([s['path'] for s in got], ['nfs://PC/Media/Movies/', 'nfs://pc/Media/TV/'])
        self.assertEqual(got[1]['name'], 'Movies (2)')


# ---------------------------------------------------------------- logic
class FakeConn(object):
    def __init__(self, triggers=None, dbs=('MyVideos121', 'MyVideos131'), history=False):
        self.sql = []
        self.triggers = triggers or {}
        self.dbs = dbs
        self.history = history

    def query(self, sql, params=None):
        sql = mysql.format_query(sql, params)
        self.sql.append(sql)
        if sql.startswith('SHOW TABLES'):
            return [{'t': t} for t in ('movie', 'episode', 'files', 'tvshow', 'path')]
        if 'information_schema.TRIGGERS' in sql:
            return [{'TRIGGER_NAME': k, 'ACTION_STATEMENT': v} for k, v in self.triggers.items()]
        if 'information_schema.ROUTINES' in sql and 'log_activity' in sql:
            return [{'n': '1' if self.history else '0'}]
        if 'information_schema.ROUTINES' in sql and 'log_watched' in sql:
            return [{'n': '1' if self.history == 'details' else '0'}]
        if sql.startswith('SHOW DATABASES'):
            return [{'d': d} for d in self.dbs]
        return []

    def scalar(self, sql, params=None):
        rows = self.query(sql, params)
        return list(rows[0].values())[0] if rows else None


class LogicTests(unittest.TestCase):
    def test_guard_triggers_created_once(self):
        c = FakeConn()
        guarded = server.ensure_guard(c, 'MyVideos131')
        self.assertEqual(guarded, ['episode', 'files', 'movie', 'tvshow'])  # musicvideo table absent
        creates = [s for s in c.sql if s.startswith('CREATE TRIGGER')]
        self.assertEqual(len(creates), 4)
        self.assertIn("BEFORE DELETE ON `MyVideos131`.`movie`", creates[2])
        self.assertIn("kodi_shared.guard_check('MyVideos131', 'movie', OLD.idMovie", creates[2])
        current = {'ksl_guard_movie': 'CALL ... ksl-guard-v2 ...', 'ksl_guard_episode': 'CALL ... ksl-guard-v1 ...'}
        c2 = FakeConn(current)
        server.ensure_guard(c2, 'MyVideos131')
        self.assertFalse(any('ksl_guard_movie' in s for s in c2.sql if s.startswith(('CREATE', 'DROP'))))
        self.assertTrue(any(s.startswith('DROP TRIGGER') and 'ksl_guard_episode' in s for s in c2.sql))

    def test_history_triggers_only_with_procedure(self):
        # Without kodi_shared.log_activity on the server, no history trigger may be created
        # (it would make Kodi's own inserts fail).
        c = FakeConn(history=False)
        server.ensure_guard(c, 'myvideos131')
        self.assertFalse(any('ksl_log_' in s for s in c.sql if s.startswith('CREATE')))
        c = FakeConn(history=True)
        server.ensure_guard(c, 'myvideos131')
        creates = {s.split('`.`')[1].split('`')[0]: s for s in c.sql if s.startswith('CREATE TRIGGER')}
        self.assertIn('ksl_log_movie_add', creates)
        self.assertIn('AFTER INSERT ON `myvideos131`.`movie`', creates['ksl_log_movie_add'])
        self.assertIn('AFTER UPDATE ON `myvideos131`.`files`', creates['ksl_log_watched'])
        self.assertIn("IF IFNULL(NEW.playCount, 0) <> IFNULL(OLD.playCount, 0) THEN", creates['ksl_log_watched'])
        self.assertTrue(creates['ksl_log_watched'].rstrip().endswith('END IF; END'))
        self.assertIn("ksl-log-v2", creates['ksl_log_episode_add'])
        # Kodi inserts an empty row and then fills it in: the addition is logged when the title arrives.
        named = creates['ksl_log_movie_named']
        self.assertIn('AFTER UPDATE ON `myvideos131`.`movie`', named)
        self.assertIn("IF NOT (IFNULL(OLD.c00, '') <> '') AND (IFNULL(NEW.c00, '') <> '') THEN CALL kodi_shared.log_activity('added'", named)
        self.assertIn("IF IFNULL(NEW.c00, '') <> '' THEN", creates['ksl_log_movie_add'])
        self.assertIn('AFTER UPDATE ON `myvideos131`.`tvshow`', creates['ksl_log_tvshow_named'])
        self.assertIn("IF NOT ((IFNULL(OLD.c00, '') <> '' OR IFNULL(OLD.c13, '') <> ''))", creates['ksl_log_episode_named'])
        # TVs with the v1 triggers replace them.
        c = FakeConn({'ksl_log_movie_add': "BEGIN SET @ksl_version = 'ksl-log-v1'; CALL ... END"}, history=True)
        server.ensure_guard(c, 'myvideos131')
        self.assertTrue(any(q.startswith('DROP TRIGGER') and 'ksl_log_movie_add' in q for q in c.sql))
        self.assertIn("ksl-guard-v2", creates['ksl_guard_episode'])
        self.assertIn("(SELECT NULLIF(s.c00, '') FROM tvshow s WHERE s.idShow = OLD.idShow)", creates['ksl_guard_episode'])

    def test_watched_trigger_records_genre_and_runtime(self):
        # PC setup without log_watched: the old trigger (log_activity), unchanged.
        c = FakeConn(history=True)
        server.ensure_guard(c, 'myvideos131')
        creates = {s.split('`.`')[1].split('`')[0]: s for s in c.sql if s.startswith('CREATE TRIGGER')}
        self.assertNotIn('kodi_shared.log_watched', creates['ksl_log_watched'])
        # With it: genre and running time of the movie or of the episode's show, recorded when watched.
        c = FakeConn(history='details')
        server.ensure_guard(c, 'myvideos131')
        creates = {s.split('`.`')[1].split('`')[0]: s for s in c.sql if s.startswith('CREATE TRIGGER')}
        t = creates['ksl_log_watched']
        self.assertIn("CALL kodi_shared.log_watched(IF(IFNULL(NEW.playCount, 0) > 0, 'watched', 'unwatched')", t)
        self.assertIn("(SELECT m.c14 FROM movie m WHERE m.idFile = NEW.idFile LIMIT 1), (SELECT m.c11 FROM movie m", t)
        self.assertIn("(SELECT s.c08 FROM episode e JOIN tvshow s ON s.idShow = e.idShow WHERE e.idFile = NEW.idFile LIMIT 1)", t)
        self.assertTrue(t.rstrip().endswith('END IF; END IF; END'))
        self.assertEqual(t.count('BEGIN'), 1)
        # Its marker keeps TVs on an older add-on (which look for ksl-log-v2) from replacing it, and the new
        # add-on replaces the old trigger once the PC has log_watched.
        self.assertIn("'ksl-log-v2 ksl-log-v3'", t)
        old = "BEGIN SET @ksl_version = 'ksl-log-v2'; IF ... log_activity ... END"
        c = FakeConn({'ksl_log_watched': old}, history='details')
        server.ensure_guard(c, 'myvideos131')
        self.assertTrue(any(q.startswith('DROP TRIGGER') and 'ksl_log_watched' in q for q in c.sql))
        c = FakeConn({'ksl_log_watched': t.split(' FOR EACH ROW ', 1)[1]}, history='details')
        server.ensure_guard(c, 'myvideos131')
        self.assertFalse(any('ksl_log_watched' in q for q in c.sql if q.startswith(('DROP', 'CREATE'))))

    def test_history_query(self):
        c = FakeConn()
        server.history(c, 'watched', 50, "Rea'cher%")
        sql = c.sql[-1]
        self.assertIn("kind IN ('watched', 'unwatched')", sql)
        self.assertIn("LIKE '%Rea\\'cher%'", sql)
        self.assertIn("DATE_FORMAT(ts, '%Y-%m-%d %H:%i')", sql)
        self.assertTrue(sql.endswith('LIMIT 50'))
        self.assertEqual(server.clean_info('ksl-guard-v1'), '(no title recorded)')
        self.assertEqual(server.clean_info('ksl-guard-v2 | The Bear S01E08 - x'), 'The Bear S01E08 - x')

    def test_video_db_name(self):
        c = FakeConn()
        self.assertEqual(server.video_db_name(c, 21, {21: 131}), 'MyVideos131')
        self.assertIsNone(server.video_db_name(c, 22, {22: 140}))
        self.assertEqual(server.video_db_name(c, 23, {}), 'MyVideos131')
        # MariaDB on Windows (lower_case_table_names=1) lists Kodi's databases in lower case.
        lower = FakeConn(dbs=('myvideos121', 'myvideos131', 'kodi_shared'))
        self.assertEqual(server.video_db_name(lower, 21, {21: 131}), 'myvideos131')
        self.assertEqual(server.video_db_name(lower, 23, {}), 'myvideos131')
        self.assertIsNone(server.video_db_name(FakeConn(dbs=()), 21, {21: 131}))

    def test_versions(self):
        others = [{'name': 'Bedroom', 'kodi_version': '22.0', 'kodi_major': '22'},
                  {'name': 'Kitchen', 'kodi_version': '21.1', 'kodi_major': '21'}]
        blocking, info = server.version_problems('21.2', 21, others)
        self.assertEqual(len(blocking), 1)
        self.assertIn('Update this TV', blocking[0])
        self.assertEqual(len(info), 1)

    def test_compare_sources(self):
        mine = [{'path': 'nfs://PC/Media/Movies/'}, {'path': 'nfs://pc/Kids/'}]
        canon = [{'path': 'nfs://pc/Media/Movies'}, {'path': 'nfs://pc/Media/TV/'}]
        missing, extra = server.compare_sources(mine, canon)
        self.assertEqual([s['path'] for s in missing], ['nfs://pc/Media/TV/'])
        self.assertEqual([s['path'] for s in extra], ['nfs://pc/Kids/'])

    def test_task_lease_is_atomic(self):
        c = FakeConn()
        c.affected_rows = 1
        self.assertTrue(server.try_acquire(c, 'scan', 'dev1', 'Living room', 360))
        sql = c.sql[-1]
        # Lease and "is it due" must be decided in the same UPDATE, or two TVs could both start.
        self.assertTrue(sql.startswith('UPDATE kodi_shared.tasks SET lease_owner'))
        self.assertIn("WHERE task = 'scan' AND (lease_until IS NULL OR lease_until < NOW() OR lease_owner IN "
                      "(SELECT c.device_id FROM kodi_shared.clients c WHERE c.last_seen < NOW() - INTERVAL 12 MINUTE))", sql)
        self.assertIn('last_finished < NOW() - INTERVAL 360 MINUTE', sql)
        c.affected_rows = 0                     # another TV got it first / not due yet
        self.assertFalse(server.try_acquire(c, 'scan', 'dev2', 'Bedroom', 360))
        server.finish(c, 'scan', 'dev1', 'ok')
        self.assertIn("lease_owner = 'dev1'", c.sql[-1])  # only the owner can finish
        server.record_external(c, 'clean', 'Bedroom', 'by hand')
        self.assertIn('lease_until IS NULL OR lease_until < NOW()', c.sql[-1])  # never overrides a live lease
        server.task_status_ago(c)
        self.assertIn('AS interrupted', c.sql[-1])
        self.assertIn('LEFT JOIN kodi_shared.clients c ON c.device_id = t.lease_owner', c.sql[-1])

    def test_backup_settings_are_validated(self):
        c = FakeConn()
        server.set_backup_setting(c, 'time', '23:30')
        server.set_backup_setting(c, 'keep', '14')
        server.set_backup_setting(c, 'enabled', '0')
        self.assertEqual(len([s for s in c.sql if s.startswith('UPDATE kodi_shared.backup_settings')]), 3)
        for k, v in (('time', '24:00'), ('time', "04:00'; DROP"), ('keep', '0'), ('keep', '999'), ('enabled', 'yes'),
                     ('path', 'C:/')):
            with self.assertRaises(ValueError):
                server.set_backup_setting(c, k, v)
        server.request_delete(c, "x'.zip", 'TV')
        self.assertIn("'x\\'.zip'", c.sql[-1])  # escaped; the PC also only accepts [A-Za-z0-9._-]+.zip
        self.assertEqual(server.human_size(1572864), '1.5 MB')

    def test_now_playing_sql(self):
        c = FakeConn()
        server.set_now_playing(c, 'dev1', "Reacher S03E01 - It's", 120, 2880, True)
        self.assertIn("now_playing = 'Reacher S03E01 - It\\'s'", c.sql[-1])
        self.assertIn('np_paused = 1', c.sql[-1])
        self.assertIn("WHERE device_id = 'dev1'", c.sql[-1])
        server.set_now_playing(c, 'dev1', None, None, None, False)
        self.assertIn('now_playing = NULL', c.sql[-1])

    def test_additions_since_sql(self):
        c = FakeConn()
        server.additions_since(c, 41)
        self.assertIn("kind = 'added' AND detail IN ('movie', 'episode') AND id > 41 ORDER BY id LIMIT 50", c.sql[-1])

    def test_ago(self):
        self.assertEqual(server.ago(None), 'never')
        self.assertEqual(server.ago('0'), 'just now')
        self.assertEqual(server.ago('7'), '7 min ago')
        self.assertEqual(server.ago(180), '3 h ago')
        self.assertEqual(server.ago(5 * 1440), '5 days ago')

    def test_candidate_dirs(self):
        dirs = candidate_dirs([{'path': 'nfs://192.168.1.10/D/Media/Movies/'}, {'path': 'multipath://x'}])
        self.assertEqual(dirs, ['nfs://192.168.1.10/D/Media/Movies/', 'nfs://192.168.1.10/D/Media/',
                                'nfs://192.168.1.10/D/', 'nfs://192.168.1.10/'])


class TrailerTests(unittest.TestCase):
    def test_youtube_key_and_path(self):
        from sharedlib import trailers
        self.assertEqual(trailers.youtube_key('plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI'), 'm08TxIsFTRI')
        self.assertEqual(trailers.youtube_key('plugin://plugin.video.youtube/?action=play_video&videoid=KzZf7EJ3W9s'), 'KzZf7EJ3W9s')
        self.assertEqual(trailers.youtube_key('https://youtu.be/x1yfGmXWvS8'), 'x1yfGmXWvS8')
        self.assertIsNone(trailers.youtube_key(''))
        self.assertIsNone(trailers.youtube_key('/movies/trailer.mkv'))
        self.assertEqual(trailers.trailer_path('m08TxIsFTRI', 'plugin://plugin.video.youtube/?action=play_video&videoid=abcdefghijk'),
                         'plugin://plugin.video.youtube/?action=play_video&videoid=m08TxIsFTRI')
        self.assertEqual(trailers.trailer_path('m08TxIsFTRI'), 'plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI')

    def test_options_same_order_as_pc(self):
        from sharedlib import trailers
        def v(key, typ, lang, official, size, date, site='YouTube'):
            return {'site': site, 'key': key, 'type': typ, 'iso_639_1': lang, 'official': official, 'size': size,
                    'published_at': date + 'T10:00:00.000Z', 'name': key}
        vids = [v('aaaaaaaaaaa', 'Teaser', 'en', True, 1080, '2025-01-01'), v('bbbbbbbbbbb', 'Trailer', 'pt', True, 1080, '2025-01-01'),
                v('ccccccccccc', 'Trailer', 'en', False, 2160, '2025-01-01'), v('ddddddddddd', 'Trailer', 'en', True, 1080, '2025-01-01'),
                v('eeeeeeeeeee', 'Trailer', 'en', True, 2160, '2024-01-01'), v('bad', 'Trailer', 'en', True, 1080, '2025-01-01'),
                v('fffffffffff', 'Behind the Scenes', 'en', True, 1080, '2025-01-01'),
                v('ggggggggggg', 'Trailer', 'en', True, 1080, '2025-01-01', site='Vimeo')]
        opts = trailers.select_options(vids, 'aaaaaaaaaaa')
        self.assertEqual([o['key'] for o in opts], ['aaaaaaaaaaa', 'eeeeeeeeeee', 'ddddddddddd', 'bbbbbbbbbbb', 'ccccccccccc'])
        self.assertTrue(opts[0]['current'])
        self.assertEqual(opts[1]['published'], '2024-01-01')
        self.assertEqual(trailers.describe(opts[3]), 'Trailer  |  Portuguese  |  1080p  |  2025-01-01  |  official')
        self.assertEqual(trailers.select_options(None), [])

    def test_remember_trailer_sql(self):
        c = FakeConn()
        server.remember_trailer(c, 687163, 'm08TxIsFTRI', "KODI SALA")
        self.assertIn("VALUES ('687163', 'm08TxIsFTRI', 'KODI SALA', NOW())", c.sql[-1])
        self.assertIn('ON DUPLICATE KEY UPDATE', c.sql[-1])
        self.assertEqual(server.tmdb_key(c), '')


class ShowTrailerTests(unittest.TestCase):
    """Trailers of TV shows: Kodi's API has none, so the add-on uses the shared library itself."""
    class Conn(FakeConn):
        def __init__(self, table=True, trailer='', key='k' * 32):
            FakeConn.__init__(self)
            self.table, self.trailer, self.key = table, trailer, key

        def query(self, sql, params=None):
            rows = FakeConn.query(self, sql, params)
            sql = self.sql[-1]
            if 'show_trailer_choice' in sql and sql.startswith('SHOW TABLES'):
                return [{'t': 'show_trailer_choice'}] if self.table else []
            if 'tmdb_key' in sql:
                return [{'v': self.key}]
            if 'c16' in sql and sql.startswith('SELECT'):
                return [] if self.trailer is None else [{'trailer': self.trailer}]
            return rows

        def wrote(self):
            return [q for q in self.sql if q.startswith(('UPDATE', 'INSERT', 'DELETE'))]

    def setUp(self):
        from sharedlib import actions, kodi, trailers
        self.actions, self.trailers = actions, trailers
        self.said, self.played, self.built, self.picks = [], [], [], []
        xbmc, gui = sys.modules['xbmc'], sys.modules['xbmcgui']
        played, picks = self.played, self.picks

        class Player(object):
            def play(self, path):
                played.append(path)

        class Dialog(object):
            def select(self, heading, items, **kw):
                return picks.pop(0)
        self.conn = self.Conn()
        for obj, name, value in (
                (kodi, 'rpc', lambda method, params=None: {'tvshowdetails': {'title': "Grey's", 'year': 2005, 'uniqueid': {'tmdb': '1416'}}}),
                (kodi, 'ok', self.said.append), (kodi, 'notify', self.said.append),
                (kodi, 'kodi_version', lambda: ('21.2', 21)), (kodi, 'device_name', lambda: 'SALA'),
                (actions, '_with_conn', lambda fn: fn(self.conn)), (actions, '_guarded', lambda fn: fn()),
                (actions, '_item', lambda *a: a),
                (trailers, 'youtube_country', lambda: None),
                (trailers, 'show_options_for', lambda key, tmdb, cur: trailers.select_options([self._video('m08TxIsFTRI')], cur)),
                (xbmc, 'executebuiltin', self.built.append), (xbmc, 'sleep', lambda ms: None), (xbmc, 'Player', Player),
                (xbmc, 'getInfoLabel', lambda label: ''), (gui, 'Dialog', Dialog)):
            self._set(obj, name, value)

    def _set(self, obj, name, value):
        missing = object()
        old = getattr(obj, name, missing)
        self.addCleanup(lambda: delattr(obj, name) if old is missing else setattr(obj, name, old))
        setattr(obj, name, value)

    @staticmethod
    def _video(key, name='Official Trailer'):
        return {'site': 'YouTube', 'key': key, 'type': 'Trailer', 'iso_639_1': 'en', 'official': True, 'size': 1080,
                'published_at': '2025-01-01', 'name': name}

    def _open_context_menu(self, kind, dbid):
        tag = types.SimpleNamespace(getDbId=lambda: dbid, getMediaType=lambda: kind)
        self._set(sys, 'listitem', types.SimpleNamespace(getVideoInfoTag=lambda: tag))

    def test_choose_saves_for_every_tv_and_reads_the_list_again(self):
        self._open_context_menu('tvshow', 7)
        self.picks[:] = [0, 1]            # the first trailer > use it
        self.actions.context_trailer()
        writes = self.conn.wrote()
        self.assertEqual(len(writes), 2, writes)
        self.assertIn("INTO kodi_shared.show_trailer_choice (tmdb_id, video_key, chosen_by, chosen_at) VALUES ('1416', 'm08TxIsFTRI', 'SALA'", writes[0])
        self.assertIn("tvshow SET c16 = 'plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI' WHERE idShow = 7 AND c00 = 'Grey", writes[1])
        self.assertIn('Container.Refresh', self.built)

    def test_nothing_is_written_when_it_cannot_be_kept(self):
        for conn in (self.Conn(table=False), self.Conn(trailer=None), self.Conn(key='')):   # old setup, local library, no key
            self.conn, self.said[:] = conn, []
            self.assertFalse(self.actions.choose_show_trailer(7))
            self.assertEqual(conn.wrote(), [])
            self.assertEqual(len(self.said), 1)
        self.assertFalse(server.show_trailers_supported(self.Conn(), 'MyVideos140'))        # a Kodi not checked yet
        self.assertFalse(server.show_trailers_supported(self.Conn(), None))

    def test_leaving_the_list_changes_nothing(self):
        self.picks[:] = [-1]
        self.assertFalse(self.actions.choose_show_trailer(7))
        self.assertEqual(self.conn.wrote(), [])

    def test_watch_plays_the_one_in_the_library(self):
        self.conn = self.Conn(trailer='plugin://plugin.video.youtube/play/?video_id=mHC6FzMhBeI')
        self._open_context_menu('tvshow', 7)
        self.actions.context_watch_trailer()
        self.assertEqual(self.played, ['plugin://plugin.video.youtube/play/?video_id=mHC6FzMhBeI'])
        self.conn = self.Conn()
        self.actions.context_watch_trailer()
        self.assertEqual(len(self.played), 1)
        self.assertIn('has no trailer yet', self.said[-1])

    def test_context_menu_tells_movies_from_shows(self):
        called = []
        self._set(self.actions, 'choose_trailer', lambda i: called.append(('movie', i)))
        self._set(self.actions, 'choose_show_trailer', lambda i: called.append(('tvshow', i)))
        for kind in ('movie', 'tvshow', 'episode'):
            self._open_context_menu(kind, 5)
            self.actions.context_trailer()
        self.assertEqual(called, [('movie', 5), ('tvshow', 5)])
        self.assertNotIn('Container.Refresh', self.built)


class BlockedTrailerTests(unittest.TestCase):
    """Videos YouTube does not play in this country."""
    PLAYER = '{"playabilityStatus":{"status":"UNPLAYABLE"},"microformat":{"playerMicroformatRenderer":{"availableCountries":%s}}}'

    def setUp(self):
        from sharedlib import trailers
        self.t = trailers
        self.addCleanup(setattr, trailers, '_youtube', trailers._youtube)
        self.country = ')]}\'\n[["yt.sw.adr",null,[[["pt-PT","PT",null,"x"]]]]]'
        self.videos = {'aaaaaaaaaaa': '["US","CA"]', 'bbbbbbbbbbb': '["PT","US"]', 'ccccccccccc': '[]'}
        trailers._youtube = self._youtube

    def _youtube(self, path, body=None, timeout=5):
        if body is None:
            return self.country
        if body['videoId'] not in self.videos:
            raise IOError('no answer')
        return self.PLAYER % self.videos[body['videoId']]

    def _options(self):
        return [{'key': k * 11, 'type': 'Trailer', 'lang': 'en', 'size': 0, 'published': '', 'official': True} for k in 'abcd']

    def test_blocked_go_last_and_say_so(self):
        opts = self.t.mark_blocked(self._options())
        self.assertEqual([o['key'][0] for o in opts], ['b', 'c', 'd', 'a'])
        self.assertEqual([bool(o.get('blocked')) for o in opts], [False, False, False, True])   # no list, no answer: not known
        self.assertTrue(self.t.describe(opts[3]).startswith('Not available in Portugal  |  Trailer'))
        self.assertTrue(self.t.describe(opts[0]).startswith('Trailer'))

    def test_nothing_is_marked_without_the_country(self):
        self.country = 'something else'
        self.assertEqual([o['key'][0] for o in self.t.mark_blocked(self._options())], ['a', 'b', 'c', 'd'])
        self.assertEqual(self.t.mark_blocked([]), [])


class SearchTrailerTests(ShowTrailerTests):
    """Choose trailer > Search YouTube, through the same screens (inherits the ones of TMDB's list)."""
    @staticmethod
    def _answer(*videos):
        return json.dumps({'contents': {'twoColumnSearchResultsRenderer': {'primaryContents': {'sectionListRenderer': {'contents': [
            {'itemSectionRenderer': {'contents': [{'adSlotRenderer': {}}] + [{'videoRenderer': {
                'videoId': key, 'title': {'runs': [{'text': name}]}, 'ownerText': {'runs': [{'text': 'IGN'}]},
                'lengthText': {'simpleText': length}, 'publishedTimeText': {'simpleText': '3 months ago'}}} for key, name, length in videos]}},
            {'continuationItemRenderer': {}}]}}}}})

    def setUp(self):
        ShowTrailerTests.setUp(self)
        self.asked = []
        self.answers = {
            'The Cycle (2026)': [('aaaaaaaaaaa', 'The Circle | Official Trailer', '0:41'), ('bbbbbbbbbbb', 'THE CYCLE review', '26:10'),
                                 ('ccccccccccc', 'THE CYCLE Official Trailer (2026)', '2:31')],
            'It (2017)': [('ddddddddddd', 'Wait for it', '1:00'), ('eeeeeeeeeee', 'Italy by train', '2:00'), ('fffffffffff', 'IT - Official Trailer 1', '2:24')],
            u'Am\u00e9lie (2001)': [('ggggggggggg', 'Another film', '1:00'), ('hhhhhhhhhhh', 'AMELIE | Official Trailer', '1:11')],
            'Nothing': []}

        def youtube(path, body=None, timeout=5):
            self.asked.append(body['query'])
            return self._answer(*self.answers[body['query'][:-len(' trailer')]])
        self._set(self.trailers, '_youtube', youtube)

    def test_the_right_title_first_for_several_titles(self):
        for name, keys in (('The Cycle (2026)', 'ca'), ('It (2017)', 'dfe'), (u'Am\u00e9lie (2001)', 'hg'), ('Nothing (?)', '')):
            self.assertEqual(''.join(o['key'][0] for o in self.trailers.search_options(name)), keys, name)
        o = self.trailers.search_options('The Cycle (2026)', 'ccccccccccc')[0]
        self.assertTrue(o['current'])
        self.assertEqual(self.trailers.describe(o), 'IGN  |  2:31  |  3 months ago')
        self.assertEqual(self.trailers.describe(dict(o, blocked='Portugal')), 'Not available in Portugal  |  IGN  |  2:31  |  3 months ago')

    def test_search_choose_and_save(self):
        self.answers["Grey's (2005)"] = [('iiiiiiiiiii', "Grey's trailer", '1:00')]
        self.picks[:] = [1, 0, 1]         # after TMDB's only one: Search YouTube > the first > use it
        self.assertTrue(self.actions.choose_show_trailer(7))
        self.assertIn("VALUES ('1416', 'iiiiiiiiiii', 'SALA'", self.conn.wrote()[0])

    def test_search_comes_first_when_nothing_plays_and_can_go_back(self):
        self.answers["Grey's (2005)"] = [('iiiiiiiiiii', "Grey's trailer", '1:00')]
        for listed in ([], [dict(self.trailers.select_options([self._video('m08TxIsFTRI')])[0], blocked='Portugal')]):
            self._set(self.trailers, 'show_options_for', lambda key, tmdb, cur, listed=listed: listed)
            self.asked[:] = []
            self.picks[:] = [0, 1, -1]    # Search YouTube (first) > Back to TMDB's list (last) > leave
            self.assertFalse(self.actions.choose_show_trailer(7))
            self.assertEqual(self.asked, ["Grey's (2005) trailer"])
        self.assertEqual(self.conn.wrote(), [])

    def test_a_failed_search_says_so_and_keeps_the_list(self):
        self.picks[:] = [1, -1]           # no answer prepared for this title: the search fails
        self.assertFalse(self.actions.choose_show_trailer(7))
        self.assertIn('Could not search YouTube', self.said[-1])


class ShowTrailerTmdbTests(unittest.TestCase):
    def setUp(self):
        from sharedlib import trailers
        self.t, self.asked, self.saved = trailers, [], trailers.tmdb_get
        self.addCleanup(setattr, trailers, 'tmdb_get', self.saved)

    def _answers(self, answers):
        def get(key, path, params=None, timeout=10):
            self.asked.append(path)
            return answers.get(path, {})
        self.t.tmdb_get = get

    def test_the_shows_own_videos_first(self):
        v = ShowTrailerTests._video
        self._answers({'/tv/9/videos': {'results': [v('aaaaaaaaaaa')]}})
        self.assertEqual([o['key'] for o in self.t.show_options_for('k', '9', None)], ['aaaaaaaaaaa'])
        self.assertEqual(self.asked, ['/tv/9/videos'])

    def test_season_videos_when_the_show_has_none(self):
        v = ShowTrailerTests._video
        self._answers({'/tv/9': {'seasons': [{'season_number': 0}, {'season_number': 1}, {'season_number': 2}]},
                       '/tv/9/season/2/videos': {'results': [v('bbbbbbbbbbb', 'Trailer')]}})
        opts = self.t.show_options_for('k', '9', None)
        self.assertEqual([(o['key'], o['name']) for o in opts], [('bbbbbbbbbbb', 'Season 2: Trailer')])
        self.assertNotIn('/tv/9/season/0/videos', self.asked)

    def test_show_id(self):
        self._answers({'/find/tt1': {'tv_results': []}, '/find/77': {'tv_results': [{'id': 12}], 'movie_results': [{'id': 99}]}})
        self.assertEqual(self.t.tmdb_show_id('k', {'tmdb': '5'}), '5')
        self.assertEqual(self.t.tmdb_show_id('k', {'imdb': 'tt1', 'tvdb': '77'}), '12')
        self.assertIsNone(self.t.tmdb_show_id('k', {}))


class NewMarkTests(unittest.TestCase):
    def test_new_mark(self):
        import datetime
        from sharedlib import actions
        today = datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')
        old = (datetime.datetime.now() - datetime.timedelta(days=9)).strftime('%Y-%m-%d %H:%M:%S')
        self.assertIn('NEW', actions._new('Whalefall (2026)', today, True))
        self.assertEqual(actions._new('Whalefall (2026)', today, False), 'Whalefall (2026)')
        self.assertEqual(actions._new('Old (2020)', old, True), 'Old (2020)')
        self.assertEqual(actions._new('No date', '', True), 'No date')
        self.assertEqual(actions._new('Bad date', 'not-a-date', True), 'Bad date')

    def test_no_strptime_in_the_addon(self):
        # Inside Kodi datetime.strptime is None from the second time an add-on runs: Library > TV shows failed (1.5.83).
        base = os.path.join(ROOT, 'addon', 'service.sharedlibrary')
        for folder, _, files in os.walk(base):
            for name in files:
                if name.endswith('.py'):
                    with open(os.path.join(folder, name), encoding='utf-8') as f:
                        self.assertNotIn('.strptime(', f.read(), name)


class FirstUnwatchedTests(unittest.TestCase):
    def test_same_choice_as_kodi(self):
        from sharedlib import diagnose
        seasons = [{'season': -1, 'playcount': 0}, {'season': 0, 'playcount': 0},
                   {'season': 1, 'playcount': 1}, {'season': 2, 'playcount': 0}, {'season': 3, 'playcount': 0}]
        self.assertEqual(diagnose.first_unwatched(seasons), 3)
        self.assertEqual(diagnose.first_unwatched(seasons, *diagnose.include_flags(2)), 1)   # specials included
        self.assertEqual(diagnose.first_unwatched(seasons, *diagnose.include_flags(3)), 0)   # both
        eps = [{'season': 2, 'episode': 1, 'playcount': 1}, {'season': 2, 'episode': 3, 'playcount': 0},
               {'season': 2, 'episode': 2, 'playcount': 0, 'resume': {'position': 300, 'total': 3000}}]
        self.assertEqual(diagnose.first_unwatched(eps), 2)
        self.assertIsNone(diagnose.first_unwatched([{'season': 1, 'episode': 1, 'playcount': 2}]))
        season_dir = {'season': 1, 'episode': 3, 'playcount': 0, 'filetype': 'directory', 'label': 'Miniseries'}
        self.assertFalse(diagnose.is_episode(season_dir))
        self.assertTrue(diagnose.describe(season_dir).startswith('Season 1  Miniseries'))
        self.assertIn('S02E02', diagnose.describe(dict(eps[2], label='Two')))
        self.assertIn('10%', diagnose.describe(dict(eps[2], label='Two')))


class FirstUnwatchedHelperTests(unittest.TestCase):
    def test_reads_the_list_and_moves_from_the_top(self):
        import xbmc
        from sharedlib import firstunwatched, kodi
        labels = {'Container.NumItems': '3', 'Container.Content': 'episodes', 'ListItem.Label': '..',
                  'System.CurrentControlId': '50'}
        rows = [('..', '', '', ''), ('1x06. A', '1', '6', '1'), ('1x07. B', '1', '7', '0'), ('1x08. C', '1', '8', '0')]
        for i, (lab, season, ep, pc) in enumerate(rows):
            labels['Container.ListItemAbsolute(%d).Label' % i] = lab
            labels['Container.ListItemAbsolute(%d).Season' % i] = season
            labels['Container.ListItemAbsolute(%d).Episode' % i] = ep
            labels['Container.ListItemAbsolute(%d).PlayCount' % i] = pc
        done = []
        old = (getattr(xbmc, 'getInfoLabel', None), getattr(xbmc, 'executebuiltin', None), kodi.rpc, kodi.log)
        xbmc.getInfoLabel = lambda k: labels.get(k, '')
        xbmc.executebuiltin = done.append
        kodi.rpc = lambda m, p=None: {'value': 2 if p['setting'].endswith('selectfirstunwatcheditem') else 0}
        kodi.log = lambda *a, **k: None
        try:
            items = firstunwatched.visible_items('episodes')
            self.assertEqual([it['label'] for it in items], ['..', '1x06. A', '1x07. B', '1x08. C'])
            helper = firstunwatched.Helper.__new__(firstunwatched.Helper)
            helper.fix('videodb://tvshows/titles/1/-2/?tvshowid=1')
            self.assertEqual(done, ['SetFocus(50,2,absolute)'])
            self.assertIn('moved from ".." to "1x07. B"', helper.fix('videodb://tvshows/titles/1/-2/?tvshowid=1'))
            done[:] = []
            done[:] = []
            labels['ListItem.Label'] = '1x08. C'          # Kodi (or the user) already moved: leave it
            self.assertIn('left alone', helper.fix('videodb://tvshows/titles/1/-2/?tvshowid=1'))
            self.assertEqual(done, [])
        finally:
            xbmc.getInfoLabel, xbmc.executebuiltin, kodi.rpc, kodi.log = old


class WaitForNetworkTests(unittest.TestCase):
    def test_turns_on_kodis_wait_for_network(self):
        from sharedlib import service_main, kodi, actions
        calls, value = [], {'v': 0}

        def rpc(method, params=None):
            calls.append((method, params))
            if method == 'Settings.GetSettingValue':
                return {'value': value['v']}
            value['v'] = params['value']
            return True
        old = (kodi.rpc, kodi.log, kodi.setting_bool, actions.current_cfg)
        kodi.rpc, kodi.log = rpc, (lambda *a, **k: None)
        kodi.setting_bool = lambda key, default=False: default
        actions.current_cfg = lambda: {'host': 'server'}
        try:
            svc = service_main.Service.__new__(service_main.Service)
            svc.wait_for_network_set = False
            self.assertTrue(svc.ensure_wait_for_network())
            self.assertEqual(value['v'], 30)
            self.assertIn('Close Kodi now', svc.missed_library_message())
            calls[:] = []
            svc2 = service_main.Service.__new__(service_main.Service)
            svc2.wait_for_network_set = False
            self.assertFalse(svc2.ensure_wait_for_network())       # already 30: left alone
            self.assertEqual([c[0] for c in calls], ['Settings.GetSettingValue'])
            actions.current_cfg = lambda: None                     # local library: not touched
            value['v'] = 0
            self.assertFalse(svc2.ensure_wait_for_network())
            self.assertEqual(value['v'], 0)
        finally:
            kodi.rpc, kodi.log, kodi.setting_bool, actions.current_cfg = old


class RenameTvTests(unittest.TestCase):
    def test_backing_out_never_clears_the_name(self):
        import xbmcgui
        from sharedlib import actions, kodi
        setting = {'device_name': 'KODI SALA'}
        script = {'select': [], 'input': [], 'yesno': []}

        class Dialog(object):
            def select(self, heading, options):
                return script['select'].pop(0)

            def input(self, heading, default=''):
                return script['input'].pop(0)
        had = (getattr(xbmcgui, 'Dialog', None), getattr(kodi.ADDON, 'setSetting', None), kodi.ADDON.getSetting,
               kodi.yesno, kodi.log, kodi.device_name, actions._send_name)
        sent = []
        actions._send_name = lambda: sent.append(setting['device_name'])
        xbmcgui.Dialog = Dialog
        kodi.ADDON.getSetting = lambda key: setting.get(key, '')
        kodi.ADDON.setSetting = lambda key, value: setting.__setitem__(key, value)
        kodi.yesno = lambda *a, **k: script['yesno'].pop(0)
        kodi.log = lambda *a, **k: None
        kodi.device_name = lambda own=False: 'Kodi (tv.lan) [10.0.0.9]' if own else setting['device_name']
        try:
            script['select'], script['input'] = [0], ['']        # Change the name, then back out of the keyboard
            actions.rename_tv()
            self.assertEqual(setting['device_name'], 'KODI SALA')
            script['select'] = [-1]                               # back out of the choice
            actions.rename_tv()
            self.assertEqual(setting['device_name'], 'KODI SALA')
            script['select'], script['yesno'] = [1], [False]      # Kodi's own name, then No
            actions.rename_tv()
            self.assertEqual(setting['device_name'], 'KODI SALA')
            script['select'], script['input'] = [0], ['Sala']     # a new name
            actions.rename_tv()
            self.assertEqual(setting['device_name'], 'Sala')
            script['select'], script['yesno'] = [1], [True]       # Kodi's own name, confirmed: the only way to clear
            actions.rename_tv()
            self.assertEqual(setting['device_name'], '')
            script['input'] = ['KODI SALA']                       # no name yet: straight to the keyboard
            actions.rename_tv()
            self.assertEqual(setting['device_name'], 'KODI SALA')
            self.assertEqual(sent, ['Sala', '', 'KODI SALA'])       # sent at once, only when it changed
        finally:
            (xbmcgui.Dialog, kodi.ADDON.setSetting, kodi.ADDON.getSetting, kodi.yesno, kodi.log,
             kodi.device_name, actions._send_name) = had


class FocusHelperTests(unittest.TestCase):
    def test_gives_the_focus_back_to_the_visible_list(self):
        import xbmc
        from sharedlib import firstunwatched, kodi
        state = {'control': '9999', 'visible': {50}, 'dialog': False}
        done = []
        old = (getattr(xbmc, 'getInfoLabel', None), getattr(xbmc, 'getCondVisibility', None),
               getattr(xbmc, 'executebuiltin', None), kodi.log)

        def cond(c):
            if c.startswith('System.HasActiveModalDialog') or c.startswith('Window.IsActive(busy'):
                return state['dialog']
            if c.startswith('Control.IsVisible('):
                return int(c[len('Control.IsVisible('):-1]) in state['visible']
            return False
        xbmc.getInfoLabel = lambda k: state['control'] if k == 'System.CurrentControlId' else ''
        xbmc.getCondVisibility = cond
        xbmc.executebuiltin = done.append
        kodi.log = lambda *a, **k: None
        try:
            helper = firstunwatched.Helper.__new__(firstunwatched.Helper)
            path = 'videodb://tvshows/titles/1/-2/?tvshowid=1'
            state['dialog'] = True
            self.assertIsNone(helper.fix_focus(path))          # wait for the "Loading" dialog
            state['dialog'] = False
            self.assertIn('given back to list 50', helper.fix_focus(path))
            self.assertEqual(done, ['SetFocus(50)'])
            done[:] = []
            state['control'] = '50'
            self.assertIsNone(helper.fix_focus(path))          # on the list: nothing to do
            state['control'], state['visible'] = '9000', {50, 9000}
            self.assertIn('left alone', helper.fix_focus(path))  # e.g. the side menu the user opened
            self.assertIsNone(helper.fix_focus(path, early=True))  # just opened: may still be Kodi's own step
            self.assertEqual(done, [])
            state['control'], state['visible'] = '', {55}           # Kodi asked for control 50 and could not
            self.assertIn('given back to list 55', helper.fix_focus(path, early=True))
            self.assertIn('none (Kodi could not', helper.fix_focus(path))
            self.assertLess(firstunwatched.FAST_POLL, firstunwatched.SETTLE)
        finally:
            xbmc.getInfoLabel, xbmc.getCondVisibility, xbmc.executebuiltin, kodi.log = old


class NewTitlesCheckTests(unittest.TestCase):
    def test_new_titles_are_looked_for_between_check_ins(self):
        from sharedlib import actions, kodi, service_main
        saved = (actions.current_cfg, kodi.setting_int, kodi.setting_bool, server.connect)
        seen, timeouts = [], []

        class Conn(object):
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False
        try:
            actions.current_cfg = lambda: {'host': 'pc'}
            kodi.setting_bool = lambda key, default=False: default
            server.connect = lambda cfg, timeout=8.0: timeouts.append(timeout) or Conn()
            svc = service_main.Service()
            svc.notify_additions = lambda conn: seen.append(conn)
            for i, minutes in ((0, 1), (1, 2), (2, 5), (9, 1), ('', 1)):
                kodi.setting_int = lambda key, default=0, i=i: default if i == '' else i
                self.assertEqual(svc.notify_every(), minutes)
            for i, ms in ((0, 3000), (1, 5000), (3, 12000), (9, 5000), ('', 5000)):   # default 5 s (was 10-12 s)
                kodi.setting_int = lambda key, default=0, i=i: default if i == '' else i
                self.assertEqual(svc.notify_ms(), ms)
            svc.check_new_titles()
            self.assertEqual(seen, [])                      # not before Kodi's startup checks
            svc.first_tick = False
            svc.check_new_titles()
            self.assertEqual((len(seen), timeouts), (1, [5]))
            kodi.setting_bool = lambda key, default=False: False if key == 'notify_new' else default
            svc.check_new_titles()
            self.assertEqual(len(seen), 1)                  # notifications off: no connection at all
        finally:
            actions.current_cfg, kodi.setting_int, kodi.setting_bool, server.connect = saved


class ServiceStatusTests(unittest.TestCase):
    def test_a_failing_step_does_not_stop_the_others_and_is_reported(self):
        from sharedlib import actions, firstunwatched, kodi, service_main
        names = ('connect', 'video_db_name', 'heartbeat', 'status_supported', 'set_status')
        saved_server = {n: getattr(server, n) for n in names}
        saved = (actions.current_cfg, kodi.state, kodi.kodi_version, kodi.device_name, kodi.local_ip, kodi.log)
        status = []

        class Conn(object):
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False
        try:
            actions.current_cfg = lambda: {'host': 'pc'}
            kodi.state = lambda: {'device_id': 'dev1'}
            kodi.kodi_version = lambda: ('21.2', 21)
            kodi.device_name = lambda: 'KODI PAIS'
            kodi.local_ip = lambda: ''
            kodi.log = lambda *a, **k: None
            server.connect = lambda cfg, timeout=8.0: Conn()
            server.video_db_name = lambda conn, major, versions: 'myvideos131'
            server.heartbeat = lambda *a: None
            server.status_supported = lambda conn: True
            server.set_status = lambda conn, dev, text: status.append(text)
            firstunwatched._stats['alive'] = '21:40:12'
            svc = service_main.Service()
            svc.first_tick = False
            svc.ticks = 1                       # no safeguard check this time
            svc.check_blocks = lambda conn=None: None

            def broken(conn):
                raise ValueError('boom')
            svc.notify_additions = broken
            ran = []
            svc.auto_tasks = lambda conn, st: ran.append('tasks')
            svc.tick()
            self.assertEqual(ran, ['tasks'])                    # the steps after the failing one still ran
            self.assertTrue(status[0].startswith("Problems: new titles: ValueError('boom')"), status[0])
            self.assertTrue(status[0].endswith(' | helper last looked 21:40:12'), status[0])
            svc.notify_additions = lambda conn: None
            svc.tick()
            self.assertTrue(status[1].startswith('OK | '), status[1])
        finally:
            for n, f in saved_server.items():
                setattr(server, n, f)
            actions.current_cfg, kodi.state, kodi.kodi_version, kodi.device_name, kodi.local_ip, kodi.log = saved


class VideoBufferTests(unittest.TestCase):
    def test_sets_kodis_buffer_only_when_the_choice_changes(self):
        from sharedlib import kodi, service_main
        value, store, choice = {'v': 20}, {}, {'i': 2}

        def rpc(method, params=None):
            if method == 'Settings.GetSettingValue':
                return {'value': value['v']}
            value['v'] = params['value']
            return True
        old = (kodi.rpc, kodi.log, kodi.setting_int, kodi.load_json, kodi.save_json)
        kodi.rpc, kodi.log = rpc, (lambda *a, **k: None)
        kodi.setting_int = lambda key, default=0: choice['i']
        kodi.load_json = lambda name, default=None: store.get(name, default)
        kodi.save_json = lambda name, data: store.__setitem__(name, data)
        try:
            svc = service_main.Service.__new__(service_main.Service)
            self.assertTrue(svc.ensure_video_buffer())             # default choice: 128 MB
            self.assertEqual(value['v'], 128)
            value['v'] = 48                                        # changed by hand in Kodi afterwards: stays
            self.assertFalse(svc.ensure_video_buffer())
            self.assertEqual(value['v'], 48)
            choice['i'] = 3                                        # a new choice in the add-on: applied
            self.assertTrue(svc.ensure_video_buffer())
            self.assertEqual(value['v'], 256)
            choice['i'] = 0                                        # "Kodi's own": back to Kodi's 20 MB
            self.assertTrue(svc.ensure_video_buffer())
            self.assertEqual(value['v'], 20)
            self.assertFalse(svc.ensure_video_buffer())
            store.clear(); value['v'] = 64                         # "Kodi's own" from the start: never touched
            self.assertFalse(svc.ensure_video_buffer())
            self.assertEqual(value['v'], 64)
        finally:
            kodi.rpc, kodi.log, kodi.setting_int, kodi.load_json, kodi.save_json = old


class HelperOffTests(unittest.TestCase):
    def test_status_says_when_the_option_is_off(self):
        from sharedlib import firstunwatched
        saved = dict(firstunwatched._stats)
        try:
            firstunwatched._stats.update(alive='21:40:12', off=True)
            self.assertEqual(firstunwatched.status(), 'first unwatched option off')
            firstunwatched._stats['off'] = False
            self.assertEqual(firstunwatched.status(), 'helper last looked 21:40:12')
            self.assertGreaterEqual(firstunwatched.OFF_POLL, 5)
        finally:
            firstunwatched._stats.clear(); firstunwatched._stats.update(saved)


class StoppingTests(unittest.TestCase):
    def test_no_server_message_while_kodi_stops_the_service(self):
        """Kodi installs a new add-on version right after it starts: the service is stopped while it connects."""
        from sharedlib import actions, kodi, service_main
        shown = []
        saved = (actions.current_cfg, kodi.state, kodi.kodi_version, kodi.log, kodi.yesno, kodi.notify, server.connect)
        try:
            actions.current_cfg = lambda: {'host': 'pc'}
            kodi.state = lambda: {'device_id': 'dev1'}
            kodi.kodi_version = lambda: ('21.2', 21)
            kodi.log = lambda *a, **k: None
            kodi.yesno = lambda *a, **k: shown.append(('yesno', a)) or False
            kodi.notify = lambda *a, **k: shown.append(('notify', a))

            def refused(cfg, timeout=8.0):
                raise OSError('connection reset')
            server.connect = refused
            _Monitor.aborting = True
            svc = service_main.Service()
            svc.tick()                                   # first tick, stopped
            svc.first_tick = False
            svc.tick()                                   # later tick, stopped
            self.assertEqual(shown, [])
            _Monitor.aborting = False                    # not stopping: the server problem is shown as before
            svc.tick()
            self.assertEqual([k for k, _ in shown], ['notify'])
        finally:
            _Monitor.aborting = False
            actions.current_cfg, kodi.state, kodi.kodi_version, kodi.log, kodi.yesno, kodi.notify, server.connect = saved

class SubtitleTests(unittest.TestCase):
    STREAMS = [
        {'index': 0, 'language': 'por', 'name': 'Brazilian', 'isforced': False, 'isimpaired': False},
        {'index': 1, 'language': 'por', 'name': 'Portuguese (Forced)', 'isforced': True, 'isimpaired': False},
        {'index': 2, 'language': 'por', 'name': '', 'isforced': False, 'isimpaired': False},
        {'index': 3, 'language': 'eng', 'name': 'English SDH', 'isforced': False, 'isimpaired': True},
        {'index': 4, 'language': 'eng', 'name': 'English', 'isforced': False, 'isimpaired': False},
    ]

    def test_tells_portugal_from_brazil(self):
        from sharedlib.subtitles import language_of
        cases = {('por', 'Brazilian'): 'pt-br', ('pob', ''): 'pt-br', ('', 'Portuguese (Brazil)'): 'pt-br',
                 ('pt-BR', 'movie.pt-BR.srt (External)'): 'pt-br', ('por', 'Português do Brasil'): 'pt-br',
                 ('por', ''): 'pt-pt', ('pt', ''): 'pt-pt', ('por', 'European'): 'pt-pt',
                 ('', 'Portuguese'): 'pt-pt', ('eng', ''): 'en', ('', 'English (SDH)'): 'en',
                 ('spa', 'Latin American'): 'es', ('fre', ''): 'fr', ('ger', 'Deutsch'): '', ('', ''): ''}
        for (lang, name), want in cases.items():
            self.assertEqual(language_of({'language': lang, 'name': name}), want, (lang, name))

    def test_follows_the_order(self):
        from sharedlib.subtitles import choose
        self.assertEqual(choose(self.STREAMS, ['pt-pt', 'pt-br', 'en']), 2)     # forced track skipped
        self.assertEqual(choose(self.STREAMS, ['pt-br', 'pt-pt', 'en']), 0)
        self.assertEqual(choose(self.STREAMS[3:], ['pt-pt', 'pt-br', 'en']), 4)  # English, not the SDH one
        self.assertEqual(choose(self.STREAMS[3:4], ['pt-pt', '', 'en']), 3)      # only SDH: still English
        self.assertIsNone(choose(self.STREAMS[3:], ['pt-pt', 'pt-br', '']))
        self.assertIsNone(choose([], ['pt-pt', 'pt-br', 'en']))

    def test_offset_presses(self):
        from sharedlib.subtitles import parse_delay, presses
        self.assertEqual(presses(0.0, 1.5), (15, 'SubtitleDelayPlus'))
        self.assertEqual(presses(0.0, -0.3), (3, 'SubtitleDelayMinus'))
        self.assertEqual(presses(0.0, 0.0)[0], 0)
        self.assertEqual(parse_delay('-0.300 s'), -0.3)
        self.assertEqual(parse_delay('0,500 s'), 0.5)
        self.assertIsNone(parse_delay(''))

    def _run_handle(self, delay_label, settings, on_after=0, files=('a.mkv',), item='nfs://pc/a.mkv'):
        """Runs handle() on a simulated clock. The subtitles report as on from look number `on_after` (None: never);
        `files` is what is playing at each look (the last one repeats; '' is nothing playing)."""
        import xbmc
        from sharedlib import kodi, subtitles
        calls, pressed, looks, clock, files = [], [], [], [0.0], list(files)
        props = {'subtitles': self.STREAMS, 'currentsubtitle': {'index': 0}, 'subtitleenabled': on_after == 0,
                 'currentaudiostream': {'language': 'eng', 'name': 'English'}}

        def rpc(method, params=None):
            calls.append((method, params))
            if method == 'Player.GetActivePlayers':
                return [{'type': 'video', 'playerid': 1}]
            if method == 'Settings.GetSettingValue':
                return {'value': 'Portuguese'}
            if method == 'Player.GetProperties':
                if params['properties'] == ['subtitleenabled']:
                    looks.append(1)
                    return {'subtitleenabled': on_after is not None and len(looks) > on_after}
                return props
            return 'OK'

        class Player(object):
            def getPlayingItem(self):
                return types.SimpleNamespace(getPath=lambda: item)

            def getPlayingFile(self):
                name = files.pop(0) if len(files) > 1 else files[0]
                if not name:
                    raise RuntimeError('Kodi is not playing any media file')
                return name

        def sleep(seconds):
            clock[0] += seconds
        old = (kodi.rpc, subtitles.settings, getattr(xbmc, 'getInfoLabel', None),
               getattr(xbmc, 'executebuiltin', None), getattr(xbmc, 'Player', None), subtitles.time)
        kodi.rpc, subtitles.settings = rpc, lambda: settings
        xbmc.getInfoLabel = lambda k: delay_label
        xbmc.executebuiltin = pressed.append
        xbmc.Player = Player
        subtitles.time = types.SimpleNamespace(sleep=sleep, monotonic=lambda: clock[0])
        try:
            return subtitles.handle(), calls, pressed, props
        finally:
            (kodi.rpc, subtitles.settings, xbmc.getInfoLabel, xbmc.executebuiltin, xbmc.Player,
             subtitles.time) = old

    def test_handle_picks_the_track_and_sets_the_offset_once(self):
        done, calls, pressed, _ = self._run_handle('0.000 s', (True, ['pt-pt', 'pt-br', 'en'], 0.5))
        self.assertIn(('Player.SetSubtitle', {'playerid': 1, 'subtitle': 2, 'enable': True}), calls)
        self.assertEqual(pressed, ['Action(SubtitleDelayPlus)'] * 5)
        self.assertIn('track 2 chosen', done)
        done, calls, pressed, _ = self._run_handle('0.500 s', (True, ['pt-pt', 'pt-br', 'en'], 0.5))
        self.assertEqual(pressed, [])                       # the file already has an offset: never twice
        self.assertIn('already has an offset', done)

    def test_youtube_videos_are_left_alone(self):
        # The file being played is the address of the stream; only the item says it comes from YouTube.
        for item in ('plugin://plugin.video.youtube/play/?video_id=abc',
                     'plugin://plugin.video.youtube/?action=play_video&videoid=abc'):
            done, calls, pressed, _ = self._run_handle('0.000 s', (True, ['pt-pt', 'pt-br', 'en'], 0.5), item=item,
                                                       files=('http://127.0.0.1:50152/youtube/manifest/dash',))
            self.assertEqual(done, 'YouTube video: left alone')
            self.assertEqual([c[0] for c in calls], ['Player.GetActivePlayers'])
            self.assertEqual(pressed, [])

    def test_offset_waits_for_kodi_to_switch_the_subtitles_on(self):
        # Kodi answers SetSubtitle before the subtitles are on (KODI SALA, 17 December 2026: offset skipped).
        done, calls, pressed, _ = self._run_handle('0.000 s', (True, ['pt-pt', 'pt-br', 'en'], -0.5), on_after=3)
        self.assertEqual(pressed, ['Action(SubtitleDelayMinus)'] * 5)
        self.assertIn('track 2 chosen', done)
        self.assertIn('subtitles on after 0.30 s', done)

    def test_offset_not_set_when_the_subtitles_never_come_on(self):
        from sharedlib import subtitles
        done, calls, pressed, _ = self._run_handle('0.000 s', (True, ['pt-pt', 'pt-br', 'en'], -0.5), on_after=None)
        self.assertEqual(pressed, [])
        self.assertIn('subtitles off after', done)
        looks = [c for c in calls if c[0] == 'Player.GetProperties']
        self.assertLessEqual(len(looks), subtitles.ON_LIMIT / subtitles.ON_POLL + 3)      # it gives up

    def test_offset_wait_ends_when_the_video_stops_or_changes(self):
        for after in ('', 'b.mkv'):
            done, calls, pressed, _ = self._run_handle('0.000 s', (True, ['pt-pt'], -0.5), on_after=5,
                                                       files=('a.mkv', 'a.mkv', after))
            self.assertEqual(pressed, [])
            self.assertIn('video stopped or changed after 0.10 s', done)

    def test_handle_leaves_portuguese_audio_and_off_setting_alone(self):
        done, calls, pressed, _ = self._run_handle('0.000 s', (False, ['pt-pt'], 0.0))
        self.assertFalse([c for c in calls if c[0] == 'Player.SetSubtitle'])
        self.assertEqual(done, 'nothing to do')
        import xbmc
        from sharedlib import kodi, subtitles
        old = kodi.rpc

        def rpc(method, params=None):
            if method == 'Player.GetActivePlayers':
                return [{'type': 'video', 'playerid': 1}]
            if method == 'Settings.GetSettingValue':
                return {'value': 'Portuguese'}
            if method == 'Player.GetProperties':
                return {'subtitles': self.STREAMS, 'currentaudiostream': {'language': 'por', 'name': ''}}
            raise AssertionError('should not change the track: %s' % method)
        kodi.rpc = rpc
        try:
            text, picked = subtitles.pick_track(1, ['pt-pt'])
            self.assertIn('audio in Portuguese', text)
            self.assertIsNone(picked)
        finally:
            kodi.rpc = old

    def _follow(self, changes, until=20.0, jumps=(), next_video=None, **fixed):
        """Plays a video on a simulated clock. `changes` is [(second, properties)]; `jumps` the seconds at which the
        user jumps. Returns the seconds at which the add-on went back, and its log."""
        import xbmc
        from sharedlib import kodi, subtitles
        clock, went, logged = [0.0], [], []

        def rpc(method, params=None):
            props = {'currentsubtitle': {'index': 0, 'language': 'eng', 'name': ''}, 'subtitleenabled': True,
                     'speed': 1, 'canseek': True, 'live': False}
            for at, change in changes:
                if clock[0] >= at:
                    props.update(change)
            props.update(fixed)
            return props

        class Player(object):
            def getPlayingFile(self):
                if clock[0] >= until:
                    raise RuntimeError('Kodi is not playing any media file')
                return 'a.mkv'

            def getTime(self):
                return 600.0 + clock[0]

            def seekTime(self, seconds):
                self_test.assertAlmostEqual(seconds, 599.0 + clock[0])
                went.append(round(clock[0], 1))

        class Monitor(object):
            def waitForAbort(self, seconds):
                clock[0] += seconds
                return False
        self_test = self
        names = ('Player', 'Monitor', 'getLocalizedString')
        old = [getattr(xbmc, n, None) for n in names], kodi.rpc, kodi.log, subtitles.time
        xbmc.Player, xbmc.Monitor, xbmc.getLocalizedString = Player, Monitor, lambda n: '(External)'
        kodi.rpc, kodi.log = rpc, lambda text, *level: logged.append(text)
        subtitles.time = types.SimpleNamespace(monotonic=lambda: clock[0])
        try:
            subtitles.follow_changes(1, 'a.mkv', lambda: next_video is None or clock[0] < next_video,
                                     lambda: len(went) + len([j for j in jumps if clock[0] >= j]))
        finally:
            for n, value in zip(names, old[0]):
                setattr(xbmc, n, value)
            kodi.rpc, kodi.log, subtitles.time = old[1:]
        return went, logged

    @staticmethod
    def _track(index, name=''):
        return {'currentsubtitle': {'index': index, 'language': 'por', 'name': name}, 'subtitleenabled': True}

    def test_goes_back_once_after_a_change_by_hand(self):
        went, logged = self._follow([(10, self._track(2))])
        self.assertEqual(len(went), 1)
        self.assertTrue(10.5 <= went[0] <= 11.2, went)
        self.assertIn('track changed to 2 (por): went back 1 s', logged[0])
        went, _ = self._follow([(10, self._track(2)), (14, self._track(3))])     # two separate changes
        self.assertEqual(len(went), 2)

    def test_stepping_through_the_tracks_goes_back_once(self):
        went, _ = self._follow([(10, self._track(1)), (10.4, self._track(2)), (10.8, self._track(3))])
        self.assertEqual(len(went), 1)
        self.assertGreaterEqual(went[0], 11.3)

    def test_does_not_go_back_when_there_is_no_need(self):
        off = {'subtitleenabled': False}
        self.assertEqual(self._follow([])[0], [])
        self.assertEqual(self._follow([(1, self._track(2))])[0], [])                        # start of the video
        self.assertEqual(self._follow([(10, off)])[0], [])                                  # turned off
        self.assertEqual(self._follow([(10, off), (14, {'subtitleenabled': True})])[0], []) # and on again
        self.assertEqual(self._follow([(10, self._track(2)), (10.4, off)])[0], [])
        self.assertEqual(self._follow([(10, self._track(2))], jumps=(10.4,))[0], [])        # already went back
        self.assertEqual(self._follow([(10, self._track(2, 'a.srt (External)'))])[0], [])
        self.assertEqual(self._follow([(10, self._track(2))], canseek=False)[0], [])
        self.assertEqual(self._follow([(10, self._track(2))], live=True)[0], [])

    def test_going_back_waits_while_paused_and_ends_with_the_video(self):
        went, _ = self._follow([(10, dict(self._track(2), speed=0)), (15, {'speed': 1})])
        self.assertEqual(len(went), 1)
        self.assertGreaterEqual(went[0], 15)
        self.assertEqual(self._follow([(10, self._track(2))], until=10.2)[0], [])
        self.assertEqual(self._follow([(10, self._track(2))], next_video=10.2)[0], [])

    def test_going_back_only_up_to_kodi_21(self):
        import xbmc
        from sharedlib import kodi, subtitles
        names = ('handle', '_video_player', '_playing_file', 'follow_changes', 'is_youtube')
        old = [getattr(subtitles, n) for n in names], kodi.kodi_version, kodi.log
        followed, at_start = [], []
        subtitles.handle = lambda seeks: at_start.append(seeks is not None) or 'ok'
        subtitles._video_player, subtitles.is_youtube = lambda: 1, lambda: False
        subtitles._playing_file, kodi.log = lambda: 'a.mkv', lambda *a: None
        subtitles.follow_changes = lambda *a: followed.append(kodi.kodi_version()[1])
        try:
            for major in (0, 21, 22):
                kodi.kodi_version = lambda: ('', major)
                subtitles._run(lambda: True, lambda: 0)
            subtitles.is_youtube, kodi.kodi_version = lambda: True, lambda: ('', 21)
            subtitles._run(lambda: True, lambda: 0)             # a trailer: not followed
        finally:
            for n, value in zip(names, old[0]):
                setattr(subtitles, n, value)
            kodi.kodi_version, kodi.log = old[1:]
        self.assertEqual(followed, [21])
        self.assertEqual(at_start, [False, True, False, True])

    def _start(self, times, streams=None, files=('a.mkv',), jumped_at=None, kodi_does_it=False, **fixed):
        """Starts a video in which Kodi has the subtitles off. `times` is the playing time at each look (the last one
        repeats). Returns the times the add-on jumped to, and what handle() says."""
        import xbmc
        from sharedlib import kodi, subtitles
        clock, went, times, files = [0.0], [], list(times), list(files)
        props = {'subtitles': streams or self.STREAMS[3:], 'currentsubtitle': {'index': 4}, 'subtitleenabled': False,
                 'currentaudiostream': {'language': 'eng', 'name': ''}, 'speed': 1, 'canseek': True, 'live': False}
        props.update(fixed)

        def rpc(method, params=None):
            return {'Player.GetActivePlayers': [{'type': 'video', 'playerid': 1}],
                    'Settings.GetSettingValue': {'value': 'Portuguese'},
                    'Player.GetProperties': props}.get(method, 'OK')

        class Player(object):
            def getPlayingItem(self):
                return types.SimpleNamespace(getPath=lambda: 'nfs://pc/a.mkv')

            def getPlayingFile(self):
                return files.pop(0) if len(files) > 1 else files[0]

            def getTime(self):
                return times.pop(0) if len(times) > 1 else times[0]

            def seekTime(self, seconds):
                went.append(round(seconds, 2))

        def sleep(seconds):
            clock[0] += seconds
        names = ('Player', 'getLocalizedString')
        old = [getattr(xbmc, n, None) for n in names], kodi.rpc, subtitles.settings, subtitles.time
        xbmc.Player, xbmc.getLocalizedString = Player, lambda n: '(External)'
        kodi.rpc, subtitles.settings = rpc, lambda: (True, ['pt-pt', 'pt-br', 'en'], 0.0)
        subtitles.time = types.SimpleNamespace(sleep=sleep, monotonic=lambda: clock[0])
        try:
            seeks = None if kodi_does_it else lambda: int(jumped_at is not None and clock[0] >= jumped_at)
            return went, subtitles.handle(seeks)
        finally:
            for n, value in zip(names, old[0]):
                setattr(xbmc, n, value)
            kodi.rpc, subtitles.settings, subtitles.time = old[1:]

    def test_goes_back_at_the_start_after_setting_the_track(self):
        # KODI SALA, 22 December 2026: Kodi had the right track but off, so its first seconds had no subtitles.
        went, done = self._start([0.4, 0.6])
        self.assertEqual(went, [0.0])
        self.assertIn('track 4 chosen', done)
        self.assertIn('went back 1 s from 0.6 s', done)

    def test_going_back_at_the_start_keeps_the_place_of_a_resumed_video(self):
        self.assertEqual(self._start([1200.0, 1200.2])[0], [1199.2])
        self.assertEqual(self._start([0.0, 0.0, 1200.0, 1200.2])[0], [1199.2])      # not known yet at first

    def test_does_not_go_back_at_the_start_when_there_is_no_need(self):
        self.assertEqual(self._start([0.4, 0.6], subtitleenabled=True)[0], [])      # already in use
        self.assertEqual(self._start([0.4, 0.6], kodi_does_it=True)[0], [])         # Kodi 22
        self.assertEqual(self._start([0.4, 0.6], jumped_at=0.1)[0], [])
        self.assertEqual(self._start([0.4, 0.6], live=True)[0], [])
        self.assertEqual(self._start([0.4, 0.6], canseek=False)[0], [])
        self.assertEqual(self._start([0.4, 0.4])[0], [])                            # paused: it gives up
        self.assertEqual(self._start([0.4, 0.6], files=('a.mkv', 'a.mkv', 'b.mkv'))[0], [])
        external = [dict(self.STREAMS[4], name='a.en.srt (External)')]
        self.assertEqual(self._start([0.4, 0.6], streams=external)[0], [])

    # ------------------------------------------------ the region read from the file (mkvtags.py)
    @staticmethod
    def _mkv(tracks, before=b'', with_tracks=True):
        """A minimal Matroska file; `tracks` is a list of (type, LanguageIETF or None)."""
        def el(ident, content):
            return bytes.fromhex(ident) + struct.pack('>Q', len(content) | 1 << 56) + content
        entries = b''.join(el('AE', el('83', bytes([kind])) + el('22B59C', b'por') +
                              (el('22B59D', region.encode()) if region is not None else b''))
                           for kind, region in tracks)
        body = before + (el('1654AE6B', entries) if with_tracks else b'') + el('1F43B675', b'video')
        # The segment has an unknown size, as in files written while they are recorded.
        return el('1A45DFA3', b'head') + bytes.fromhex('18538067') + b'\x01' + b'\xff' * 7 + body

    @staticmethod
    def _regions(data, reads=None):
        from sharedlib import mkvtags

        def read(pos, count):
            if reads is not None:
                reads.append((pos, count))
            return data[pos:pos + count]
        return mkvtags.subtitle_regions(read)

    TWO = [{'index': 0, 'language': 'eng', 'name': '', 'isforced': False, 'isimpaired': False},
           {'index': 1, 'language': 'por', 'name': '', 'isforced': False, 'isimpaired': False},
           {'index': 2, 'language': 'por', 'name': '', 'isforced': False, 'isimpaired': False}]

    def test_reads_the_regions_of_the_subtitle_tracks_only(self):
        data = self._mkv([(1, 'en'), (2, 'pt-BR'), (17, None), (17, 'pt-BR'), (17, 'pt-PT')])
        self.assertEqual(self._regions(data), ['', 'pt-BR', 'pt-PT'])

    def test_jumps_over_what_comes_before_the_track_list(self):
        void = b'\xec' + struct.pack('>Q', 5000000 | 1 << 56) + bytes(5000000)
        reads = []
        self.assertEqual(self._regions(self._mkv([(17, 'pt-PT')], before=void), reads), ['pt-PT'])
        self.assertLess(sum(count for _, count in reads), 200000)       # not the 5 MB in between

    def test_gives_up_on_files_it_cannot_read(self):
        from sharedlib import mkvtags
        good = self._mkv([(17, 'pt-BR'), (17, 'pt-PT')])
        cases = [b'', b'\x00' * 100, b'\x00\x00\x00\x20ftypisom' + bytes(100), self._mkv([], with_tracks=False)]
        cases += [good[:n] for n in range(0, good.index(bytes.fromhex('1F43B675')), 3)]     # cut short anywhere
        for data in cases:
            with self.assertRaises(mkvtags.MkvError):
                self._regions(data)

    def _pick(self, streams, order, data=None, error=None, playing_after='a.mkv'):
        """pick_track() with `data` as the file being played. Returns (track set or None, opened, log lines)."""
        import xbmc
        import xbmcvfs
        from sharedlib import kodi, subtitles
        chosen, opened, lines = [], [], []

        class File(object):
            def __init__(self, path):
                opened.append(path)
                if error:
                    raise error
                self.pos = 0

            def seek(self, pos, whence):
                self.pos = pos
                return pos

            def readBytes(self, count):
                return bytearray(data[self.pos:self.pos + count])

            def close(self):
                opened.append('closed')

        def rpc(method, params=None):
            if method == 'Player.SetSubtitle':
                chosen.append(params['subtitle'])
            return {'Settings.GetSettingValue': {'value': 'Portuguese'},
                    'Player.GetProperties': {'subtitles': streams, 'currentaudiostream': {'language': 'eng'}}}.get(method)
        old = (kodi.rpc, kodi.log, subtitles._playing_file, getattr(xbmcvfs, 'File', None),
               getattr(xbmc, 'getLocalizedString', None))
        kodi.rpc, kodi.log = rpc, lambda message, *a: lines.append(message)
        subtitles._playing_file, xbmcvfs.File = lambda: playing_after, File
        xbmc.getLocalizedString = lambda n: '(External)'
        try:
            subtitles.pick_track(1, order, 'a.mkv')
        finally:
            (kodi.rpc, kodi.log, subtitles._playing_file, xbmcvfs.File, xbmc.getLocalizedString) = old
        return (chosen[0] if chosen else None), opened, lines

    def test_two_unnamed_portuguese_tracks_are_told_apart_by_the_file(self):
        # One Hundred Years of Solitude, The Rings of Power (21 December 2026): Brazil first, both just "por".
        data = self._mkv([(1, 'en'), (2, 'en'), (17, 'en'), (17, 'pt-BR'), (17, 'pt-PT')])
        chosen, opened, lines = self._pick(self.TWO, ['pt-pt', 'pt-br', 'en'], data)
        self.assertEqual((chosen, opened), (2, ['a.mkv', 'closed']))
        self.assertIn('regions read from the file', lines[0])
        self.assertEqual(self._pick(self.TWO, ['pt-br', 'pt-pt', 'en'], data)[0], 1)

    def test_the_file_is_not_opened_when_the_names_tell(self):
        for names in (('Brazilian', ''), ('Portuguese (Brazil)', 'Portuguese (Portugal)'), ('European', 'pt-PT SDH')):
            streams = [self.TWO[0], dict(self.TWO[1], name=names[0]), dict(self.TWO[2], name=names[1])]
            self.assertEqual(self._pick(streams, ['pt-pt', 'en'], b'')[1], [], names)

    def test_as_before_when_the_file_does_not_help(self):
        three = [(17, 'en'), (17, None), (17, None)]
        cases = [dict(data=b'not a video'), dict(error=RuntimeError('no such file')), dict(data=self._mkv(three)),
                 dict(data=self._mkv([(17, 'pt-BR'), (17, 'pt-PT')])),                 # another number of tracks
                 dict(data=self._mkv([(17, 'pt-BR'), (17, 'en'), (17, 'pt-PT')]))]     # another order
        for case in cases:
            self.assertEqual(self._pick(self.TWO, ['pt-pt', 'pt-br', 'en'], **case)[0], 1, case)

    def test_subtitles_from_their_own_file_do_not_count(self):
        data = self._mkv([(17, 'en'), (17, 'pt-BR'), (17, 'pt-PT')])
        outside = {'index': 3, 'language': 'eng', 'name': 'film.en.srt (External)', 'isforced': False,
                   'isimpaired': False}
        self.assertEqual(self._pick(self.TWO + [outside], ['pt-pt', 'en'], data)[0], 2)

    def test_track_left_alone_when_the_video_changed_while_reading(self):
        data = self._mkv([(17, 'en'), (17, 'pt-BR'), (17, 'pt-PT')])
        self.assertIsNone(self._pick(self.TWO, ['pt-pt'], data, playing_after='b.mkv')[0])

    def test_settings_list_the_same_languages(self):
        import re as _re
        from sharedlib import subtitles
        xml = open(os.path.join(ROOT, 'addon', 'service.sharedlibrary', 'resources', 'settings.xml'),
                   encoding='utf-8').read()
        values = _re.search(r'id="sub_lang1"[^>]*values="([^"]+)"', xml).group(1).split('|')
        self.assertEqual(len(values), len(subtitles.LANGUAGES))
        self.assertEqual(values[-1], 'None')
        self.assertEqual(subtitles.LANGUAGES[-1], '')

if __name__ == '__main__':
    unittest.main()


class NetCheckTests(unittest.TestCase):
    def test_memory_buffer_and_verdict(self):
        from sharedlib import netcheck
        self.assertEqual(netcheck.ram_mb('1872MB'), 1872)
        self.assertEqual(netcheck.ram_mb('2.5GB'), 2560)
        self.assertEqual(netcheck.ram_mb(''), 0)
        self.assertEqual(netcheck.buffer_for(1872), 256)          # 2 GB TV, network unknown or tight: biggest
        self.assertEqual(netcheck.buffer_for(1872, 1.2), 256)
        self.assertEqual(netcheck.buffer_for(1872, 4.0), 128)     # plenty of network: smaller is enough
        self.assertEqual(netcheck.buffer_for(1200), 128)
        self.assertEqual(netcheck.buffer_for(800), 64)
        self.assertEqual(netcheck.buffer_for(0), 128)             # memory unknown
        self.assertEqual([netcheck.verdict(m) for m in (None, 3, 1.2, 0.8)], ['unknown', 'ok', 'tight', 'slow'])

    def test_heaviest_film_and_read_speed(self):
        from sharedlib import netcheck
        movies = {'movies': [
            {'file': 'nfs://pc/m/a.mkv', 'streamdetails': {'video': [{'width': 3840, 'duration': 1000}]}},
            {'file': 'nfs://pc/m/b.mp4', 'streamdetails': {'video': [{'width': 3840, 'duration': 2000}]}},
            {'file': 'nfs://pc/m/c.mkv', 'streamdetails': {'video': [{'width': 1920, 'duration': 100}]}},
            {'file': 'stack://x', 'streamdetails': {'video': [{'width': 3840, 'duration': 10}]}},
            {'file': 'nfs://pc/m/d.mkv', 'streamdetails': {'video': []}},
        ]}
        sizes = {'nfs://pc/m/a.mkv': 3000000000, 'nfs://pc/m/b.mp4': 8000000000, 'nfs://pc/m/c.mkv': 10 ** 8}
        best = netcheck.heaviest_film(rpc=lambda m, p=None: movies, stat=lambda p: sizes[p])
        self.assertEqual(best, ('nfs://pc/m/b.mp4', 4000000.0, 8000000000))

        class F(object):
            def __init__(self, path):
                self.reads, self.pos = 0, None

            def seek(self, pos, whence):
                self.pos = pos

            def readBytes(self, n):
                self.reads += 1
                return b'x' * n if self.reads <= 4 else b''

            def close(self):
                pass
        t = {'now': 0.0}

        def clock():
            t['now'] += 0.5       # every look at the clock: half a second later
            return t['now']
        bps = netcheck.measure_read('f', 8000000000, playing=lambda: False, opener=F, clock=clock)
        self.assertAlmostEqual(bps, 4 * netcheck.CHUNK / 3.0)   # 4 MB in 3 s (6 looks at the clock after the start)
        self.assertIsNone(netcheck.measure_read('f', 10, playing=lambda: True, opener=F))   # a video started

    def test_summary_and_auto_buffer_applied(self):
        from sharedlib import kodi, netcheck, service_main
        r = {'ts': 0, 'ram_mb': 1872, 'buffer_mb': 256, 'read_bps': 2.6e6, 'need_bps': 3.4e6, 'verdict': 'slow',
             'film': 'b.mp4'}
        self.assertEqual(netcheck.summary(r), '256 MB | read 2.6 MB/s, heaviest film needs 3.4 MB/s: TOO SLOW')
        self.assertIn('Too slow', netcheck.details(r))
        self.assertTrue(netcheck.due(None) and netcheck.due({'ts': 0}, now=86400) and not netcheck.due({'ts': 0}, now=3600))
        value, store = {'v': 128}, {'video_buffer.json': {'applied': 128}}     # was on the old default, 128 MB

        def rpc(method, params=None):
            if method == 'Settings.GetSettingValue':
                return {'value': value['v']}
            value['v'] = params['value']
            return True
        old = (kodi.rpc, kodi.log, kodi.setting_int, kodi.load_json, kodi.save_json, netcheck.last)
        kodi.rpc, kodi.log = rpc, (lambda *a, **k: None)
        kodi.setting_int = lambda key, default=0: default          # never changed: the new default, Automatic
        kodi.load_json = lambda name, default=None: store.get(name, default)
        kodi.save_json = lambda name, data: store.__setitem__(name, data)
        netcheck.last = lambda: r
        try:
            self.assertTrue(service_main.Service.ensure_video_buffer())
            self.assertEqual((value['v'], store['video_buffer.json']), (256, {'applied': 256, 'mode': 'auto'}))
            self.assertFalse(service_main.Service.ensure_video_buffer())
            r['buffer_mb'] = 128                                        # a new check found another size
            self.assertTrue(service_main.Service.ensure_video_buffer())
            self.assertEqual(value['v'], 128)
        finally:
            kodi.rpc, kodi.log, kodi.setting_int, kodi.load_json, kodi.save_json, netcheck.last = old


class ImdbLoadTests(unittest.TestCase):
    """The IMDb ratings load in the background, so a new movie does not hold up the library update (1.5.90)."""

    def setUp(self):
        from sharedlib import imdbload, kodi
        self.il, self.kodi = imdbload, kodi
        self.saved = (sys.modules.get('imdbratings'), kodi.log, kodi.is_playing, imdbload._thread)
        self.calls, self.logs = [], []
        self.module = types.ModuleType('imdbratings')
        self.module.dataset_date = lambda: 'Tue, 22 Dec 2026 00:38:06 GMT'
        self.module.refresh = lambda abort=None: self.calls.append(abort) or True
        sys.modules['imdbratings'] = self.module
        kodi.log = lambda msg, level=1: self.logs.append(msg)
        kodi.is_playing = lambda: False
        imdbload._thread = None

    def tearDown(self):
        module, self.kodi.log, self.kodi.is_playing, self.il._thread = self.saved
        if module is None:
            sys.modules.pop('imdbratings', None)
        else:
            sys.modules['imdbratings'] = module

    def test_loads_and_stops_for_a_video(self):
        self.assertTrue(self.il.load())
        self.assertEqual(self.calls, [self.kodi.is_playing])

    def test_nothing_to_do(self):
        self.module.dataset_date = lambda: None         # first load ever: left to the scraper, which waits for it
        self.assertFalse(self.il.load())
        sys.modules['imdbratings'] = None               # not installed on this TV
        self.assertFalse(self.il.load())
        self.assertEqual((self.calls, self.logs), ([], []))

    def test_an_error_is_logged_and_goes_no_further(self):
        def fail(abort=None):
            raise OSError('disk full')
        self.module.refresh = fail
        self.assertFalse(self.il.load())
        self.assertIn('disk full', self.logs[0])

    def test_one_load_at_a_time(self):
        go = threading.Event()
        self.module.refresh = lambda abort=None: self.calls.append(1) or go.wait(10)
        t = self.il.start()
        self.assertIsNone(self.il.start())
        go.set()
        t.join(10)
        self.assertEqual(self.calls, [1])
        self.il.start().join(10)
        self.assertEqual(self.calls, [1, 1])

    def test_starts_before_the_update_and_not_for_a_clean(self):
        from sharedlib import service_main
        saved, order = (self.il.start, self.kodi.rpc), []
        try:
            self.il.start = lambda: order.append('ratings')
            self.kodi.rpc = lambda method, params=None: order.append(method)
            svc = service_main.Service()
            svc.start_task(None, 'scan', 'dev1')
            svc.start_task(None, 'clean', 'dev1')
            self.assertEqual(order, ['ratings', 'VideoLibrary.Scan', 'VideoLibrary.Clean'])
            svc.onScanStarted('music')
            svc.onScanStarted('video')                  # an update started by hand
            self.assertEqual(order[3:], ['ratings'])
        finally:
            self.il.start, self.kodi.rpc = saved

    def test_the_ratings_module_is_an_optional_dependency(self):
        import xml.etree.ElementTree as ET
        root = ET.parse(os.path.join(ROOT, 'addon', 'service.sharedlibrary', 'addon.xml')).getroot()
        found = [i for i in root.iter('import') if i.get('addon') == 'script.module.imdbratings']
        self.assertEqual([i.get('optional') for i in found], ['true'])


class RematchTests(unittest.TestCase):
    """"Fix match" of the PC dashboard, carried out by a TV."""
    REQUEST = {'id': '3', 'show_id': '12', 'path': "nfs://pc/G/SERIES/Cien a\u00f1os's/", 'title': 'Solitude', 'tmdb_id': '207333'}

    class Conn(object):
        """Answers by the first text found in the query; remembers every query."""
        affected_rows = 1

        def __init__(self, answers):
            self.answers, self.sql = answers, []

        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

        def query(self, sql, params=None):
            sql = mysql.format_query(sql, params)
            self.sql.append(sql)
            self.affected_rows = 1
            for text, rows in self.answers:
                if text in sql:
                    if isinstance(rows, int):
                        self.affected_rows, rows = rows, []
                    return rows
            return []

        def scalar(self, sql, params=None):
            rows = self.query(sql, params)
            return list(rows[0].values())[0] if rows else None

        def sent(self, text):
            return [q for q in self.sql if text in q]

    def test_outcome(self):
        from sharedlib import rematch
        show = {'id': 40, 'tmdb': '207333', 'episodes': 16}
        self.assertIsNone(rematch.outcome(self.REQUEST, None, 50))                       # removed, not back yet
        self.assertIsNone(rematch.outcome(self.REQUEST, dict(show, id=12), 50))          # Kodi has not started
        self.assertIsNone(rematch.outcome(self.REQUEST, show, 1))                        # still adding episodes
        self.assertEqual(rematch.outcome(self.REQUEST, show, 5), (True, '16 episodes in the library.', 40))
        self.assertFalse(rematch.outcome(self.REQUEST, dict(show, tmdb='9'), 5)[0])
        self.assertIsNone(rematch.outcome(self.REQUEST, dict(show, episodes=0), 5))      # waits longer when empty
        self.assertFalse(rematch.outcome(self.REQUEST, dict(show, episodes=0), 24)[0])

    def test_guard_room(self):
        def room(episodes, used, allowed='0'):
            return server.guard_room(self.Conn([
                ('guard_override', [{'a': allowed}]),
                ('guard_config', [{'tbl': 'tvshow', 'max_deletes': '5', 'used': '0'},
                                  {'tbl': 'episode', 'max_deletes': '200', 'used': str(used)}])]), episodes)
        self.assertEqual(room(16, 0), 'ok')
        self.assertEqual(room(200, 0), 'ok')
        self.assertEqual(room(16, 190), 'wait')
        self.assertEqual(room(201, 0), 'never')
        self.assertEqual(room(201, 0, allowed='1'), 'ok')

    def _start(self, *answers):
        from sharedlib import kodi, rematch
        conn, ran = self.Conn(list(answers)), []
        saved = kodi.device_name, rematch.run
        try:
            kodi.device_name = lambda: 'KODI SALA'
            rematch.run = lambda request, db, device_id, abort: ran.append(request['id'])
            t = rematch.start_next(conn, 'myvideos131', 'dev1', lambda s: False)
            if t:
                t.join(5)
        finally:
            kodi.device_name, rematch.run = saved
        return conn, ran

    def test_claims_only_when_it_is_safe(self):
        pending = ("IN ('pending', 'waiting') AND db_name", [self.REQUEST])
        show = ('tvshowlinkpath', [{'id': '12', 'tmdb': '1', 'episodes': '8'}])
        limits = ('guard_config', [{'tbl': 'episode', 'max_deletes': '200', 'used': '0'}])
        conn, ran = self._start(pending, show, limits)
        self.assertEqual(ran, ['3'])
        self.assertIn("status IN ('pending', 'waiting')", conn.sent("SET status = 'running'")[0])      # atomic: one TV gets it
        self.assertEqual(self._start()[1], [])                                           # nothing asked
        for refused in ("WHERE task = 'clean' AND (", "WHERE task = 'scan' AND (", "SET status = 'running'"):
            conn, ran = self._start(pending, show, limits, (refused, 0))                 # busy, or another TV got it
            self.assertEqual(ran, [], refused)
            self.assertEqual(bool(conn.sent('SET lease_owner = NULL')), 'clean' not in refused, refused)
        conn, ran = self._start(pending, ('tvshowlinkpath', [{'id': '13', 'tmdb': '1', 'episodes': '8'}]), limits)
        self.assertEqual(ran, [])                                                        # another show there now
        self.assertTrue(conn.sent("SET status = 'failed', result = 'The show changed"))
        conn, ran = self._start(pending, ('tvshowlinkpath', [{'id': '12', 'tmdb': '1', 'episodes': '300'}]), limits)
        self.assertEqual(ran, [])
        self.assertTrue(conn.sent('Allow a mass removal and try again'))

    def _run(self, shows, rpc_error=None, abort=lambda s: False):
        from sharedlib import actions, kodi, rematch
        conn, calls = self.Conn([('playCount > 0', [{'path': 'p/', 'file': "it's.mkv", 'plays': '2', 'last': '2026-12-01 21:00:00'}]),
                                 ('information_schema.ROUTINES', [{'n': '1'}])]), []
        saved = actions.current_cfg, kodi.rpc, kodi.log, kodi.device_name, server.connect, server.show_at

        def rpc(method, params=None):
            calls.append((method, params))
            if rpc_error:
                raise kodi.RpcError(rpc_error)
        try:
            actions.current_cfg = lambda: {'host': 'pc'}
            kodi.rpc, kodi.log, kodi.device_name = rpc, lambda *a, **k: None, lambda: 'KODI SALA'
            server.connect = lambda cfg, timeout=8.0: conn
            server.show_at = lambda c, db, path: shows.pop(0) if len(shows) > 1 else shows[0]
            rematch.run(self.REQUEST, 'myvideos131', 'dev1', abort)
        finally:
            actions.current_cfg, kodi.rpc, kodi.log, kodi.device_name, server.connect, server.show_at = saved
        return conn, calls

    def test_refreshes_waits_and_reports(self):
        new = {'id': 40, 'tmdb': '207333', 'episodes': 16}
        conn, calls = self._run([{'id': 12, 'tmdb': '1', 'episodes': 8}, None, dict(new, episodes=3), new])
        self.assertEqual(calls, [('VideoLibrary.RefreshTVShow', {'tvshowid': 12, 'ignorenfo': False, 'refreshepisodes': True})])
        done = conn.sent("SET status = 'done'")
        self.assertEqual(len(done), 1)
        self.assertIn('16 episodes in the library.', done[0])
        self.assertIn('new_show_id = 40', done[0])
        put_back = conn.sent('UPDATE `myvideos131`.files')[0]                # only where Kodi lost it
        self.assertIn('IFNULL(f.playCount, 0) = 0', put_back)
        self.assertIn("it\\'s.mkv", put_back)
        self.assertTrue(conn.sent('log_activity'))
        self.assertEqual(len(conn.sent('SET lease_owner = NULL')), 2)        # scan and clean are free again

    RENAMES = {'undo': False, 'sonarr': [9], 'files': [
        {'dir': 'Season 01/', 'old': 'S - S01E16.mkv', 'new': 'S - S02E08.mkv', 'video': True, 'plays': 1, 'last': '2026-12-01 21:00:00'},
        {'dir': 'Season 01/', 'old': 'S - S01E16.srt', 'new': 'S - S02E08.srt', 'video': False, 'plays': 0, 'last': ''}]}

    def test_renamed_files_keep_what_kodi_knows(self):
        from sharedlib import rematch
        self.assertEqual(rematch.renamed_files(self.REQUEST), [])            # setup before schema 11, or nothing renamed
        self.assertEqual(rematch.renamed_files(dict(self.REQUEST, renames=None)), [])
        request = dict(self.REQUEST, renames=json.dumps(self.RENAMES))
        files = rematch.renamed_files(request)
        self.assertEqual([f['path'] for f in files], [self.REQUEST['path'] + 'Season 01/'])     # the video only
        conn = self.Conn([("strFilename = 'S - S01E16.mkv'", [{'idFile': '70'}])])
        watched = rematch._watched(conn, 'myvideos131', request, files)
        moved = conn.sent('SET strFilename')
        self.assertEqual(moved, ["UPDATE `myvideos131`.files SET strFilename = 'S - S02E08.mkv' WHERE idFile = 70"])
        self.assertLess(conn.sql.index(moved[0]), conn.sql.index(conn.sent('playCount > 0')[0]))
        self.assertEqual(watched[-1]['file'], 'S - S02E08.mkv')              # also when a clean removed the old record
        self.assertEqual(watched[-1]['plays'], 1)

    def test_move_files(self):
        def move(found, *pairs):
            conn = self.Conn([("strFilename = '%s'" % n, [{'idFile': str(i)}]) for n, i in found.items()])
            n = server.move_files(conn, 'myvideos131', [{'path': 'p/', 'old': a, 'new': b} for a, b in pairs])
            return n, [q.split('SET ')[1] for q in conn.sent('SET strFilename')]
        self.assertEqual(move({'a': 1}, ('a', 'b')), (1, ["strFilename = 'b' WHERE idFile = 1"]))
        self.assertEqual(move({'a': 1, 'b': 2}, ('a', 'b')), (0, []))        # Kodi already knows the new name
        self.assertEqual(move({}, ('a', 'b')), (0, []))                      # it was never in the library
        self.assertEqual(move({'a': 1, 'b': 2}, ('a', 'b'), ('b', 'a'))[0], 2)       # two files swap numbers

    def test_failures_are_reported_and_closing_kodi_is_not(self):
        conn, _ = self._run([None], rpc_error='Invalid params')
        self.assertIn('Kodi refused the refresh', conn.sent("SET status = 'failed'")[0])
        conn, _ = self._run([None], abort=lambda s: True)
        self.assertEqual(conn.sent('SET status'), [])


class MenuTests(unittest.TestCase):
    def test_main_screen_order_and_tvs_summary(self):
        from sharedlib import actions, kodi, server
        clients = [
            {'device_id': 'a', 'name': 'SALA', 'mins': 1, 'kodi_major': 21},
            {'device_id': 'b', 'name': 'PAIS', 'mins': 2, 'kodi_major': 21},
            {'device_id': 'c', 'name': 'OLD', 'mins': 900, 'kodi_major': 20},
        ]
        saved_s = {n: getattr(server, n) for n in ('all_clients', 'now_playing_supported', 'now_playing_all',
                                                   'video_db_name', 'library_totals', 'guard_status', 'blocked_count')}
        saved_a = {n: getattr(actions, n) for n in ('current_cfg', '_with_conn', '_updates_info', '_backup_summary',
                                                    '_history_summary')}
        saved_k = (kodi.state, kodi.kodi_version, kodi.device_name)
        server.all_clients = lambda conn: clients
        server.now_playing_supported = lambda conn: True
        server.now_playing_all = lambda conn: {'b': {'title': 'Film (2025)'}}
        server.video_db_name = lambda conn, major, versions: 'myvideos131'
        server.library_totals = lambda conn, db: {'movies': 1, 'tvshows': 2, 'episodes': 3}
        server.guard_status = lambda conn: ({}, {})
        server.blocked_count = lambda conn: 0
        actions.current_cfg = lambda: {'host': 'pc'}
        actions._with_conn = lambda fn: fn(None)
        actions._updates_info = lambda conn: ('u', [])
        actions._backup_summary = actions._history_summary = lambda conn: 's'
        kodi.state = lambda: {'device_id': 'a'}
        kodi.kodi_version = lambda: ('21.2', 21)
        kodi.device_name = lambda: 'SALA'
        try:
            rows = actions.dashboard_rows()
            self.assertEqual([r[0] for r in rows],
                             ['Library', 'History', 'TVs', 'Library updates', 'Backups', 'Safeguards', 'This TV'])
            tvs = rows[2][1]
            self.assertTrue(tvs.startswith('3 TVs  |  2 on now  |  '), tvs)
            self.assertIn('Film (2025) on PAIS', tvs)
            self.assertIn('different Kodi version: OLD', tvs)
        finally:
            for n, f in saved_s.items():
                setattr(server, n, f)
            for n, f in saved_a.items():
                setattr(actions, n, f)
            kodi.state, kodi.kodi_version, kodi.device_name = saved_k


class EmptyShowsConn(object):
    """The library (shows: id -> title, folder), the removals recorded and the lease, as the server would answer."""
    def __init__(self, shows, log=(), used=0, limit=5, lease=1, refuses=()):
        self.shows, self.log, self.used, self.limit, self.lease = dict(shows), list(log), used, limit, lease
        self.refuses, self.affected_rows, self.sql = refuses, 0, []
        self.allowed, self.scanning, self.permissions = False, False, []

    def query(self, sql, params=None):
        self.sql.append(sql)
        if 'GROUP_CONCAT' in sql:
            return [{'idShow': str(i), 'title': t, 'paths': p} for i, (t, p) in sorted(self.shows.items())]
        if "tbl = 'episode'" in sql:
            return [{'info': i, 'since': d, 'days': str(n)} for i, d, n in self.log]
        if 'guard_config' in sql:
            return [{'max_deletes': str(self.limit), 'window_min': '30'}]
        if 'guard_override' in sql:
            return [{'active': '1' if self.allowed else '0'}]
        if 'allow_mass_delete' in sql:
            self.allowed = params[0] > 0
            self.permissions.append(params[0])
        self.affected_rows = self.lease if 'lease_owner = %s, lease_until' in sql else 1
        return []

    def scalar(self, sql, params=None):
        self.sql.append(sql)
        if "tbl = 'tvshow'" in sql:
            return str(self.used)
        if 'WHERE idShow' in sql:
            return '1' if params[0] in self.shows else '0'
        if 'AND NOT (lease_until' in sql:
            return '1' if self.scanning else '0'
        return None


class EmptyShowsTests(unittest.TestCase):
    ROOT = 'nfs://pc/tv/'

    def setUp(self):
        from sharedlib import actions, emptyshows, kodi, xmlfiles as xf
        self.es, self.kodi = emptyshows, kodi
        vfs = sys.modules['xbmcvfs']
        saved = (kodi.load_json, kodi.save_json, kodi.rpc, kodi.log, kodi.device_name, xf.read_video_sources,
                 actions.sources_path, server.log_event, getattr(vfs, 'exists', None))

        def restore():
            (kodi.load_json, kodi.save_json, kodi.rpc, kodi.log, kodi.device_name, xf.read_video_sources,
             actions.sources_path, server.log_event, vfs.exists) = saved
        self.addCleanup(restore)
        self.file, self.folders, self.events, self.removed = {}, set(), [], []
        kodi.load_json = lambda name, default=None: dict(self.file) or default
        kodi.save_json = lambda name, data: self.file.update(data)
        kodi.log = lambda *a, **k: None
        kodi.device_name = lambda: 'SALA'
        xf.read_video_sources = lambda path: [{'name': 'TV', 'path': self.ROOT}]
        actions.sources_path = lambda: ''
        server.log_event = lambda conn, kind, item, detail='': self.events.append((kind, item))
        vfs.exists = lambda p: p in self.folders

    def _library(self, n=6, **kw):
        conn = EmptyShowsConn({i: ('Show %d' % i, self.ROOT + 'Show %d/' % i) for i in range(1, n + 1)}, **kw)

        def rpc(method, params=None):
            i = params['tvshowid']
            if method == 'VideoLibrary.RemoveTVShow':
                self.removed.append(i)
                if i not in conn.refuses and (conn.used < conn.limit or conn.allowed):    # the safeguard's rule
                    del conn.shows[i]
                    conn.used += 1
                return 'OK'
            return {'tvshowdetails': {'title': conn.shows[i][0], 'episode': self.episodes.get(i, 0)}}
        self.episodes = {}
        self.kodi.rpc = rpc
        return conn

    def _remove(self, conn, ids, ok=lambda: True, by_hand=True, step=None):
        shows = [s for s in server.empty_shows(conn, 'db') if s['id'] in ids]
        return self.es.remove(conn, 'myvideos131', 'dev1', shows, ok, by_hand, step)

    def test_date_comes_from_the_last_episode_removed(self):
        conn = EmptyShowsConn({1: ('Dark', 'a\nb'), 2: ('Dark Matter', 'c'), 3: ('No record', '')}, log=[
            ('ksl-guard-v2 | Dark Matter S01E02 - Trip S01E01', '2026-11-20', 32),
            ('ksl-guard-v2 | dark S03E08', '2026-10-01', 82),
            ('ksl-guard-v2 | Dark S01E01 - Secrets', '2026-09-01', 112), ('ksl-guard-v1', '2026-08-01', 143)])
        shows = {s['title']: s for s in server.empty_shows(conn, 'myvideos131')}
        self.assertEqual((shows['Dark']['since'], shows['Dark']['days'], shows['Dark']['paths']),
                         ('2026-10-01', 82, ['a', 'b']))
        self.assertEqual(shows['Dark Matter']['days'], 32)
        self.assertEqual((shows['No record']['days'], shows['No record']['paths']), (None, []))
        self.assertEqual([s['title'] for s in self.es.due(shows.values(), 60)], ['Dark'])   # no date: never automatic
        self.assertEqual(self.es.due(shows.values(), 0), [])

    def test_folder_state(self):
        sources = [{'path': 'nfs://PC/tv'}]
        self.folders = {'nfs://pc/tv/Here/', 'nfs://pc/tv/'}
        for paths, state in ((['nfs://pc/tv/Gone/'], 'gone'), (['nfs://pc/tv/Here/'], 'present'),
                             (['nfs://pc/tv/Gone/', 'nfs://pc/tv/Here/'], 'present'), (['nfs://pc/tv/'], 'outside'),
                             (['nfs://pc/tv2/Gone/'], 'outside'), ([], 'outside')):
            self.assertEqual(self.es.folder_state(paths, sources), state, paths)

    def test_chosen_by_hand_go_all_at_once(self):
        conn = self._library(7)
        res = self._remove(conn, range(1, 8))
        self.assertEqual((len(res['removed']), res['stopped'], conn.shows), (7, '', {}))
        # The first four fit under the limit; for each of the others the safeguard is paused and put back.
        self.assertEqual(conn.permissions, [1, 0] * 3)
        self.assertFalse(conn.allowed)
        self.assertEqual([k for k, _ in self.events], ['cleanup'])

    def test_a_permission_given_by_the_user_is_left_alone(self):
        conn = self._library(6)
        conn.allowed = True
        self.assertEqual(len(self._remove(conn, range(1, 7))['removed']), 6)
        self.assertEqual((conn.permissions, conn.allowed), ([], True))

    def test_the_safeguard_is_put_back_when_kodi_fails(self):
        conn = self._library(1, used=5)
        rpc = self.kodi.rpc

        def broken(method, params=None):
            if method == 'VideoLibrary.RemoveTVShow':
                raise self.kodi.RpcError('boom')
            return rpc(method, params)
        self.kodi.rpc = broken
        self.assertRaises(self.kodi.RpcError, self._remove, conn, [1])
        self.assertEqual((conn.permissions, conn.allowed), ([1, 0], False))
        self.assertTrue([q for q in conn.sql if 'lease_owner = NULL' in q])

    def test_can_be_stopped_half_way(self):
        conn = self._library(3)
        steps = []
        res = self._remove(conn, [1, 2, 3], step=lambda n, title: steps.append((n, title)) or n < 1)
        self.assertEqual((res['removed'], res['stopped'], steps), (['Show 1'], 'cancelled', [(0, 'Show 1'), (1, 'Show 2')]))

    def test_automatic_never_pauses_the_safeguard(self):
        conn = self._library(6)
        res = self._remove(conn, range(1, 7), by_hand=False)
        self.assertEqual((len(res['removed']), res['stopped'], conn.permissions), (4, 'limit', []))
        self.assertEqual(self._remove(conn, [5, 6], by_hand=False)['stopped'], 'limit')     # no room for now
        conn.used = 0
        self.assertEqual(self._remove(conn, [5, 6], by_hand=False)['removed'], ['Show 5', 'Show 6'])

    def test_the_old_queue_goes_all_at_once(self):
        conn = self._library(6)
        self.es.save(queue=[{'id': i, 'title': 'Show %d' % i} for i in range(1, 6)] + [{'id': 6, 'title': 'Other'}])
        self.assertEqual(self.es.run_queue(conn, 'db', 'dev1', lambda: False)['stopped'], 'sources')
        self.assertEqual(len(self.file['queue']), 6)                    # still waiting for a better moment
        self.assertEqual(len(self.es.run_queue(conn, 'db', 'dev1', lambda: True)['removed']), 5)
        self.assertEqual((self.file['queue'], list(conn.shows)), ([], [6]))     # 6 is another show now: kept

    def test_stays_under_the_limit_set_on_the_server(self):
        for used, limit, left in ((0, 5, 4), (3, 5, 1), (9, 5, 0), (0, 3, 2), (0, 1, 0), (0, 50, 4)):
            self.assertEqual(server.show_removals_left(EmptyShowsConn({}, used=used, limit=limit), 4), left)

    def test_kept_when_anything_does_not_fit(self):
        conn = self._library(3)
        self.assertEqual(self._remove(conn, [1, 2, 3], ok=lambda: False)['stopped'], 'sources')
        answers = [True, False]
        self.assertEqual(self._remove(conn, [1, 2, 3], ok=lambda: answers.pop(0))['stopped'], 'sources')  # meanwhile
        conn.lease = 0
        self.assertEqual(self._remove(conn, [1, 2, 3])['stopped'], 'busy')      # another TV is cleaning
        conn.lease, conn.scanning = 1, True
        self.assertEqual(self._remove(conn, [1, 2, 3])['stopped'], 'busy')
        conn.scanning = False
        shows = server.empty_shows(conn, 'db')
        self.folders = {self.ROOT + 'Show 1/'}                          # the folder is back
        self.episodes = {2: 1}                                          # Kodi has an episode of it now
        conn.shows[3] = ('Renamed', self.ROOT + 'Show 3/')              # the number is another show now
        res = self.es.remove(conn, 'db', 'dev1', shows, lambda: True, True)
        self.assertEqual((res['kept'], res['removed'], self.removed), (['Show 1', 'Show 2', 'Show 3'], [], []))

    def test_a_refused_removal_is_noticed(self):
        conn = self._library(2, refuses=(1,))
        res = self._remove(conn, [1, 2])
        self.assertEqual((res['failed'], res['removed'], res['stopped']), (['Show 1'], [], 'refused'))
        self.assertTrue([q for q in conn.sql if 'lease_owner = NULL' in q])     # the lease is always given back

    def test_automatic_only_when_on_and_old_enough(self):
        log = [('ksl-guard-v2 | Show 1 S01E01', '2026-11-01', 51), ('ksl-guard-v2 | Show 2 S01E01', '2026-12-10', 12)]
        conn = self._library(3, log=log)
        self.assertIsNone(self.es.run_auto(conn, 'db', 'dev1', lambda: True))   # off by default
        self.es.save(days=30)
        self.assertEqual(self.es.run_auto(conn, 'db', 'dev1', lambda: True)['removed'], ['Show 1'])
        self.file['days'] = 7                                           # not one of the choices
        self.assertEqual(self.es.load()['days'], 0)

    def test_service_looks_once_after_each_clean(self):
        from sharedlib import service_main
        saved = (server.last_finished, server.video_db_name, self.es.run_auto, self.es.run_queue, self.kodi.kodi_version)

        def res(stopped='', failed=()):
            return {'removed': ['A'], 'kept': [], 'failed': list(failed), 'stopped': stopped}
        calls, clean, result = [], ['2026-12-22 04:00:00'], [None]
        try:
            server.last_finished = lambda conn, task: clean[0]
            server.video_db_name = lambda *a: 'myvideos131'
            self.kodi.kodi_version = lambda: ('21.2', 21)
            self.es.run_auto = lambda *a: calls.append('auto') or result[0]
            self.es.run_queue = lambda *a: calls.append('queue') or result[0]
            svc = service_main.Service()
            svc.remove_empty_shows(None, 'dev1')
            self.assertEqual(calls, [])                                 # off and nothing waiting: nothing is asked
            self.es.save(days=30)
            result[0] = res('limit')
            svc.remove_empty_shows(None, 'dev1')
            result[0] = None
            svc.remove_empty_shows(None, 'dev1')                        # some were left: looks again
            svc.remove_empty_shows(None, 'dev1')                        # done until the next clean
            self.assertEqual(calls, ['auto', 'auto'])
            clean[0] = '2026-12-23 04:00:00'
            result[0] = res('refused', ['B'])
            self.assertRaises(RuntimeError, svc.remove_empty_shows, None, 'dev1')   # reported to the PC
            self.es.save(queue=[{'id': 1, 'title': 'C'}])
            svc.remove_empty_shows(None, 'dev1')                        # refused: waits half an hour
            self.assertEqual(calls, ['auto'] * 3)
            svc.empty_retry_at, result[0] = 0, res('busy')
            svc.remove_empty_shows(None, 'dev1')
            self.assertEqual(calls[-1], 'queue')
        finally:
            (server.last_finished, server.video_db_name, self.es.run_auto, self.es.run_queue,
             self.kodi.kodi_version) = saved

    def test_screen_choice(self):
        from sharedlib import actions, service_main
        gui = sys.modules['xbmcgui']
        conn = self._library(3)
        saved = (getattr(gui, 'Dialog', None), getattr(gui, 'DialogProgress', None), self.kodi.yesno, self.kodi.ok,
                 actions._item, actions._with_conn, service_main.Service.safe_to_clean, server.video_db_name,
                 self.kodi.kodi_version, self.kodi.state)
        shown, asked, said, bar = {}, [], [], []

        class Progress(object):
            def create(self, *a):
                bar.append('open')

            def update(self, percent, text):
                bar.append(text)

            def iscanceled(self):
                return False

            def close(self):
                bar.append('closed')

        class Dialog(object):
            def multiselect(self, heading, options, preselect=None, useDetails=False):
                shown.update(options=options, preselect=preselect)
                return [0, 1]

            def select(self, heading, options, preselect=-1):
                shown['days'] = options
                return 1
        shows = server.empty_shows(conn, 'db')
        shows[0].update(since='2026-11-01', days=51)
        shows[1].update(since='2026-12-21', days=1)
        try:
            gui.Dialog, gui.DialogProgress = Dialog, Progress
            actions._with_conn = lambda fn: fn(conn)
            service_main.Service.safe_to_clean = staticmethod(lambda c, what='': True)
            server.video_db_name = lambda *a: 'myvideos131'
            self.kodi.kodi_version = lambda: ('21.2', 21)
            self.kodi.state = lambda: {'device_id': 'dev1'}
            actions._item = lambda label, label2, icon, poster=None: (label, label2)
            self.kodi.ok = said.append
            self.kodi.yesno = lambda msg, **k: asked.append(msg) or len(asked) > 1
            actions._choose_empty_days()
            self.assertEqual((self.es.load()['days'], len(said)), (0, 1))       # not before the first choice by hand
            actions._choose_empty_shows(shows)
            self.assertEqual(shown['preselect'], [0])                           # only empty for 30 days or more
            self.assertEqual(shown['options'][1], ('Show 2', 'Empty since 2026-12-21 (1 day)'))
            self.assertEqual(self.removed, [])                                  # answered Cancel
            actions._choose_empty_shows(shows)
            self.assertEqual(self.removed, [1, 2])                              # at once, nothing waits
            self.assertEqual(bar, ['open', 'Removing 1 of 2: Show 1', 'Removing 2 of 2: Show 2', 'closed'])
            self.assertEqual(said[-1], '2 TV shows removed from the library.')
            self.assertIn('these 2 TV shows', asked[1])
            actions._choose_empty_days()
            self.assertEqual(self.es.load()['days'], 30)
        finally:
            service_main.Service.safe_to_clean = staticmethod(saved[6])
            (gui.Dialog, gui.DialogProgress, self.kodi.yesno, self.kodi.ok, actions._item, actions._with_conn, _,
             server.video_db_name, self.kodi.kodi_version, self.kodi.state) = saved


class NetworkStatusTests(unittest.TestCase):
    def test_status_text_and_old_default_moves_to_automatic(self):
        from sharedlib import kodi, netcheck, service_main
        r = {'ts': 0, 'ram_mb': 1872, 'buffer_mb': 256, 'read_bps': 11.8e6, 'need_bps': 3.4e6, 'verdict': 'ok'}
        t = netcheck.status_text(r, 256, True)
        self.assertTrue(t.startswith('Network: OK, read 11.8 MB/s, needs 3.4 MB/s, buffer 256 MB auto, checked '), t)
        self.assertNotIn('|', t)
        self.assertEqual(netcheck.status_text({'note': 'a|b'}, 128, False),
                         'Network: not measured (a/b), buffer 128 MB fixed')
        store, setting = {'video_buffer.json': {'applied': 128}}, {'video_buffer': '2'}
        had = getattr(kodi.ADDON, 'setSetting', None)
        old = (kodi.load_json, kodi.save_json, kodi.setting_int, kodi.log)
        kodi.load_json = lambda name, default=None: store.get(name, default)
        kodi.save_json = lambda name, data: store.__setitem__(name, data)
        kodi.setting_int = lambda key, default=0: int(setting.get(key, default))
        kodi.ADDON.setSetting = lambda key, value: setting.__setitem__(key, value)
        kodi.log = lambda *a, **k: None
        try:
            svc = service_main.Service.__new__(service_main.Service)
            svc.migrate_buffer_choice()
            self.assertEqual(setting['video_buffer'], '4')                 # old default: now Automatic
            setting['video_buffer'] = '2'
            svc.migrate_buffer_choice()
            self.assertEqual(setting['video_buffer'], '2')                 # only once: a later 128 MB choice stays
        finally:
            kodi.load_json, kodi.save_json, kodi.setting_int, kodi.log = old
            kodi.ADDON.setSetting = had

