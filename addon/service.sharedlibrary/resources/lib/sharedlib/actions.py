# -*- coding: utf-8 -*-
"""Menu shown when the add-on is opened (Add-ons > Program add-ons > Shared Video Library),
plus the switches between the shared and the local library used by the service."""
import sys

import xbmc
import xbmcgui

from . import diagnose, discovery, kodi, library, server, trailers, xmlfiles
from .mysql import MySQLError

ADV_XML = 'special://profile/advancedsettings.xml'
SOURCES_XML = 'special://profile/sources.xml'


def adv_path():
    return kodi.translate(ADV_XML)


def sources_path():
    return kodi.translate(SOURCES_XML)


def current_cfg():
    """Shared DB settings currently in advancedsettings.xml, or None."""
    try:
        vdb = xmlfiles.read_videodatabase(adv_path())
    except xmlfiles.XmlFileError:
        return None
    if not vdb:
        return None
    return {'host': vdb.get('host'), 'port': int(vdb.get('port') or 3306),
            'user': vdb.get('user'), 'password': vdb.get('pass', '')}


# -- switching between shared and local library ---------------------------------
def save_watched_for(direction):
    """Saves the watched state of the library in use, to merge into the one we switch to."""
    try:
        watched = library.export_watched()
    except kodi.RpcError as e:
        kodi.log('Could not export watched state: %s' % e)
        watched = []
    data = {'created': kodi.timestamp(), 'direction': direction, 'watched': watched, 'seeds': []}
    kodi.save_json('pending.json', data)
    kodi.save_json('watched-backup-%s.json' % kodi.timestamp(), data)
    return data


def go_offline(cfg):
    """Server unreachable: use this TV's local library for now; remember how to come back."""
    xmlfiles.remove_videodatabase(adv_path())
    kodi.update_state(offline=True, offline_cfg=cfg)


def go_online():
    """Server is back: merge what was watched offline and switch back to the shared library."""
    st = kodi.state()
    cfg = st.get('offline_cfg')
    if not cfg:
        return False
    ok_, msg = server.test_connection(cfg)
    if not ok_:
        kodi.ok('The server is still unreachable.\n%s' % msg)
        return False
    save_watched_for('to_shared')
    xmlfiles.apply_videodatabase(adv_path(), cfg['host'], cfg['port'], cfg['user'], cfg['password'])
    kodi.update_state(offline=False, offline_cfg=None, pending_first_run=True)
    return True


# -- setup wizard -------------------------------------------------------------
def _manual_config():
    d = xbmcgui.Dialog()
    host = d.input('IP address of the PC running MariaDB')
    if not host:
        return None
    port = d.input('Port', '3306', type=xbmcgui.INPUT_NUMERIC) or '3306'
    user = d.input('User', 'kodi') or 'kodi'
    pw = d.input('Password (in C:\\ProgramData\\KodiSharedLibrary\\secrets.json on the PC)',
                 option=xbmcgui.ALPHANUM_HIDE_INPUT)
    if not pw:
        return None
    return {'hosts': [host], 'port': int(port), 'user': user, 'password': pw}


def setup():
    version, major = kodi.kodi_version()
    if major and major < 19:
        kodi.ok('This add-on needs Kodi 19 or newer.')
        return

    existing = current_cfg()
    if existing and not kodi.yesno('This TV already uses the shared library (server %s).\n'
                                   'Set it up again?' % existing['host']):
        return

    # 1. Find the server configuration.
    progress = xbmcgui.DialogProgress()
    progress.create(kodi.ADDON_NAME, 'Looking for the configuration in the NFS share...')
    try:
        found, marker = discovery.find_config()
    finally:
        progress.close()
    if not found:
        if not kodi.yesno('kodi-shared-library.json was not found in this TV\'s video sources.\n'
                          'Run the setup on the PC (or add the NFS movies source first).\n'
                          'Enter the server details by hand?'):
            return
        found, marker = _manual_config(), None
        if not found:
            return

    # 2. Test the connection (nothing changes on this TV until this works).
    cfg, last_err = None, ''
    for host in found['hosts']:
        candidate = {'host': host, 'port': int(found.get('port') or 3306),
                     'user': found.get('user') or 'kodi', 'password': found['password']}
        ok_, msg = server.test_connection(candidate)
        if ok_:
            cfg = candidate
            break
        last_err = msg
    if not cfg:
        kodi.ok('Could not connect to the server. Nothing was changed.\n%s' % last_err)
        return

    device_id = kodi.state()['device_id']
    name = kodi.device_name()
    sources_changed = False
    try:
        with server.connect(cfg) as conn:
            # 3. Kodi versions must match (each major version uses its own database).
            others = server.other_clients(conn, device_id)
            blocking, info = server.version_problems(version, major, others)
            if blocking and not kodi.yesno(
                    'WARNING - different Kodi versions:\n%s\n\nWith different versions the TVs end up with '
                    'separate libraries. Continue anyway?' % '\n'.join(blocking), yes='Continue', no='Cancel'):
                return

            # 4. Sources must be identical on every TV: a library clean on one TV removes the
            #    content of any source the other TVs have and it doesn't.
            mine = xmlfiles.read_video_sources(sources_path())
            canonical = server.canonical_sources(conn)
            if not canonical:
                if not mine:
                    kodi.ok('This TV has no video sources. Add the NFS movies source first.')
                    return
                server.publish_sources(conn, mine, name)
                canonical = server.canonical_sources(conn)
            missing, extra = server.compare_sources(mine, canonical)
            if extra:
                lines = '\n'.join('- %s' % s['path'] for s in extra)
                if not kodi.yesno('This TV has sources the other TVs don\'t:\n%s\n\nAll TVs must have the same '
                                  'sources. Add these to the shared list (the other TVs add them by themselves)?'
                                  % lines, yes='Add', no='Cancel'):
                    kodi.ok('Setup cancelled. Nothing was changed.')
                    return
                server.publish_sources(conn, extra, name)
            if missing:
                lines = '\n'.join('- %s' % s['path'] for s in missing)
                if not kodi.yesno('The other TVs have sources this TV doesn\'t:\n%s\n\nAll TVs must have the same '
                                  'sources so a library clean never removes anything by mistake. Add them here?'
                                  % lines, yes='Add', no='Cancel'):
                    kodi.ok('Setup cancelled. Nothing was changed.')
                    return
                xmlfiles.add_video_sources(sources_path(), missing)
                sources_changed = True

            # 5. Save what this TV knows today (watched state, 'Set content' settings) before switching.
            if not existing:
                progress.create(kodi.ADDON_NAME, 'Saving this TV\'s watched state...')
                try:
                    pending = save_watched_for('to_shared')
                    pending['seeds'] = library.local_path_seeds(major)
                    kodi.save_json('pending.json', pending)
                finally:
                    progress.close()

            # 6. Point Kodi at the shared database.
            xmlfiles.apply_videodatabase(adv_path(), cfg['host'], cfg['port'], cfg['user'], cfg['password'])
            server.heartbeat(conn, device_id, name, kodi.local_ip(), version, major, None, kodi.ADDON_VERSION)
            server.log_event(conn, 'tv', '%s joined the shared library' % name, 'Kodi %s' % version)
    except xmlfiles.XmlFileError as e:
        kodi.ok(str(e))
        return
    except MySQLError as e:
        kodi.ok('Server error: %s\nNothing was changed on this TV.' % e.msg)
        return

    kodi.update_state(configured=True, marker_path=marker, pending_first_run=True, last_block_id=-1,
                      offline=False, offline_cfg=None)
    msg = 'Setup complete.'
    if info:
        msg += '\n' + '\n'.join(info)
    if sources_changed:
        msg += '\nMissing sources were added to this TV.'
    kodi.ask_restart(msg)


# -- other menu entries ---------------------------------------------------------
def _with_conn(fn):
    cfg = current_cfg()
    if not cfg:
        kodi.ok('This TV does not use the shared library yet. Choose "Set up this TV".')
        return None
    try:
        with server.connect(cfg) as conn:
            return fn(conn)
    except MySQLError as e:
        kodi.ok('Server error: %s' % e.msg)
    except OSError as e:
        kodi.ok('Cannot reach the server %s: %s' % (cfg['host'], e))
    return None


def status():
    cfg = current_cfg()
    st = kodi.state()
    version, major = kodi.kodi_version()
    lines = ['[B]This TV[/B]: %s - Kodi %s' % (kodi.device_name(), version)]
    if not cfg:
        if st.get('offline'):
            lines.append('[COLOR orange]Offline mode: using the local library until the server is back.[/COLOR]')
        else:
            lines.append('Shared library: [COLOR red]not set up[/COLOR]')
        xbmcgui.Dialog().textviewer(kodi.ADDON_NAME, '\n'.join(lines))
        return
    lines.append('Server: %s:%s' % (cfg['host'], cfg['port']))
    reach = discovery.marker_reachable(st.get('marker_path'))
    if reach is not None:
        lines.append('NFS share: %s' % ('[COLOR green]reachable[/COLOR]' if reach else '[COLOR red]UNREACHABLE[/COLOR]'))

    def body(conn):
        db = server.video_db_name(conn, major, kodi.VIDEO_DB_VERSIONS)
        lines.append('Database: %s (MariaDB %s)' % (db or 'not created yet', conn.server_version))
        if db:
            guarded = server.ensure_guard(conn, db)
            lines.append('Mass-delete guard: [COLOR green]active[/COLOR] on %s' % ', '.join(guarded))
        limits, ov = server.guard_status(conn)
        lines.append('Limits: ' + ', '.join('%s %s per %s min' % (c['tbl'], c['max_deletes'], c['window_min'])
                                           for c in limits))
        if ov.get('active') == '1':
            lines.append('[COLOR orange]Temporary permission active until %s (%s)[/COLOR]'
                         % (ov['allow_until'], ov['set_by']))
        lines.append('')
        lines.append('[B]Automatic updates[/B] (whichever TV is on does them)')
        if server.tasks_available(conn):
            mine_on = []
            if kodi.setting_bool('auto_scan', True):
                mine_on.append('update')
            if kodi.setting_bool('auto_clean', True):
                mine_on.append('clean')
            lines.append('On this TV: %s' % (', '.join(mine_on) or 'off'))
            for t in server.task_status(conn):
                label = 'Library update' if t['task'] == 'scan' else 'Library clean'
                if t['running'] == '1':
                    lines.append('- %s: [COLOR orange]running now[/COLOR] on %s' % (label, t['last_by']))
                elif t['last_finished']:
                    lines.append('- %s: last %s by %s (%s)' % (label, t['last_finished'][:16], t['last_by'],
                                                               t['last_result']))
                else:
                    lines.append('- %s: not run yet' % label)
        else:
            lines.append('[COLOR orange]Run KodiSharedLibrary-Setup 1.1.0 or newer on the PC to enable them.[/COLOR]')
        lines.append('')
        lines.append('[B]Other TVs[/B]')
        others = server.other_clients(conn, st['device_id'])
        for o in others:
            lines.append('- %s: Kodi %s, %s, last seen %s' % (o['name'], o['kodi_version'], o['db_name'], o['last_seen']))
        if not others:
            lines.append('- none registered')
        blocking, info = server.version_problems(version, major, others)
        lines.extend('[COLOR red]%s[/COLOR]' % m for m in blocking)
        lines.extend('[COLOR orange]%s[/COLOR]' % m for m in info)
        missing, extra = server.compare_sources(xmlfiles.read_video_sources(sources_path()),
                                                server.canonical_sources(conn))
        lines.append('')
        if missing or extra:
            lines.append('[COLOR red]Sources differ from the other TVs![/COLOR]')
            lines.extend('- missing here: %s' % s['path'] for s in missing)
            lines.extend('- only here: %s' % s['path'] for s in extra)
        else:
            lines.append('Sources: [COLOR green]same as the other TVs[/COLOR]')
        lines.append('')
        lines.append('[B]Latest removals[/B]')
        for r in server.recent_deletes(conn):
            flag = ' [COLOR red]BLOCKED[/COLOR]' if r['blocked'] == '1' else ''
            lines.append('- %s %s: %s (%s)%s' % (r['ts'][:16], r['tbl'], server.clean_info(r['info']), r['client_host'], flag))
        return True

    _with_conn(body)
    xbmcgui.Dialog().textviewer(kodi.ADDON_NAME, '\n'.join(lines))


def allow_mass_delete():
    if not kodi.yesno('The guard blocks removing many items at once (for example a library clean while the '
                      'NFS share is offline).\n\nOnly allow it if you REALLY want to remove many items now. '
                      'It is allowed for 15 minutes, on every TV.', yes='Allow 15 min', no='Cancel'):
        return
    if _with_conn(lambda c: server.allow_mass_delete(c, 15, kodi.device_name()) or
                  server.log_event(c, 'guard', 'Mass removal allowed for 15 minutes', 'on %s' % kodi.device_name()) or True):
        kodi.ok('Allowed for 15 minutes. Run the clean or removal now.')


def cancel_allow():
    if _with_conn(lambda c: server.allow_mass_delete(c, 0, kodi.device_name()) or
                  server.log_event(c, 'guard', 'Mass removal permission cancelled', 'on %s' % kodi.device_name()) or True):
        kodi.notify('Guard restored.')


def restore_watched():
    pending = kodi.load_json('pending.json')
    if not pending or not pending.get('watched'):
        kodi.ok('There is no saved watched state left to restore.')
        return
    applied, remaining = library.apply_watched(pending['watched'])
    pending['watched'] = remaining
    kodi.save_json('pending.json', pending)
    kodi.ok('Updated %d items. %d are not in the library yet (scan, then try again).' % (applied, len(remaining)))


def back_online():
    try:
        if go_online():
            kodi.ask_restart('Switched back to the shared library.')
    except xmlfiles.XmlFileError as e:
        kodi.ok(str(e))


def disable():
    if not current_cfg() and not kodi.state().get('offline'):
        kodi.ok('This TV already uses its local library.')
        return
    if not kodi.yesno('Switch this TV back to its own local library, for good?\n\nThe shared library stays as it '
                      'is for the other TVs. The current watched state is carried over; new movies need a scan.',
                      yes='Use local library', no='Cancel'):
        return
    if current_cfg():
        save_watched_for('to_local')
        try:
            xmlfiles.remove_videodatabase(adv_path())
        except xmlfiles.XmlFileError as e:
            kodi.ok(str(e))
            return
    kodi.update_state(configured=False, offline=False, offline_cfg=None)
    kodi.ask_restart('Done. You can now disable or uninstall this add-on if you like.')


# -- dashboard ---------------------------------------------------------------------
GREEN, ORANGE, RED, GREY = 'FF2ECC71', 'FFF39C12', 'FFE74C3C', 'FF9E9E9E'


def _c(color, text):
    return '[COLOR %s]%s[/COLOR]' % (color, text)


def _item(label, label2, icon, poster=None):
    li = xbmcgui.ListItem(label, label2)
    li.setArt({'icon': poster or icon, 'thumb': poster or icon})
    return li


def _pick(heading, rows):
    """rows: list of (label, label2, icon, action or None[, poster]).
    Returns the chosen action, None for an information-only row, or False when cancelled."""
    items = [_item(r[0], r[1], r[2], r[4] if len(r) > 4 else None) for r in rows]
    idx = xbmcgui.Dialog().select(heading, items, useDetails=True)
    action = rows[idx][3] if idx >= 0 else False
    if action:
        xbmc.sleep(150)  # let this dialog close before the next one opens
    return action


def _tv_rows(conn):
    """One dashboard row per registered TV; selecting it shows its details."""
    me = kodi.state()['device_id']
    _, my_major = kodi.kodi_version()
    playing = server.now_playing_all(conn) if server.now_playing_supported(conn) else {}
    rows = []
    for c in server.all_clients(conn):
        on = c['mins'] is not None and int(c['mins']) <= server.ONLINE_MINUTES
        this = c['device_id'] == me
        name = 'TV: %s%s' % (c['name'], '  (this TV)' if this else '')
        state = _c(GREEN, 'On now') if on else _c(GREY, 'Off, last seen %s' % server.ago(c['mins']))
        version = 'Kodi %s' % c['kodi_version']
        different = bool(c['kodi_major']) and int(c['kodi_major']) != my_major
        if different:
            version = _c(RED, version + ' (different version!)')
        label2 = '%s  |  %s  |  add-on %s' % (state, version, c['addon_version'])
        np = playing.get(c['device_id']) if on else None
        np_text = ''
        if np:
            pc = int(round(100.0 * np['position'] / np['total'])) if np['total'] else 0
            np_text = '%s %s  %d%%  (%s of %s)' % ('Paused:' if np['paused'] else 'Playing:', np['title'], pc,
                                                  library.minutes(np['position']), library.minutes(np['total']))
            label2 = '%s  |  %s' % (_c(GREEN, np_text), label2)
        details = '\n'.join([
            '[B]%s[/B]%s' % (c['name'], '  (this TV)' if this else ''),
            '',
            'Status:         %s' % ('[COLOR %s]on now[/COLOR]' % GREEN if on else
                                    'off, last seen %s (%s)' % (server.ago(c['mins']), c['last_seen'])),
            'Kodi version:   %s%s' % (c['kodi_version'],
                                      '  [COLOR %s]different from this TV: they do not share the library[/COLOR]'
                                      % RED if different else ''),
            'Add-on version: %s' % c['addon_version'],
            'IP address:     %s' % (c['ip'] or 'not known yet'),
            'Library:        %s' % (c['db_name'] or 'not created yet'),
            'Now playing:    %s' % (np_text or 'nothing'),
            'Last check-in:  %s' % c['last_seen'],
            '',
            'Each TV checks in every 5 minutes while Kodi is open.',
        ])
        rows.append((name, label2, 'DefaultNetwork.png',
                     lambda d=details, n=c['name']: xbmcgui.Dialog().textviewer('TV: %s' % n, d)))
    return rows


# -- library browser ------------------------------------------------------------------
def _browse(heading, rows):
    """Shows a list until the user goes back; selecting a row runs its action (usually a details view)."""
    while True:
        action = _pick(heading, rows)
        if action is False:
            return
        if action:
            action()
        xbmc.sleep(150)


def _textview(title, text):
    return lambda: xbmcgui.Dialog().textviewer(title, text)


def _is_new(dateadded, days=7):
    """Added in the last days (Kodi's 'YYYY-MM-DD HH:MM:SS')."""
    import datetime
    try:
        # Not strptime: inside Kodi it is None from the second time an add-on runs (a Python bug Kodi never got around).
        year, month, day = (dateadded or '')[:10].split('-')
        added = datetime.date(int(year), int(month), int(day))
    except ValueError:
        return False
    return (datetime.date.today() - added).days < days


def _new(label, dateadded, unwatched):
    return '%s  %s' % (label, _c(ORANGE, 'NEW')) if unwatched and _is_new(dateadded) else label


def _watched(n, item=None):
    if n:
        return _c(GREEN, 'Watched')
    p = library.progress(item) if item else None
    return _c(ORANGE, 'In progress %d%%' % p) if p is not None else _c(GREY, 'Not watched')


def library_screen():
    try:
        ms, ss = library.movies(), library.tvshows()
    except kodi.RpcError as e:
        kodi.ok('Could not read the library: %s' % e)
        return
    watched = sum(1 for m in ms if m.get('playcount'))
    eps = sum(s.get('episode') or 0 for s in ss)
    weps = sum(s.get('watchedepisodes') or 0 for s in ss)

    def movie_rows():
        return [(_new('%s (%s)' % (m['title'], m.get('year') or '?'), m.get('dateadded'), not m.get('playcount')),
                 '%s  |  added %s  |  %d min' % (_watched(m.get('playcount'), m), (m.get('dateadded') or '')[:10],
                                                  (m.get('runtime') or 0) // 60),
                 'DefaultMovies.png', lambda m=m: _movie_menu(m),
                 (m.get('art') or {}).get('poster')) for m in ms]

    def show_rows():
        rows = []
        for s in ss:
            total, seen = s.get('episode') or 0, s.get('watchedepisodes') or 0
            prog = _c(GREEN, 'All watched') if total and seen >= total else '%d of %d episodes watched' % (seen, total)
            rows.append((_new('%s (%s)' % (s['title'], s.get('year') or '?'), s.get('dateadded'), seen < total),
                         '%s  |  %s seasons  |  added %s' % (prog, s.get('season') or 0, (s.get('dateadded') or '')[:10]),
                         'DefaultTVShows.png', lambda s=s: _show_menu(s),
                         (s.get('art') or {}).get('poster')))
        return rows

    def recent_rows():
        rows = []
        for kind, x in library.recently_added():
            art = x.get('art') or {}
            if kind == 'movie':
                rows.append(('%s (%s)' % (x['title'], x.get('year') or '?'),
                             'Movie  |  added %s  |  %s' % ((x.get('dateadded') or '')[:16], _watched(x.get('playcount'))),
                             'DefaultMovies.png', None, art.get('poster')))
            else:
                rows.append(('%s  S%02dE%02d' % (x.get('showtitle'), x.get('season') or 0, x.get('episode') or 0),
                             '%s  |  added %s  |  %s' % (x.get('title'), (x.get('dateadded') or '')[:16],
                                                          _watched(x.get('playcount'))),
                             'DefaultTVShows.png', None, art.get('tvshow.poster') or art.get('thumb')))
        return rows

    def continue_rows():
        rows = []
        for kind, x in library.in_progress():
            r = x.get('resume') or {}
            pc = int(round(100.0 * r.get('position', 0) / r['total'])) if r.get('total') else 0
            when = '%s of %s  |  last played %s' % (library.minutes(r.get('position')), library.minutes(r.get('total')),
                                                    (x.get('lastplayed') or '')[:16])
            art = x.get('art') or {}
            if kind == 'movie':
                rows.append(('%s (%s)  %s' % (x['title'], x.get('year') or '?', _c(ORANGE, '%d%%' % pc)), 'Movie  |  ' + when,
                             'DefaultMovies.png', None, art.get('poster')))
            else:
                rows.append(('%s  S%02dE%02d  %s' % (x.get('showtitle'), x.get('season') or 0, x.get('episode') or 0,
                                                    _c(ORANGE, '%d%%' % pc)), '%s  |  %s' % (x.get('title'), when),
                             'DefaultTVShows.png', None, art.get('tvshow.poster') or art.get('thumb')))
        return rows or [('Nothing in progress', 'Movies and episodes stopped part-way appear here', 'DefaultIconInfo.png', None)]

    started = sum(1 for m in ms if library.progress(m) is not None)
    rows = [('Continue watching', 'Movies and episodes stopped part-way; any TV resumes from the same point',
             'DefaultInProgressShows.png', lambda: _browse('Continue watching', continue_rows())),
            ('Movies', '%d movies  |  %d watched  |  %d in progress  |  %d to watch'
             % (len(ms), watched, started, len(ms) - watched - started),
             'DefaultMovies.png', lambda: _browse('Movies (%d)' % len(ms), movie_rows())),
            ('TV shows', '%d shows  |  %d of %d episodes watched' % (len(ss), weps, eps),
             'DefaultTVShows.png', lambda: _browse('TV shows (%d)' % len(ss), show_rows())),
            ('Recently added', 'The latest movies and episodes', 'DefaultRecentlyAddedMovies.png',
             lambda: _browse('Recently added', recent_rows()))]
    _browse('Library', rows)


def _movie_menu(m):
    name = '%s (%s)' % (m['title'], m.get('year') or '?')
    action = _pick(name, [
        ('Details', 'Plot, rating, file, watched state', 'DefaultMovies.png', _textview(m['title'], library.movie_details(m))),
        ('Watch trailer', 'Play the trailer in use', 'DefaultVideo.png', lambda: watch_trailer(m['movieid'])),
        ('Choose trailer', 'Replace the trailer the scraper found, on every TV', 'DefaultVideo.png',
         lambda: choose_trailer(m['movieid']))])
    if action:
        action()


def _show_menu(s):
    action = _pick('%s (%s)' % (s['title'], s.get('year') or '?'), [
        ('Details', 'Plot, seasons, watched state', 'DefaultTVShows.png', _textview(s['title'], library.show_details(s))),
        ('Watch trailer', 'Play the trailer in use', 'DefaultVideo.png', lambda: watch_show_trailer(s['tvshowid'])),
        ('Choose trailer', 'One for the whole show, on every TV', 'DefaultVideo.png',
         lambda: choose_show_trailer(s['tvshowid']))])
    if action:
        action()


# -- trailers --------------------------------------------------------------------------------
def _preview(path):
    """Plays a trailer full screen and waits until it is stopped, then the list comes back."""
    player, mon = xbmc.Player(), xbmc.Monitor()
    player.play(path)
    for _ in range(40):  # up to 20 s for YouTube to start
        if player.isPlaying() or mon.waitForAbort(0.5):
            break
    while player.isPlaying() and not mon.waitForAbort(0.5):
        pass
    xbmc.sleep(300)


def _search_trailers(name, current):
    """What YouTube finds for the title, or [] after saying why."""
    xbmc.executebuiltin('ActivateWindow(busydialognocancel)')
    try:
        found, problem = trailers.mark_blocked(trailers.search_options(name, current)), 'YouTube found no trailers for %s.' % name
    except Exception as e:
        found, problem = [], 'Could not search YouTube. Try again later. (%s)' % e
    finally:
        xbmc.executebuiltin('Dialog.Close(busydialognocancel)')
    if not found:
        kodi.ok(problem)
    return found


def _choose_trailer(conn, name, uniqueid, current_path, find_id, find_options, save):
    """Lists the YouTube trailers TMDB has for the title (or what a YouTube search finds), with a preview; save(tmdb id, video key, path) keeps the
    chosen one. True when one was saved."""
    key = server.tmdb_key(conn)
    if not key:
        kodi.ok('First save your TMDB key in the dashboard on the PC (Settings > TMDB and ratings). '
                'It needs the PC setup 1.5.4 or newer.')
        return False
    current = trailers.youtube_key(current_path)
    xbmc.executebuiltin('ActivateWindow(busydialognocancel)')
    try:
        tmdb = find_id(key, uniqueid)
        opts = trailers.mark_blocked(find_options(key, tmdb, current)) if tmdb else []
    except Exception as e:
        xbmc.executebuiltin('Dialog.Close(busydialognocancel)')
        kodi.ok('Could not ask TMDB for the trailers: %s' % e)
        return False
    xbmc.executebuiltin('Dialog.Close(busydialognocancel)')
    if not tmdb:
        kodi.ok('%s has no TMDB or IMDb id in the library, so its trailers cannot be looked up.' % name)
        return False
    from_tmdb, searching = opts, False
    while True:
        other = (("Back to TMDB's list", '', 'DefaultFolderBack.png', 'tmdb') if searching else
                 ('Search YouTube', 'For a trailer TMDB does not have. Check that it is the right one: a search also finds other videos',
                  'DefaultAddonsSearch.png', 'search'))
        rows = [(o['name'] + ('  ' + _c(GREEN, '(in use)') if o['current'] else ''), trailers.describe(o),
                 'DefaultVideo.png', o, 'https://i.ytimg.com/vi/%s/mqdefault.jpg' % o['key']) for o in opts]
        none_plays = not any(not o.get('blocked') for o in opts)
        rows = [other] + rows if none_plays else rows + [other]
        heading = 'Trailer for %s' % name
        if none_plays and not searching:
            heading = ('TMDB\'s trailers do not play here: %s' if opts else 'TMDB has no trailers for %s') % name
        o = _pick(heading, rows)
        if o is False:
            return False
        if o == 'tmdb':
            opts, searching = from_tmdb, False
            continue
        if o == 'search':
            found = _search_trailers(name, current)
            if found:
                opts, searching = found, True
            continue
        path = trailers.trailer_path(o['key'], current_path)
        choice = xbmcgui.Dialog().select(o['name'], ['Preview (full screen; stop to come back here)',
                                                     'Already in use' if o['current'] else 'Use this trailer on every TV'])
        if choice == 0:
            _preview(path)
        elif choice == 1 and not o['current']:
            save(tmdb, o['key'], path)
            return True
        xbmc.sleep(150)


def choose_trailer(movieid):
    """Another trailer for the movie; it replaces the scraper's on every TV."""
    try:
        m = (kodi.rpc('VideoLibrary.GetMovieDetails', {'movieid': int(movieid),
                                                        'properties': ['title', 'year', 'trailer', 'uniqueid']}) or {}).get('moviedetails')
    except kodi.RpcError as e:
        kodi.ok('Could not read the movie: %s' % e)
        return
    if not m:
        kodi.ok('This movie is not in the library.')
        return
    name = '%s (%s)' % (m['title'], m.get('year') or '?')

    def body(conn):
        def save(tmdb, video_key, path):
            kodi.rpc('VideoLibrary.SetMovieDetails', {'movieid': int(movieid), 'trailer': path})
            kept = server.trailer_choices_available(conn)
            if kept:
                server.remember_trailer(conn, tmdb, video_key, kodi.device_name())
            server.log_event(conn, 'trailer', 'Trailer chosen: %s' % name, 'on %s' % kodi.device_name())
            if kept:
                kodi.notify('Trailer saved for %s on every TV.' % name)
            else:
                kodi.ok('Trailer saved for %s on every TV. Update the PC setup (1.5.4 or newer) so it is kept '
                        'when the library is refreshed.' % name)
        _choose_trailer(conn, name, m.get('uniqueid'), m.get('trailer'), trailers.tmdb_movie_id, trailers.options_for, save)

    _with_conn(body)


def _show(showid):
    """The TV show as Kodi knows it (without the trailer: its API leaves it out), or None after saying why."""
    try:
        s = (kodi.rpc('VideoLibrary.GetTVShowDetails', {'tvshowid': int(showid),
                                                         'properties': ['title', 'year', 'uniqueid']}) or {}).get('tvshowdetails')
    except kodi.RpcError as e:
        kodi.ok('Could not read the TV show: %s' % e)
        return None
    if not s:
        kodi.ok('This TV show is not in the library.')
    return s or None


def _show_trailer(conn, showid, title):
    """(library database, trailer in use) of a TV show, or None after saying why it cannot be read."""
    db = server.video_db_name(conn, kodi.kodi_version()[1], kodi.VIDEO_DB_VERSIONS)
    if not server.show_trailers_supported(conn, db):
        kodi.ok('Trailers of TV shows need the PC setup 1.5.91 or newer, and Kodi 21. Nothing was changed.')
        return None
    path = server.show_trailer(conn, db, showid, title)
    if path is None:
        kodi.ok('%s is not in the shared library. Is this TV using its local library?' % title)
        return None
    return db, path


def choose_show_trailer(showid):
    """Another trailer for the TV show (one per show), on every TV. True when one was saved."""
    s = _show(showid)
    if not s:
        return False
    name = '%s (%s)' % (s['title'], s.get('year') or '?')

    def body(conn):
        found = _show_trailer(conn, showid, s['title'])
        if not found:
            return False
        db, current = found

        def save(tmdb, video_key, path):
            server.remember_show_trailer(conn, tmdb, video_key, kodi.device_name())
            server.set_show_trailer(conn, db, showid, s['title'], path)
            server.log_event(conn, 'trailer', 'Trailer chosen: %s' % name, 'on %s' % kodi.device_name())
            kodi.notify('Trailer saved for %s on every TV.' % name)
        return _choose_trailer(conn, name, s.get('uniqueid'), current, trailers.tmdb_show_id, trailers.show_options_for, save)

    return bool(_with_conn(body))


def _context_title():
    """(kind, library id) of the title whose context menu was opened; the id is -1 when it is not in the library."""
    item = getattr(sys, 'listitem', None)
    tag = item.getVideoInfoTag() if item is not None else None
    dbid = tag.getDbId() if tag else -1
    kind = tag.getMediaType() if tag else ''
    if not dbid or dbid < 0:
        dbid = int(xbmc.getInfoLabel('ListItem.DBID') or -1)
    return kind or xbmc.getInfoLabel('ListItem.DBType'), dbid


def context_trailer():
    """Context menu of a movie or TV show in Kodi's own library: Choose trailer."""
    def run():
        kind, dbid = _context_title()
        if dbid < 0 or kind not in ('movie', 'tvshow'):
            kodi.ok('Choose trailer works on movies and TV shows of the library.')
        elif kind == 'movie':
            choose_trailer(dbid)
        elif choose_show_trailer(dbid):
            # Kodi does not know the show changed: read the list again, so Watch trailer and Information have it.
            xbmc.executebuiltin('Container.Refresh')
    _guarded(run)


def watch_trailer(movieid):
    """Plays the movie's trailer (the one chosen on a TV or the PC, or the scraper's)."""
    m = (kodi.rpc('VideoLibrary.GetMovieDetails', {'movieid': int(movieid), 'properties': ['title', 'trailer']}) or {}).get('moviedetails') or {}
    if not m.get('trailer'):
        kodi.ok('%s has no trailer yet. Use "Choose trailer" to pick one.' % (m.get('title') or 'This movie'))
        return
    xbmc.Player().play(m['trailer'])


def watch_show_trailer(showid):
    """Plays the TV show's trailer, read now: another TV or the PC may have changed it since the list was opened."""
    s = _show(showid)
    found = _with_conn(lambda conn: _show_trailer(conn, showid, s['title'])) if s else None
    if not found:
        return
    if not found[1]:
        kodi.ok('%s has no trailer yet. Use "Choose trailer" to pick one.' % s['title'])
        return
    xbmc.Player().play(found[1])


def context_watch_trailer():
    """Context menu of a movie or TV show in Kodi's own library: Watch trailer."""
    def run():
        kind, dbid = _context_title()
        if dbid < 0 or kind not in ('movie', 'tvshow'):
            kodi.ok('Watch trailer works on movies and TV shows of the library.')
        elif kind == 'movie':
            watch_trailer(dbid)
        else:
            watch_show_trailer(dbid)
    _guarded(run)


# -- backups ------------------------------------------------------------------------------
def _backup_summary(conn):
    if not server.backups_available(conn):
        return _c(RED, 'Run KodiSharedLibrary-Setup 1.3.0 or newer on the PC')
    settings, meta, copies, _ = server.backup_overview(conn)
    agent = meta.get('agent_seen') or {}
    parts = ['%d %s' % (len(copies), 'copy' if len(copies) == 1 else 'copies')]
    if copies:
        parts.append('last %s' % server.ago(copies[0]['mins']))
    parts.append(('daily at %s' % settings.get('time', '04:00')) if settings.get('enabled', '1') != '0'
                 else _c(ORANGE, 'daily OFF'))
    if agent.get('mins') is None or int(agent['mins']) > 40:
        parts.append(_c(RED, 'PC agent not seen recently'))
    return '  |  '.join(parts)


def backups_screen():
    me = kodi.device_name()

    def load(conn):
        return server.backup_overview(conn) if server.backups_available(conn) else 'old'

    def change(fn, done_msg):
        if _with_conn(lambda c: fn(c) or server.log_event(c, 'setting', done_msg, 'on %s' % me) or True):
            kodi.notify(done_msg)

    def back_up_now():
        change(lambda c: server.request_backup(c, me), 'Backup requested: the PC makes it within 15 minutes.')

    def change_daily():
        options = ['Off'] + ['%02d:00' % h for h in range(24)]
        idx = xbmcgui.Dialog().select('Daily backup', options)
        if idx < 0:
            return
        if idx == 0:
            change(lambda c: server.set_backup_setting(c, 'enabled', '0'), 'Daily backup turned off.')
        else:
            change(lambda c: (server.set_backup_setting(c, 'time', options[idx]),
                              server.set_backup_setting(c, 'enabled', '1')),
                   'Daily backup at %s.' % options[idx])

    def change_keep():
        choices = server.BACKUP_KEEP_CHOICES
        idx = xbmcgui.Dialog().select('How many copies to keep', ['%d copies' % n for n in choices])
        if idx >= 0:
            change(lambda c: server.set_backup_setting(c, 'keep', str(choices[idx])),
                   'Keeping %d copies; older ones are removed by the PC.' % choices[idx])

    def delete_copy(name, created):
        if kodi.yesno('Delete the backup from %s?\n\n%s\n\nIt cannot be undone.' % (created, name),
                      yes='Delete', no='Cancel'):
            change(lambda c: server.request_delete(c, name, me), 'Delete requested: the PC does it within 15 minutes.')

    while True:
        res = _with_conn(load)
        if res is None:
            return
        if res == 'old':
            kodi.ok('Managing backups from the TVs needs KodiSharedLibrary-Setup 1.3.0 or newer on the PC.\n'
                    'Until then the PC keeps making its daily backup as before.')
            return
        settings, meta, copies, requests = res
        agent = meta.get('agent_seen') or {}
        last = meta.get('last_backup_result') or {}
        rows = []
        if agent.get('mins') is None or int(agent['mins']) > 40:
            rows.append(('PC agent not seen recently', _c(RED, 'Is the PC on? Requests wait until it is.'),
                         'DefaultIconWarning.png', None))
        last_txt = last.get('v') or 'none yet'
        if 'FAILED' in last_txt:
            last_txt = _c(RED, last_txt)
        rows.append(('Back up now', 'The PC makes it within 15 minutes  |  last result: %s' % last_txt,
                     'DefaultAddonsUpdates.png', back_up_now))
        enabled = settings.get('enabled', '1') != '0'
        rows.append(('Daily backup: %s' % (('at %s' % settings.get('time', '04:00')) if enabled else 'OFF'),
                     'If the PC is off at that time, it is made as soon as the PC is on', 'DefaultAddonService.png',
                     change_daily))
        rows.append(('Copies kept: %s' % settings.get('keep', '30'),
                     'Older ones are removed automatically (copies taken before a restore are always kept)',
                     'DefaultAddonService.png', change_keep))
        for r in requests:
            what = 'Back up now' if r['action'] == 'backup' else 'Delete %s' % (r['target'] or '')
            color = {'pending': ORANGE, 'running': ORANGE, 'done': GREEN, 'failed': RED}.get(r['status'], GREY)
            rows.append(('Request: %s' % what, '%s  |  by %s, %s%s' % (
                _c(color, r['status']), r['requested_by'], server.ago(r['mins']),
                ('  |  %s' % r['result']) if r['result'] else ''), 'DefaultIconInfo.png', None))
        for cp in copies:
            created = (cp['created'] or '')[:16]
            rows.append(('Backup %s' % created, '%s  |  %s  |  %s' % (cp['reason'], server.human_size(cp['size_bytes']),
                                                                     server.ago(cp['mins'])),
                         'DefaultFile.png', lambda n=cp['name'], d=created: delete_copy(n, d)))
        rows.append(('Restore a backup', 'Only on the PC: Start menu > Kodi Shared Library > Restore a backup',
                     'DefaultIconInfo.png', None))
        action = _pick('Backups on the PC (%d %s)' % (len(copies), 'copy' if len(copies) == 1 else 'copies'), rows)
        if action is False:
            return
        if action:
            action()
        xbmc.sleep(200)


# -- history ------------------------------------------------------------------------------
KIND_LABELS = {
    'added': ('Added', GREEN, 'DefaultAddSource.png'),
    'removed': ('Removed', ORANGE, 'DefaultIconWarning.png'),
    'blocked': ('Blocked removal', RED, 'DefaultIconError.png'),
    'watched': ('Watched', GREEN, 'DefaultTVShows.png'),
    'unwatched': ('Marked unwatched', GREY, 'DefaultTVShows.png'),
    'update': ('Library update', GREY, 'DefaultAddonsUpdates.png'),
    'clean': ('Library clean', GREY, 'DefaultAddonsUpdates.png'),
    'backup': ('Backup', GREY, 'DefaultHardDisk.png'),
    'restore': ('Restore', ORANGE, 'DefaultHardDisk.png'),
    'guard': ('Safeguard', ORANGE, 'DefaultIconInfo.png'),
    'tv': ('TV', GREY, 'DefaultNetwork.png'),
    'setting': ('Setting', GREY, 'DefaultAddonProgram.png'),
    'cleanup': ('Cleanup', ORANGE, 'DefaultIconWarning.png'),
    'ratings': ('Ratings', GREY, 'DefaultIconInfo.png'),
    'trailer': ('Trailer', GREY, 'DefaultVideo.png'),
    'match': ('Match', GREY, 'DefaultTVShows.png'),
}
HISTORY_FILTERS = [('all', 'Everything'), ('added', 'Added'), ('removed', 'Removed and blocked'),
                   ('watched', 'Watched'), ('system', 'Updates, backups and settings')]


def _who(client, names):
    ip = (client or '').split('@')[-1]
    return 'PC' if client == 'PC' else names.get(ip, ip or '?')


def history_screen():
    group, search = 'all', ''
    while True:
        def load(conn):
            names = {c['ip']: c['name'] for c in server.all_clients(conn) if c['ip']}
            return server.history(conn, group, 200, search), names
        res = _with_conn(load)
        if res is None:
            return
        events, names = res
        label = dict(HISTORY_FILTERS)[group]
        rows = [('Show: %s' % label, 'Change what is listed', 'DefaultIconInfo.png', 'filter'),
                ('Search: %s' % (search or 'all titles'), 'Find a title', 'DefaultAddonsSearch.png', 'search')]
        for e in events:
            text, color, icon = KIND_LABELS.get(e['kind'], (e['kind'], GREY, 'DefaultIconInfo.png'))
            item = server.clean_info(e['item']) if e['kind'] in ('removed', 'blocked') else (e['item'] or '')
            rows.append(('%s  %s' % (_c(color, text), item),
                         '%s  |  %s  |  %s%s' % (e['ts'], server.ago(e['mins']), _who(e['client'], names),
                                                 ('  |  %s' % e['detail']) if e['detail'] and e['kind'] not in
                                                 ('removed', 'blocked', 'added', 'watched', 'unwatched') else ''),
                         icon, None))
        if len(rows) == 2:
            rows.append(('Nothing yet', 'Events appear here as they happen', 'DefaultIconInfo.png', None))
        action = _pick('History (%d)' % len(events), rows)
        if action is False:
            return
        if action == 'filter':
            idx = xbmcgui.Dialog().select('Show', [f[1] for f in HISTORY_FILTERS])
            if idx >= 0:
                group = HISTORY_FILTERS[idx][0]
        elif action == 'search':
            search = xbmcgui.Dialog().input('Search a title', search).strip()
        xbmc.sleep(150)


def _history_summary(conn):
    try:
        last = server.history(conn, 'all', 1)
    except Exception:
        return ''
    if not last:
        return 'Nothing yet'
    e = last[0]
    text = KIND_LABELS.get(e['kind'], (e['kind'],))[0]
    item = server.clean_info(e['item']) if e['kind'] in ('removed', 'blocked') else (e['item'] or '')
    return 'Last: %s %s, %s' % (text.lower(), item, server.ago(e['mins']))


def _kodi_startup_update():
    """Kodi's own 'Update library on startup' (True/False, None if unknown)."""
    try:
        return bool((kodi.rpc('Settings.GetSettingValue', {'setting': 'videolibrary.updateonstartup'}) or {})
                    .get('value'))
    except kodi.RpcError:
        return None


def _library_auto_update():
    try:
        d = kodi.rpc('Addons.GetAddonDetails', {'addonid': 'service.libraryautoupdate', 'properties': ['enabled']})
    except kodi.RpcError:
        return 'not installed'
    return 'enabled' if (d or {}).get('addon', {}).get('enabled') else 'disabled'


def _updates_info(conn):
    """(dashboard summary, rows for the 'Library updates' screen) from this TV's settings and the shared tasks."""
    on_start = kodi.setting_bool('scan_on_start', True)
    regular = kodi.setting_bool('auto_scan', True)
    clean = kodi.setting_bool('auto_clean', True)
    scan_h = kodi.SCAN_HOURS[min(max(kodi.setting_int('scan_interval', 2), 0), len(kodi.SCAN_HOURS) - 1)]
    clean_h = kodi.CLEAN_HOURS[min(max(kodi.setting_int('clean_interval', 1), 0), len(kodi.CLEAN_HOURS) - 1)]
    native = _kodi_startup_update()
    lau = _library_auto_update()
    tasks_ok = server.tasks_available(conn)

    last = {}
    if tasks_ok:
        for t in server.task_status_ago(conn):
            if t['running'] == '1':
                last[t['task']] = _c(ORANGE, 'running now on %s' % t['last_by'])
            elif t.get('interrupted') == '1':
                last[t['task']] = _c(ORANGE, 'interrupted on %s (TV off); the next TV that is on takes over'
                                     % t['last_by'])
            elif t['mins_ago'] is not None:
                last[t['task']] = 'last %s on %s' % (server.ago(t['mins_ago']), t['last_by'])
            else:
                last[t['task']] = 'not run yet'

    def onoff(v):
        return _c(GREEN, 'ON') if v else _c(GREY, 'OFF')

    def hours(h):
        return '%d hours' % h if h < 48 else '%d days' % (h // 24)

    if native is None:
        native_txt = 'unknown'
    elif native and on_start:
        native_txt = _c(ORANGE, 'ON (turned off at the next Kodi start)')
    elif native:
        native_txt = 'ON'
    else:
        native_txt = 'OFF' + (' (this add-on does it)' if on_start else '')
    lau_txt = _c(RED, 'ENABLED: disable it to avoid double updates') if lau == 'enabled' else lau.capitalize()

    if not tasks_ok:
        summary = _c(RED, 'Off: run KodiSharedLibrary-Setup 1.1.0 or newer on the PC')
    else:
        parts = ['At start %s' % onoff(on_start),
                 ('Every %s' % hours(scan_h)) if regular else 'Regular OFF',
                 ('Clean every %s' % hours(clean_h)) if clean else 'Clean OFF']
        summary = '  |  '.join(parts) + '  |  Update %s' % last.get('scan', 'not run yet')
    rows = [
        ('Update when Kodi starts: %s' % ('ON' if on_start else 'OFF'),
         'Kodi\'s own "Update library on startup": %s' % native_txt, 'DefaultAddonsUpdates.png', None),
        ('Regular update: %s' % (('every %s' % hours(scan_h)) if regular else 'OFF'),
         last.get('scan', '') or ' ', 'DefaultAddonsUpdates.png', None),
        ('Regular clean: %s' % (('every %s' % hours(clean_h)) if clean else 'OFF'),
         (last.get('clean', '') + '  |  only when every source is reachable').strip(' |'), 'DefaultAddonsUpdates.png',
         None),
        ('Library Auto Update add-on', lau_txt, 'DefaultAddonService.png', None),
        ('Change these settings', 'They apply to this TV; whichever TV is on does the job',
         'DefaultAddonProgram.png', kodi.ADDON.openSettings),
    ]
    if not tasks_ok:
        rows.insert(0, ('Automatic updates are off', _c(RED, 'Run KodiSharedLibrary-Setup 1.1.0 or newer on the PC'),
                        'DefaultIconError.png', None))
    return summary, rows


# -- TV shows with no episodes ---------------------------------------------------------
def _empty_since(s):
    if s['days'] is None:
        return 'Empty for an unknown time'
    return 'Empty since %s (%s)' % (s['since'], 'today' if s['days'] < 1 else
                                    '1 day' if s['days'] == 1 else '%d days' % s['days'])


def _load_empty_shows():
    """(shows that can go, shows that stay with the reason), or None after saying why the folders cannot be checked."""
    from . import emptyshows, service_main
    _, major = kodi.kodi_version()
    progress = xbmcgui.DialogProgress()
    progress.create(kodi.ADDON_NAME, 'Checking the folders of the TV shows with no episodes...')

    def body(conn):
        db = server.video_db_name(conn, major, kodi.VIDEO_DB_VERSIONS)
        shows = server.empty_shows(conn, db) if db else []
        sources_ok = service_main.Service.safe_to_clean
        if shows and not sources_ok(conn, 'Empty TV shows'):
            return False
        sources = xmlfiles.read_video_sources(sources_path())
        go, stay = [], []
        for s in shows:
            state = emptyshows.folder_state(s['paths'], sources)
            if state == emptyshows.GONE:
                go.append(s)
            else:
                stay.append((s, 'its folder is still there: Kodi could add it again' if state == emptyshows.PRESENT
                             else 'its folder is not in the shared sources'))
        # Checked again: if the share stopped answering meanwhile, the folders only look gone.
        return (go, stay) if not go or sources_ok(conn, 'Empty TV shows') else False
    try:
        res = _with_conn(body)
    finally:
        progress.close()
    if res is False:
        kodi.ok('The shared folders do not all answer, or this TV does not have the same sources as the others, so it '
                'is not possible to tell which TV shows were deleted. Nothing was changed. Check that the PC is on '
                'and try again.')
        return None
    return res


def _choose_empty_shows(shows):
    from . import emptyshows
    ticked = [i for i, s in enumerate(shows) if s['days'] is not None and s['days'] >= emptyshows.SUGGESTED_DAYS]
    chosen = xbmcgui.Dialog().multiselect('Remove from the library (ticked: empty for %d days or more)'
                                          % emptyshows.SUGGESTED_DAYS,
                                          [_item(s['title'], _empty_since(s), 'DefaultTVShows.png') for s in shows],
                                          preselect=ticked, useDetails=True)
    if not chosen:
        return
    picked = [shows[i] for i in chosen]
    n = len(picked)
    names = ', '.join(s['title'] for s in picked[:4]) + (' and %d more' % (n - 4) if n > 4 else '')
    if not kodi.yesno('Remove %s from the library, on every TV?\n%s\n\nNo files are deleted. If a show comes back later, '
                      'your rating and the posters you chose for it are lost.'
                      % ('this TV show' if n == 1 else 'these %d TV shows' % n, names), yes='Remove', no='Cancel'):
        return
    _remove_empty_shows(picked)


EMPTY_STOPPED = {
    'sources': 'The shared folders stopped answering. Check that the PC is on and try again.',
    'busy': 'The library is being updated or cleaned right now. Try again in a few minutes.',
    'cancelled': 'Stopped. The rest stay in the library.',
}


def _remove_empty_shows(picked):
    from . import emptyshows, service_main
    n = len(picked)
    _, major = kodi.kodi_version()
    progress = xbmcgui.DialogProgress()
    progress.create(kodi.ADDON_NAME, 'Checking the shared folders...')

    def step(i, title):
        progress.update(100 * i // n, 'Removing %d of %d: %s' % (i + 1, n, title))
        return not progress.iscanceled()

    def body(conn):
        db = server.video_db_name(conn, major, kodi.VIDEO_DB_VERSIONS)
        return emptyshows.remove(conn, db, kodi.state()['device_id'], picked,
                                 lambda: service_main.Service.safe_to_clean(conn, 'Empty TV shows'), by_hand=True, step=step)
    try:
        res = _with_conn(body)
    finally:
        progress.close()
    if not res:
        return      # _with_conn already said why
    done = len(res['removed'])
    if done:
        emptyshows.save(confirmed=True)
    lines = ['%d TV show%s removed from the library.' % (done, '' if done == 1 else 's')]
    if res['kept']:
        lines.append('Not removed, because something changed since the list was made: %s.' % ', '.join(res['kept']))
    if res['failed']:
        lines.append('The server did not remove %s. Look at Safeguards and try again.' % ', '.join(res['failed']))
    elif res['stopped']:
        lines.append(EMPTY_STOPPED[res['stopped']])
    kodi.ok('\n'.join(lines))


def _choose_empty_days():
    from . import emptyshows
    saved = emptyshows.load()
    if not saved['confirmed'] and not saved['days']:
        kodi.ok('First choose and remove the TV shows in the list yourself. After that you can let the add-on do it.')
        return
    labels = ['Off' if not d else 'When empty for %d days' % d for d in emptyshows.AUTO_DAYS]
    idx = xbmcgui.Dialog().select('Remove automatically (this TV, after a clean)', labels,
                                  preselect=emptyshows.AUTO_DAYS.index(saved['days']))
    if idx >= 0:
        emptyshows.save(days=emptyshows.AUTO_DAYS[idx])


def empty_shows_screen():
    """Library updates > TV shows with no episodes: Kodi's clean leaves them behind when their folder is deleted."""
    from . import emptyshows
    while True:
        res = _load_empty_shows()       # read again each time: what was just removed is gone from the list
        if not res:
            return
        go, stay = res
        saved = emptyshows.load()
        rows = []
        if go:
            rows.append(('Choose what to remove (%d)' % len(go), 'TV shows with no episodes whose folder was deleted',
                         'DefaultTVShows.png', lambda: _choose_empty_shows(go)))
        elif not stay:
            rows.append(('Nothing to remove', 'Every TV show in the library has episodes', 'DefaultIconInfo.png', None))
        rows.append(('Remove automatically: %s' % ('after %d days' % saved['days'] if saved['days'] else 'OFF'),
                     'On this TV, after a library clean; only when the folder was deleted', 'DefaultAddonsUpdates.png',
                     _choose_empty_days))
        rows += [('Stays: %s' % s['title'], '%s  |  %s' % (_empty_since(s), why), 'DefaultTVShows.png', None)
                 for s, why in stay]
        action = _pick('TV shows with no episodes', rows)
        if action is False:
            return
        if action:
            action()
        xbmc.sleep(150)


def updates_screen():
    def body(conn):
        summary, rows = _updates_info(conn)
        db = server.video_db_name(conn, kodi.kodi_version()[1], kodi.VIDEO_DB_VERSIONS)
        n = server.empty_shows_count(conn, db) if db else 0
        rows.insert(len(rows) - 1, ('TV shows with no episodes: %d' % n, 'Left behind when their folder is deleted; see and '
                                    'remove them', 'DefaultTVShows.png', empty_shows_screen))
        return summary, rows
    res = _with_conn(body)
    if not res:
        return
    while True:
        action = _pick('Library updates (settings of this TV)', res[1])
        if action is False:
            return
        if action:
            action()
            return
        xbmc.sleep(150)


def safeguards_screen():
    def body(conn):
        _, ov = server.guard_status(conn)
        active = ov.get('active') == '1'
        blocked = server.blocked_count(conn)
        rows = [('Details and latest removals', 'Limits, every TV, sources and the last removals',
                 'DefaultIconInfo.png', status)]
        if active:
            rows.append(('Cancel the mass-removal permission', _c(ORANGE, 'Allowed until %s' % ov['allow_until']),
                         'DefaultIconWarning.png', cancel_allow))
        else:
            rows.append(('Allow a mass removal (15 min)', 'Only when you really want to remove many items',
                         'DefaultIconWarning.png', allow_mass_delete))
        summary = _c(GREEN, 'Active') + ('  |  %d blocked in the last 30 days' % blocked if blocked else '')
        return summary, rows
    res = _with_conn(body)
    if not res:
        return
    action = _pick('Safeguards: %s' % res[0], res[1])
    if action:
        action()


def _setting(key, default=None):
    try:
        return (kodi.rpc('Settings.GetSettingValue', {'setting': key}) or {}).get('value', default)
    except kodi.RpcError:
        return default


def _list_dir(path):
    res = kodi.rpc('Files.GetDirectory', {'directory': path, 'media': 'video',
                                          'properties': ['playcount', 'season', 'episode', 'resume']}) or {}
    return res.get('files') or []


def _open_and_read(path):
    """Opens the path in Kodi's Videos window, as when browsing, and returns what Kodi selected there."""
    xbmc.executebuiltin('ActivateWindow(Videos,%s,return)' % path)
    mon = xbmc.Monitor()
    for _ in range(30):
        if mon.waitForAbort(0.5):
            return None
        if (xbmc.getCondVisibility('Window.IsActive(videos)') and not xbmc.getCondVisibility('Container.IsUpdating')
                and xbmc.getInfoLabel('Container.FolderPath').rstrip('/') == path.rstrip('/')):
            break
    mon.waitForAbort(1.5)
    return {'position': xbmc.getInfoLabel('Container.CurrentItem'), 'label': xbmc.getInfoLabel('ListItem.Label'),
            'folder': xbmc.getInfoLabel('Container.FolderPath'), 'count': xbmc.getInfoLabel('Container.NumItems')}


def _press_ok_on_show(show):
    """Opens the TV shows list, puts the cursor on the show and presses OK, as you do with the remote."""
    mon = xbmc.Monitor()
    _open_and_read('videodb://tvshows/titles/')
    if xbmc.getInfoLabel('Container.FolderPath').rstrip('/') != 'videodb://tvshows/titles':
        # The Videos window was already open on another folder: change folder inside it.
        xbmc.executebuiltin('Container.Update(videodb://tvshows/titles/)')
        for _ in range(20):
            if mon.waitForAbort(0.5):
                return {}
            if xbmc.getInfoLabel('Container.FolderPath').rstrip('/') == 'videodb://tvshows/titles' and \
                    not xbmc.getCondVisibility('Container.IsUpdating'):
                break
        mon.waitForAbort(1.0)
    control = xbmc.getInfoLabel('System.CurrentControlId')
    total = int(xbmc.getInfoLabel('Container.NumItems') or 0) + 1
    pos = None
    for i in range(min(total, 3000)):
        if xbmc.getInfoLabel('Container.ListItemAbsolute(%d).Label' % i) == show['label']:
            pos = i
            break
    if pos is None or not control:
        return {'label': 'show not found in the TV shows list (a filter?)'}
    xbmc.executebuiltin('SetFocus(%s,%d,absolute)' % (control, pos))
    mon.waitForAbort(0.8)
    before = xbmc.getInfoLabel('Container.FolderPath')
    xbmc.executebuiltin('Action(Select)')
    for _ in range(20):
        if mon.waitForAbort(0.5):
            return {}
        if xbmc.getInfoLabel('Container.FolderPath') != before and not xbmc.getCondVisibility('Container.IsUpdating'):
            break
    mon.waitForAbort(2.0)
    control = xbmc.getInfoLabel('System.CurrentControlId')
    return {'label': xbmc.getInfoLabel('ListItem.Label'), 'position': xbmc.getInfoLabel('Container.CurrentItem'),
            'count': xbmc.getInfoLabel('Container.NumItems'), 'folder': xbmc.getInfoLabel('Container.FolderPath'),
            'focus': '%s%s' % (control or 'none', '' if control and xbmc.getCondVisibility('Control.IsVisible(%s)' % control)
                               else ' (hidden)')}


def check_first_unwatched():
    """This TV > Check 'Select first unwatched': settings, what Kodi should select and what it really selects."""
    mode = _setting('videolibrary.tvshowsselectfirstunwatcheditem', 0)
    all_seasons, specials = diagnose.include_flags(_setting('videolibrary.tvshowsincludeallseasonsandspecials', 0))
    parent = bool(_setting('filelists.showparentdiritems', False))
    shows = (kodi.rpc('VideoLibrary.GetTVShows', {'properties': ['watchedepisodes', 'episode'],
                                                  'sort': {'method': 'lastplayed', 'order': 'descending'}}) or {}).get('tvshows') or []
    shows = [s for s in shows if 0 < int(s.get('watchedepisodes') or 0) < int(s.get('episode') or 0)]
    if not shows:
        kodi.ok('No TV show is part-way watched, so there is nothing to check.')
        return
    i = xbmcgui.Dialog().select('Check with which TV show?', ['%s  (%s of %s watched)' % (s['label'], s['watchedepisodes'], s['episode'])
                                                             for s in shows])
    if i < 0:
        return
    show = shows[i]
    lines = ['Skin: %s   Kodi %s' % (xbmc.getSkinDir(), kodi.kodi_version()[0]),
             'Select first unwatched: %s' % diagnose.SELECT_NAMES.get(int(mode or 0), mode),
             'Include all seasons / specials: %s / %s' % ('yes' if all_seasons else 'no', 'yes' if specials else 'no'),
             'Parent folder item (..) shown: %s' % ('yes' if parent else 'no'), '',
             'TV show: %s (%s of %s episodes watched)' % (show['label'], show['watchedepisodes'], show['episode'])]
    offset = 1 if parent else 0
    path = 'videodb://tvshows/titles/%d/' % show['tvshowid']
    # The way you browse: the TV shows list, the cursor on the show, OK. First with the add-on's helper paused
    # (what Kodi alone does), then with it.
    home = xbmcgui.Window(10000)
    lines += ['', 'Last time a list opened (before this check): selection: %s' % (
                  home.getProperty('sharedlibrary.firstunwatched.last') or 'nothing recorded'),
              '  focus: %s' % (home.getProperty('sharedlibrary.firstunwatched.focus') or 'stayed on the list')]
    lines += ['', 'Add-on helper: %s (last check %s)' % (
        'on' if kodi.setting_bool('fix_first_unwatched', True) else 'OFF in the add-on settings',
        home.getProperty('sharedlibrary.firstunwatched.alive') or 'never: it is not running, restart Kodi')]
    for paused in (True, False):
        if paused:
            home.setProperty('sharedlibrary.firstunwatched.pause', '1')
        home.clearProperty('sharedlibrary.firstunwatched.last')
        try:
            res = _press_ok_on_show(show)
        finally:
            home.clearProperty('sharedlibrary.firstunwatched.pause')
        lines.append('Pressing OK on the show in the TV shows list, %s: cursor on "%s" (item %s of %s, focus on control %s) in %s' % (
            'Kodi alone' if paused else 'with the helper', res.get('label') or '?', res.get('position') or '?',
            res.get('count') or '?', res.get('focus') or '?', res.get('folder') or '?'))
        if not paused:
            lines.append('  Helper: %s' % (home.getProperty('sharedlibrary.firstunwatched.last') or 'did nothing'))
    lines += ['', 'Opened directly:']
    for _ in range(2):
        seen = _open_and_read(path) or {}
        # A show with one season opens straight on its episodes (Kodi's "Flatten TV show seasons"): use what Kodi shows.
        if (seen.get('folder') or '').startswith('videodb://'):
            path = seen['folder']
        items = _list_dir(path)
        idx = diagnose.first_unwatched(items, all_seasons, specials)
        episodes_here = any(diagnose.is_episode(it) for it in items)
        lines += ['', '%s (%s):' % ('Episodes' if episodes_here else 'Seasons', path)] + \
                 ['  %d. %s' % (n + 1 + offset, diagnose.describe(it)) for n, it in enumerate(items[:40])]
        lines.append('  Kodi should select: %s' % (items[idx].get('label') if idx is not None else 'the top (nothing unwatched)'))
        lines.append('  Kodi selected: %s (item %s of %s shown)' % (seen.get('label') or '?', seen.get('position') or '?',
                                                                  seen.get('count') or '?'))
        try:
            if int(seen.get('count') or 0) and int(seen['count']) < len(items):
                lines.append('  Kodi shows %s of the %d items (a filter such as Unwatched is on).' % (seen['count'], len(items)))
        except ValueError:
            pass
        if episodes_here or idx is None:
            break
        path = items[idx]['file']
    report = '\n'.join(lines)
    kodi.log('First unwatched check:\n' + report)
    xbmcgui.Dialog().textviewer('Select first unwatched - check', report)


def _tvs_summary(conn):
    """Main screen: how many TVs, which are on and what is playing; a different Kodi version shows in red."""
    me = kodi.state()['device_id']
    _, my_major = kodi.kodi_version()
    clients = server.all_clients(conn)
    on = [c for c in clients if c['mins'] is not None and int(c['mins']) <= server.ONLINE_MINUTES]
    parts = ['%d TV%s' % (len(clients), '' if len(clients) == 1 else 's'), '%d on now' % len(on)]
    playing = server.now_playing_all(conn) if server.now_playing_supported(conn) else {}
    for c in on:
        np = playing.get(c['device_id'])
        if np:
            parts.append(_c(GREEN, '%s on %s' % (np['title'], 'this TV' if c['device_id'] == me else c['name'])))
    odd = [c['name'] for c in clients if c['kodi_major'] and int(c['kodi_major']) != my_major]
    if odd:
        parts.append(_c(RED, 'different Kodi version: %s' % ', '.join(odd)))
    return '  |  '.join(parts)


def tvs_screen():
    while True:
        rows = _with_conn(_tv_rows)
        if not rows:
            return
        action = _pick('TVs (select one for its details)', rows)
        if not action:
            return
        action()
        xbmc.sleep(200)


def this_tv_screen():
    st = kodi.state()
    configured = current_cfg() is not None
    rows = []
    if st.get('offline'):
        rows.append(('Switch back to the shared library', 'The server is reachable again?', 'DefaultAddonsUpdates.png',
                     back_online))
    # Order: settings, then the checks, then setting up and leaving the shared library.
    rows.append(('Settings', 'Name of this TV, notifications, video buffer, library updates', 'DefaultAddonProgram.png',
                 kodi.ADDON.openSettings))
    from . import netcheck
    rows.append(('Check the video buffer and network', 'Last check: %s' % netcheck.summary(netcheck.last()),
                 'DefaultNetwork.png', network_check))
    rows.append(('Check "Select first unwatched"', 'Opens a TV show and shows what Kodi selects, and why',
                 'DefaultTVShows.png', check_first_unwatched))
    rows.append(('Set up again' if configured else 'Set up this TV', 'Find the server and connect this TV',
                 'DefaultAddonService.png', setup))
    if configured:
        rows.append(('Restore saved watched state', 'Merge the watched state saved at setup', 'DefaultTVShows.png',
                     restore_watched))
    if configured or st.get('offline'):
        rows.append(('Switch this TV back to the local library', 'Leave the shared library on this TV',
                     'DefaultIconWarning.png', disable))
    action = _pick(kodi.device_name(), rows)
    if action:
        action()


def dashboard_rows():
    st = kodi.state()
    cfg = current_cfg()
    version, major = kodi.kodi_version()
    if not cfg:
        if st.get('offline'):
            return [('Offline - using the local library', _c(ORANGE, 'Switch back when the server is reachable'),
                     'DefaultIconWarning.png', back_online),
                    ('This TV', kodi.device_name(), 'DefaultAddonProgram.png', this_tv_screen)]
        return [('Set up this TV', 'Connect this TV to the shared library on your PC', 'DefaultAddonService.png', setup)]

    def body(conn):
        db = server.video_db_name(conn, major, kodi.VIDEO_DB_VERSIONS)
        rows = []
        if db:
            t = server.library_totals(conn, db)
            lib = '%d movies  |  %d TV shows  |  %d episodes' % (t['movies'], t['tvshows'], t['episodes'])
        else:
            lib = _c(ORANGE, 'Database not created yet')
        # Order: what is used every day first, then what is shared by every TV, then this TV.
        rows.append(('Library', lib, 'DefaultMovies.png', library_screen))
        rows.append(('History', _history_summary(conn), 'DefaultYear.png', history_screen))
        rows.append(('TVs', _tvs_summary(conn), 'DefaultNetwork.png', tvs_screen))

        summary, _ = _updates_info(conn)
        rows.append(('Library updates', summary, 'DefaultAddonsUpdates.png', updates_screen))
        rows.append(('Backups', _backup_summary(conn), 'DefaultHardDisk.png', backups_screen))

        _, ov = server.guard_status(conn)
        blocked = server.blocked_count(conn)
        guard = _c(GREEN, 'Active')
        if ov.get('active') == '1':
            guard = _c(ORANGE, 'Mass removal allowed until %s' % ov['allow_until'])
        elif blocked:
            guard += '  |  %d blocked in the last 30 days' % blocked
        rows.append(('Safeguards', guard, 'DefaultIconInfo.png', safeguards_screen))
        rows.append(('This TV', '%s  |  Kodi %s' % (kodi.device_name(), version), 'DefaultAddonProgram.png',
                     this_tv_screen))
        return rows

    rows = _with_conn(body)
    if rows is None:  # server unreachable: still offer the TV options
        rows = [('Server unreachable', _c(RED, 'Cannot reach %s' % cfg['host']), 'DefaultIconError.png', None),
                ('This TV', kodi.device_name(), 'DefaultAddonProgram.png', this_tv_screen)]
    return rows


def _guarded(fn):
    """Runs fn showing the real error on screen (and keeping it) instead of Kodi's generic "check the log"."""
    try:
        fn()
    except Exception as e:
        import traceback
        detail = traceback.format_exc()
        kodi.log('Unexpected error: %s' % detail, xbmc.LOGERROR)
        kodi.save_json('last-error.json', {'when': kodi.timestamp(), 'error': detail})
        xbmcgui.Dialog().textviewer(kodi.ADDON_NAME + ' - unexpected error',
                                    'Nothing else was changed. Please send a photo of this screen.\n\n'
                                    '%s: %s\n\n%s' % (type(e).__name__, e, detail))


def menu():
    try:
        while True:
            action = _pick('%s %s' % (kodi.ADDON_NAME, kodi.ADDON_VERSION), dashboard_rows())
            if action is False:
                return
            if action is not None:
                action()
                if action in (setup, disable, back_online):
                    return
            # Let the previous dialog finish closing: on some Android TVs a dialog opened right away
            # closes again at once, which looked like "clicking exits".
            xbmc.sleep(200)
    except Exception as e:
        # Show the real error on screen (and keep it) instead of Kodi's generic "check the log".
        import traceback
        detail = traceback.format_exc()
        kodi.log('Unexpected error: %s' % detail, xbmc.LOGERROR)
        kodi.save_json('last-error.json', {'when': kodi.timestamp(), 'error': detail})
        xbmcgui.Dialog().textviewer(kodi.ADDON_NAME + ' - unexpected error',
                                    'Nothing else was changed. Please send a photo of this screen.\n\n'
                                    '%s: %s\n\n%s' % (type(e).__name__, e, detail))


def network_check():
    """This TV > Check the video buffer and network (and Settings > Playback > Check now): measures this TV's memory and network now, applies the automatic video
    buffer (when chosen) and shows the result."""
    from . import netcheck, service_main
    if kodi.is_playing():
        kodi.ok('Stop the video first: the check reads a film from the shared folder for a few seconds.')
        return
    progress = xbmcgui.DialogProgress()
    progress.create(kodi.ADDON_NAME, 'Reading a film from the shared folder for a few seconds...')
    try:
        r = netcheck.run()
    finally:
        progress.close()
    if not r:
        kodi.ok('The check stopped because a video started.')
        return
    applied = ''
    if kodi.setting_int('video_buffer', netcheck.AUTO_INDEX) == netcheck.AUTO_INDEX:
        service_main.Service.ensure_video_buffer()
        applied = '\n\nApplied to Kodi (Settings > Services > Caching).'
    _textview('Video buffer and network', netcheck.details(r) + applied)


def rename_tv():
    """Settings > General > Change the name of this TV. The name itself is shown read-only in the settings: an
    editable text field there takes the focus when the settings open, and the remote's arrows then move its cursor."""
    current = kodi.ADDON.getSetting('device_name').strip()
    own = kodi.device_name(own=True)
    if current:
        # Leaving the keyboard returns an empty text, the same as clearing it: going back to Kodi's own name is
        # a separate, explicit choice, so a name is never lost by backing out of the keyboard (1.5.76).
        choice = xbmcgui.Dialog().select('Name of this TV: %s' % current,
                                         ['Change the name', "Use Kodi's own name instead (%s)" % own])
        if choice == 1:
            if kodi.yesno('Stop using "%s" and show this TV as "%s"?' % (current, own), yes='Yes', no='No'):
                kodi.ADDON.setSetting('device_name', '')
                kodi.log("Name of this TV set to Kodi's device name")
                _send_name()
            return
        if choice != 0:
            return
    name = xbmcgui.Dialog().input('Name of this TV (shown to the other TVs)', current).strip()
    if not name or name == current:
        return      # left the keyboard, or nothing changed: keep the name as it is
    kodi.ADDON.setSetting('device_name', name)
    kodi.log('Name of this TV set to %r' % (name or "Kodi's device name"))
    _send_name()


def _send_name():
    """Show the new name on the other TVs and the PC dashboard now, not at the next 5-minute check-in. Quiet:
    if the server cannot be reached, the check-in sends it later."""
    cfg = current_cfg()
    if not cfg:
        return
    try:
        with server.connect(cfg) as conn:
            server.rename_client(conn, kodi.state()['device_id'], kodi.device_name())
    except (MySQLError, OSError) as e:
        kodi.log('New TV name not sent yet (%s); the next check-in sends it' % e, xbmc.LOGWARNING)
