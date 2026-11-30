# -*- coding: utf-8 -*-
"""Choosing a movie's trailer on the TV: the YouTube videos TMDB has for it, a full-screen preview, and the
choice saved in the shared library for every TV (it replaces the scraper's trailer; the PC agent puts it back
if a library refresh replaces it, and writes it to the movie's .nfo).

The TMDB key is the one saved in the PC dashboard (Settings > TMDB and ratings), published by the PC."""
import json
import re

try:  # Kodi's Python 3
    from urllib.parse import quote, urlencode
    from urllib.request import Request, urlopen
except ImportError:  # pragma: no cover
    from urllib import quote, urlencode
    from urllib2 import Request, urlopen

YT_KEY = re.compile(r'^[A-Za-z0-9_-]{11}$')
_YT_IN = re.compile(r'(?:video_?id=|youtube\.com/watch\?v=|youtu\.be/|youtube(?:-nocookie)?\.com/embed/)([A-Za-z0-9_-]{11})')
VIDEO_TYPES = ('Trailer', 'Teaser', 'Clip', 'Featurette')
LANG_RANK = {'en': 0, 'pt': 1}
LANG_NAMES = {'en': 'English', 'pt': 'Portuguese', 'es': 'Spanish', 'fr': 'French', 'de': 'German', 'it': 'Italian'}


def youtube_key(trailer):
    """plugin://plugin.video.youtube/play/?video_id=ID (or the older ?action=play_video&videoid=ID) -> ID."""
    m = _YT_IN.search(trailer or '')
    return m.group(1) if m else None


def trailer_path(key, current=''):
    """What Kodi plays, in the style the library already uses (the YouTube add-on understands both)."""
    if 'action=play_video' in (current or ''):
        return 'plugin://plugin.video.youtube/?action=play_video&videoid=%s' % key
    return 'plugin://plugin.video.youtube/play/?video_id=%s' % key


def select_options(videos, current_key=None, limit=30):
    """TMDB videos -> the YouTube ones worth offering, best first: the one in use, trailers before teasers,
    official first, English then Portuguese, best quality, newest. Same order as the PC dashboard."""
    ok = [v for v in (videos or []) if v and v.get('site') == 'YouTube' and YT_KEY.match(str(v.get('key') or ''))
          and v.get('type') in VIDEO_TYPES]
    ok.sort(key=lambda v: str(v.get('published_at') or ''), reverse=True)
    ok.sort(key=lambda v: int(v.get('size') or 0), reverse=True)
    ok.sort(key=lambda v: (v.get('key') != current_key, VIDEO_TYPES.index(v['type']), not v.get('official'),
                           LANG_RANK.get(v.get('iso_639_1'), 2)))
    return [{'key': v['key'], 'name': v.get('name') or v['type'], 'type': v['type'], 'lang': v.get('iso_639_1') or '',
             'official': bool(v.get('official')), 'size': int(v.get('size') or 0),
             'published': str(v.get('published_at') or '')[:10], 'current': v['key'] == current_key} for v in ok[:limit]]


def describe(o):
    parts = [o['type'], LANG_NAMES.get(o['lang'], o['lang']), '%dp' % o['size'] if o['size'] else '', o['published'],
             'official' if o['official'] else 'not official']
    return '  |  '.join(p for p in parts if p)


def tmdb_get(key, path, params=None, timeout=10):
    """GET from the TMDB API with the short "API Key" (in the address) or the long "Read Access Token" (header)."""
    params = dict(params or {})
    headers = {'Accept': 'application/json', 'User-Agent': 'KodiSharedLibrary'}
    if key.startswith('eyJ'):
        headers['Authorization'] = 'Bearer ' + key
    else:
        params['api_key'] = key
    url = 'https://api.themoviedb.org/3' + path + ('?' + urlencode(params) if params else '')
    with urlopen(Request(url, headers=headers), timeout=timeout) as r:
        return json.loads(r.read().decode('utf-8'))


def tmdb_movie_id(key, uniqueid):
    """The movie's TMDB id from Kodi's ids, or found through its IMDb id."""
    uniqueid = uniqueid or {}
    tmdb = str(uniqueid.get('tmdb') or '')
    if tmdb.isdigit():
        return tmdb
    imdb = str(uniqueid.get('imdb') or '')
    if re.match(r'^tt\d+$', imdb):
        found = (tmdb_get(key, '/find/%s' % quote(imdb), {'external_source': 'imdb_id'}).get('movie_results') or [])
        if found and str(found[0].get('id', '')).isdigit():
            return str(found[0]['id'])
    return None


def options_for(key, tmdb_id, current_key):
    data = tmdb_get(key, '/movie/%s/videos' % tmdb_id, {'include_video_language': 'en,pt,null'})
    return select_options(data.get('results'), current_key)
