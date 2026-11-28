# -*- coding: utf-8 -*-
"""Background service: keeps every TV in step, watches the safeguards, handles offline mode."""
import xbmc

from . import actions, discovery, kodi, library, server, xmlfiles
from .mysql import MySQLError

TICK_SECONDS = 300          # light heartbeat: one connection and a handful of indexed queries
GUARD_CHECK_EVERY = 12      # re-check the triggers every 12 ticks (1 hour)


class Service(xbmc.Monitor):
    def __init__(self):
        xbmc.Monitor.__init__(self)
        self.first_tick = True
        self.db_error_notified = False
        self.online_offer_made = False
        self.ticks = 0

    # -- Kodi callbacks ---------------------------------------------------
    def onScanFinished(self, library_name):
        if library_name == 'video':
            self.apply_pending_watched()

    def onCleanStarted(self, library_name):
        if library_name != 'video' or not actions.current_cfg():
            return
        if discovery.marker_reachable(kodi.state().get('marker_path')) is False:
            kodi.notify('Library clean while the NFS share is unreachable! The guard will block mass removals.',
                        error=True, ms=15000)

    def onCleanFinished(self, library_name):
        if library_name == 'video':
            self.check_blocks()

    # -- main loop ----------------------------------------------------------
    def run(self):
        kodi.log('Service started (version %s)' % kodi.ADDON_VERSION)
        if self.waitForAbort(15):
            return
        while not self.abortRequested():
            try:
                self.tick()
            except Exception as e:  # never let the service die
                kodi.log('Service error: %r' % e, xbmc.LOGERROR)
            if self.waitForAbort(TICK_SECONDS):
                break

    def tick(self):
        cfg = actions.current_cfg()
        st = kodi.state()
        if not cfg:
            self.tick_local(st)
            return
        version, major = kodi.kodi_version()
        try:
            conn = server.connect(cfg)
        except (MySQLError, OSError) as e:
            kodi.log('Cannot reach the server: %s' % e, xbmc.LOGWARNING)
            self.server_unreachable(cfg)
            return
        self.db_error_notified = False
        with conn:
            db = server.video_db_name(conn, major, kodi.VIDEO_DB_VERSIONS)
            server.heartbeat(conn, st['device_id'], kodi.device_name(), kodi.local_ip(), version, major,
                             db, kodi.ADDON_VERSION)
            if db and self.ticks % GUARD_CHECK_EVERY == 0:
                server.ensure_guard(conn, db)
            self.ticks += 1
            self.check_blocks(conn)
            # Startup checks may show dialogs: wait until nothing is playing.
            if self.first_tick and not kodi.is_playing():
                self.first_tick = False
                self.startup_checks(conn, st, version, major, db)

    # -- offline handling -----------------------------------------------------
    def server_unreachable(self, cfg):
        """At startup, offer the local library; later on, just warn once."""
        if self.first_tick and not kodi.is_playing():
            self.first_tick = False
            if kodi.yesno('The shared library server (%s) cannot be reached, so the library looks empty.\n\n'
                          'Use this TV\'s local library until the server is back? (Nothing is lost; you will '
                          'be offered to switch back when it returns.)' % cfg['host'],
                          yes='Use local library', no='Keep waiting'):
                try:
                    actions.go_offline(cfg)
                except xmlfiles.XmlFileError as e:
                    kodi.ok(str(e))
                    return
                kodi.ask_restart('Switched to the local library for now.')
            return
        if not self.db_error_notified:
            kodi.notify('No connection to the shared library server (%s).' % cfg['host'], error=True, ms=12000)
            self.db_error_notified = True

    def tick_local(self, st):
        if self.first_tick:
            self.first_tick = False
            pending = kodi.load_json('pending.json') or {}
            if pending.get('direction') == 'to_local':
                self.apply_pending_watched()
        if not st.get('offline') or self.online_offer_made or kodi.is_playing():
            return
        ok_, _msg = server.test_connection(st.get('offline_cfg') or {})
        if not ok_:
            return
        self.online_offer_made = True
        if kodi.yesno('The shared library server is back.\nSwitch back to the shared library? '
                      '(What you watched meanwhile is carried over.)', yes='Switch back', no='Later'):
            actions.back_online()

    # -- startup checks ---------------------------------------------------------
    def startup_checks(self, conn, st, version, major, db):
        blocking, _info = server.version_problems(version, major, server.other_clients(conn, st['device_id']))
        if blocking:
            kodi.ok('Kodi versions differ between TVs:\n%s\n\nUntil they match, the TVs do not share the library.'
                    % '\n'.join(blocking))

        if discovery.marker_reachable(st.get('marker_path')) is False:
            kodi.notify('NFS share unreachable. Do not clean the library until it is back.', error=True, ms=12000)

        # Sources: add any source the other TVs have (adding is always safe); never remove.
        mine = xmlfiles.read_video_sources(actions.sources_path())
        missing, extra = server.compare_sources(mine, server.canonical_sources(conn))
        if extra:
            server.publish_sources(conn, extra, kodi.device_name())
            kodi.log('New sources shared with the other TVs: %s' % [s['path'] for s in extra])
        if missing:
            try:
                added, _ = xmlfiles.add_video_sources(actions.sources_path(), missing)
            except xmlfiles.XmlFileError as e:
                kodi.ok(str(e))
                added = 0
            if added:
                kodi.ask_restart('Added %d sources that the other TVs have.' % added)
                return

        # Copy this TV's 'Set content' settings (scraper per source) into the shared database.
        # Retried on every start until it has been done, so a failed first attempt is not final.
        seeded_now = False
        pending = kodi.load_json('pending.json') or {}
        if db and pending.get('seeds') and not pending.get('seeded'):
            n = server.seed_paths(conn, db, pending['seeds'])
            pending['seeded'] = True
            kodi.save_json('pending.json', pending)
            kodi.log('Copied %d source content settings to the shared database' % n)
            seeded_now = n > 0

        if st.get('pending_first_run') or seeded_now:
            kodi.update_state(pending_first_run=False)
            if st.get('last_block_id', -1) < 0:
                kodi.update_state(last_block_id=server.last_block_id(conn))
            self.first_run()

    def first_run(self):
        movies, shows = library.library_counts()
        if movies or shows:
            self.apply_pending_watched()
            kodi.notify('Shared library active: %d movies, %d TV shows.' % (movies, shows))
            return
        # Empty shared library: this is the first TV. Its content settings are already copied; scan.
        if kodi.yesno('The shared library is empty. Scan the sources now?\n'
                      '(This TV\'s watched state is restored at the end.)', yes='Scan', no='Later'):
            kodi.rpc('VideoLibrary.Scan', {'showdialogs': True})

    def apply_pending_watched(self):
        pending = kodi.load_json('pending.json')
        if not pending or not pending.get('watched'):
            return
        try:
            applied, remaining = library.apply_watched(pending['watched'])
        except kodi.RpcError as e:
            kodi.log('Could not restore watched state: %s' % e, xbmc.LOGWARNING)
            return
        pending['watched'] = remaining
        kodi.save_json('pending.json', pending)
        if applied:
            kodi.notify('Watched state restored on %d items.' % applied)

    # -- guard events -------------------------------------------------------------
    def check_blocks(self, conn=None):
        cfg = actions.current_cfg()
        if not cfg:
            return
        if conn is None:
            try:
                with server.connect(cfg) as c:
                    return self.check_blocks(c)
            except (MySQLError, OSError):
                return
        last = kodi.state().get('last_block_id', -1)
        if last < 0:
            kodi.update_state(last_block_id=server.last_block_id(conn))
            return
        events = server.blocked_events_since(conn, last)
        if not events:
            return
        kodi.update_state(last_block_id=int(events[-1]['id']))
        ip = kodi.local_ip()
        mine = bool(ip) and any(('@' + ip) in (e['client_host'] or '') for e in events)
        msg = ('The guard blocked a mass removal from the library (%s). Nothing was deleted.'
               % ', '.join(sorted({e['tbl'] for e in events})))
        if mine and not kodi.is_playing():
            kodi.ok(msg + '\n\nIf the NFS share was offline, bring it back and all is well.\n'
                    'If you really meant to remove many items: open the add-on > "Allow a mass removal" and repeat.')
        else:
            kodi.notify(msg, error=True, ms=12000)
