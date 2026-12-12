# -*- coding: utf-8 -*-
"""Small wrappers around the Kodi API used by the rest of the add-on."""
import json
import os
import re
import time
import uuid

import xbmc
import xbmcaddon
import xbmcgui
import xbmcvfs

ADDON = xbmcaddon.Addon()
ADDON_ID = ADDON.getAddonInfo('id')
ADDON_NAME = 'Shared Video Library'
ADDON_VERSION = ADDON.getAddonInfo('version')
PROFILE_DIR = xbmcvfs.translatePath(ADDON.getAddonInfo('profile'))

SCAN_HOURS = [1, 3, 6, 12, 24]      # settings enum 'scan_interval'
CLEAN_HOURS = [12, 24, 72, 168]     # settings enum 'clean_interval'

# Kodi major version -> video database schema number (MyVideosNNN).
VIDEO_DB_VERSIONS = {19: 119, 20: 121, 21: 131}


class RpcError(Exception):
    pass


def log(msg, level=xbmc.LOGINFO):
    xbmc.log('[%s] %s' % (ADDON_ID, msg), level)


def notify(msg, error=False, ms=8000):
    icon = xbmcgui.NOTIFICATION_ERROR if error else xbmcgui.NOTIFICATION_INFO
    xbmcgui.Dialog().notification(ADDON_NAME, msg, icon, ms)


def ok(msg):
    xbmcgui.Dialog().ok(ADDON_NAME, msg)


def yesno(msg, yes='Yes', no='No'):
    return bool(xbmcgui.Dialog().yesno(ADDON_NAME, msg, nolabel=no, yeslabel=yes))


def is_playing():
    return xbmc.Player().isPlaying()


def rpc(method, params=None):
    req = {'jsonrpc': '2.0', 'id': 1, 'method': method}
    if params is not None:
        req['params'] = params
    resp = json.loads(xbmc.executeJSONRPC(json.dumps(req)))
    if 'error' in resp:
        raise RpcError('%s: %s' % (method, resp['error']))
    return resp.get('result')


def translate(path):
    return xbmcvfs.translatePath(path)


def kodi_version():
    """Returns ('MAJOR.MINOR', major int)."""
    label = xbmc.getInfoLabel('System.BuildVersion')
    m = re.match(r'(\d+)\.(\d+)', label)
    if not m:
        return label, 0
    return '%s.%s' % (m.group(1), m.group(2)), int(m.group(1))


def _label(name):
    """Info label value, or '' while Kodi is still working it out (it answers 'Busy')."""
    value = (xbmc.getInfoLabel(name) or '').strip()
    return '' if value.lower() == 'busy' else value


def local_ip():
    """This TV's LAN address. Kodi's info label is often empty on Android, so fall back to the
    address the OS would use to reach the LAN (a UDP 'connect' sends no packet)."""
    ip = _label('Network.IPAddress')
    if ip:
        return ip
    try:
        import socket
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(('10.255.255.255', 9))
            return s.getsockname()[0]
        finally:
            s.close()
    except Exception:
        return ''


def setting_bool(key, default=False):
    v = ADDON.getSetting(key)
    return default if v == '' else v.lower() == 'true'


def setting_int(key, default=0):
    try:
        return int(ADDON.getSetting(key))
    except (TypeError, ValueError):
        return default


def device_name(own=False):
    """The name of this TV: the one set in the add-on, else Kodi's own device name with the IP.
    own=True: always Kodi's own (what the TV would be called with no name set in the add-on)."""
    custom = '' if own else ADDON.getSetting('device_name').strip()
    if custom:
        return custom
    name = _label('System.FriendlyName') or 'Kodi'
    name = name.replace(' [Busy]', '')
    ip = local_ip()
    if ip and ip not in name:
        name = '%s [%s]' % (name, ip)
    return name


# -- add-on data files ------------------------------------------------------
def _data_path(name):
    if not os.path.isdir(PROFILE_DIR):
        os.makedirs(PROFILE_DIR)
    return os.path.join(PROFILE_DIR, name)


def load_json(name, default=None):
    path = _data_path(name)
    if not os.path.exists(path):
        return default
    try:
        with open(path, 'r', encoding='utf-8') as f:
            return json.load(f)
    except Exception as e:
        log('Could not read %s: %s' % (name, e), xbmc.LOGWARNING)
        return default


def save_json(name, data):
    path = _data_path(name)
    tmp = path + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=1)
    os.replace(tmp, path)


def state():
    s = load_json('state.json', {}) or {}
    if not s.get('device_id'):
        s['device_id'] = uuid.uuid4().hex
        save_json('state.json', s)
    return s


def update_state(**kw):
    s = state()
    s.update(kw)
    save_json('state.json', s)
    return s


def timestamp():
    return time.strftime('%Y%m%d-%H%M%S')


def quit_kodi():
    xbmc.executebuiltin('Quit')


def ask_restart(msg):
    if yesno(msg + '\n\nKodi must restart for this to take effect. Close Kodi now? (then open it again)',
             yes='Close Kodi', no='Later'):
        quit_kodi()


def now_playing():
    """(title, position seconds, total seconds, paused) of the video playing on this TV, or None."""
    try:
        player = xbmc.Player()
        if not player.isPlayingVideo():
            return None
        tag = player.getVideoInfoTag()
        title, show = tag.getTitle(), tag.getTVShowTitle()
        if show:
            label = '%s S%02dE%02d%s' % (show, max(tag.getSeason(), 0), max(tag.getEpisode(), 0),
                                         (' - ' + title) if title else '')
        elif title:
            label = '%s (%d)' % (title, tag.getYear()) if tag.getYear() > 0 else title
        else:
            label = xbmc.getInfoLabel('Player.Title') or os.path.basename(player.getPlayingFile())
        return (label[:500], int(player.getTime()), int(player.getTotalTime()),
                bool(xbmc.getCondVisibility('Player.Paused')))
    except Exception:
        return None
