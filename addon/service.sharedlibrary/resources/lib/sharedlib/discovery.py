# -*- coding: utf-8 -*-
"""Finds the kodi-shared-library.json file the PC installer puts in the NFS share."""
import json

import xbmcvfs

from . import kodi, xmlfiles

MARKER = 'kodi-shared-library.json'
SOURCES_XML = 'special://profile/sources.xml'


def split_url(path):
    """nfs://host/a/b/ -> ('nfs', 'host', 'a/b')"""
    if '://' not in path:
        return '', '', path
    scheme, rest = path.split('://', 1)
    host, _, tail = rest.partition('/')
    return scheme, host, tail.strip('/')


def candidate_dirs(sources, depth=3):
    """Each source folder and up to `depth` parent folders on the same server."""
    seen = []
    for s in sources:
        scheme, host, tail = split_url(s['path'])
        if not scheme or scheme in ('multipath', 'special', 'plugin'):
            continue
        parts = tail.split('/') if tail else []
        for i in range(len(parts), max(len(parts) - depth, 0) - 1, -1):
            d = ('%s://%s/%s' % (scheme, host, '/'.join(parts[:i]))).rstrip('/') + '/'
            if d not in seen:
                seen.append(d)
    return seen


def read_marker(path):
    f = xbmcvfs.File(path)
    try:
        return json.loads(f.read())
    finally:
        f.close()


def find_config():
    """Returns (config dict, marker path) or (None, None).
    config['hosts'] lists host candidates: the NFS server first (same PC), then the IP the PC wrote."""
    sources = xmlfiles.read_video_sources(kodi.translate(SOURCES_XML))
    for d in candidate_dirs(sources):
        marker = d + MARKER
        try:
            if not xbmcvfs.exists(marker):
                continue
            cfg = read_marker(marker)
        except Exception as e:
            kodi.log('Could not read %s: %s' % (marker, e))
            continue
        if not cfg.get('password'):
            continue
        _, share_host, _ = split_url(d)
        hosts = []
        for h in (share_host, cfg.get('host')):
            if h and h not in hosts:
                hosts.append(h)
        cfg['hosts'] = hosts
        return cfg, marker
    return None, None


def marker_reachable(marker_path):
    """True/False, or None when we don't know the marker path."""
    if not marker_path:
        return None
    try:
        return bool(xbmcvfs.exists(marker_path))
    except Exception:
        return False
