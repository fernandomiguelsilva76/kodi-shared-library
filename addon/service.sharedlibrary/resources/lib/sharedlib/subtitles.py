# -*- coding: utf-8 -*-
"""Subtitles: the preferred languages in order, and a fixed subtitle offset.

Kodi has a single preferred subtitle language and does not tell Portugal from Brazil: many files label the
Brazilian track just "por" (with "Brazilian" only in the track name), so Kodi often picks it. When a video
starts, this picks the first track found in the order set in the add-on (default: Portuguese (Portugal),
Portuguese (Brazil), English), once per video, so a track chosen by hand afterwards is left alone.

The offset: Kodi keeps the subtitle offset of each file in the shared library once it differs from 0. The
add-on only sets its offset on a file still at 0, so a resumed file (or one adjusted by hand) never gets it
twice. Kodi has no call to set the offset, so the add-on presses Kodi's own offset buttons (0.1 s a press).
"""
import re
import threading
import time

import xbmc

from . import kodi

# Setting values 'sub_lang1..3' (enum index) -> language key.
LANGUAGES = ('pt-pt', 'pt-br', 'en', 'es', 'fr', '')
DEFAULT_ORDER = (0, 1, 2)
STEP = 0.1                 # seconds Kodi moves the offset per press of its offset buttons
PRESS_PAUSE = 0.05         # seconds between presses
ON_LIMIT = 3.0             # longest wait, in seconds, for Kodi to report the subtitles as on
ON_POLL = 0.1              # seconds between looks while waiting
CODES = {'en': ('eng', 'en', 'english'), 'es': ('spa', 'es', 'spanish', 'español'),
         'fr': ('fre', 'fra', 'fr', 'french', 'français')}
_BRAZIL = re.compile(r'(\bpob\b|\bpt[-_ ]?br\b|\bbra[sz]il|\bbrasileiro)')
_PORTUGUESE = re.compile(r'(\bpor\b|\bpt\b|portugu)')
# Kodi's preferred subtitle language when the user does not want subtitles chosen for them.
KODI_NO_SUBTITLES = ('none', 'forced_only')
_PT_AUDIO = re.compile(r'(\bpor\b|\bpob\b|\bpt\b|portugu)')


def language_of(stream):
    """'pt-pt', 'pt-br', 'en', 'es', 'fr' or '' for a Kodi subtitle stream (its language code and name)."""
    text = ('%s %s' % (stream.get('language') or '', stream.get('name') or '')).lower()
    if _BRAZIL.search(text):
        return 'pt-br'
    if _PORTUGUESE.search(text):
        return 'pt-pt'        # "por" without Brazil: Portugal (pt-PT, European, or not said)
    words = set(re.findall(r'[a-zçñ]+', text))
    for key, codes in CODES.items():
        if words.intersection(codes):
            return key
    return ''


def choose(streams, order):
    """The index of the track to use, or None: first language of `order` found; forced tracks are skipped and
    a plain track is preferred to one for the hearing impaired."""
    for want in order:
        if not want:
            continue
        found = [s for s in streams if not s.get('isforced') and language_of(s) == want]
        if found:
            found.sort(key=lambda s: bool(s.get('isimpaired')))
            return found[0].get('index')
    return None


def presses(current, wanted):
    """How many presses of Kodi's offset buttons, and which button, to go from `current` to `wanted` seconds."""
    n = int(round((wanted - current) / STEP))
    return abs(n), ('SubtitleDelayPlus' if n > 0 else 'SubtitleDelayMinus')


def parse_delay(label):
    """Kodi's Player.SubtitleDelay label ('-0.300 s', '0,5 s', '') -> seconds, or None."""
    m = re.search(r'-?\d+(?:[.,]\d+)?', label or '')
    return float(m.group(0).replace(',', '.')) if m else None


def settings():
    order = []
    for n, default in zip((1, 2, 3), DEFAULT_ORDER):
        i = kodi.setting_int('sub_lang%d' % n, default)
        order.append(LANGUAGES[i] if 0 <= i < len(LANGUAGES) else '')
    try:
        delay = float(kodi.ADDON.getSetting('sub_delay') or 0)
    except ValueError:
        delay = 0.0
    return kodi.setting_bool('sub_choose', True), order, round(delay, 1)


def _video_player():
    for p in kodi.rpc('Player.GetActivePlayers') or []:
        if p.get('type') == 'video':
            return p.get('playerid')
    return None


def _playing_file():
    """The file being played, or '' when nothing is."""
    try:
        return xbmc.Player().getPlayingFile()
    except RuntimeError:       # Kodi raises it when nothing is playing
        return ''


def handle():
    """At the start of a video: choose the track, then the offset. Returns what was done (for the log)."""
    on, order, delay = settings()
    pid = _video_player()
    if pid is None:
        return 'not a video'
    playing = _playing_file()
    done = []
    if on:
        done.append(pick_track(pid, order))
    if delay:
        done.append(apply_delay(pid, delay, playing))
    return '; '.join(d for d in done if d) or 'nothing to do'


def pick_track(pid, order):
    pref = (kodi.rpc('Settings.GetSettingValue', {'setting': 'locale.subtitlelanguage'}) or {}).get('value', '')
    if str(pref).lower() in KODI_NO_SUBTITLES:
        return "Kodi's subtitle language is %s: track left alone" % pref
    props = kodi.rpc('Player.GetProperties', {'playerid': pid, 'properties': [
        'subtitles', 'currentsubtitle', 'subtitleenabled', 'currentaudiostream']}) or {}
    audio = props.get('currentaudiostream') or {}
    if _PT_AUDIO.search(('%s %s' % (audio.get('language') or '', audio.get('name') or '')).lower()):
        return 'audio in Portuguese: track left alone'
    streams = props.get('subtitles') or []
    index = choose(streams, order)
    if index is None:
        return 'none of the preferred languages among %d tracks' % len(streams)
    current = (props.get('currentsubtitle') or {}).get('index')
    if index == current and props.get('subtitleenabled'):
        return 'track %s already in use' % index
    kodi.rpc('Player.SetSubtitle', {'playerid': pid, 'subtitle': index, 'enable': True})
    picked = [s for s in streams if s.get('index') == index][0]
    return 'track %s chosen (%s, %s)' % (index, picked.get('language'), picked.get('name'))


def wait_until_on(pid, playing):
    """Wait for Kodi to report the subtitles as on: Player.SetSubtitle answers before the player has switched them
    on. Returns (state, seconds waited); state is 'on', 'off' (still off at the limit) or 'changed' (the video
    stopped, or another one started)."""
    start = time.monotonic()
    while True:
        waited = time.monotonic() - start
        if _playing_file() != playing:
            return 'changed', waited
        props = kodi.rpc('Player.GetProperties', {'playerid': pid, 'properties': ['subtitleenabled']}) or {}
        if props.get('subtitleenabled'):
            return 'on', waited
        if waited >= ON_LIMIT:
            return 'off', waited
        time.sleep(ON_POLL)


def apply_delay(pid, delay, playing):
    state, waited = wait_until_on(pid, playing)
    if state == 'changed':
        return 'video stopped or changed after %.2f s: offset not set' % waited
    if state == 'off':
        return 'subtitles off after %.2f s: offset not set' % waited
    return 'subtitles on after %.2f s; %s' % (waited, _set_delay(delay))


def _set_delay(delay):
    current = parse_delay(xbmc.getInfoLabel('Player.SubtitleDelay'))
    if current is None:
        return 'offset not readable: not set'
    if abs(current) >= STEP / 2:
        return 'file already has an offset (%.1f s): kept' % current
    count, action = presses(current, delay)
    for _ in range(count):
        xbmc.executebuiltin('Action(%s)' % action)
        time.sleep(PRESS_PAUSE)
    time.sleep(0.3)
    now = parse_delay(xbmc.getInfoLabel('Player.SubtitleDelay'))
    return 'offset set to %s s (wanted %.1f)' % ('?' if now is None else '%.1f' % now, delay)


def _run():
    try:
        kodi.log('Subtitles: %s' % handle())
    except Exception as e:      # never break playback
        kodi.log('Subtitles: could not apply the preferences: %r' % e, xbmc.LOGWARNING)


def make_watcher():
    """An xbmc.Player that applies the preferences when a video starts (kept alive by the service)."""
    class Watcher(xbmc.Player):
        def onAVStarted(self):
            t = threading.Thread(target=_run, name='ksl-subtitles')
            t.daemon = True
            t.start()
    return Watcher()
