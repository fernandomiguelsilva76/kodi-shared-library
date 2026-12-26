# -*- coding: utf-8 -*-
"""Subtitles: the preferred languages in order, and a fixed subtitle offset.

Kodi has a single preferred subtitle language and does not tell Portugal from Brazil: many files label the
Brazilian track just "por" (with "Brazilian" only in the track name), so Kodi often picks it. When a video
starts, this picks the first track found in the order set in the add-on (default: Portuguese (Portugal),
Portuguese (Brazil), English), once per video, so a track chosen by hand afterwards is left alone. When the names
do not tell two Portuguese tracks apart, their region is read from the file itself (see mkvtags.py).

The offset: Kodi keeps the subtitle offset of each file in the shared library once it differs from 0. The
add-on only sets its offset on a file still at 0, so a resumed file (or one adjusted by hand) never gets it
twice. Kodi has no call to set the offset, so the add-on presses Kodi's own offset buttons (0.1 s a press).

A track changed by hand: Kodi 21 reads up to 8 s ahead and throws away the subtitles of the other tracks, so the new
track stays empty until playback gets there. Going back 1 s makes Kodi read that part again with the new track (see
follow_changes). Kodi 22 does it by itself (xbmc issue 21086, pull requests 27770 and 30423). The same happens when a
video starts and the add-on sets the track or turns the subtitles on, so it goes back there too (see show_from_start).

YouTube videos (trailers) are left alone: no track, no offset, no going back.
"""
import re
import threading
import time

import xbmc
import xbmcvfs

from . import kodi, mkvtags

# Setting values 'sub_lang1..3' (enum index) -> language key.
LANGUAGES = ('pt-pt', 'pt-br', 'en', 'es', 'fr', '')
DEFAULT_ORDER = (0, 1, 2)
YOUTUBE = 'plugin://plugin.video.youtube/'
STEP = 0.1                 # seconds Kodi moves the offset per press of its offset buttons
PRESS_PAUSE = 0.05         # seconds between presses
ON_LIMIT = 3.0             # longest wait, in seconds, for Kodi to report the subtitles as on
ON_POLL = 0.1              # seconds between looks while waiting
# Going back after a track change by hand (seconds). Only up to this Kodi version: later ones do it themselves.
RESEEK_MAX_KODI = 21
RESEEK_BACK = 1.0          # how far back
RESEEK_POLL = 0.3          # between looks at the current track
RESEEK_SETTLE = 0.5        # the track must stay the same this long (someone stepping through the tracks)
RESEEK_GRACE = 5.0         # at the start of a video, changes are Kodi's or the add-on's own
START_POLL = 0.2           # at the start of a video: between looks at the playing time
START_STEP = 1.0           # the time must move on, but by no more than this between two looks, to be trusted
START_LIMIT = 5.0          # longest wait for that
EXTERNAL = 21602           # Kodi's text "(External)", in the name of subtitles that come from a file of their own
CODES = {'en': ('eng', 'en', 'english'), 'es': ('spa', 'es', 'spanish', 'español'),
         'fr': ('fre', 'fra', 'fr', 'french', 'français')}
_BRAZIL = re.compile(r'(\bpob\b|\bpt[-_ ]?br\b|\bbra[sz]il|\bbrasileiro)')
_PORTUGUESE = re.compile(r'(\bpor\b|\bpt\b|portugu)')
_PORTUGAL = re.compile(r'(\bpt[-_ ]?pt\b|\bportugal\b|\beurope)')      # says Portugal, not just "Portuguese"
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


def is_external(stream):
    external = xbmc.getLocalizedString(EXTERNAL)
    return bool(external) and external in (stream.get('name') or '')


def region_unknown(stream):
    """A Portuguese track that does not say whether it is from Portugal or Brazil."""
    text = ('%s %s' % (stream.get('language') or '', stream.get('name') or '')).lower()
    return language_of(stream) == 'pt-pt' and not _PORTUGAL.search(text)


def needs_regions(streams):
    """True when two or more tracks look like Portugal and at least one of them does not say so."""
    alike = [s for s in streams if not s.get('isforced') and language_of(s) == 'pt-pt']
    return len(alike) > 1 and any(region_unknown(s) and not is_external(s) for s in alike)


def with_regions(streams, regions):
    """The streams, with the region from the file on the Portuguese tracks that do not say theirs. `regions` has one
    entry per subtitle track of the file, in order. Returns None when the two lists do not match."""
    inside = [s for s in streams if not is_external(s)]
    if len(inside) != len(regions):
        return None
    result = {id(s): s for s in streams}
    for stream, region in zip(inside, regions):
        portuguese = region.lower().split('-')[0] in ('pt', 'por')
        if region and portuguese != (language_of(stream) in ('pt-pt', 'pt-br')):
            return None
        if region and region_unknown(stream):
            result[id(stream)] = dict(stream, language=region)
    return [result[id(s)] for s in streams]


def read_regions(playing):
    """The region of each subtitle track of the file being played (raises mkvtags.MkvError)."""
    f = xbmcvfs.File(playing)
    try:
        def read(pos, count):
            if f.seek(pos, 0) != pos:
                raise mkvtags.MkvError('could not move to byte %d' % pos)
            return f.readBytes(count)
        return mkvtags.subtitle_regions(read)
    finally:
        f.close()


def tell_apart(streams, playing):
    """(streams, note for the log): the region of the Portuguese tracks read from the file when their names do not
    tell. If that fails, the streams as they are."""
    if not playing or not needs_regions(streams):
        return streams, ''
    start = time.monotonic()
    try:
        found = with_regions(streams, read_regions(playing))
        note = 'regions read from the file' if found else 'regions in the file do not match the tracks'
    except Exception as e:      # any failure: choose by the names alone
        found, note = None, 'regions not read (%s)' % (e if isinstance(e, mkvtags.MkvError) else type(e).__name__)
    return found or streams, '%s in %.2f s' % (note, time.monotonic() - start)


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


def is_youtube():
    """True while a YouTube video plays, such as a trailer. getPlayingFile() gives the address of the stream; the item
    keeps the one that was asked for."""
    try:
        return xbmc.Player().getPlayingItem().getPath().lower().startswith(YOUTUBE)
    except RuntimeError:       # Kodi raises it when nothing is playing
        return False


def handle(seeks=None):
    """At the start of a video: choose the track, then the offset, then go back a little if the track was set here.
    `seeks()` counts the jumps so far (None: never go back, for Kodi versions that do not need it). Returns what was
    done (for the log)."""
    on, order, delay = settings()
    pid = _video_player()
    if pid is None:
        return 'not a video'
    if is_youtube():
        return 'YouTube video: left alone'
    playing = _playing_file()
    done, picked, jumps = [], None, seeks() if seeks else 0
    if on:
        text, picked = pick_track(pid, order, playing)
        done.append(text)
    if delay:
        done.append(apply_delay(pid, delay, playing))
    if picked and seeks:
        done.append(show_from_start(pid, picked, playing, seeks, jumps))
    return '; '.join(d for d in done if d) or 'nothing to do'


def pick_track(pid, order, playing=''):
    """Returns (what was done, for the log; the track that was set, or None when nothing was changed)."""
    pref = (kodi.rpc('Settings.GetSettingValue', {'setting': 'locale.subtitlelanguage'}) or {}).get('value', '')
    if str(pref).lower() in KODI_NO_SUBTITLES:
        return "Kodi's subtitle language is %s: track left alone" % pref, None
    props = kodi.rpc('Player.GetProperties', {'playerid': pid, 'properties': [
        'subtitles', 'currentsubtitle', 'subtitleenabled', 'currentaudiostream']}) or {}
    audio = props.get('currentaudiostream') or {}
    if _PT_AUDIO.search(('%s %s' % (audio.get('language') or '', audio.get('name') or '')).lower()):
        return 'audio in Portuguese: track left alone', None
    streams = props.get('subtitles') or []
    streams, note = tell_apart(streams, playing)
    if note:
        kodi.log('Subtitles: %s' % note)
        if _playing_file() != playing:
            return 'video stopped or changed: track left alone', None
    index = choose(streams, order)
    if index is None:
        return 'none of the preferred languages among %d tracks' % len(streams), None
    current = (props.get('currentsubtitle') or {}).get('index')
    if index == current and props.get('subtitleenabled'):
        return 'track %s already in use' % index, None
    kodi.rpc('Player.SetSubtitle', {'playerid': pid, 'subtitle': index, 'enable': True})
    picked = [s for s in streams if s.get('index') == index][0]
    return 'track %s chosen (%s, %s)' % (index, picked.get('language'), picked.get('name')), picked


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


def show_from_start(pid, stream, playing, seeks, jumps):
    """After the add-on set the track at the start of a video: go back a little, because what Kodi had already read
    has no subtitles. It waits until the playing time moves on steadily: a time read too early could be 0 on a video
    being resumed, and going back from there would lose the place. Returns what was done (for the log)."""
    if is_external(stream):
        return 'subtitles from their own file: nothing to read again'
    player = xbmc.Player()
    start = time.monotonic()
    last = None                    # the playing time at the last look
    while True:
        if _playing_file() != playing:
            return 'video stopped or changed: did not go back'
        if seeks() != jumps:
            return 'already jumped in the video: no need to go back'
        props = kodi.rpc('Player.GetProperties', {'playerid': pid, 'properties': ['speed', 'canseek', 'live']}) or {}
        try:
            now = player.getTime()
        except RuntimeError:       # the video has just ended
            return 'video stopped or changed: did not go back'
        ready = props.get('speed') == 1 and props.get('canseek') and not props.get('live')
        if ready and last is not None and 0 < now - last <= START_STEP:
            player.seekTime(max(0.0, now - RESEEK_BACK))
            return 'went back %.0f s from %.1f s to show the first ones' % (RESEEK_BACK, now)
        if time.monotonic() - start >= START_LIMIT:
            return 'paused, or cannot go back: the first subtitles may be missing'
        last = now
        time.sleep(START_POLL)


def _go_back(stream, props):
    """Go back a little so Kodi reads the new track's subtitles. Returns what was done (for the log)."""
    what = 'track changed to %s (%s)' % (stream.get('index'), stream.get('language'))
    if is_external(stream):
        return '%s, from its own file: nothing to read again' % what
    if props.get('live') or not props.get('canseek'):
        return '%s: this video cannot go back' % what
    player = xbmc.Player()
    player.seekTime(max(0.0, player.getTime() - RESEEK_BACK))
    return '%s: went back %.0f s to show it at once' % (what, RESEEK_BACK)


def follow_changes(pid, playing, is_current, seeks):
    """Until the video ends, go back a little after each change of track by hand. Kodi 21 has no callback for such a
    change, so this looks at the track a few times a second. `is_current()` is False once another video started;
    `seeks()` counts the jumps so far: someone who already went back does not need another one."""
    monitor = xbmc.Monitor()
    start = time.monotonic()
    last = changed = None          # the last track in use; when it changed, while there is something to do
    jumps = 0
    while is_current() and _playing_file() == playing:
        try:
            props = kodi.rpc('Player.GetProperties', {'playerid': pid, 'properties': [
                'currentsubtitle', 'subtitleenabled', 'speed', 'canseek', 'live']}) or {}
        except kodi.RpcError:      # the video has just ended
            return
        now = time.monotonic()
        stream = props.get('currentsubtitle') or {}
        index = stream.get('index')
        if now - start < RESEEK_GRACE:
            last = index
        elif not props.get('subtitleenabled'):
            changed = None
        elif index != last:
            last, changed, jumps = index, now, seeks()
        if changed is not None and seeks() != jumps:
            changed = None
        if changed is not None and now - changed >= RESEEK_SETTLE and props.get('speed') == 1:
            changed = None
            kodi.log('Subtitles: %s' % _go_back(stream, props))
        if monitor.waitForAbort(RESEEK_POLL):
            return


def _run(is_current, seeks):
    needs_help = False             # Kodi does not read the new track's subtitles again by itself
    try:
        needs_help = 0 < kodi.kodi_version()[1] <= RESEEK_MAX_KODI
        kodi.log('Subtitles: %s' % handle(seeks if needs_help else None))
    except Exception as e:      # never break playback
        kodi.log('Subtitles: could not apply the preferences: %r' % e, xbmc.LOGWARNING)
    try:
        pid, playing = _video_player(), _playing_file()
        if pid is not None and playing and needs_help and not is_youtube():
            follow_changes(pid, playing, is_current, seeks)
    except Exception as e:
        kodi.log('Subtitles: stopped following track changes: %r' % e, xbmc.LOGWARNING)


def make_watcher():
    """An xbmc.Player that applies the preferences when a video starts (kept alive by the service)."""
    class Watcher(xbmc.Player):
        video = 0          # counts the videos started, so the thread of an earlier one ends
        jumps = 0          # counts the jumps in the video (by hand or by the add-on)

        def onPlayBackSeek(self, time, seekOffset):
            self.jumps += 1

        def onAVStarted(self):
            self.video += 1
            mine = self.video
            t = threading.Thread(target=_run, name='ksl-subtitles',
                                 args=(lambda: self.video == mine, lambda: self.jumps))
            t.daemon = True
            t.start()
    return Watcher()
