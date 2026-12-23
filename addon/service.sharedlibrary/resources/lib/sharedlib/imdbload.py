# -*- coding: utf-8 -*-
"""Loads IMDb's newest ratings in the background while the library updates (1.5.90).

Kodi's movie scraper (metadata.themoviedb.org.python 4) reads the IMDb ratings from script.module.imdbratings, which keeps
a copy of IMDb's whole ratings file on the TV. When IMDb has a newer file (every day), the first new movie loads it again
and the library update waits: 89 s of a 108 s update on a TV. That module lets one add-on load at a time, and a scraper
that finds it busy waits 5 s at most and answers from the copy the TV already has. So the add-on starts the load itself."""
import threading

import xbmc

from . import kodi

_thread = None


def start():
    """Starts the load, unless one is running. Returns its thread, or None. Never waits, and never raises."""
    global _thread
    if _thread is not None and _thread.is_alive():
        return None
    try:
        t = threading.Thread(target=load, name='ksl-imdb-ratings')
        t.daemon = True
        t.start()
    except Exception as e:
        kodi.log('IMDb ratings not loaded in the background: %r' % e, xbmc.LOGWARNING)
        return None
    _thread = t
    return t


def load():
    """Loads the ratings when IMDb has newer ones. True when it did."""
    try:
        import imdbratings      # optional dependency: only there when a scraper installed it
    except ImportError:
        return False
    try:
        if not imdbratings.dataset_date():
            return False        # no copy yet: the scraper has to wait for the first one, or movies get no IMDb rating
        # A video needs the TV's processor: the load stops and the copy it had stays.
        loaded = imdbratings.refresh(abort=kodi.is_playing)
        if loaded:
            kodi.log('IMDb ratings loaded in the background')
        return loaded
    except Exception as e:
        kodi.log('IMDb ratings not loaded in the background: %r' % e, xbmc.LOGWARNING)
        return False
