#!/usr/bin/env python3
"""Builds the Kodi add-on zips and the Kodi repository site into dist/site/.

dist/site/
  index.html                                   <- page Kodi can browse ("Add source" in File manager)
  repository.kodisharedlibrary-X.Y.Z.zip       <- install this zip once per TV
  repo/addons.xml, repo/addons.xml.md5
  repo/<addon id>/<addon id>-<version>.zip
"""
import hashlib
import html
import os
import shutil
import sys
import xml.etree.ElementTree as ET
import zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
ADDONS = os.path.join(ROOT, 'addon')
SITE = os.path.join(ROOT, 'dist', 'site')
REPO = os.path.join(SITE, 'repo')
REPOSITORY_ID = 'repository.kodisharedlibrary'
SKIP_DIRS = {'__pycache__', '.git'}
SKIP_EXT = {'.pyc', '.pyo'}


def addon_info(folder):
    root = ET.parse(os.path.join(folder, 'addon.xml')).getroot()
    return root.get('id'), root.get('version')


def zip_addon(folder, addon_id, version):
    out_dir = os.path.join(REPO, addon_id)
    os.makedirs(out_dir, exist_ok=True)
    out = os.path.join(out_dir, '%s-%s.zip' % (addon_id, version))
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
        for base, dirs, files in os.walk(folder):
            dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
            for name in sorted(files):
                if os.path.splitext(name)[1] in SKIP_EXT:
                    continue
                full = os.path.join(base, name)
                rel = os.path.relpath(full, folder).replace(os.sep, '/')
                z.write(full, '%s/%s' % (addon_id, rel))  # forward slashes: Kodi on Android needs them
    shutil.copy2(os.path.join(folder, 'addon.xml'), os.path.join(out_dir, 'addon.xml'))
    # Kodi shows icons of not-yet-installed add-ons from <datadir>/<id>/<asset path>.
    meta = ET.parse(os.path.join(folder, 'addon.xml')).getroot().find(
        "extension[@point='xbmc.addon.metadata']/assets")
    for asset in (meta if meta is not None else []):
        if asset.text:
            src = os.path.join(folder, asset.text.strip())
            dst = os.path.join(out_dir, asset.text.strip())
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
    return out


def main():
    if os.path.isdir(SITE):
        shutil.rmtree(SITE)
    os.makedirs(REPO)
    parts, built = [], {}
    for name in sorted(os.listdir(ADDONS)):
        folder = os.path.join(ADDONS, name)
        if not os.path.isfile(os.path.join(folder, 'addon.xml')):
            continue
        addon_id, version = addon_info(folder)
        if addon_id != name:
            sys.exit('Folder %s does not match add-on id %s' % (name, addon_id))
        built[addon_id] = zip_addon(folder, addon_id, version)
        with open(os.path.join(folder, 'addon.xml'), encoding='utf-8') as f:
            text = f.read()
        if text.startswith('<?xml'):
            text = text.split('?>', 1)[1]
        parts.append(text.strip())
        print('built %s %s' % (addon_id, version))

    addons_xml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n<addons>\n%s\n</addons>\n' % '\n'.join(parts)
    with open(os.path.join(REPO, 'addons.xml'), 'w', encoding='utf-8', newline='\n') as f:
        f.write(addons_xml)
    with open(os.path.join(REPO, 'addons.xml.md5'), 'w', encoding='ascii', newline='\n') as f:
        f.write(hashlib.md5(addons_xml.encode('utf-8')).hexdigest())

    repo_zip = built[REPOSITORY_ID]
    shutil.copy2(repo_zip, SITE)
    zip_name = os.path.basename(repo_zip)
    page = ('<!DOCTYPE html>\n<html><head><meta charset="utf-8"><title>Kodi Shared Library</title></head>\n'
            '<body>\n<h1>Kodi Shared Library</h1>\n'
            '<p>In Kodi: Add-ons &gt; Install from zip file &gt; this source &gt; pick the zip below.</p>\n'
            '<a href="%s">%s</a>\n</body></html>\n') % (html.escape(zip_name), html.escape(zip_name))
    with open(os.path.join(SITE, 'index.html'), 'w', encoding='utf-8', newline='\n') as f:
        f.write(page)
    with open(os.path.join(SITE, '.nojekyll'), 'w') as f:
        f.write('')
    print('site ready in %s' % SITE)


if __name__ == '__main__':
    main()
