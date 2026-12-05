# -*- coding: utf-8 -*-
"""Makes Kodi's "Select first unwatched TV show season/episode" work when browsing.

On these TVs Kodi applies the setting when a season list is opened directly, but not when you open a show from
the TV shows list: the cursor stays on the first item. This helper watches the Videos window and, right after a
season or episode list of the library opens with the cursor still at the top, moves it to the first unwatched
item, using Kodi's own rule (diagnose.first_unwatched) and only when Kodi's setting asks for it. If the cursor
is already elsewhere (Kodi did it, or you moved), it does nothing.
"""
import threading
import time

import xbmc
import xbmcgui

from . import diagnose, kodi

PAUSE_PROPERTY = 'sharedlibrary.firstunwatched.pause'   # set on the Home window by the check screen
ALIVE_PROPERTY = 'sharedlibrary.firstunwatched.alive'   # time of the last poll (the check shows whether it runs)
LAST_PROPERTY = 'sharedlibrary.firstunwatched.last'     # what it did last time, and why
FOCUS_PROPERTY = 'sharedlibrary.firstunwatched.focus'   # what it saw (and did) about the list's focus
# Estuary's views (list, poster, icon wall, shift, info wall, wide list, wall, banner, fanart): the list to focus.
VIEW_IDS = (50, 51, 52, 53, 54, 55, 500, 501, 502)
FOCUS_WINDOW = 5.0    # seconds after entering a folder in which a lost focus is given back to the list
POLL = 0.3
SETTLE = 0.4          # seconds after the list is shown, so Kodi's own selection comes first
GIVE_UP = 3.0         # seconds after entering a folder: later, the cursor is the user's

# How long library lists take to open on this TV (the time Kodi's "Loading" dialog stays up), and whether the
# focus had to be given back. The service sends them to the PC every 5 minutes and when Kodi closes
# (kodi_shared.open_times).
TIMINGS_MAX = 200
_timings = []
_timings_lock = threading.Lock()


# What the helper did since Kodi started, for the status the service reports to the PC.
_stats = {'alive': '', 'measured': 0, 'sent': 0, 'error': ''}


def count_sent(n):
    with _timings_lock:
        _stats['sent'] += n


def status():
    """One line: whether the helper runs (time of its last look) and how many list timings it made and sent."""
    with _timings_lock:
        s = dict(_stats)
    text = ('helper last looked %s' % s['alive']) if s['alive'] else 'helper not running'
    text += ', lists timed %d, sent %d' % (s['measured'], s['sent'])
    if s['error']:
        text += ', timing failed: %s' % s['error']
    return text


def has_timings():
    with _timings_lock:
        return bool(_timings)


def take_timings():
    """The measurements not sent yet (and forgets them)."""
    with _timings_lock:
        out = list(_timings)
        del _timings[:]
    return out


def _record(item):
    with _timings_lock:
        _stats['measured'] += 1
        _timings.append(item)
        del _timings[:-TIMINGS_MAX]


def _label(name):
    return xbmc.getInfoLabel(name)


def _int(text, default=0):
    try:
        return int(text)
    except (TypeError, ValueError):
        return default


def _setting(key, default=0):
    try:
        return (kodi.rpc('Settings.GetSettingValue', {'setting': key}) or {}).get('value', default)
    except kodi.RpcError:
        return default


def visible_items(content):
    """The list as Kodi shows it, by absolute position (the '..' item included)."""
    items = []
    count = _int(_label('Container.NumItems')) + 1      # NumItems leaves out '..'
    for i in range(min(count, 400)):
        label = _label('Container.ListItemAbsolute(%d).Label' % i)
        if not label and i >= count - 1:
            break
        it = {'label': label, 'playcount': _int(_label('Container.ListItemAbsolute(%d).PlayCount' % i)),
              'season': _int(_label('Container.ListItemAbsolute(%d).Season' % i), -1)}
        if label == '..':
            it['season'] = None     # never chosen
            it['playcount'] = 1
        if content == 'episodes':
            it['episode'] = _int(_label('Container.ListItemAbsolute(%d).Episode' % i))
            it['filetype'] = 'file'
        else:
            it['filetype'] = 'directory'
        items.append(it)
    return items


class Helper(object):
    # measuring (see measure)
    busy_since = None
    loading = 0.0
    pending = None
    measured_path = None

    def __init__(self):
        self.monitor = xbmc.Monitor()
        self.home = xbmcgui.Window(10000)

    def run(self):
        last, entered, done, focus_done = None, 0.0, True, True
        # Always every 0.3 s (also while "Loading" is up: polling faster there could itself slow Kodi down).
        while not self.monitor.waitForAbort(POLL):
            try:
                self.home.setProperty(ALIVE_PROPERTY, time.strftime('%H:%M:%S'))
                _stats['alive'] = time.strftime('%H:%M:%S')
                try:
                    self.measure()
                except Exception as e:
                    kodi.log('Timing library lists: %r' % e, xbmc.LOGWARNING)
                    _stats['error'] = repr(e)[:150]
                if not kodi.setting_bool('fix_first_unwatched', True) or self.home.getProperty(PAUSE_PROPERTY):
                    last = None
                    continue
                if not xbmc.getCondVisibility('Window.IsActive(videos)'):
                    last = None
                    continue
                path = _label('Container.FolderPath')
                if path != last:
                    last, entered, done, focus_done = path, time.time(), False, False
                if done and focus_done:
                    continue
                waited = time.time() - entered
                if waited > FOCUS_WINDOW:
                    if not focus_done and _label('Container.Content') in ('seasons', 'episodes'):
                        self.home.setProperty(FOCUS_PROPERTY, '%s: stayed on the list (control %s)' % (
                            time.strftime('%H:%M:%S'), _label('System.CurrentControlId') or '?'))
                    done = focus_done = True
                    continue
                if waited < SETTLE or xbmc.getCondVisibility('Container.IsUpdating'):
                    continue
                if not done:
                    done = True
                    result = self.fix(path) if waited <= GIVE_UP else None
                    if result:
                        self.home.setProperty(LAST_PROPERTY, '%s: %s' % (time.strftime('%H:%M:%S'), result))
                if not focus_done:
                    result = self.fix_focus(path)
                    if result:
                        focus_done = True
                        if 'given back' in result and self.pending and self.pending['path'] == path:
                            self.pending['focus_fixed'] = True
                        self.home.setProperty(FOCUS_PROPERTY, '%s: %s' % (time.strftime('%H:%M:%S'), result))
            except Exception as e:   # never let the helper die
                kodi.log('First unwatched helper: %r' % e, xbmc.LOGWARNING)

    def measure(self, now=None):
        """Times how long each library list takes to open: Kodi shows its "Loading" dialog while it fetches a list
        from the shared database, and the folder path changes once the list is there. One measurement per list
        opened, sent to the PC with whether the focus had to be given back (to find what makes opening slow)."""
        now = time.time() if now is None else now
        if not xbmc.getCondVisibility('Window.IsActive(videos)'):
            self.finish_measure()
            self.busy_since, self.loading, self.measured_path = None, 0.0, None
            return
        busy = xbmc.getCondVisibility('Window.IsActive(busydialog) | Window.IsActive(busydialognocancel)')
        if busy and self.busy_since is None:
            self.busy_since = now
        elif not busy and self.busy_since is not None:
            self.loading += now - self.busy_since
            self.busy_since = None
        if busy:
            return
        path = _label('Container.FolderPath')
        if path != self.measured_path:
            self.finish_measure()
            self.measured_path = path
            if path.startswith('videodb://'):
                self.pending = {'at': now, 'path': path, 'content': _label('Container.Content') or '',
                                'label': _label('Container.FolderName') or '', 'loading': round(self.loading, 1),
                                'focus_fixed': False}
            self.loading = 0.0
        elif self.pending and now - self.pending['at'] > FOCUS_WINDOW + 1:
            self.finish_measure()

    def finish_measure(self):
        if self.pending:
            _record(self.pending)
            self.pending = None

    def fix_focus(self, path):
        """After a library list opens, the cursor must be on the list. On these TVs it sometimes is on a hidden
        control instead (no item highlighted, the remote seems to do nothing): give the focus back to the list,
        keeping the selected item. Returns what it found, or None to look again a moment later."""
        if not path.startswith('videodb://'):
            return 'not a library list'
        if xbmc.getCondVisibility('System.HasActiveModalDialog') or \
                xbmc.getCondVisibility('Window.IsActive(busydialog) | Window.IsActive(busydialognocancel)'):
            return None     # a dialog (e.g. "Loading") is open: look again when it closes
        control = _label('System.CurrentControlId')
        views = [v for v in VIEW_IDS if xbmc.getCondVisibility('Control.IsVisible(%d)' % v)]
        if control and int(_int(control)) in views:
            return None     # on the list: fine for now, keep watching a moment (a dialog may still take it)
        visible = bool(control) and xbmc.getCondVisibility('Control.IsVisible(%s)' % control)
        if visible:
            return 'focus on control %s (visible): left alone' % control
        if not views:
            return 'focus on control %s (hidden), but no known list is visible' % (control or 'none')
        xbmc.executebuiltin('SetFocus(%d)' % views[0])
        kodi.log('First unwatched: focus was on hidden control %s, given back to list %d in %s' % (control, views[0], path))
        return 'focus was on hidden control %s: given back to list %d' % (control or 'none', views[0])

    def fix(self, path):
        """Returns what it did (for the check screen), or None for lists it does not handle."""
        content = _label('Container.Content')
        if not path.startswith('videodb://tvshows/') or content not in ('seasons', 'episodes'):
            return None
        mode = _int(_setting('videolibrary.tvshowsselectfirstunwatcheditem', 0))
        if mode == 0:
            return 'setting is Never'
        items = visible_items(content)
        if not items:
            return 'empty list'
        focused = _label('ListItem.Label')
        top = [it['label'] for it in items[:2]] if items[0]['label'] == '..' else [items[0]['label']]
        if focused not in top:
            return 'left alone: cursor already on "%s"' % focused
        all_seasons, specials = diagnose.include_flags(_setting('videolibrary.tvshowsincludeallseasonsandspecials', 0))
        idx = diagnose.first_unwatched(items, all_seasons, specials)
        if idx is None:
            return 'nothing unwatched among %d items' % len(items)
        if items[idx]['label'] == focused:
            return 'already on "%s"' % focused
        control = _label('System.CurrentControlId')
        if not control:
            return 'no focused list'
        xbmc.executebuiltin('SetFocus(%s,%d,absolute)' % (control, idx))
        kodi.log('First unwatched: moved to "%s" in %s' % (items[idx]['label'], path))
        return 'moved from "%s" to "%s" (list %s, item %d)' % (focused, items[idx]['label'], control, idx)
