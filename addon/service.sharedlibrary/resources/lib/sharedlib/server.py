# -*- coding: utf-8 -*-
"""Everything that talks to the shared MariaDB server (no Kodi imports)."""
import re

from .mysql import Connection, MySQLError, quote_ident
from .xmlfiles import normalize_path

GUARD_VERSION = 'ksl-guard-v1'

# table -> (primary key column, SQL expression describing the deleted row)
GUARDED_TABLES = {
    'movie': ('idMovie', 'OLD.c00'),
    'tvshow': ('idShow', 'OLD.c00'),
    'episode': ('idEpisode', "CONCAT_WS(' ', OLD.c00, CONCAT('S', OLD.c12, 'E', OLD.c13))"),
    'musicvideo': ('idMVideo', 'OLD.c00'),
    'files': ('idFile', 'OLD.strFilename'),
}


def connect(cfg, database=None, timeout=8.0):
    return Connection(cfg['host'], int(cfg.get('port') or 3306), cfg['user'], cfg['password'],
                      database=database, timeout=timeout)


def test_connection(cfg):
    """Returns (ok, message)."""
    try:
        with connect(cfg) as c:
            c.query('SELECT 1')
            has_guard = c.scalar("SELECT COUNT(*) FROM information_schema.ROUTINES "
                                 "WHERE ROUTINE_SCHEMA='kodi_shared' AND ROUTINE_NAME='guard_check'")
            if not has_guard or int(has_guard) == 0:
                return False, ('The server answers, but the safeguard schema (kodi_shared) is missing. '
                               'Run the setup on the PC.')
            return True, 'MariaDB %s' % c.server_version
    except MySQLError as e:
        return False, 'Server error: %s' % e.msg
    except Exception as e:
        return False, 'Cannot reach %s:%s (%s)' % (cfg.get('host'), cfg.get('port'), e)


def video_db_name(conn, kodi_major, known_versions):
    """Name of the MyVideos database this Kodi version uses (None if it doesn't exist yet)."""
    # On Windows MariaDB stores database names in lower case (lower_case_table_names=1), so Kodi's
    # 'MyVideos131' shows up as 'myvideos131'. Match without case and return the real name.
    rows = conn.query("SHOW DATABASES LIKE 'MyVideos%%'", ())
    found = {}
    for r in rows:
        name = list(r.values())[0]
        m = re.match(r'^myvideos(\d+)$', name, re.IGNORECASE)
        if m:
            found[int(m.group(1))] = name
    if not found:
        return None
    wanted = known_versions.get(kodi_major)
    if wanted is not None:
        return found.get(wanted)
    return found[max(found)]


# -- client registry / versions ---------------------------------------------
def heartbeat(conn, device_id, name, ip, version, major, db_name, addon_version):
    conn.query(
        "INSERT INTO kodi_shared.clients (device_id, name, ip, kodi_version, kodi_major, db_name, "
        "addon_version, first_seen, last_seen) VALUES (%s,%s,%s,%s,%s,%s,%s,NOW(),NOW()) "
        "ON DUPLICATE KEY UPDATE name=VALUES(name), ip=VALUES(ip), kodi_version=VALUES(kodi_version), "
        "kodi_major=VALUES(kodi_major), db_name=VALUES(db_name), addon_version=VALUES(addon_version), "
        "last_seen=NOW()",
        (device_id, name, ip, version, major, db_name, addon_version))


def other_clients(conn, device_id, days=60):
    return conn.query(
        "SELECT name, ip, kodi_version, kodi_major, db_name, last_seen FROM kodi_shared.clients "
        "WHERE device_id <> %s AND last_seen > NOW() - INTERVAL %s DAY ORDER BY last_seen DESC",
        (device_id, days))


def version_problems(my_version, my_major, others):
    """Returns (blocking list, info list) of human readable messages."""
    blocking, info = [], []
    for o in others:
        try:
            o_major = int(o.get('kodi_major') or 0)
        except ValueError:
            o_major = 0
        if o_major and o_major != my_major:
            if o_major > my_major:
                blocking.append('"%s" runs Kodi %s and this TV runs %s. Update this TV.'
                                % (o['name'], o['kodi_version'], my_version))
            else:
                blocking.append('"%s" still runs Kodi %s and this TV already runs %s. Update that TV.'
                                % (o['name'], o['kodi_version'], my_version))
        elif o.get('kodi_version') and o['kodi_version'] != my_version:
            info.append('"%s" runs Kodi %s (this TV: %s). The library is not affected, but keep them equal.'
                        % (o['name'], o['kodi_version'], my_version))
    return blocking, info


# -- canonical sources ------------------------------------------------------
def canonical_sources(conn):
    return conn.query("SELECT path, name FROM kodi_shared.sources ORDER BY name")


def publish_sources(conn, sources, by):
    for s in sources:
        conn.query("INSERT IGNORE INTO kodi_shared.sources (path, name, added_by, added_at) "
                   "VALUES (%s,%s,%s,NOW())", (s['path'], s.get('name') or '', by))


def compare_sources(mine, canonical):
    """Returns (missing here, extra here) as lists of source dicts."""
    mine_n = {normalize_path(s['path']): s for s in mine}
    canon_n = {normalize_path(s['path']): s for s in canonical}
    missing = [canon_n[k] for k in canon_n if k not in mine_n]
    extra = [mine_n[k] for k in mine_n if k not in canon_n]
    return missing, extra


# -- mass delete guard ------------------------------------------------------
def ensure_guard(conn, db_name):
    """Creates/refreshes the BEFORE DELETE triggers on the video database. Returns list of tables guarded."""
    db_q = quote_ident(db_name)
    tables = {list(r.values())[0] for r in conn.query('SHOW TABLES FROM %s' % db_q)}
    existing = {r['TRIGGER_NAME']: r['ACTION_STATEMENT'] for r in conn.query(
        "SELECT TRIGGER_NAME, ACTION_STATEMENT FROM information_schema.TRIGGERS "
        "WHERE TRIGGER_SCHEMA = %s AND TRIGGER_NAME LIKE 'ksl\\_guard\\_%%'", (db_name,))}
    guarded = []
    for tbl, (pk, info) in sorted(GUARDED_TABLES.items()):
        if tbl not in tables:
            continue
        trig = 'ksl_guard_%s' % tbl
        body = ("CALL kodi_shared.guard_check('%s', '%s', OLD.%s, CONCAT_WS(' | ', '%s', %s))"
                % (db_name, tbl, pk, GUARD_VERSION, info))
        if trig in existing and GUARD_VERSION in (existing[trig] or ''):
            guarded.append(tbl)
            continue
        if trig in existing:
            conn.query('DROP TRIGGER %s.%s' % (db_q, quote_ident(trig)))
        conn.query('CREATE TRIGGER %s.%s BEFORE DELETE ON %s.%s FOR EACH ROW %s'
                   % (db_q, quote_ident(trig), db_q, quote_ident(tbl), body))
        guarded.append(tbl)
    return guarded


def guard_status(conn):
    cfg = conn.query("SELECT tbl, max_deletes, window_min FROM kodi_shared.guard_config ORDER BY tbl")
    ov = conn.query("SELECT allow_until, set_by, (allow_until > NOW()) AS active "
                    "FROM kodi_shared.guard_override WHERE id = 1")
    return cfg, (ov[0] if ov else {})


def allow_mass_delete(conn, minutes, by):
    conn.query('CALL kodi_shared.allow_mass_delete(%s, %s)', (int(minutes), by))


def blocked_events_since(conn, last_id):
    return conn.query(
        "SELECT id, ts, tbl, info, client_host FROM kodi_shared.delete_log "
        "WHERE blocked = 1 AND id > %s ORDER BY id", (int(last_id),))


def last_block_id(conn):
    v = conn.scalar("SELECT IFNULL(MAX(id), 0) FROM kodi_shared.delete_log WHERE blocked = 1")
    return int(v or 0)


def recent_deletes(conn, limit=15):
    return conn.query(
        "SELECT ts, tbl, info, client_host, blocked FROM kodi_shared.delete_log "
        "WHERE tbl IN ('movie','tvshow','episode','musicvideo') ORDER BY id DESC LIMIT %s", (int(limit),))


# -- seeding source content settings ----------------------------------------
def seed_paths(conn, db_name, seeds):
    """Copies 'Set content' (scraper) settings of sources into the shared DB, only where missing.
    Returns number of paths inserted."""
    db_q = quote_ident(db_name)
    cols = {r['Field'] for r in conn.query('SHOW COLUMNS FROM %s.`path`' % db_q)}
    existing = {r['strPath'] for r in conn.query(
        "SELECT strPath FROM %s.`path` WHERE strContent IS NOT NULL AND strContent <> ''" % db_q)}
    inserted = 0
    for seed in seeds:
        path = seed.get('strPath')
        if not path or path in existing:
            continue
        row = conn.query('SELECT idPath FROM %s.`path` WHERE strPath = %%s' % db_q, (path,))
        use = [c for c in sorted(seed) if c in cols and c not in ('idPath', 'idParentPath', 'strHash')]
        if row:
            sets = ', '.join('%s = %%s' % quote_ident(c) for c in use if c != 'strPath')
            vals = [seed[c] for c in use if c != 'strPath'] + [row[0]['idPath']]
            conn.query('UPDATE %s.`path` SET %s WHERE idPath = %%s' % (db_q, sets), vals)
        else:
            conn.query('INSERT INTO %s.`path` (%s) VALUES (%s)'
                       % (db_q, ', '.join(quote_ident(c) for c in use), ', '.join(['%s'] * len(use))),
                       [seed[c] for c in use])
        inserted += 1
    return inserted


# -- coordinated library tasks (scan / clean) ---------------------------------
# Whichever TV is on runs a task, never two at once. Taking the lease and checking that the
# task is due happen in one atomic UPDATE, so two TVs can never both win.
TASK_LEASE_MINUTES = 30


def tasks_available(conn):
    return bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'tasks'", ()))


def try_acquire(conn, task, owner, by, min_age_minutes, lease_minutes=TASK_LEASE_MINUTES):
    """True when this TV now owns the task: nobody holds a live lease and the last run finished
    more than min_age_minutes ago."""
    conn.query(
        "UPDATE kodi_shared.tasks SET lease_owner = %s, lease_until = NOW() + INTERVAL %s MINUTE, "
        "last_started = NOW(), last_by = %s "
        "WHERE task = %s AND (lease_until IS NULL OR lease_until < NOW()) "
        "AND (last_finished IS NULL OR last_finished < NOW() - INTERVAL %s MINUTE)",
        (owner, int(lease_minutes), by, task, int(min_age_minutes)))
    return conn.affected_rows == 1


def renew(conn, task, owner, lease_minutes=TASK_LEASE_MINUTES):
    conn.query("UPDATE kodi_shared.tasks SET lease_until = NOW() + INTERVAL %s MINUTE "
               "WHERE task = %s AND lease_owner = %s", (int(lease_minutes), task, owner))
    return conn.affected_rows == 1


def finish(conn, task, owner, result):
    conn.query("UPDATE kodi_shared.tasks SET last_finished = NOW(), lease_owner = NULL, lease_until = NULL, "
               "last_result = %s WHERE task = %s AND lease_owner = %s", (result[:255], task, owner))


def record_external(conn, task, by, result):
    """A scan/clean started by someone else (by hand, Radarr/Sonarr, another add-on) also counts."""
    conn.query("UPDATE kodi_shared.tasks SET last_started = IFNULL(last_started, NOW()), last_finished = NOW(), "
               "last_by = %s, last_result = %s WHERE task = %s AND (lease_until IS NULL OR lease_until < NOW())",
               (by, result[:255], task))


def lease_active(conn, task):
    v = conn.scalar("SELECT COUNT(*) FROM kodi_shared.tasks WHERE task = %s AND lease_until > NOW()", (task,))
    return bool(v and int(v))


def task_status(conn):
    return conn.query("SELECT task, last_finished, last_by, last_result, (lease_until > NOW()) AS running "
                      "FROM kodi_shared.tasks ORDER BY task")


# -- dashboard ------------------------------------------------------------------
ONLINE_MINUTES = 12   # a TV whose service checked in within this time counts as "on"


def all_clients(conn, days=60):
    """Every registered TV, with minutes since it last checked in (server clock, no TV clock skew)."""
    return conn.query(
        "SELECT device_id, name, ip, kodi_version, kodi_major, db_name, addon_version, last_seen, "
        "TIMESTAMPDIFF(MINUTE, last_seen, NOW()) AS mins FROM kodi_shared.clients "
        "WHERE last_seen > NOW() - INTERVAL %s DAY ORDER BY name", (days,))


def library_totals(conn, db_name):
    db_q = quote_ident(db_name)
    row = conn.query('SELECT (SELECT COUNT(*) FROM %s.movie) AS movies, (SELECT COUNT(*) FROM %s.tvshow) AS tvshows, '
                     '(SELECT COUNT(*) FROM %s.episode) AS episodes' % (db_q, db_q, db_q))
    return {k: int(v or 0) for k, v in row[0].items()} if row else {'movies': 0, 'tvshows': 0, 'episodes': 0}


def blocked_count(conn, days=30):
    v = conn.scalar("SELECT COUNT(*) FROM kodi_shared.delete_log WHERE blocked = 1 AND ts > NOW() - INTERVAL %s DAY",
                    (days,))
    return int(v or 0)


def task_status_ago(conn):
    return conn.query("SELECT task, last_by, last_result, (lease_until > NOW()) AS running, "
                      "TIMESTAMPDIFF(MINUTE, last_finished, NOW()) AS mins_ago FROM kodi_shared.tasks ORDER BY task DESC")


def ago(minutes):
    if minutes is None or minutes == '':
        return 'never'
    m = int(minutes)
    if m < 2:
        return 'just now'
    if m < 60:
        return '%d min ago' % m
    if m < 48 * 60:
        return '%d h ago' % (m // 60)
    return '%d days ago' % (m // 1440)


# -- backups (managed from the TVs, carried out by the PC agent) ---------------------
BACKUP_KEEP_CHOICES = [7, 14, 30, 60, 90]


def backups_available(conn):
    return bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'backup_requests'", ()))


def backup_overview(conn):
    settings = {r['k']: r['v'] for r in conn.query("SELECT k, v FROM kodi_shared.backup_settings")}
    meta = {r['k']: r for r in conn.query(
        "SELECT k, v, TIMESTAMPDIFF(MINUTE, CAST(v AS DATETIME), NOW()) AS mins FROM kodi_shared.meta "
        "WHERE k IN ('agent_seen', 'last_backup_at', 'last_backup_result')")}
    copies = conn.query("SELECT name, created, size_bytes, reason, TIMESTAMPDIFF(MINUTE, created, NOW()) AS mins "
                        "FROM kodi_shared.backups ORDER BY created DESC")
    requests = conn.query(
        "SELECT id, action, target, requested_by, status, result, TIMESTAMPDIFF(MINUTE, requested_at, NOW()) AS mins "
        "FROM kodi_shared.backup_requests WHERE status IN ('pending', 'running') "
        "OR done_at > NOW() - INTERVAL 1 DAY ORDER BY id DESC LIMIT 8")
    return settings, meta, copies, requests


def request_backup(conn, by):
    conn.query("INSERT INTO kodi_shared.backup_requests (action, requested_by, requested_at) VALUES ('backup', %s, NOW())",
               (by,))


def request_delete(conn, name, by):
    conn.query("INSERT INTO kodi_shared.backup_requests (action, target, requested_by, requested_at) "
               "VALUES ('delete', %s, %s, NOW())", (name, by))


def set_backup_setting(conn, key, value):
    valid = {'enabled': lambda v: v in ('0', '1'),
             'time': lambda v: bool(re.match(r'^([01]\d|2[0-3]):[0-5]\d$', v)),
             'keep': lambda v: v.isdigit() and 1 <= int(v) <= 365}
    if key not in valid or not valid[key](value):
        raise ValueError('Invalid backup setting %s=%s' % (key, value))
    conn.query("UPDATE kodi_shared.backup_settings SET v = %s WHERE k = %s", (value, key))


def human_size(n):
    n = float(n or 0)
    for unit in ('B', 'KB', 'MB', 'GB'):
        if n < 1024 or unit == 'GB':
            return ('%d %s' % (n, unit)) if unit == 'B' else ('%.1f %s' % (n, unit))
        n /= 1024.0
