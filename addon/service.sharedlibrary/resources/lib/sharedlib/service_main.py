# -*- coding: utf-8 -*-
"""Background service: keeps every TV in step, watches the safeguards, handles offline mode."""
import threading
import time

import xbmc
import xbmcvfs

from . import actions, discovery, emptyshows, imdbload, kodi, library, netcheck, server, xmlfiles
from .mysql import MySQLError

TICK_SECONDS = 300          # light heartbeat: one connection and a handful of indexed queries
LOOP_SECONDS = 60           # the service wakes up every minute; 'now playing' is sent then (only while playing)
NOTIFY_SECONDS = (3, 5, 8, 12)     # setting 'notify_seconds': how long the new-titles notification stays
NOTIFY_EVERY_MINUTES = (1, 2, 5)  # setting 'notify_every': how often to look for new titles to announce
GUARD_CHECK_EVERY = 12      # re-check the triggers every 12 ticks (1 hour)
START_SCAN_MIN_AGE = 2                # minutes: at Kodi start, scan unless a scan finished just now
STARTUP_WAIT_SECONDS = 120            # at Kodi start, wait this long for the network before offering the local library
STARTUP_RETRY_SECONDS = 5
# Kodi's own "Wait for network" (Settings > System > Power saving, 0-30 s): Kodi waits for a network connection
# before it opens its databases (Kodi never retries a database that failed at start). Limit on Android: Kodi lists
# the networks once, when it starts; if Android has none yet, the list is empty and Kodi skips the wait. It only
# helps when the network is known but not connected yet.
WAIT_FOR_NETWORK_SECONDS = 30
# Setting 'video_buffer': the memory Kodi uses to read a video ahead (Kodi's "filecache.memorysize", Settings >
# Services > Caching, in MB). Kodi's own 20 MB is 2-3 s of a 4K file over the network; 0 = leave Kodi's value.
# The last choice, Automatic (the default, 1.5.59), takes the size from netcheck.py (TV memory and network).
VIDEO_BUFFER_MB = (0, 64, 128, 256)
KODI_DEFAULT_BUFFER_MB = 20


class Service(xbmc.Monitor):
    def __init__(self):
        xbmc.Monitor.__init__(self)
        self.first_tick = True
        self.db_error_notified = False
        self.online_offer_made = False
        self.ticks = 0
        self.running = None           # 'scan' or 'clean' while this TV runs a coordinated task
        self.running_since = 0.0
        self.start_scan_done = False
        self.tasks_missing_logged = False
        self.np_sent = False          # this TV currently shows as playing on the server
        self.np_supported = None      # server has the now-playing columns (PC setup 1.3.6+)
        self.status_supported = None  # server has the add-on status columns (PC setup 1.5.39+)
        self.waited_for_network = False
        self.library_missing = False   # Kodi could not open the shared library at start: no automatic tasks
        self.wait_for_network_set = False   # this start turned on Kodi's "Wait for network"
        self.match_supported = None    # server has the "Fix match" requests (PC setup with schema 10)
        self.match_thread = None       # runs one of those requests (see rematch.py)
        self.empty_checked = None      # the last clean after which the empty TV shows were looked at
        self.empty_retry_at = 0.0      # a removal was refused: try again after this
        self.last_problems = []        # sent again with the status outside the 5-minute check-in

    # -- Kodi callbacks ---------------------------------------------------
    def onSettingsChanged(self):
        try:
            self.ensure_video_buffer()
        except Exception as e:
            kodi.log('Could not set the video buffer: %r' % e, xbmc.LOGWARNING)

    def onScanStarted(self, library_name):
        if library_name == 'video':
            imdbload.start()    # also for an update started by hand; does nothing when start_task just did it

    def onScanFinished(self, library_name):
        if library_name == 'video':
            self.task_done('scan')
            self.apply_pending_watched()

    def onCleanStarted(self, library_name):
        if library_name != 'video' or not actions.current_cfg():
            return
        if discovery.marker_reachable(kodi.state().get('marker_path')) is False:
            kodi.notify('Library clean while the NFS share is unreachable! The guard will block mass removals.',
                        error=True, ms=15000)

    def onCleanFinished(self, library_name):
        if library_name == 'video':
            self.task_done('clean')
            self.check_blocks()

    def task_done(self, task):
        """Marks a scan/clean as done in the shared table: ours, or one started by anyone else."""
        cfg = actions.current_cfg()
        if not cfg:
            return
        try:
            with server.connect(cfg) as conn:
                if not server.tasks_available(conn):
                    return
                if self.running == task:
                    server.finish(conn, task, kodi.state()['device_id'], 'ok')
                    how = 'automatic'
                else:
                    server.record_external(conn, task, kodi.device_name(), 'started outside the add-on')
                    how = 'started by hand or by another program'
                server.log_event(conn, 'update' if task == 'scan' else 'clean',
                                 'Library %s on %s' % ('update' if task == 'scan' else 'clean', kodi.device_name()), how)
        except (MySQLError, OSError) as e:
            kodi.log('Could not record %s: %s' % (task, e), xbmc.LOGWARNING)
        finally:
            if self.running == task:
                self.running = None

    # -- main loop ----------------------------------------------------------
    def run(self):
        kodi.log('Service started (version %s)' % kodi.ADDON_VERSION)
        # Kodi's "Select first unwatched" when browsing (see firstunwatched.py); its own thread, it polls 3x a second.
        try:
            from . import firstunwatched
            t = threading.Thread(target=firstunwatched.Helper().run, name='ksl-first-unwatched')
            t.daemon = True
            t.start()
        except Exception as e:
            kodi.log('First unwatched helper not started: %r' % e, xbmc.LOGWARNING)
        # Preferred subtitle languages and offset, when a video starts (see subtitles.py); kept alive here.
        try:
            from . import subtitles
            self.subtitle_watcher = subtitles.make_watcher()
        except Exception as e:
            kodi.log('Subtitle preferences not started: %r' % e, xbmc.LOGWARNING)
        if self.waitForAbort(2):   # just enough for Kodi to finish starting
            return
        try:
            self.ensure_wait_for_network()
        except Exception as e:
            kodi.log('Could not check Kodi\'s "Wait for network": %r' % e, xbmc.LOGWARNING)
        try:
            self.migrate_buffer_choice()
            self.ensure_video_buffer()
        except Exception as e:
            kodi.log('Could not set the video buffer: %r' % e, xbmc.LOGWARNING)
        loops = 0
        every = max(1, TICK_SECONDS // LOOP_SECONDS)
        while not self.abortRequested():
            try:
                if loops % every == 0:
                    self.tick()
                elif loops % self.notify_every() == 0:
                    self.check_new_titles()     # between check-ins, so a new title is announced sooner
                if loops % 60 == 59 and self.np_supported is False:
                    self.np_supported = None   # check again hourly, in case the PC setup was updated
                if loops % 60 == 59 and self.match_supported is False:
                    self.match_supported = None
                self.update_now_playing()
                if loops >= 1:      # a minute after Kodi starts, then once a day, never during a video
                    self.check_network()
                    self.check_match_requests()
            except Exception as e:  # never let the service die
                if self.stopping():
                    break    # stopped mid-way (Kodi closing or updating the add-on): not an error
                kodi.log('Service error: %r' % e, xbmc.LOGERROR)
            loops += 1
            if self.waitForAbort(LOOP_SECONDS):
                break
        self.release_task('interrupted: Kodi was closed')
        self.clear_now_playing()
        self.send_status()      # Kodi is closing: the PC keeps the latest status (and network check)

    def report_status(self, conn, st, problems):
        """What the add-on is doing on this TV and the last problems, shown in the PC dashboard's TV list (so a
        problem on a TV no longer stays hidden in its log)."""
        self.last_problems = list(problems)
        try:
            from . import firstunwatched
            r = netcheck.last()
            if r and r.get('verdict') == 'slow':
                problems = problems + ['network too slow for the heaviest films (read %s, they need %s)'
                                       % (netcheck.mbs(r['read_bps']), netcheck.mbs(r['need_bps']))]
            text = ('Problems: ' + '; '.join(problems)) if problems else 'OK'
            if r:
                auto = self.auto_buffer()
                idx = kodi.setting_int('video_buffer', netcheck.AUTO_INDEX)
                fixed = VIDEO_BUFFER_MB[idx] if 0 <= idx < len(VIDEO_BUFFER_MB) else 0
                text = '%s | %s' % (text, netcheck.status_text(r, r['buffer_mb'] if auto else fixed, auto))
            text = '%s | %s' % (text, firstunwatched.status())
            if self.status_supported is None:
                self.status_supported = server.status_supported(conn)
            if self.status_supported:
                server.set_status(conn, st['device_id'], text)
        except Exception as e:
            kodi.log('Could not report the add-on status: %r' % e, xbmc.LOGWARNING)

    # -- new in the library --------------------------------------------------------------
    def notify_ms(self):
        i = kodi.setting_int('notify_seconds', 1)
        return 1000 * (NOTIFY_SECONDS[i] if 0 <= i < len(NOTIFY_SECONDS) else NOTIFY_SECONDS[1])

    def notify_every(self):
        i = kodi.setting_int('notify_every', 0)
        return NOTIFY_EVERY_MINUTES[i] if 0 <= i < len(NOTIFY_EVERY_MINUTES) else NOTIFY_EVERY_MINUTES[0]

    def check_new_titles(self):
        """Only the new-titles notification, with its own short connection (the full check-in is every 5 min)."""
        if not kodi.setting_bool('notify_new', True) or self.first_tick or self.library_missing:
            return
        cfg = actions.current_cfg()
        if not cfg:
            return
        try:
            with server.connect(cfg, timeout=5) as conn:
                self.notify_additions(conn)
        except Exception as e:
            kodi.log('Could not look for new titles: %r' % e, xbmc.LOGWARNING)

    def notify_additions(self, conn):
        if not kodi.setting_bool('notify_new', True) or not server.activity_available(conn):
            return
        last = kodi.state().get('last_added_id')
        if last is None:   # first time: start from now, don't announce the whole history
            kodi.update_state(last_added_id=server.last_activity_id(conn))
            return
        if kodi.is_playing():
            return   # keep them for later; nothing pops up over a movie
        rows = server.additions_since(conn, last)
        if not rows:
            return
        kodi.update_state(last_added_id=int(rows[-1]['id']))
        names = [r['item'] for r in rows if r['item']]
        if len(names) == 1:
            kodi.notify('New in the library: %s' % names[0], ms=self.notify_ms())
        elif names:
            kodi.notify('%d new in the library: %s%s' % (len(names), ', '.join(names[:3]), '...' if len(names) > 3 else ''),
                        ms=self.notify_ms())

    # -- now playing --------------------------------------------------------------------
    def update_now_playing(self):
        """Tells the server what this TV is playing (every minute while playing; cleared once when it stops)."""
        info = kodi.now_playing()
        if info is None and not self.np_sent:
            return
        cfg = actions.current_cfg()
        if not cfg or self.np_supported is False:
            return
        try:
            with server.connect(cfg, timeout=5) as conn:
                if self.np_supported is None:
                    self.np_supported = server.now_playing_supported(conn)
                    if not self.np_supported:
                        kodi.log('Now playing needs the PC setup 1.3.6 or newer')
                        return
                device = kodi.state()['device_id']
                if info is None:
                    server.set_now_playing(conn, device, None, None, None, False)
                else:
                    server.set_now_playing(conn, device, *info)
                self.np_sent = info is not None
        except (MySQLError, OSError) as e:
            kodi.log('Could not send now playing: %s' % e, xbmc.LOGDEBUG)

    # -- "Fix match" on the PC dashboard -----------------------------------------------------
    def check_match_requests(self):
        """Every minute, unless something plays or Kodi is busy with the library: runs the next request, if any."""
        if (self.first_tick or self.library_missing or self.running or self.match_supported is False or kodi.is_playing()
                or (self.match_thread and self.match_thread.is_alive()) or xbmc.getCondVisibility('Library.IsScanningVideo')):
            return
        cfg = actions.current_cfg()
        if not cfg:
            return
        from . import rematch
        try:
            with server.connect(cfg, timeout=5) as conn:
                if self.match_supported is None:
                    self.match_supported = server.match_supported(conn)
                if not self.match_supported:
                    return
                db = server.video_db_name(conn, kodi.kodi_version()[1], kodi.VIDEO_DB_VERSIONS)
                if db:
                    self.match_thread = rematch.start_next(conn, db, kodi.state()['device_id'], self.waitForAbort)
        except (MySQLError, OSError) as e:
            kodi.log('Could not look for match requests: %s' % e, xbmc.LOGWARNING)

    def clear_now_playing(self):
        if self.np_sent:
            try:
                with server.connect(actions.current_cfg(), timeout=3) as conn:
                    server.set_now_playing(conn, kodi.state()['device_id'], None, None, None, False)
            except Exception:
                pass

    def release_task(self, why):
        """Kodi is closing: hand back the task so another TV can take over at once."""
        if not self.running:
            return
        cfg = actions.current_cfg()
        try:
            with server.connect(cfg, timeout=3) as conn:
                server.finish(conn, self.running, kodi.state()['device_id'], why)
            kodi.log('Released the %s task (%s)' % (self.running, why))
        except Exception as e:
            kodi.log('Could not release the %s task: %s' % (self.running, e), xbmc.LOGWARNING)
        self.running = None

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
            if self.stopping():
                return
            # Right after the TV is switched on the network often comes up a little after Kodi: wait for it
            # quietly instead of offering the local library at once.
            conn = self.wait_for_server(cfg) if self.first_tick and not self.waited_for_network else None
            if conn is None:
                self.server_unreachable(cfg)
                return
        self.db_error_notified = False
        with conn:
            db = server.video_db_name(conn, major, kodi.VIDEO_DB_VERSIONS)
            server.heartbeat(conn, st['device_id'], kodi.device_name(), kodi.local_ip(), version, major,
                             db, kodi.ADDON_VERSION)
            # Each step on its own: a problem in one (reported to the PC, see report_status) no longer stops the
            # ones after it.
            problems = []
            try:
                guard_due = self.ticks % GUARD_CHECK_EVERY == 0
                self.ticks += 1
                for what, step in (('safeguard triggers', lambda: server.ensure_guard(conn, db) if db and guard_due else None),
                                   ('blocked removals', lambda: self.check_blocks(conn)),
                                   ('new titles', lambda: self.notify_additions(conn))):
                    try:
                        step()
                    except Exception as e:
                        kodi.log('Service step failed (%s): %r' % (what, e), xbmc.LOGERROR)
                        problems.append('%s: %r' % (what, e))
                try:
                    # Startup checks may show dialogs: wait until nothing is playing.
                    if self.first_tick and not kodi.is_playing():
                        self.first_tick = False
                        if self.kodi_missed_library(conn, db):
                            # Kodi opens the shared library only once, when it starts; without network then, it
                            # stays empty until Kodi is opened again. Nothing else can work meanwhile.
                            kodi.log('Kodi started before the server was reachable: its library is empty', xbmc.LOGWARNING)
                            self.library_missing = True
                            problems.append('Kodi started without the shared library')
                            if kodi.yesno(self.missed_library_message(), yes='Close Kodi', no='Later'):
                                kodi.quit_kodi()
                            return
                        # Right after the checks (a few seconds after Kodi starts): the startup scan.
                        if self.startup_checks(conn, st, version, major, db) and db:
                            self.auto_tasks(conn, st)
                            self.sync_kodi_startup_update(conn)
                    elif not self.first_tick and db and not self.library_missing:
                        self.auto_tasks(conn, st)
                except Exception as e:
                    kodi.log('Service step failed (startup / library tasks): %r' % e, xbmc.LOGERROR)
                    problems.append('startup / library tasks: %r' % e)
            finally:
                if not self.stopping():
                    self.report_status(conn, st, problems)

    # -- coordinated scan / clean -------------------------------------------------
    def auto_tasks(self, conn, st):
        if not server.tasks_available(conn):
            if not self.tasks_missing_logged:
                kodi.log('Automatic updates need the PC setup 1.1.0 or newer (kodi_shared.tasks missing)')
                self.tasks_missing_logged = True
            return
        owner, name = st['device_id'], kodi.device_name()
        if self.running:
            # Keep our lease alive while Kodi works; if Kodi stopped without telling us, release it.
            if self.running == 'scan':
                busy = xbmc.getCondVisibility('Library.IsScanningVideo')
            else:  # Kodi has no "is cleaning" flag: trust onCleanFinished, for at most an hour
                busy = time.time() - self.running_since < 3600
            if busy:
                server.renew(conn, self.running, owner)
            else:
                server.finish(conn, self.running, owner, 'ended')
                self.running = None
            return
        start_due = not self.start_scan_done and kodi.setting_bool('scan_on_start', True)
        if kodi.is_playing() or xbmc.getCondVisibility('Library.IsScanningVideo'):
            if start_due:
                kodi.log('Startup update skipped: something is playing or Kodi is already scanning')
                self.start_scan_done = True
            return

        min_age = None
        if start_due:
            min_age = START_SCAN_MIN_AGE
        elif kodi.setting_bool('auto_scan', True):
            hours = kodi.SCAN_HOURS[min(max(kodi.setting_int("scan_interval", 2), 0), len(kodi.SCAN_HOURS) - 1)]
            min_age = hours * 60
        self.start_scan_done = True
        if min_age is not None:
            if server.try_acquire(conn, 'scan', owner, name, min_age):
                self.start_task(conn, 'scan', owner)
                return
            if start_due:
                kodi.log('Startup update skipped: another TV is updating or just did')

        if kodi.setting_bool('auto_clean', True) and not server.lease_active(conn, 'scan'):
            if not self.safe_to_clean(conn):
                return
            hours = kodi.CLEAN_HOURS[min(max(kodi.setting_int("clean_interval", 1), 0), len(kodi.CLEAN_HOURS) - 1)]
            if server.try_acquire(conn, 'clean', owner, name, hours * 60):
                self.start_task(conn, 'clean', owner)
                return
        self.remove_empty_shows(conn, owner)

    def remove_empty_shows(self, conn, owner):
        """TV shows with no episodes: after each clean, when turned on, the ones empty for long enough (a few; the rest
        another time). Also the ones chosen before 1.5.86, which were still waiting. See emptyshows.py."""
        saved = emptyshows.load()
        if not (saved['queue'] or saved['days']) or time.time() < self.empty_retry_at:
            return
        last_clean = server.last_finished(conn, 'clean') if saved['days'] else None
        auto = last_clean is not None and last_clean != self.empty_checked
        if not (saved['queue'] or auto):
            return
        db = server.video_db_name(conn, kodi.kodi_version()[1], kodi.VIDEO_DB_VERSIONS)
        if not db:
            return

        def sources_ok():
            return self.safe_to_clean(conn, 'Removing empty TV shows')
        if saved['queue']:
            res = emptyshows.run_queue(conn, db, owner, sources_ok)
            if res and res['removed'] and not res['stopped']:
                kodi.notify('The TV shows with no episodes you chose are out of the library.')
        else:
            res = emptyshows.run_auto(conn, db, owner, sources_ok)
            if not res or res['stopped'] not in ('limit', 'sources', 'busy'):
                self.empty_checked = last_clean
        if res and res['failed']:
            self.empty_retry_at = time.time() + 1800
            raise RuntimeError('the server did not remove %s' % ', '.join(res['failed']))

    def sync_kodi_startup_update(self, conn):
        """One switch: when the add-on updates the library at start, Kodi's own 'Update library on startup'
        is turned off (and Library Auto Update offered to be disabled), so two updates never run together."""
        if not (kodi.setting_bool('scan_on_start', True) and server.tasks_available(conn)):
            return
        try:
            native = kodi.rpc('Settings.GetSettingValue', {'setting': 'videolibrary.updateonstartup'})
            if native and native.get('value'):
                kodi.rpc('Settings.SetSettingValue', {'setting': 'videolibrary.updateonstartup', 'value': False})
                kodi.notify('Kodi\'s own "Update library on startup" was turned off: this add-on now does it, '
                            'coordinated with the other TVs.', ms=10000)
        except kodi.RpcError as e:
            kodi.log('Could not check Kodi\'s update-on-startup setting: %s' % e, xbmc.LOGWARNING)
        st = kodi.state()
        if st.get('lau_asked'):
            return
        try:
            details = kodi.rpc('Addons.GetAddonDetails', {'addonid': 'service.libraryautoupdate',
                                                          'properties': ['enabled']})
        except kodi.RpcError:
            return  # not installed
        if (details or {}).get('addon', {}).get('enabled'):
            kodi.update_state(lau_asked=True)
            if kodi.yesno('"Library Auto Update" is also enabled on this TV. This add-on now updates and cleans '
                          'the library, coordinated between TVs. Disable Library Auto Update?',
                          yes='Disable it', no='Keep it'):
                try:
                    kodi.rpc('Addons.SetAddonEnabled', {'addonid': 'service.libraryautoupdate', 'enabled': False})
                    kodi.notify('Library Auto Update disabled.')
                except kodi.RpcError as e:
                    kodi.ok('Could not disable it (%s). Disable it in Add-ons > My add-ons > Services.' % e)

    def start_task(self, conn, task, owner):
        method = 'VideoLibrary.Scan' if task == 'scan' else 'VideoLibrary.Clean'
        try:
            self.running = task
            self.running_since = time.time()
            if task == 'scan':
                imdbload.start()    # before the scan, so a new movie does not wait for it
            # Scan: show Kodi's usual progress bar (top right, does not block). Clean: its dialog is modal, so hide it.
            kodi.rpc(method, {'showdialogs': task == 'scan'})
            kodi.log('Started coordinated %s' % task)
        except kodi.RpcError as e:
            self.running = None
            server.finish(conn, task, owner, 'failed to start: %s' % e)

    @staticmethod
    def safe_to_clean(conn, what='Automatic clean'):
        """Only clean when every source is reachable and this TV has exactly the shared sources."""
        mine = xmlfiles.read_video_sources(actions.sources_path())
        canonical = server.canonical_sources(conn)
        missing, extra = server.compare_sources(mine, canonical)
        if missing or extra or not mine:
            kodi.log('%s skipped: sources differ from the shared list' % what)
            return False
        if discovery.marker_reachable(kodi.state().get('marker_path')) is False:
            kodi.log('%s skipped: NFS share unreachable' % what)
            return False
        for s in mine:
            try:
                if not xbmcvfs.exists(s['path'] if s['path'].endswith('/') else s['path'] + '/'):
                    kodi.log('%s skipped: source unreachable %s' % (what, s['path']))
                    return False
            except Exception:
                return False
        return True

    # -- network at Kodi start ------------------------------------------------
    def wait_for_server(self, cfg):
        """Kodi start without the server: retries for up to STARTUP_WAIT_SECONDS. Returns a connection or None."""
        self.waited_for_network = True
        kodi.notify('Waiting for the network to reach the shared library...', ms=6000)
        waited = 0
        while waited < STARTUP_WAIT_SECONDS:
            if self.waitForAbort(STARTUP_RETRY_SECONDS):
                return None
            waited += STARTUP_RETRY_SECONDS
            try:
                conn = server.connect(cfg, timeout=4)
                kodi.log('Server reachable after %d s' % waited)
                return conn
            except (MySQLError, OSError):
                continue
        kodi.log('Server still unreachable after %d s' % waited, xbmc.LOGWARNING)
        return None

    def ensure_wait_for_network(self):
        """Turns on Kodi's "Wait for network" (30 s) on TVs that use the shared library, so Kodi opens it only once
        the network is up. Returns True when it changed the setting."""
        if not actions.current_cfg() or not kodi.setting_bool('wait_for_network', True):
            return False
        current = (kodi.rpc('Settings.GetSettingValue', {'setting': 'powermanagement.waitfornetwork'}) or {}).get('value')
        try:
            current = int(current)
        except (TypeError, ValueError):
            return False    # setting not there (other Kodi version): nothing to do
        if current >= WAIT_FOR_NETWORK_SECONDS:
            return False
        kodi.rpc('Settings.SetSettingValue', {'setting': 'powermanagement.waitfornetwork', 'value': WAIT_FOR_NETWORK_SECONDS})
        kodi.log('Kodi\'s "Wait for network" set from %d to %d s' % (current, WAIT_FOR_NETWORK_SECONDS))
        self.wait_for_network_set = True
        return True

    def send_status(self):
        """Sends the status now (after a network check, and when Kodi closes) instead of at the next check-in."""
        cfg = actions.current_cfg()
        if not cfg or self.status_supported is False:
            return
        try:
            with server.connect(cfg, timeout=3) as conn:
                self.report_status(conn, kodi.state(), self.last_problems)
        except Exception as e:
            kodi.log('Could not send the add-on status: %r' % e, xbmc.LOGWARNING)

    def migrate_buffer_choice(self):
        """Once: a TV still on the old default (128 MB, never changed in 1.5.46-1.5.58) moves to Automatic, the
        new default. Kodi keeps the old saved value, so the new default alone did not reach these TVs."""
        saved = kodi.load_json('video_buffer.json')
        if saved and 'mode' not in saved and saved.get('applied') == 128 and kodi.setting_int('video_buffer', 2) == 2:
            kodi.ADDON.setSetting('video_buffer', str(netcheck.AUTO_INDEX))
            kodi.save_json('video_buffer.json', dict(saved, mode='manual'))
            kodi.log('Video buffer: moved from the old default (128 MB) to Automatic')

    def auto_buffer(self):
        return kodi.setting_int('video_buffer', netcheck.AUTO_INDEX) == netcheck.AUTO_INDEX

    def check_network(self):
        """Measures the network when the last check is a day old (or missing), never during a video; in Automatic,
        applies the size it found. Sends the result to the PC at once. Warns once when the TV became too slow for
        the heaviest films."""
        if kodi.is_playing():
            return
        before = netcheck.last()
        if not netcheck.due(before):
            return
        r = netcheck.run()
        if not r:
            return      # a video started meanwhile: next minute
        self.ensure_video_buffer()
        self.send_status()
        if r['verdict'] == 'slow' and (before or {}).get('verdict') != 'slow':
            kodi.notify('This TV reads the shared folder slower than the heaviest films play (%s, they need %s): '
                        'they may stop to fill the buffer.' % (netcheck.mbs(r['read_bps']), netcheck.mbs(r['need_bps'])),
                        error=True, ms=15000)

    @staticmethod
    def ensure_video_buffer():
        """Sets Kodi's video buffer to the size chosen in the add-on settings. Only when the choice (or, in
        Automatic, the size it found) changes, or the first time, so a value set by hand in Kodi's own settings
        afterwards stays. Returns True when it changed it."""
        idx = kodi.setting_int('video_buffer', netcheck.AUTO_INDEX)
        saved = kodi.load_json('video_buffer.json') or {}
        applied, mode = saved.get('applied'), saved.get('mode', 'manual')
        if idx == netcheck.AUTO_INDEX:
            r = netcheck.last()
            want, new_mode = (r['buffer_mb'] if r else netcheck.buffer_for(netcheck.ram_mb())), 'auto'
        else:
            want = VIDEO_BUFFER_MB[idx] if 0 <= idx < len(VIDEO_BUFFER_MB) else VIDEO_BUFFER_MB[2]
            new_mode = 'manual'
        if want == applied and new_mode == mode:
            return False
        if want == 0 and not applied:
            kodi.save_json('video_buffer.json', {'applied': 0, 'mode': new_mode})
            return False
        target = want or KODI_DEFAULT_BUFFER_MB      # "Kodi's own": back to Kodi's default
        try:
            current = int((kodi.rpc('Settings.GetSettingValue', {'setting': 'filecache.memorysize'}) or {}).get('value'))
        except (TypeError, ValueError, kodi.RpcError):
            return False    # setting not there (other Kodi version): nothing to do
        changed = current != target
        if changed:
            kodi.rpc('Settings.SetSettingValue', {'setting': 'filecache.memorysize', 'value': target})
            kodi.log("Kodi's video buffer set from %d to %d MB" % (current, target))
        kodi.save_json('video_buffer.json', {'applied': want, 'mode': new_mode})
        return changed

    def missed_library_message(self):
        return ('The network came up a moment after Kodi started, so Kodi could not open the shared library and it '
                'looks empty. Kodi only opens it when it starts.\n\nClose Kodi now and open it again to load the library?'
                '\n\nTo avoid it: open Kodi once the TV shows it is connected, or keep the TV\'s network on in standby '
                '(or use a network cable).')

    def kodi_missed_library(self, conn, db):
        """True when the server has titles but Kodi shows none: Kodi could not open the shared library when it
        started (no network yet) and will not retry until it is opened again."""
        if not db:
            return False
        try:
            totals = server.library_totals(conn, db)
        except (MySQLError, OSError):
            return False
        if not (totals['movies'] or totals['tvshows']):
            return False
        try:
            return library.kodi_title_count() == 0
        except kodi.RpcError:
            return True   # Kodi answers with an error when its video library could not be opened

    # -- offline handling -----------------------------------------------------
    def stopping(self):
        """Kodi is stopping this service: when it closes, and also when it installs a new version of the add-on
        (often right after Kodi starts, while the service is connecting). A connection cut then is not a server
        problem, so nothing is shown or reported."""
        return self.abortRequested()

    def server_unreachable(self, cfg):
        """At startup, offer the local library; later on, just warn once."""
        if self.stopping():
            return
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
                return False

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
            return False   # first run handles its own scan question
        return True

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
