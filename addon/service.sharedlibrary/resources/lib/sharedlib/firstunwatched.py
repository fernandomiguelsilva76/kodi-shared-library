# -*- coding: utf-8 -*-
"""Makes Kodi's "Select first unwatched TV show season/episode" work when browsing.

On these TVs Kodi applies the setting when a season list is opened directly, but not when you open a show from
the TV shows list: the cursor stays on the first item. This helper watches the Videos window and, right after a
season or episode list of the library opens with the cursor still at the top, moves it to the first unwatched
item, using Kodi's own rule (diagnose.first_unwatched) and only when Kodi's setting asks for it. If the cursor
is already elsewhere (Kodi did it, or you moved), it does nothing.
"""
import time

import xbmc
import xbmcgui

from . import diagnose, kodi

PAUSE_PROPERTY = 'sharedlibrary.firstunwatched.pause'   # set on the Home window by the check screen
ALIVE_PROPERTY = 'sharedlibrary.firstunwatched.alive'   # time of the last poll (the check shows whether it runs)
LAST_PROPERTY = 'sharedlibrary.firstunwatched.last'     # what it did last time, and why
POLL = 0.3
SETTLE = 0.4          # seconds after the list is shown, so Kodi's own selection comes first
GIVE_UP = 3.0         # seconds after entering a folder: later, the cursor is the user's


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
    def __init__(self):
        self.monitor = xbmc.Monitor()
        self.home = xbmcgui.Window(10000)

    def run(self):
        last, entered, done = None, 0.0, True
        while not self.monitor.waitForAbort(POLL):
            try:
                self.home.setProperty(ALIVE_PROPERTY, time.strftime('%H:%M:%S'))
                if not kodi.setting_bool('fix_first_unwatched', True) or self.home.getProperty(PAUSE_PROPERTY):
                    last = None
                    continue
                if not xbmc.getCondVisibility('Window.IsActive(videos)'):
                    last = None
                    continue
                path = _label('Container.FolderPath')
                if path != last:
                    last, entered, done = path, time.time(), False
                if done:
                    continue
                waited = time.time() - entered
                if waited > GIVE_UP:
                    done = True
                    continue
                if waited < SETTLE or xbmc.getCondVisibility('Container.IsUpdating'):
                    continue
                done = True
                result = self.fix(path)
                if result:
                    self.home.setProperty(LAST_PROPERTY, '%s: %s' % (time.strftime('%H:%M:%S'), result))
            except Exception as e:   # never let the helper die
                kodi.log('First unwatched helper: %r' % e, xbmc.LOGWARNING)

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
