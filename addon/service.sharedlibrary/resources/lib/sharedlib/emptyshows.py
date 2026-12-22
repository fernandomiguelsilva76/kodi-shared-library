# -*- coding: utf-8 -*-
"""TV shows left in the library with no episodes (add-on 1.5.82).

Kodi's clean removes the episodes of a deleted TV show but usually leaves the show itself: removing the episodes
clears the hash of the show's folder, and the clean only checks folders that have one. So the show stays with 0
episodes and later cleans skip it too.

A show is removed only when it has no episodes AND its folder is gone from a source that answers: while the folder
exists, even empty, Kodi can add the show again at the next update. Removals go through Kodi itself, a few at a time,
so they stay under the mass-delete limit (5 TV shows in 30 minutes) instead of asking for permission to exceed it."""
import xbmcvfs

from . import actions, kodi, server, xmlfiles

FILE = 'empty-shows.json'       # this TV: days (0: off), confirmed, queue [{'id', 'title'}]
AUTO_DAYS = (0, 30, 60, 90)
SUGGESTED_DAYS = 30             # ticked beforehand in the list when empty for at least this long
BATCH = 4                       # at most, per safeguard window (see server.show_removals_left)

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


def enqueue(shows):
    waiting = load()['queue']
    known = {q['id'] for q in waiting}
    waiting += [{'id': s['id'], 'title': s['title']} for s in shows if s['id'] not in known]
    save(queue=waiting, confirmed=True)


def _dequeue(ids):
    save(queue=[q for q in load()['queue'] if q['id'] not in ids])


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


def run(conn, db, owner, sources_ok, auto):
    """Removes what is waiting (chosen by hand) and, when auto, what is due. Returns (removed titles, failed titles,
    whether some are left for later). sources_ok: function telling that every shared source answers."""
    saved = load()
    queued = {q['id']: q['title'] for q in saved['queue']}
    if not queued and not (auto and saved['days']):
        return [], [], False
    empty = {s['id']: s for s in server.empty_shows(conn, db)}
    # Chosen by hand but no longer empty, or gone already: forget them.
    stale = {i for i, title in queued.items() if i not in empty or empty[i]['title'] != title}
    if stale:
        _dequeue(stale)
    wanted = [empty[i] for i in queued if i not in stale]
    if auto:
        wanted += [s for s in due(empty.values(), saved['days']) if s['id'] not in queued]
    if not wanted:
        return [], [], False
    left = server.show_removals_left(conn, BATCH)
    if left <= 0:
        return [], [], True
    if not sources_ok():
        return [], [], True
    if not server.borrow_lease(conn, 'clean', owner):
        return [], [], True     # another TV is cleaning or removing
    removed, failed, more = [], [], False
    try:
        sources = xmlfiles.read_video_sources(actions.sources_path())
        for show in wanted:
            if len(removed) >= left:
                more = True
                break
            state = folder_state(show['paths'], sources)
            if state == GONE and not sources_ok():
                more = True     # the share stopped answering meanwhile: "gone" means nothing
                break
            if state != GONE or not _still_empty_in_kodi(show):
                kodi.log('Empty TV show kept: %s (folder %s)' % (show['title'], state))
                _dequeue({show['id']})
                continue
            kodi.rpc('VideoLibrary.RemoveTVShow', {'tvshowid': show['id']})
            # Kodi answers OK even when the database refused: look.
            if server.show_exists(conn, db, show['id']):
                failed.append(show['title'])
                _dequeue({show['id']})
                break
            removed.append(show['title'])
            _dequeue({show['id']})
    finally:
        server.return_lease(conn, 'clean', owner)
        if removed:
            server.log_event(conn, 'cleanup', 'TV shows with no episodes removed: %s' % ', '.join(removed),
                             'on %s' % kodi.device_name())
    return removed, failed, more
