# -*- coding: utf-8 -*-
"""Local library helpers: watched state export/restore and 'Set content' settings of the local DB."""
import os
import re
import sqlite3

from . import kodi

MOVIE_PROPS = ['file', 'playcount', 'lastplayed', 'resume']


def library_counts():
    movies = kodi.rpc('VideoLibrary.GetMovies', {'limits': {'start': 0, 'end': 1}}) or {}
    shows = kodi.rpc('VideoLibrary.GetTVShows', {'limits': {'start': 0, 'end': 1}}) or {}
    return (movies.get('limits', {}).get('total', 0), shows.get('limits', {}).get('total', 0))


def _items(kind):
    if kind == 'movie':
        res = kodi.rpc('VideoLibrary.GetMovies', {'properties': MOVIE_PROPS}) or {}
        return [(m['movieid'], m) for m in res.get('movies', [])]
    res = kodi.rpc('VideoLibrary.GetEpisodes', {'properties': MOVIE_PROPS}) or {}
    return [(e['episodeid'], e) for e in res.get('episodes', [])]


def export_watched():
    """Watched / in-progress items of the current library, keyed by file path."""
    out = []
    for kind in ('movie', 'episode'):
        for _id, it in _items(kind):
            resume = it.get('resume') or {}
            if it.get('playcount') or resume.get('position'):
                out.append({'type': kind, 'file': it.get('file'), 'playcount': it.get('playcount') or 0,
                            'lastplayed': it.get('lastplayed') or '',
                            'position': resume.get('position') or 0, 'total': resume.get('total') or 0})
    return out


def apply_watched(entries):
    """Merges saved watched state into the shared library. Never lowers a play count and never
    overwrites an existing resume point. Returns (applied, entries still not found)."""
    index = {}
    for kind in ('movie', 'episode'):
        for _id, it in _items(kind):
            index[(kind, it.get('file'))] = (_id, it)
    applied, remaining = 0, []
    for e in entries:
        hit = index.get((e['type'], e['file']))
        if not hit:
            remaining.append(e)
            continue
        _id, cur = hit
        params = {}
        cur_resume = cur.get('resume') or {}
        if e['playcount'] > (cur.get('playcount') or 0):
            params['playcount'] = e['playcount']
            if e.get('lastplayed'):
                params['lastplayed'] = e['lastplayed']
        elif not e['playcount'] and not cur.get('playcount') and e['position'] and not cur_resume.get('position'):
            params['resume'] = {'position': e['position'], 'total': e['total']}
        if params:
            if e['type'] == 'movie':
                params['movieid'] = _id
                kodi.rpc('VideoLibrary.SetMovieDetails', params)
            else:
                params['episodeid'] = _id
                kodi.rpc('VideoLibrary.SetEpisodeDetails', params)
            applied += 1
    return applied, remaining


def local_video_db_file(kodi_major):
    folder = kodi.translate('special://database/')
    wanted = kodi.VIDEO_DB_VERSIONS.get(kodi_major)
    if wanted:
        path = os.path.join(folder, 'MyVideos%d.db' % wanted)
        return path if os.path.exists(path) else None
    nums = []
    for name in os.listdir(folder):
        m = re.match(r'^MyVideos(\d+)\.db$', name)
        if m:
            nums.append(int(m.group(1)))
    return os.path.join(folder, 'MyVideos%d.db' % max(nums)) if nums else None


def local_path_seeds(kodi_major):
    """'Set content' settings (scraper, recursion, ...) of the local SQLite library."""
    path = local_video_db_file(kodi_major)
    if not path:
        return []
    con = sqlite3.connect(path, timeout=10)
    try:
        cols = [r[1] for r in con.execute('PRAGMA table_info(path)')]
        keep = [c for c in cols if c not in ('idPath', 'idParentPath', 'strHash')]
        rows = con.execute("SELECT %s FROM path WHERE strContent IS NOT NULL AND strContent <> ''"
                           % ', '.join('"%s"' % c for c in keep)).fetchall()
        return [dict(zip(keep, r)) for r in rows]
    finally:
        con.close()


# -- browsing (this TV's library is the shared one, so Kodi's own API is enough) -----------
def _date(s):
    return (s or '')[:10]


def movies():
    res = kodi.rpc('VideoLibrary.GetMovies', {
        'properties': ['title', 'year', 'playcount', 'dateadded', 'runtime', 'rating', 'plot', 'file', 'art', 'genre',
                       'resume'],
        'sort': {'method': 'sorttitle', 'order': 'ascending', 'ignorearticle': True}}) or {}
    return res.get('movies', [])


def kodi_title_count():
    """Movies + TV shows Kodi itself can see (raises kodi.RpcError if its video library is not open)."""
    total = 0
    for method in ('VideoLibrary.GetMovies', 'VideoLibrary.GetTVShows'):
        res = kodi.rpc(method, {'limits': {'start': 0, 'end': 1}}) or {}
        total += int((res.get('limits') or {}).get('total') or 0)
    return total


def tvshows():
    res = kodi.rpc('VideoLibrary.GetTVShows', {
        'properties': ['title', 'year', 'episode', 'watchedepisodes', 'season', 'dateadded', 'plot', 'art', 'genre'],
        'sort': {'method': 'sorttitle', 'order': 'ascending', 'ignorearticle': True}}) or {}
    return res.get('tvshows', [])


def recently_added(limit=25):
    m = (kodi.rpc('VideoLibrary.GetRecentlyAddedMovies', {
        'properties': ['title', 'year', 'dateadded', 'playcount', 'art'], 'limits': {'start': 0, 'end': limit}})
         or {}).get('movies', [])
    e = (kodi.rpc('VideoLibrary.GetRecentlyAddedEpisodes', {
        'properties': ['showtitle', 'season', 'episode', 'title', 'dateadded', 'playcount', 'art'],
        'limits': {'start': 0, 'end': limit}}) or {}).get('episodes', [])
    items = [('movie', x) for x in m] + [('episode', x) for x in e]
    items.sort(key=lambda t: t[1].get('dateadded') or '', reverse=True)
    return items[:limit]


def progress(item):
    """Percentage watched of a movie/episode stopped part-way, or None."""
    r = item.get('resume') or {}
    if item.get('playcount') or not r.get('position') or not r.get('total'):
        return None
    return int(round(100.0 * r['position'] / r['total']))


def in_progress():
    """Movies and episodes stopped part-way, most recently played first."""
    flt = {'field': 'inprogress', 'operator': 'true', 'value': ''}
    m = (kodi.rpc('VideoLibrary.GetMovies', {'filter': flt, 'properties': ['title', 'year', 'resume', 'lastplayed', 'art']})
         or {}).get('movies', [])
    e = (kodi.rpc('VideoLibrary.GetEpisodes', {'filter': flt, 'properties': ['showtitle', 'season', 'episode', 'title',
                                                                             'resume', 'lastplayed', 'art']})
         or {}).get('episodes', [])
    items = [('movie', x) for x in m] + [('episode', x) for x in e]
    items.sort(key=lambda t: t[1].get('lastplayed') or '', reverse=True)
    return items


def minutes(seconds):
    s = int(seconds or 0) // 60
    return '%d h %02d' % (s // 60, s % 60) if s >= 60 else '%d min' % s


def movie_details(m):
    return '\n'.join([
        '[B]%s (%s)[/B]' % (m.get('title'), m.get('year') or '?'),
        '',
        'Watched: %s' % ('yes (%d times)' % m['playcount'] if m.get('playcount') else
                         ('in progress, %d%% (stopped at %s of %s)' % (progress(m), minutes((m.get('resume') or {}).get('position')),
                                                                       minutes((m.get('resume') or {}).get('total')))
                          if progress(m) is not None else 'no')),
        'Genre: %s' % (', '.join(m.get('genre') or []) or '-'),
        'Runtime: %s min' % ((m.get('runtime') or 0) // 60),
        'Rating: %.1f' % (m.get('rating') or 0),
        'Added: %s' % _date(m.get('dateadded')),
        'File: %s' % m.get('file'),
        '',
        m.get('plot') or '',
    ])


def show_details(s):
    return '\n'.join([
        '[B]%s (%s)[/B]' % (s.get('title'), s.get('year') or '?'),
        '',
        'Episodes watched: %d of %d' % (s.get('watchedepisodes') or 0, s.get('episode') or 0),
        'Seasons: %s' % (s.get('season') or 0),
        'Genre: %s' % (', '.join(s.get('genre') or []) or '-'),
        'Added: %s' % _date(s.get('dateadded')),
        '',
        s.get('plot') or '',
    ])
