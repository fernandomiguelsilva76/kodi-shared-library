# -*- coding: utf-8 -*-
"""Choosing the trailer of a movie or TV show on the TV: the YouTube videos TMDB has for it, a full-screen preview, and the
choice saved in the shared library for every TV (it replaces the scraper's trailer; the PC agent puts it back
if a library refresh replaces it, and writes it to the title's .nfo).

The TMDB key is the one saved in the PC dashboard (Settings > TMDB and ratings), published by the PC."""
import json
import re
import threading
import unicodedata

try:  # Kodi's Python 3
    from urllib.parse import quote, urlencode
    from urllib.request import Request, urlopen
except ImportError:  # pragma: no cover
    from urllib import quote, urlencode
    from urllib2 import Request, urlopen

YT_KEY = re.compile(r'^[A-Za-z0-9_-]{11}$')
_YT_IN = re.compile(r'(?:video_?id=|youtube\.com/watch\?v=|youtu\.be/|youtube(?:-nocookie)?\.com/embed/)([A-Za-z0-9_-]{11})')
VIDEO_TYPES = ('Trailer', 'Teaser', 'Clip', 'Featurette')
MAX_SEASONS = 10     # one request each
COUNTRY_NAMES = {'PT': 'Portugal'}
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


# -- videos blocked in this country ----------------------------------------------------------
# What YouTube's own page uses, without a key. It is not an official API: whatever fails counts as "not known", and a
# video is only called blocked when YouTube gives its list of countries and this one is not there.
def _youtube(path, body=None, timeout=5):
    headers = {'User-Agent': 'Mozilla/5.0', 'Content-Type': 'application/json'}
    data = json.dumps(body).encode('utf-8') if body is not None else None
    with urlopen(Request('https://www.youtube.com' + path, data=data, headers=headers), timeout=timeout) as r:
        return r.read().decode('utf-8', 'replace')


def youtube_country():
    """The country YouTube sees this home in ('PT'), or None."""
    try:
        m = re.search(r'"yt\.sw\.adr",null,\[\[\["[^"]*","([A-Z]{2})"', _youtube('/sw.js_data'))
        return m.group(1) if m else None
    except Exception:
        return None


def video_countries(key):
    """The countries a video can be played in; [] when YouTube does not say."""
    try:
        answer = json.loads(_youtube('/youtubei/v1/player?prettyPrint=false', {
            'videoId': key, 'context': {'client': {'clientName': 'WEB', 'clientVersion': '2.20261201.00.00', 'hl': 'en'}}}))
        return list(answer['microformat']['playerMicroformatRenderer']['availableCountries'])
    except Exception:
        return []


def mark_blocked(options, wait=8):
    """Sets o['blocked'] to the country's name on the videos that do not play here, and moves them to the end."""
    country = youtube_country() if options else None
    if not country:
        return options
    found, pending = {}, [o['key'] for o in options]

    def work():
        while True:
            try:
                key = pending.pop()
            except IndexError:
                return
            found[key] = video_countries(key)
    threads = [threading.Thread(target=work) for _ in range(min(8, len(options)))]
    for t in threads:
        t.daemon = True
        t.start()
    for t in threads:
        t.join(wait / float(len(threads)))
    del pending[:]
    for o in options:
        countries = found.get(o['key'])
        if countries and country not in countries:
            o['blocked'] = COUNTRY_NAMES.get(country, 'your country')
    return [o for o in options if not o.get('blocked')] + [o for o in options if o.get('blocked')]


# -- searching YouTube, for the titles whose trailers on TMDB are all blocked or missing ------
# The user always chooses: a search also brings other movies, reviews and recaps. Same rules as the PC dashboard.
def _words(text):
    plain = unicodedata.normalize('NFKD', text or '')
    return ' %s ' % ' '.join(re.findall(r'\w+', ''.join(c for c in plain if not unicodedata.combining(c)).lower()))


def _seconds(length):
    total = 0
    for part in (length or '').split(':'):
        total = total * 60 + (int(part) if part.isdigit() else 0)
    return total


def search_options(name, current_key=None, limit=15):
    """YouTube videos for "Title (year)", the ones with the title in their name first. Raises when YouTube fails."""
    name = re.sub(r' \(\?\)$', '', name)
    title = _words(re.sub(r' \(\d{4}\)$', '', name))
    answer = json.loads(_youtube('/youtubei/v1/search?prettyPrint=false', {
        'query': name + ' trailer', 'params': 'EgIQAQ==',     # videos only
        'context': {'client': {'clientName': 'WEB', 'clientVersion': '2.20261201.00.00', 'hl': 'en'}}}, timeout=10))
    found = []
    for section in answer['contents']['twoColumnSearchResultsRenderer']['primaryContents']['sectionListRenderer']['contents']:
        for item in (section.get('itemSectionRenderer') or {}).get('contents') or []:
            v = item.get('videoRenderer') or {}
            length = (v.get('lengthText') or {}).get('simpleText') or ''
            if not YT_KEY.match(str(v.get('videoId') or '')) or not 15 <= _seconds(length) <= 600:
                continue
            label = ''.join(r.get('text', '') for r in (v.get('title') or {}).get('runs') or [])
            owner = ''.join(r.get('text', '') for r in (v.get('ownerText') or {}).get('runs') or [])
            found.append({'key': v['videoId'], 'name': label, 'channel': owner, 'length': length,
                          'published': (v.get('publishedTimeText') or {}).get('simpleText') or '',
                          'current': v['videoId'] == current_key})
    found.sort(key=lambda o: title not in _words(o['name']))
    return found[:limit]


def describe(o):
    if 'channel' in o:
        parts = ['Not available in %s' % o['blocked'] if o.get('blocked') else '', o['channel'], o['length'], o['published']]
        return '  |  '.join(p for p in parts if p)
    parts = ['Not available in %s' % o['blocked'] if o.get('blocked') else '', o['type'], LANG_NAMES.get(o['lang'], o['lang']), '%dp' % o['size'] if o['size'] else '', o['published'],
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


def tmdb_show_id(key, uniqueid):
    """The TV show's TMDB id from Kodi's ids, or found through its IMDb or TheTVDB id."""
    uniqueid = uniqueid or {}
    tmdb = str(uniqueid.get('tmdb') or '')
    if tmdb.isdigit():
        return tmdb
    for kind, pattern in (('imdb', r'^tt\d+$'), ('tvdb', r'^\d+$')):
        other = str(uniqueid.get(kind) or '')
        if re.match(pattern, other):
            found = tmdb_get(key, '/find/%s' % quote(other), {'external_source': kind + '_id'}).get('tv_results') or []
            if found and str(found[0].get('id', '')).isdigit():
                return str(found[0]['id'])
    return None


def _videos(key, path):
    return tmdb_get(key, path + '/videos', {'include_video_language': 'en,pt,null'}).get('results') or []


def options_for(key, tmdb_id, current_key):
    return select_options(_videos(key, '/movie/%s' % tmdb_id), current_key)


def show_options_for(key, tmdb_id, current_key):
    """The show's own videos. Many shows have none: then the ones of their seasons. Same as the PC dashboard."""
    show = '/tv/%s' % tmdb_id
    options = select_options(_videos(key, show), current_key)
    if options:
        return options
    seasons = [s['season_number'] for s in tmdb_get(key, show).get('seasons') or [] if s.get('season_number')]
    videos = []
    for n in seasons[:MAX_SEASONS]:
        videos += [dict(v, name='Season %d: %s' % (n, v.get('name') or v.get('type')))
                   for v in _videos(key, '%s/season/%d' % (show, n))]
    return select_options(videos, current_key)
