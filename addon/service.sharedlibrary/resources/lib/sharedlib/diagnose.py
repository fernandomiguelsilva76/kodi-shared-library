# -*- coding: utf-8 -*-
"""Check of Kodi's "Select first unwatched TV show season/episode" on this TV (This TV > Check ...).

Kodi 21 (GUIWindowVideoNav::SelectFirstUnwatched) only moves the cursor in a videodb:// list of seasons or
episodes, and only looks at each item's play count: the lowest season (or season + episode) with play count 0,
leaving out "All seasons" (season < 0) and specials (season 0) unless "Include all seasons and specials" says
otherwise. This module repeats that choice (no Kodi imports, so it can be tested) and the screen in actions.py
compares it with what Kodi really selects.
"""

SELECT_NAMES = {0: 'Never', 1: 'On first entry', 2: 'Always'}
INCLUDE_NAMES = {0: 'Neither', 1: 'All seasons', 2: 'Specials', 3: 'Both'}


def include_flags(value):
    """(all seasons, specials) from videolibrary.tvshowsincludeallseasonsandspecials."""
    try:
        v = int(value)
    except (TypeError, ValueError):
        v = 0
    return v in (1, 3), v in (2, 3)


def is_episode(it):
    """A season folder also has an 'episode' value (its number of episodes): only files are episodes."""
    return it.get('filetype') != 'directory' and int(it.get('episode') or 0) > 0


def first_unwatched(items, include_all_seasons=False, include_specials=False):
    """Position (in `items`) Kodi would select, or None when nothing is unwatched (Kodi then goes to the top).

    items: dicts with 'season', 'episode' (episodes only) and 'playcount', in list order."""
    best, best_key = None, None
    for i, it in enumerate(items):
        season = int(it.get('season', -1) if it.get('season') is not None else -1)
        if (not include_all_seasons and season < 0) or (not include_specials and season == 0):
            continue
        if int(it.get('playcount') or 0) != 0:
            continue
        key = (season, int(it.get('episode') or 0) if is_episode(it) else 0)
        if best_key is None or key < best_key:
            best, best_key = i, key
    return best


def describe(it):
    season = it.get('season')
    if is_episode(it):
        what = 'S%02dE%02d' % (int(season or 0), int(it['episode']))
    else:
        what = 'Season %s' % season if season is not None and int(season) >= 0 else 'All seasons'
    resume = it.get('resume') or {}
    part = ' (stopped at %d%%)' % round(100.0 * resume['position'] / resume['total']) \
        if resume.get('position') and resume.get('total') else ''
    label = it.get('label') or ''
    name = what if not label or label == what else '%s  %s' % (what, label)
    return '%s  play count %s%s' % (name, it.get('playcount', 0), part)
