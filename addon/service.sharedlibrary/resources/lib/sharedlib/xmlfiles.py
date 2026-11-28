# -*- coding: utf-8 -*-
"""Safe editing of advancedsettings.xml and sources.xml (no Kodi imports, so it can be tested).

Rules: never overwrite a file we cannot parse, always keep a timestamped backup,
write to a temp file, re-parse it, then swap atomically.
"""
import os
import shutil
import time
import xml.etree.ElementTree as ET


class XmlFileError(Exception):
    pass


def _load(path, root_tag):
    if not os.path.exists(path):
        return ET.Element(root_tag), False
    try:
        tree = ET.parse(path)
    except ET.ParseError as e:
        raise XmlFileError('%s has errors (%s). It was not changed; fix or delete it first.'
                           % (os.path.basename(path), e))
    root = tree.getroot()
    if root.tag != root_tag:
        raise XmlFileError('%s does not start with <%s>. It was not changed.'
                           % (os.path.basename(path), root_tag))
    return root, True


def _backup(path):
    """Copies the file's contents only. Android app storage refuses chmod/utime, so shutil.copy2
    (which also copies times and permissions) fails there with PermissionError."""
    if not os.path.exists(path):
        return None
    dst = '%s.bak-%s' % (path, time.strftime('%Y%m%d-%H%M%S'))
    try:
        shutil.copyfile(path, dst)
    except OSError as e:
        raise XmlFileError('Could not back up %s (%s). It was not changed.' % (os.path.basename(path), e))
    return dst


def _save(path, root):
    if hasattr(ET, 'indent'):
        ET.indent(root, space='    ')
    data = ET.tostring(root, encoding='unicode')
    tmp = path + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as f:
        f.write('<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>\n')
        f.write(data)
        f.write('\n')
    ET.parse(tmp)  # must be valid before replacing the real file
    os.replace(tmp, path)


def _set_child(parent, tag, text):
    el = parent.find(tag)
    if el is None:
        el = ET.SubElement(parent, tag)
    el.text = text
    return el


# -- advancedsettings.xml ---------------------------------------------------
def read_videodatabase(path):
    """Returns the <videodatabase> settings as a dict, or None when not using MySQL."""
    root, exists = _load(path, 'advancedsettings')
    if not exists:
        return None
    vdb = root.find('videodatabase')
    if vdb is None:
        return None
    data = {child.tag: (child.text or '').strip() for child in vdb}
    if data.get('type', '').lower() != 'mysql':
        return None
    return data


def apply_videodatabase(path, host, port, user, password):
    """Points Kodi's video library at the shared MySQL server. Returns the backup path (or None)."""
    root, _ = _load(path, 'advancedsettings')
    backup = _backup(path)
    old = root.find('videodatabase')
    if old is not None:
        root.remove(old)
    vdb = ET.SubElement(root, 'videodatabase')
    _set_child(vdb, 'type', 'mysql')
    _set_child(vdb, 'host', str(host))
    _set_child(vdb, 'port', str(port))
    _set_child(vdb, 'user', str(user))
    _set_child(vdb, 'pass', str(password))

    vlib = root.find('videolibrary')
    if vlib is None:
        vlib = ET.SubElement(root, 'videolibrary')
    # Safeguard: never clean automatically after an update; cleaning only happens on purpose.
    _set_child(vlib, 'cleanonupdate', 'false')
    _set_child(vlib, 'importwatchedstate', 'true')
    _set_child(vlib, 'importresumepoint', 'true')
    _save(path, root)
    return backup


def remove_videodatabase(path):
    root, exists = _load(path, 'advancedsettings')
    if not exists:
        return None
    vdb = root.find('videodatabase')
    if vdb is None:
        return None
    backup = _backup(path)
    root.remove(vdb)
    _save(path, root)
    return backup


# -- sources.xml ------------------------------------------------------------
def normalize_path(p):
    p = (p or '').strip()
    if '://' in p:
        scheme, rest = p.split('://', 1)
        host, _, tail = rest.partition('/')
        p = '%s://%s/%s' % (scheme.lower(), host.lower(), tail)
    return p.rstrip('/')


def read_video_sources(path):
    """Returns a list of {'name', 'path'} for the <video> sources."""
    root, exists = _load(path, 'sources')
    if not exists:
        return []
    video = root.find('video')
    if video is None:
        return []
    out = []
    for src in video.findall('source'):
        name = (src.findtext('name') or '').strip()
        for p in src.findall('path'):
            if p.text and p.text.strip():
                out.append({'name': name, 'path': p.text.strip()})
    return out


def add_video_sources(path, sources):
    """Adds sources (list of {'name','path'}) that are not there yet. Never removes anything.
    Returns (number added, backup path)."""
    root, _ = _load(path, 'sources')
    video = root.find('video')
    if video is None:
        video = ET.SubElement(root, 'video')
        default = ET.SubElement(video, 'default')
        default.set('pathversion', '1')
    have = {normalize_path(s['path']) for s in read_video_sources(path)}
    names = {(s.findtext('name') or '') for s in video.findall('source')}
    todo = []
    for s in sources:
        key = normalize_path(s['path'])
        if key not in have:
            have.add(key)
            todo.append(s)
    if not todo:
        return 0, None
    backup = _backup(path)
    for s in todo:
        name = s.get('name') or s['path'].rstrip('/').rsplit('/', 1)[-1] or 'Videos'
        base, i = name, 2
        while name in names:
            name = '%s (%d)' % (base, i)
            i += 1
        names.add(name)
        el = ET.SubElement(video, 'source')
        _set_child(el, 'name', name)
        p = ET.SubElement(el, 'path')
        p.set('pathversion', '1')
        p.text = s['path'] if s['path'].endswith('/') else s['path'] + '/'
        _set_child(el, 'allowsharing', 'true')
    _save(path, root)
    return len(todo), backup
