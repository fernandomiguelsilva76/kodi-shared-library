# -*- coding: utf-8 -*-
"""Automatic video buffer: measures how fast this TV reads a film from the shared folder and how fast the heaviest
film in the library must be read, and picks the buffer size from the TV's memory.

Why the network and not only the buffer: the buffer only bridges short drops. If the TV reads slower on average
than the film plays, no buffer size helps (Kodi stops to refill it); the check says so instead of hiding it.
The read goes through Kodi's own file layer (the same NFS/SMB client and block size as playback)."""
import random
import re
import time

import xbmc
import xbmcvfs

from . import kodi

AUTO_INDEX = 4                 # setting 'video_buffer': "Automatic"
RESULT_FILE = 'netcheck.json'
CHECK_EVERY_HOURS = 24
READ_SECONDS = 8               # measure for this long at most...
READ_MAX_MB = 64               # ...or this much, whichever comes first
CHUNK = 1024 * 1024
CANDIDATES = 8                 # widest films looked at to find the heaviest
OK_MARGIN = 1.5                # read speed / film speed: OK from here, tight between 1.0 and this, slow below


def ram_mb(label=None):
    """Total memory of the TV in MB, from Kodi's System.Memory(total) (e.g. '1872MB' or '1.8GB'); 0 if unknown."""
    text = label if label is not None else xbmc.getInfoLabel('System.Memory(total)')
    m = re.match(r'\s*([\d.,]+)\s*([KMG]?)B', text or '', re.I)
    if not m:
        return 0
    try:
        n = float(m.group(1).replace(',', '.'))
    except ValueError:
        return 0
    unit = m.group(2).upper()
    return int(n * 1024 if unit == 'G' else n / 1024 if unit == 'K' else n)


def buffer_for(ram, margin=None):
    """Buffer size (MB) for a TV with this much memory: up to 256 MB on 2 GB TVs (Kodi 21 keeps the whole buffer in
    memory, once). With plenty of network to spare a smaller one is enough; with little, the biggest the TV allows."""
    cap = 256 if ram >= 1700 else 128 if ram >= 1000 or not ram else 64
    if margin is not None and margin >= 3:
        return min(cap, 128)
    if margin is None and not ram:
        return 128
    return cap


def verdict(margin):
    if margin is None:
        return 'unknown'
    return 'ok' if margin >= OK_MARGIN else 'tight' if margin >= 1.0 else 'slow'


def heaviest_film(rpc=None, stat=None):
    """(path, bytes per second, size) of the film with the highest bitrate among the widest ones, or None."""
    rpc = rpc or kodi.rpc
    stat = stat or (lambda p: xbmcvfs.Stat(p).st_size())
    res = rpc('VideoLibrary.GetMovies', {'properties': ['file', 'streamdetails']}) or {}
    films = []
    for m in res.get('movies') or []:
        path = m.get('file') or ''
        video = ((m.get('streamdetails') or {}).get('video') or [{}])[0] or {}
        if not path or path.startswith('stack://') or not video.get('duration'):
            continue
        films.append((int(video.get('width') or 0), int(video['duration']), path))
    films.sort(reverse=True)
    best = None
    for width, duration, path in films[:CANDIDATES]:
        try:
            size = int(stat(path))
        except Exception:
            continue
        if size > 0 and (best is None or size / duration > best[1]):
            best = (path, size / float(duration), size)
    return best


def measure_read(path, size, playing=None, opener=None, clock=time.time):
    """Bytes per second reading this file from a random point past the start, or None if a video started."""
    playing = playing or kodi.is_playing
    f = (opener or xbmcvfs.File)(path)
    try:
        if size > 4 * READ_MAX_MB * CHUNK:
            f.seek(random.randint(size // 10, size * 7 // 10), 0)
        done, start = 0, clock()
        while done < READ_MAX_MB * CHUNK and clock() - start < READ_SECONDS:
            if playing():
                return None
            data = f.readBytes(CHUNK)
            if not data:
                break
            done += len(data)
        took = clock() - start
        return done / took if done and took > 0 else None
    finally:
        f.close()


def mbs(bps):
    return '%.1f MB/s' % (bps / 1e6)


def summary(r):
    """One line for the settings and the PC dashboard."""
    if not r:
        return 'Not checked yet'
    head = '%d MB' % r['buffer_mb']
    if r.get('read_bps') and r.get('need_bps'):
        word = {'ok': 'OK', 'tight': 'tight', 'slow': 'TOO SLOW'}[r['verdict']]
        return '%s | read %s, heaviest film needs %s: %s' % (head, mbs(r['read_bps']), mbs(r['need_bps']), word)
    return '%s | network not measured (%s)' % (head, r.get('note') or 'no film found')


def status_text(r, buffer_mb, auto):
    """The 'Network: ...' part of the status sent to the PC (one segment, no '|', read by the dashboard)."""
    buf = '%d MB %s' % (buffer_mb, 'auto' if auto else 'fixed') if buffer_mb else "Kodi's own buffer"
    if r.get('read_bps') and r.get('need_bps'):
        word = {'ok': 'OK', 'tight': 'tight', 'slow': 'too slow'}[r['verdict']]
        return 'Network: %s, read %s, needs %s, buffer %s, checked %s' % (
            word, mbs(r['read_bps']), mbs(r['need_bps']), buf, time.strftime('%Y-%m-%d %H:%M', time.localtime(r['ts'])))
    return 'Network: not measured (%s), buffer %s' % ((r.get('note') or 'no film found').replace('|', '/'), buf)


def details(r):
    """Longer text for the 'Check now' dialog."""
    if not r:
        return 'Not checked yet.'
    lines = ['Video buffer: %d MB (TV memory: %s).' % (r['buffer_mb'], ('%.1f GB' % (r['ram_mb'] / 1024.0)) if r['ram_mb'] else 'unknown')]
    if r.get('read_bps') and r.get('need_bps'):
        lines.append('Reading a film from the shared folder: %s.' % mbs(r['read_bps']))
        lines.append('The heaviest film in the library needs %s (%s).' % (mbs(r['need_bps']), r.get('film') or ''))
        lines.append({
            'ok': 'OK: the network has room to spare.',
            'tight': 'Tight: it plays, but a slower moment on the network can make it stop to fill the buffer.',
            'slow': 'Too slow: this TV cannot read the heaviest films as fast as they play, so they will stop to fill '
                    'the buffer, whatever its size. Use a network cable, move the TV closer to the router, or check '
                    'the NFS server\'s maximum transfer size.',
        }[r['verdict']])
    else:
        lines.append('Network not measured: %s.' % (r.get('note') or 'no film found'))
    lines.append('Checked %s.' % time.strftime('%d %b %H:%M', time.localtime(r['ts'])))
    return '\n'.join(lines)


def run(playing=None):
    """Measures, saves and returns the result (None if a video started meanwhile)."""
    ram = ram_mb()
    r = {'ts': int(time.time()), 'ram_mb': ram}
    film = None
    try:
        film = heaviest_film()
    except Exception as e:
        r['note'] = 'could not read the library: %r' % e
    if film:
        path, need, size = film
        try:
            read = measure_read(path, size, playing=playing)
        except Exception as e:
            read, r['note'] = 0, 'could not read %s: %r' % (path, e)
        if read is None:
            return None
        if read:
            r.update(read_bps=read, need_bps=need, film=path.rstrip('/').split('/')[-1])
    margin = r['read_bps'] / r['need_bps'] if r.get('read_bps') else None
    r['verdict'] = verdict(margin)
    r['buffer_mb'] = buffer_for(ram, margin)
    kodi.save_json(RESULT_FILE, r)
    try:
        kodi.ADDON.setSetting('video_buffer_info', summary(r))
    except Exception:
        pass
    kodi.log('Network check: %s' % summary(r))
    return r


def last():
    return kodi.load_json(RESULT_FILE)


def due(r, now=None):
    return not r or (now or time.time()) - r.get('ts', 0) >= CHECK_EVERY_HOURS * 3600
