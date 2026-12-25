# -*- coding: utf-8 -*-
"""Context menu of a movie or TV show in Kodi's library: Watch trailer."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'resources', 'lib'))

from sharedlib import actions  # noqa: E402

if __name__ == '__main__':
    actions.context_watch_trailer()
