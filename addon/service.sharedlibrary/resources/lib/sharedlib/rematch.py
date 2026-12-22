# -*- coding: utf-8 -*-
"""Runs the "Fix match" requests of the PC dashboard on this TV.

The PC wrote the right series (and episode order) in the show's tvshow.nfo; here Kodi is asked to read the show
again (VideoLibrary.RefreshTVShow with its episodes). Kodi answers at once and works in the background, so the
result is read from the library: the folder gets a new show, with the series asked for.

Kodi takes the episode number from the file name only, so the PC may have renamed files: what Kodi knows of them
(watched, resume point) is given to the new names first."""
import json
import threading
import time

import xbmc

from . import actions, kodi, server

POLL_SECONDS = 5
SETTLED_CHECKS = 5          # the episode count stayed the same this many checks: Kodi finished adding them
EMPTY_CHECKS = 24           # no episode at all for this long (2 min): none has a match
TIMEOUT_SECONDS = 15 * 60   # less than server.MATCH_STALE_MINUTES
TASKS = ('clean', 'scan')   # kept from every TV (also on older add-ons) while Kodi rebuilds the show


def _return_tasks(conn, device_id):
    for task in TASKS:
        server.return_lease(conn, task, device_id)


def renamed_files(request):
    """The videos the PC renamed, with Kodi's folder: [{path, old, new, plays, last}]."""
    data = json.loads(request.get('renames') or '{}')
    return [{'path': request['path'] + (f.get('dir') or ''), 'old': f['old'], 'new': f['new'],
             'plays': int(f.get('plays') or 0), 'last': f.get('last') or None}
            for f in data.get('files') or [] if f.get('video')]


def _watched(conn, db, request, renames):
    """What was watched, by the names the files have now. Kodi's own record goes along with the new name; what the PC
    saw when it renamed them is for the case where a library clean got there first."""
    if renames:
        try:
            server.move_files(conn, db, renames)
        except server.MySQLError as e:
            kodi.log('Fix match: Kodi keeps the old file names (%s)' % e, xbmc.LOGWARNING)
    return (list(server.watched_files(conn, db, request['show_id']))
            + [{'path': r['path'], 'file': r['new'], 'plays': r['plays'], 'last': r['last']} for r in renames if r['plays']])


def outcome(request, show, settled):
    """None while Kodi works, else (ok, message, new show id). settled: checks since the episode count changed."""
    if not show or show['id'] == int(request['show_id']):
        return None
    if settled < (SETTLED_CHECKS if show['episodes'] else EMPTY_CHECKS):
        return None
    if show['tmdb'] and show['tmdb'] != str(request['tmdb_id']):
        return False, 'Kodi matched it to another series (TMDB %s).' % show['tmdb'], show['id']
    if not show['episodes']:
        return False, 'The series is right, but no episode file has a match in the chosen order.', show['id']
    return True, '%d episode%s in the library.' % (show['episodes'], '' if show['episodes'] == 1 else 's'), show['id']


def start_next(conn, db, device_id, abort):
    """Claims the oldest request and runs it in its own thread. Returns the thread, or None."""
    server.expire_matches(conn)
    request = server.next_match(conn, db)
    if not request or server.match_running(conn):
        return None
    show = server.show_at(conn, db, request['path'])
    if not show or show['id'] != int(request['show_id']):
        server.finish_match(conn, request['id'], False, 'The show changed in the library meanwhile. Open it again and retry.')
        return None
    room = server.guard_room(conn, show['episodes'])
    if room == 'never':
        server.finish_match(conn, request['id'], False, 'The safeguard does not allow rebuilding a show with %d episodes. '
                            'Allow a mass removal and try again.' % show['episodes'])
        return None
    if room == 'wait':
        return None
    minutes = TIMEOUT_SECONDS // 60 + 1
    if not server.borrow_lease(conn, 'clean', device_id, minutes):
        return None         # a TV is updating or cleaning the library: next minute
    if not (server.borrow_lease(conn, 'scan', device_id, minutes)
            and server.claim_match(conn, request['id'], device_id, kodi.device_name())):
        _return_tasks(conn, device_id)
        return None
    t = threading.Thread(target=run, args=(request, db, device_id, abort), name='ksl-rematch')
    t.daemon = True
    t.start()
    return t


def run(request, db, device_id, abort):
    """abort(seconds) waits and returns True when Kodi is closing."""
    try:
        with server.connect(actions.current_cfg()) as conn:
            watched = _watched(conn, db, request, renamed_files(request))
        kodi.log('Fix match: refreshing "%s" as TMDB %s' % (request['title'], request['tmdb_id']))
        try:
            kodi.rpc('VideoLibrary.RefreshTVShow', {'tvshowid': int(request['show_id']), 'ignorenfo': False,
                                                    'refreshepisodes': True})
            result = follow(request, db, abort)
        except kodi.RpcError as e:
            result = False, 'Kodi refused the refresh: %s' % e, None
        if result is None:
            return      # Kodi is closing: the request expires and the PC says so
        ok, message, show_id = result
        with server.connect(actions.current_cfg()) as conn:
            restored = server.restore_watched(conn, db, watched)
            if restored:
                kodi.log('Fix match: watched state put back on %d episode(s)' % restored)
            server.finish_match(conn, request['id'], ok, message, show_id)
            server.log_event(conn, 'match', 'Match %s: %s' % ('fixed' if ok else 'NOT fixed', request['title']),
                             '%s On %s' % (message, kodi.device_name()))
        kodi.log('Fix match: %s' % message)
    except Exception as e:      # the request expires on its own
        kodi.log('Fix match failed: %r' % e, xbmc.LOGERROR)
    finally:
        try:
            with server.connect(actions.current_cfg(), timeout=3) as conn:
                _return_tasks(conn, device_id)
        except Exception as e:      # they run out on their own
            kodi.log('Fix match: could not hand back the library tasks: %r' % e, xbmc.LOGWARNING)


def follow(request, db, abort):
    end = time.time() + TIMEOUT_SECONDS
    last, settled = None, 0
    while time.time() < end:
        if abort(POLL_SECONDS):
            return None
        try:
            with server.connect(actions.current_cfg()) as conn:
                show = server.show_at(conn, db, request['path'])
        except (server.MySQLError, OSError):
            continue        # a network hiccup: look again
        now = (show['id'], show['episodes']) if show else None
        settled = settled + 1 if now == last else 0
        last = now
        done = outcome(request, show, settled)
        if done:
            return done
    return False, 'Kodi did not finish in %d minutes. Look at the show on the TV.' % (TIMEOUT_SECONDS // 60), None
