# -*- coding: utf-8 -*-
"""TV shows left in the library with no episodes (add-on 1.5.82).

Kodi's clean removes the episodes of a deleted TV show but usually leaves the show itself: removing the episodes
clears the hash of the show's folder, and the clean only checks folders that have one. So the show stays with 0
episodes and later cleans skip it too.

A show is removed only when it has no episodes AND its folder is gone from a source that answers: while the folder
exists, even empty, Kodi can add the show again at the next update. Removals go through Kodi itself.

The ones the user chose and confirmed go all at once (1.5.86): past the mass-delete limit (5 TV shows in 30 minutes) the
safeguard is paused for each single removal and put back at once. The automatic ones, which nobody confirms, never pause
it: a few after a clean, and the rest another time."""
import xbmcvfs

from . import actions, kodi, server, xmlfiles

FILE = 'empty-shows.json'       # this TV: days (0: off), confirmed, queue [{'id', 'title'}] (left by 1.5.82-1.5.85)
AUTO_DAYS = (0, 30, 60, 90)
SUGGESTED_DAYS = 30             # ticked beforehand in the list when empty for at least this long
BATCH = 4                       # automatic ones: at most, per safeguard window (see server.show_removals_left)

GONE, PRESENT, OUTSIDE = 'gone', 'present', 'outside'


# -- saved on this TV ---------------------------------------------------------------
def load():
    data = kodi.load_json(FILE, {}) or {}
    days = data.get('days')
    return {'days': days if days in AUTO_DAYS else 0, 'confirmed': bool(data.get('confirmed')),
            'queue': [q for q in data.get('queue') or [] if q.get('id') and q.get('title')]}


def save(**changes):
    data = load()       # read again: the screen and the service both write this file
    data.update(changes)
    kodi.save_json(FILE, data)
    return data


# -- which shows ----------------------------------------------------------------------
def folder_state(paths, sources):
    """GONE only when every folder of the show is missing from one of the shared sources. The caller must check that
    the sources answer, before and after: Kodi also says 'does not exist' when the share cannot be reached."""
    roots = [xmlfiles.normalize_path(s['path']).rstrip('/') + '/' for s in sources]
    state = GONE
    for p in paths:
        folder = p if p.endswith('/') else p + '/'
        if not any(xmlfiles.normalize_path(folder).rstrip('/').startswith(r) for r in roots):
            state = OUTSIDE     # not in a shared source (or the source itself): nothing can be said about it
        elif xbmcvfs.exists(folder):
            return PRESENT
    return state if paths else OUTSIDE


def due(shows, days):
    """Empty for at least that many days. Without a recorded date it is never automatic."""
    return [s for s in shows if days and s['days'] is not None and s['days'] >= days]


# -- removing ---------------------------------------------------------------------------
def _still_empty_in_kodi(show):
    """Asks Kodi itself (same id, same title, no episodes), so nothing is removed by a stale list or number."""
    try:
        d = (kodi.rpc('VideoLibrary.GetTVShowDetails', {'tvshowid': show['id'], 'properties': ['title', 'episode']})
             or {}).get('tvshowdetails') or {}
    except kodi.RpcError:
        return False
    return d.get('title') == show['title'] and d.get('episode') == 0


def _remove_one(conn, show, by_hand):
    """Asks Kodi to remove it. Chosen by hand and no room left under the mass-delete limit: the safeguard is paused only
    for this removal (if this TV stops half-way, the permission ends by itself after a minute)."""
    no_room = server.show_removals_left(conn, 1000) <= 0      # 1000: only the server's own limit counts here
    pause = by_hand and no_room and server.guard_status(conn)[1].get('active') != '1'
    if pause:
        server.allow_mass_delete(conn, 1, kodi.device_name())
    try:
        kodi.rpc('VideoLibrary.RemoveTVShow', {'tvshowid': show['id']})
    finally:
        if pause:
            server.allow_mass_delete(conn, 0, kodi.device_name())


def remove(conn, db, owner, shows, sources_ok, by_hand=False, step=None):
    """Removes these shows, checking each one again. Returns {'removed', 'kept', 'failed': titles, 'stopped': why it
    ended before the last one ('' when it did not)}. sources_ok: function telling that every shared source answers.
    step(number, title): called before each one; returns False to stop."""
    res = {'removed': [], 'kept': [], 'failed': [], 'stopped': ''}
    left = len(shows) if by_hand else server.show_removals_left(conn, BATCH)
    if left <= 0:
        res['stopped'] = 'limit'
    elif not sources_ok():
        res['stopped'] = 'sources'
    elif server.lease_active(conn, 'scan') or not server.borrow_lease(conn, 'clean', owner):
        res['stopped'] = 'busy'
    if res['stopped']:
        return res
    try:
        sources = xmlfiles.read_video_sources(actions.sources_path())
        for n, show in enumerate(shows):
            if len(res['removed']) >= left:
                res['stopped'] = 'limit'
                break
            if step and not step(n, show['title']):
                res['stopped'] = 'cancelled'
                break
            state = folder_state(show['paths'], sources)
            if state == GONE and not sources_ok():
                res['stopped'] = 'sources'      # the share stopped answering meanwhile: "gone" means nothing
                break
            if state != GONE or not _still_empty_in_kodi(show):
                kodi.log('Empty TV show kept: %s (folder %s)' % (show['title'], state))
                res['kept'].append(show['title'])
                continue
            _remove_one(conn, show, by_hand)
            # Kodi answers OK even when the database refused: look.
            if server.show_exists(conn, db, show['id']):
                res['failed'].append(show['title'])
                res['stopped'] = 'refused'
                break
            res['removed'].append(show['title'])
    finally:
        server.return_lease(conn, 'clean', owner)
        if res['removed']:
            kodi.log('Empty TV shows removed: %s' % ', '.join(res['removed']))
            server.log_event(conn, 'cleanup', 'TV shows with no episodes removed: %s' % ', '.join(res['removed']),
                             '%s on %s' % ('chosen' if by_hand else 'automatic', kodi.device_name()))
    return res


def run_queue(conn, db, owner, sources_ok):
    """The shows chosen with 1.5.82 to 1.5.85, which waited for their turn: all at once, like the ones chosen now."""
    queued = {q['id']: q['title'] for q in load()['queue']}
    shows = [s for s in server.empty_shows(conn, db) if queued.get(s['id']) == s['title']]
    res = remove(conn, db, owner, shows, sources_ok, by_hand=True) if shows else None
    if not res or res['stopped'] not in ('sources', 'busy'):
        save(queue=[])
    return res


def run_auto(conn, db, owner, sources_ok):
    """After a clean: the shows empty for long enough."""
    shows = due(server.empty_shows(conn, db), load()['days'])
    return remove(conn, db, owner, shows, sources_ok) if shows else None
