# -*- coding: utf-8 -*-
"""Menu shown when the add-on is opened (Add-ons > Program add-ons > Shared Video Library),
plus the switches between the shared and the local library used by the service."""
import xbmc
import xbmcgui

from . import discovery, kodi, library, server, xmlfiles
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
            lines.append('- %s %s: %s (%s)%s' % (r['ts'][:16], r['tbl'], r['info'], r['client_host'], flag))
        return True

    _with_conn(body)
    xbmcgui.Dialog().textviewer(kodi.ADDON_NAME, '\n'.join(lines))


def allow_mass_delete():
    if not kodi.yesno('The guard blocks removing many items at once (for example a library clean while the '
                      'NFS share is offline).\n\nOnly allow it if you REALLY want to remove many items now. '
                      'It is allowed for 15 minutes, on every TV.', yes='Allow 15 min', no='Cancel'):
        return
    if _with_conn(lambda c: server.allow_mass_delete(c, 15, kodi.device_name()) or True):
        kodi.ok('Allowed for 15 minutes. Run the clean or removal now.')


def cancel_allow():
    if _with_conn(lambda c: server.allow_mass_delete(c, 0, kodi.device_name()) or True):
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


def _item(label, label2, icon):
    li = xbmcgui.ListItem(label, label2)
    li.setArt({'icon': icon, 'thumb': icon})
    return li


def _pick(heading, rows):
    """rows: list of (label, label2, icon, action or None).
    Returns the chosen action, None for an information-only row, or False when cancelled."""
    idx = xbmcgui.Dialog().select(heading, [_item(r[0], r[1], r[2]) for r in rows], useDetails=True)
    return rows[idx][3] if idx >= 0 else False


def tvs_screen():
    def body(conn):
        me = kodi.state()['device_id']
        _, my_major = kodi.kodi_version()
        rows = []
        for c in server.all_clients(conn):
            on = c['mins'] is not None and int(c['mins']) <= server.ONLINE_MINUTES
            name = c['name'] + (' (this TV)' if c['device_id'] == me else '')
            state = _c(GREEN, 'On now') if on else _c(GREY, 'Off - seen %s' % server.ago(c['mins']))
            version = 'Kodi %s' % c['kodi_version']
            if c['kodi_major'] and int(c['kodi_major']) != my_major:
                version = _c(RED, version + ' - different version!')
            label2 = '%s  |  %s  |  add-on %s  |  %s' % (state, version, c['addon_version'], c['ip'] or 'no IP yet')
            details = ('%s\n\nStatus: %s\nKodi: %s\nAdd-on: %s\nIP: %s\nDatabase: %s\nLast check-in: %s'
                       % (c['name'], 'on' if on else 'off', c['kodi_version'], c['addon_version'], c['ip'] or '-',
                          c['db_name'] or 'not created yet', c['last_seen']))
            rows.append((name, label2, 'DefaultNetwork.png',
                         lambda d=details: xbmcgui.Dialog().textviewer('TV details', d)))
        return rows
    rows = _with_conn(body)
    if rows is None:
        return
    if not rows:
        kodi.ok('No TVs registered yet.')
        return
    action = _pick('TVs using the shared library', rows)
    if action:
        action()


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


def this_tv_screen():
    st = kodi.state()
    configured = current_cfg() is not None
    rows = []
    if st.get('offline'):
        rows.append(('Switch back to the shared library', 'The server is reachable again?', 'DefaultAddonsUpdates.png',
                     back_online))
    rows.append(('Set up again' if configured else 'Set up this TV', 'Find the server and connect this TV',
                 'DefaultAddonService.png', setup))
    rows.append(('Settings', 'Automatic updates, name of this TV', 'DefaultAddonProgram.png', kodi.ADDON.openSettings))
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
        clients = server.all_clients(conn)
        on = sum(1 for c in clients if c['mins'] is not None and int(c['mins']) <= server.ONLINE_MINUTES)
        majors = {int(c['kodi_major']) for c in clients if c['kodi_major']}
        tvs = '%d registered  |  %d on now' % (len(clients), on)
        if len(majors) > 1:
            tvs += '  |  ' + _c(RED, 'different Kodi versions!')
        rows = [('TVs', tvs, 'DefaultNetwork.png', tvs_screen)]

        if db:
            t = server.library_totals(conn, db)
            lib = '%d movies  |  %d TV shows  |  %d episodes' % (t['movies'], t['tvshows'], t['episodes'])
        else:
            lib = _c(ORANGE, 'Database not created yet')
        rows.append(('Library', lib, 'DefaultMovies.png', None))

        if server.tasks_available(conn):
            parts = []
            for t in server.task_status_ago(conn):
                label = 'Update' if t['task'] == 'scan' else 'Clean'
                if t['running'] == '1':
                    parts.append('%s %s on %s' % (label, _c(ORANGE, 'running now'), t['last_by']))
                else:
                    parts.append('%s %s%s' % (label, server.ago(t['mins_ago']),
                                              (' on %s' % t['last_by']) if t['mins_ago'] is not None else ''))
            auto = '  |  '.join(parts)
        else:
            auto = _c(RED, 'Off: run KodiSharedLibrary-Setup 1.1.0 or newer on the PC')
        rows.append(('Automatic updates', auto, 'DefaultAddonsUpdates.png', kodi.ADDON.openSettings))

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


def menu():
    try:
        while True:
            action = _pick(kodi.ADDON_NAME, dashboard_rows())
            if action is False:
                return
            if action is None:   # information-only row: just show the dashboard again
                continue
            action()
            if action in (setup, disable, back_online):
                return
    except Exception as e:
        # Show the real error on screen (and keep it) instead of Kodi's generic "check the log".
        import traceback
        detail = traceback.format_exc()
        kodi.log('Unexpected error: %s' % detail, xbmc.LOGERROR)
        kodi.save_json('last-error.json', {'when': kodi.timestamp(), 'error': detail})
        xbmcgui.Dialog().textviewer(kodi.ADDON_NAME + ' - unexpected error',
                                    'Nothing else was changed. Please send a photo of this screen.\n\n'
                                    '%s: %s\n\n%s' % (type(e).__name__, e, detail))
