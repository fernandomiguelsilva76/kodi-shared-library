# -*- coding: utf-8 -*-
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'resources', 'lib'))

from sharedlib import actions  # noqa: E402

if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == 'netcheck':
        actions.network_check()     # Settings > General > Check now (automatic video buffer)
    else:
        actions.menu()
