# -*- coding: utf-8 -*-
"""Everything that talks to the shared MariaDB server (no Kodi imports)."""
import re

from .mysql import Connection, MySQLError, quote_ident
from .xmlfiles import normalize_path

GUARD_VERSION = 'ksl-guard-v2'   # bumping it makes every TV re-create the triggers

# table -> (primary key column, SQL expression describing the deleted row in a way a person recognises).
# They run inside the trigger, so the row being deleted is still readable as OLD.*.
GUARDED_TABLES = {
    # "Title (2025)", or the file name when the movie has no title
    'movie': ('idMovie', "CONCAT_WS(' ', COALESCE(NULLIF(OLD.c00, ''), "
                         "(SELECT f.strFilename FROM files f WHERE f.idFile = OLD.idFile)), "
                         "CONCAT('(', NULLIF(LEFT(OLD.premiered, 4), ''), ')'))"),
    # title, or the show's folder when it has none (Kodi removes untitled placeholders while scanning)
    'tvshow': ('idShow', "COALESCE(NULLIF(OLD.c00, ''), "
                         "(SELECT CONCAT('untitled, folder ', p.strPath) FROM tvshowlinkpath l "
                         "JOIN path p ON p.idPath = l.idPath WHERE l.idShow = OLD.idShow LIMIT 1), "
                         "CONCAT('untitled TV show #', OLD.idShow))"),
    # "Show S01E08 - Episode title"
    'episode': ('idEpisode', "CONCAT(COALESCE((SELECT NULLIF(s.c00, '') FROM tvshow s WHERE s.idShow = OLD.idShow), "
                             "'unknown show'), ' S', LPAD(IFNULL(OLD.c12, '?'), 2, '0'), 'E', "
                             "LPAD(IFNULL(OLD.c13, '?'), 2, '0'), IF(IFNULL(OLD.c00, '') = '', '', "
                             "CONCAT(' - ', OLD.c00)))"),
    'musicvideo': ('idMVideo', "COALESCE(NULLIF(OLD.c00, ''), CONCAT('music video #', OLD.idMVideo))"),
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


def rename_client(conn, device_id, name):
    """A new name for this TV, sent at once instead of waiting for the next check-in (add-on 1.5.77)."""
    conn.query("UPDATE kodi_shared.clients SET name = %s WHERE device_id = %s", (name, device_id))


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
LOG_VERSION = 'ksl-log-v2'   # bumping it makes every TV re-create the history triggers
# The watched trigger that also records genres and running time (needs kodi_shared.log_watched, PC setup 1.5.21).
# Its marker also contains LOG_VERSION, so TVs still on an older add-on leave it in place instead of replacing it.
WATCHED_VERSION = 'ksl-log-v3'

# "Show S01E08 - Title" for an episode row available as alias {r}
_EPISODE_NAME = ("CONCAT(COALESCE((SELECT NULLIF(s.c00, '') FROM tvshow s WHERE s.idShow = {r}.idShow), 'unknown show'), "
                 "' S', LPAD(IFNULL({r}.c12, '?'), 2, '0'), 'E', LPAD(IFNULL({r}.c13, '?'), 2, '0'), "
                 "IF(IFNULL({r}.c00, '') = '', '', CONCAT(' - ', {r}.c00)))")
_MOVIE_NAME = "CONCAT_WS(' ', {r}.c00, CONCAT('(', NULLIF(LEFT({r}.premiered, 4), ''), ')'))"

# Kodi adds a title in two steps: an INSERT of an empty row, then an UPDATE with the title and details. So an
# addition is logged when the row gets its title (v2); the INSERT triggers only log rows that already have one
# (v1 logged at the INSERT, where the name is still empty: movies and shows were skipped, episodes read "S0?E0?").
_NAMED = {'movie': "IFNULL({r}.c00, '') <> ''", 'tvshow': "IFNULL({r}.c00, '') <> ''",
          'episode': "(IFNULL({r}.c00, '') <> '' OR IFNULL({r}.c13, '') <> '')"}


def _added(table, name_sql):
    return ("IF %s THEN CALL kodi_shared.log_activity('added', %s, '%s'); END IF;"
            % (_NAMED[table].format(r='NEW'), name_sql, table))


def _named_now(table, name_sql):
    return ("IF NOT (%s) AND (%s) THEN CALL kodi_shared.log_activity('added', %s, '%s'); END IF;"
            % (_NAMED[table].format(r='OLD'), _NAMED[table].format(r='NEW'), name_sql, table))


# History triggers: name -> (timing/event, table, statement(s) ending with ';').
LOG_TRIGGERS = {
    'ksl_log_movie_add': ('AFTER INSERT', 'movie', _added('movie', _MOVIE_NAME.format(r='NEW'))),
    'ksl_log_movie_named': ('AFTER UPDATE', 'movie', _named_now('movie', _MOVIE_NAME.format(r='NEW'))),
    'ksl_log_tvshow_add': ('AFTER INSERT', 'tvshow', _added('tvshow', 'NEW.c00')),
    'ksl_log_tvshow_named': ('AFTER UPDATE', 'tvshow', _named_now('tvshow', 'NEW.c00')),
    'ksl_log_episode_add': ('AFTER INSERT', 'episode', _added('episode', _EPISODE_NAME.format(r='NEW'))),
    'ksl_log_episode_named': ('AFTER UPDATE', 'episode', _named_now('episode', _EPISODE_NAME.format(r='NEW'))),
    # Watched / not watched: only when the play count really changes (not on every resume point update).
    'ksl_log_watched': ('AFTER UPDATE', 'files',
                        "IF IFNULL(NEW.playCount, 0) <> IFNULL(OLD.playCount, 0) THEN "
                        "CALL kodi_shared.log_activity(IF(IFNULL(NEW.playCount, 0) > 0, 'watched', 'unwatched'), "
                        "COALESCE((SELECT %s FROM movie m WHERE m.idFile = NEW.idFile LIMIT 1), "
                        "(SELECT %s FROM episode e WHERE e.idFile = NEW.idFile LIMIT 1), NEW.strFilename), "
                        "IF(EXISTS (SELECT 1 FROM movie m WHERE m.idFile = NEW.idFile), 'movie', 'episode')); END IF;"
                        % (_MOVIE_NAME.format(r='m'), _EPISODE_NAME.format(r='e'))),
}


# Titles are often deleted once watched: genres and running time are recorded at that moment (movie: c14 genre,
# c11 seconds; episode: the show's c08 genre, c09 seconds). Plays outside the library (trailers) are not logged.
_WATCHED_KIND = "IF(IFNULL(NEW.playCount, 0) > 0, 'watched', 'unwatched')"
WATCHED_DETAILS_TRIGGER = (
    "IF IFNULL(NEW.playCount, 0) <> IFNULL(OLD.playCount, 0) THEN "
    "IF EXISTS (SELECT 1 FROM movie m WHERE m.idFile = NEW.idFile) THEN "
    "CALL kodi_shared.log_watched(%(kind)s, (SELECT %(movie)s FROM movie m WHERE m.idFile = NEW.idFile LIMIT 1), 'movie', "
    "(SELECT m.c14 FROM movie m WHERE m.idFile = NEW.idFile LIMIT 1), (SELECT m.c11 FROM movie m WHERE m.idFile = NEW.idFile LIMIT 1)); "
    "ELSEIF EXISTS (SELECT 1 FROM episode e WHERE e.idFile = NEW.idFile) THEN "
    "CALL kodi_shared.log_watched(%(kind)s, (SELECT %(episode)s FROM episode e WHERE e.idFile = NEW.idFile LIMIT 1), 'episode', "
    "(SELECT s.c08 FROM episode e JOIN tvshow s ON s.idShow = e.idShow WHERE e.idFile = NEW.idFile LIMIT 1), "
    "(SELECT e.c09 FROM episode e WHERE e.idFile = NEW.idFile LIMIT 1)); "
    "END IF; END IF;"
    % {'kind': _WATCHED_KIND, 'movie': _MOVIE_NAME.format(r='m'), 'episode': _EPISODE_NAME.format(r='e')})


def watched_details_available(conn):
    v = conn.scalar("SELECT COUNT(*) FROM information_schema.ROUTINES "
                    "WHERE ROUTINE_SCHEMA = 'kodi_shared' AND ROUTINE_NAME = 'log_watched'")
    return bool(v and int(v))


def history_available(conn):
    v = conn.scalar("SELECT COUNT(*) FROM information_schema.ROUTINES "
                    "WHERE ROUTINE_SCHEMA = 'kodi_shared' AND ROUTINE_NAME = 'log_activity'")
    return bool(v and int(v))


def ensure_guard(conn, db_name):
    """Creates/refreshes the add-on's triggers on the video database: the mass-delete guard (BEFORE DELETE)
    and, when the PC setup provides kodi_shared.log_activity, the history triggers. Returns the guarded tables.
    History triggers are never created without that procedure: a trigger calling a missing procedure would
    make Kodi's own inserts fail."""
    db_q = quote_ident(db_name)
    tables = {list(r.values())[0] for r in conn.query('SHOW TABLES FROM %s' % db_q)}
    existing = {r['TRIGGER_NAME']: r['ACTION_STATEMENT'] for r in conn.query(
        "SELECT TRIGGER_NAME, ACTION_STATEMENT FROM information_schema.TRIGGERS "
        "WHERE TRIGGER_SCHEMA = %s AND TRIGGER_NAME LIKE 'ksl\\_%%'", (db_name,))}

    wanted = {}   # name -> (timing/event, table, body, version marker)
    for tbl, (pk, info) in GUARDED_TABLES.items():
        body = ("CALL kodi_shared.guard_check('%s', '%s', OLD.%s, CONCAT_WS(' | ', '%s', %s))"
                % (db_name, tbl, pk, GUARD_VERSION, info))
        wanted['ksl_guard_%s' % tbl] = ('BEFORE DELETE', tbl, body, GUARD_VERSION)
    if history_available(conn):
        details = watched_details_available(conn)
        for name, (timing, tbl, stmts) in LOG_TRIGGERS.items():
            version, marker = LOG_VERSION, LOG_VERSION
            if name == 'ksl_log_watched' and details:
                stmts, version, marker = WATCHED_DETAILS_TRIGGER, '%s %s' % (LOG_VERSION, WATCHED_VERSION), WATCHED_VERSION
            wanted[name] = (timing, tbl, "BEGIN SET @ksl_version = '%s'; %s END" % (version, stmts), marker)

    guarded = []
    for name in sorted(wanted):
        timing, tbl, body, marker = wanted[name]
        if tbl not in tables:
            continue
        if name.startswith('ksl_guard_'):
            guarded.append(tbl)
        if name in existing and marker in (existing[name] or ''):
            continue
        if name in existing:
            conn.query('DROP TRIGGER %s.%s' % (db_q, quote_ident(name)))
        conn.query('CREATE TRIGGER %s.%s %s ON %s.%s FOR EACH ROW %s'
                   % (db_q, quote_ident(name), timing, db_q, quote_ident(tbl), body))
    return sorted(guarded)


# -- trailers chosen on a TV or on the PC dashboard ----------------------------------------
def tmdb_key(conn):
    """The TMDB key saved in the PC dashboard (published by the PC setup 1.5.4 or newer), or ''."""
    rows = conn.query("SELECT v FROM kodi_shared.meta WHERE k = 'tmdb_key'", ())
    return str(list(rows[0].values())[0] or '') if rows else ''


def trailer_choices_available(conn):
    return bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'trailer_choice'", ()))


def remember_trailer(conn, tmdb_id, video_key, by):
    """Kept by TMDB id: the PC agent puts it back if a library refresh replaces it."""
    conn.query('INSERT INTO kodi_shared.trailer_choice (tmdb_id, video_key, chosen_by, chosen_at) VALUES (%s, %s, %s, NOW()) '
               'ON DUPLICATE KEY UPDATE video_key = VALUES(video_key), chosen_by = VALUES(chosen_by), chosen_at = NOW()',
               (str(tmdb_id), video_key, (by or '')[:100]))


# Kodi's API neither reads nor changes the trailer of a TV show (Kodi 21), so it is done in the shared library itself:
# only that field, and only in the library version this was written for.
SHOW_TRAILER_DBS = ('myvideos131',)


def show_trailers_supported(conn, db_name):
    """The PC setup has the table of the choices (1.5.91 or newer) and the library is one we know."""
    return (str(db_name or '').lower() in SHOW_TRAILER_DBS
            and bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'show_trailer_choice'", ())))


def show_trailer(conn, db_name, show_id, title):
    """The trailer of the TV show ('' when it has none), or None if the shared library has no such show. The title is
    checked too: a Kodi still on its local library has other ids."""
    rows = conn.query("SELECT IFNULL(c16, '') AS trailer FROM %s.tvshow WHERE idShow = %%s AND c00 = %%s" % quote_ident(db_name),
                      (int(show_id), title))
    return str(rows[0]['trailer'] or '') if rows else None


def set_show_trailer(conn, db_name, show_id, title, path):
    conn.query('UPDATE %s.tvshow SET c16 = %%s WHERE idShow = %%s AND c00 = %%s' % quote_ident(db_name),
               (path, int(show_id), title))


def remember_show_trailer(conn, tmdb_id, video_key, by):
    """Like remember_trailer. Movies and shows are numbered separately by TMDB, so each has its own table."""
    conn.query('INSERT INTO kodi_shared.show_trailer_choice (tmdb_id, video_key, chosen_by, chosen_at) VALUES (%s, %s, %s, NOW()) '
               'ON DUPLICATE KEY UPDATE video_key = VALUES(video_key), chosen_by = VALUES(chosen_by), chosen_at = NOW()',
               (str(tmdb_id), video_key, (by or '')[:100]))


def log_event(conn, kind, item, detail=''):
    """Adds a history entry from a TV (best effort: never fails the caller)."""
    try:
        if history_available(conn):
            conn.query('CALL kodi_shared.log_activity(%s, %s, %s)', (kind, item, detail))
    except Exception:
        pass


HISTORY_KINDS = {
    'all': None,
    'added': ('added',),
    'removed': ('removed', 'blocked'),
    'watched': ('watched', 'unwatched'),
    'system': ('update', 'clean', 'backup', 'restore', 'guard', 'tv', 'setting', 'cleanup', 'ratings', 'trailer', 'match'),
}


def history(conn, group='all', limit=200, search=''):
    """Library history, newest first: removals (delete_log) plus everything in kodi_shared.activity."""
    have_activity = bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'activity'", ()))
    parts = ["SELECT ts, IF(blocked = 1, 'blocked', 'removed') AS kind, info AS item, tbl AS detail, "
             "client_host AS client FROM kodi_shared.delete_log WHERE tbl IN ('movie', 'tvshow', 'episode', 'musicvideo')"]
    if have_activity:
        parts.append("SELECT ts, kind, item, detail, client FROM kodi_shared.activity")
    # Concatenated, not %-formatted: the %% below must reach format_query intact.
    sql = ("SELECT DATE_FORMAT(ts, '%%Y-%%m-%%d %%H:%%i') AS ts, kind, item, detail, client, "
           "TIMESTAMPDIFF(MINUTE, ts, NOW()) AS mins FROM (" + ' UNION ALL '.join(parts) + ") h WHERE 1 = 1")
    params = []
    kinds = HISTORY_KINDS.get(group)
    if kinds:
        sql += ' AND kind IN (%s)' % ', '.join(['%s'] * len(kinds))
        params.extend(kinds)
    if search:
        sql += ' AND item LIKE %s'
        params.append('%' + search.replace('%', '').replace('_', '') + '%')
    sql += ' ORDER BY h.ts DESC LIMIT %d' % int(limit)
    return conn.query(sql, params)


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


def status_supported(conn):
    return bool(conn.query("SHOW COLUMNS FROM kodi_shared.clients LIKE 'addon_status'", ()))


def set_status(conn, device_id, text):
    conn.query("UPDATE kodi_shared.clients SET addon_status = %s, status_at = NOW() WHERE device_id = %s",
               ((text or '')[:500], device_id))


def tasks_available(conn):
    return bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'tasks'", ()))


# A lease is free when it expired, or when the TV holding it stopped checking in (switched off mid-task):
# then another TV takes over at once instead of waiting for the lease to run out.
OWNER_OFFLINE_MINUTES = 12
LEASE_FREE = ("(lease_until IS NULL OR lease_until < NOW() OR lease_owner IN "
              "(SELECT c.device_id FROM kodi_shared.clients c WHERE c.last_seen < NOW() - INTERVAL %d MINUTE))"
              % OWNER_OFFLINE_MINUTES)


def try_acquire(conn, task, owner, by, min_age_minutes, lease_minutes=TASK_LEASE_MINUTES):
    """True when this TV now owns the task: nobody holds a live lease and the last run finished
    more than min_age_minutes ago."""
    conn.query(
        "UPDATE kodi_shared.tasks SET lease_owner = %s, lease_until = NOW() + INTERVAL %s MINUTE, "
        "last_started = NOW(), last_by = %s "
        "WHERE task = %s AND " + LEASE_FREE + " "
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
               "last_by = %s, last_result = %s WHERE task = %s AND " + LEASE_FREE,
               (by, result[:255], task))


def lease_active(conn, task):
    v = conn.scalar("SELECT COUNT(*) FROM kodi_shared.tasks WHERE task = %s AND NOT " + LEASE_FREE, (task,))
    return bool(v and int(v))


def task_status(conn):
    return conn.query("SELECT task, last_finished, last_by, last_result, (lease_until > NOW()) AS running "
                      "FROM kodi_shared.tasks ORDER BY task")


def borrow_lease(conn, task, owner, lease_minutes=5):
    """Keeps the other TVs from running the task for a moment, without counting as a run of it."""
    conn.query("UPDATE kodi_shared.tasks SET lease_owner = %s, lease_until = NOW() + INTERVAL %s MINUTE "
               "WHERE task = %s AND " + LEASE_FREE, (owner, int(lease_minutes), task))
    return conn.affected_rows == 1


def return_lease(conn, task, owner):
    conn.query("UPDATE kodi_shared.tasks SET lease_owner = NULL, lease_until = NULL "
               "WHERE task = %s AND lease_owner = %s", (task, owner))


def last_finished(conn, task):
    return conn.scalar("SELECT last_finished FROM kodi_shared.tasks WHERE task = %s", (task,))


# -- TV shows with no episodes (see emptyshows.py) ----------------------------------
_EMPTY_SHOWS = ("FROM {db}.tvshow s WHERE IFNULL(s.c00, '') <> '' "
                "AND NOT EXISTS (SELECT 1 FROM {db}.episode e WHERE e.idShow = s.idShow)")
_EPISODE_INFO = re.compile(r'^(.*?) S[\d?]+E[\d?]+(?: - .*)?$', re.DOTALL)


def empty_shows_count(conn, db_name):
    return int(conn.scalar('SELECT COUNT(*) ' + _EMPTY_SHOWS.format(db=quote_ident(db_name))) or 0)


def empty_shows(conn, db_name):
    """TV shows with no episodes in the library: [{id, title, paths, since, days}], by title. since/days come from the
    last removal recorded for an episode of the show (kept for a year); None when there is no record."""
    db_q = quote_ident(db_name)
    shows = {}
    for r in conn.query('SELECT s.idShow, s.c00 AS title, (SELECT GROUP_CONCAT(p.strPath SEPARATOR \'\\n\') FROM '
                        '{db}.tvshowlinkpath l JOIN {db}.path p ON p.idPath = l.idPath WHERE l.idShow = s.idShow) AS paths '
                        .format(db=db_q) + _EMPTY_SHOWS.format(db=db_q) + ' ORDER BY s.c00'):
        shows[int(r['idShow'])] = {'id': int(r['idShow']), 'title': r['title'], 'since': None, 'days': None,
                                   'paths': [p for p in (r['paths'] or '').split('\n') if p]}
    if not shows:
        return []
    # Matched here and not in SQL: Kodi's tables and ours can have different collations.
    last = {}
    for r in conn.query("SELECT info, LEFT(ts, 10) AS since, TIMESTAMPDIFF(DAY, ts, NOW()) AS days "
                        "FROM kodi_shared.delete_log WHERE tbl = 'episode' AND blocked = 0 ORDER BY ts DESC"):
        m = _EPISODE_INFO.match(clean_info(r['info']))
        if m:
            last.setdefault(m.group(1).strip().lower(), (r['since'], int(r['days'])))
    for s in shows.values():
        s['since'], s['days'] = last.get(s['title'].strip().lower(), (None, None))
    return list(shows.values())


def show_exists(conn, db_name, show_id):
    return bool(int(conn.scalar('SELECT COUNT(*) FROM %s.tvshow WHERE idShow = %%s' % quote_ident(db_name),
                                (int(show_id),)) or 0))


def show_removals_left(conn, most):
    """How many TV shows can be removed now without reaching the mass-delete limit: at most `most` per window, and
    always one less than the limit, so a normal clean meanwhile still has room."""
    limit, window = 5, 30
    for r in conn.query("SELECT max_deletes, window_min FROM kodi_shared.guard_config WHERE tbl = 'tvshow'"):
        limit, window = int(r['max_deletes']), int(r['window_min'])
    used = conn.scalar("SELECT COUNT(*) FROM kodi_shared.delete_log WHERE tbl = 'tvshow' AND blocked = 0 "
                       "AND ts > NOW() - INTERVAL %s MINUTE", (window,))
    return max(0, min(most, limit - 1) - int(used or 0))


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
    """running = 1 while the owning TV is on and working; interrupted = 1 when it was switched off mid-task."""
    return conn.query(
        "SELECT t.task, t.last_by, t.last_result, "
        "IF(t.lease_until > NOW() AND IFNULL(c.last_seen > NOW() - INTERVAL %d MINUTE, 0), 1, 0) AS running, "
        "IF(t.lease_until > NOW() AND NOT IFNULL(c.last_seen > NOW() - INTERVAL %d MINUTE, 0), 1, 0) AS interrupted, "
        "TIMESTAMPDIFF(MINUTE, t.last_finished, NOW()) AS mins_ago FROM kodi_shared.tasks t "
        "LEFT JOIN kodi_shared.clients c ON c.device_id = t.lease_owner ORDER BY t.task DESC"
        % (OWNER_OFFLINE_MINUTES, OWNER_OFFLINE_MINUTES))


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


def clean_info(info):
    """What was removed, without the internal trigger marker (old entries may have no title)."""
    text = re.sub(r'^ksl-guard-v\d+\s*(\|\s*)?', '', info or '').strip()
    return text or '(no title recorded)'


# -- now playing ------------------------------------------------------------------------
NOW_PLAYING_FRESH_SECONDS = 180   # older than this, the TV probably stopped without telling


def now_playing_supported(conn):
    return bool(conn.query("SHOW COLUMNS FROM kodi_shared.clients LIKE 'now_playing'", ()))


def set_now_playing(conn, device_id, title, position, total, paused):
    """title None clears it (nothing playing)."""
    conn.query("UPDATE kodi_shared.clients SET now_playing = %s, np_position = %s, np_total = %s, np_paused = %s, "
               "np_updated = NOW() WHERE device_id = %s",
               (title, position, total, 1 if paused else 0, device_id))


def now_playing_all(conn):
    """device_id -> {title, position, total, paused, age} for TVs playing something right now."""
    rows = conn.query(
        "SELECT device_id, now_playing, np_position, np_total, np_paused, TIMESTAMPDIFF(SECOND, np_updated, NOW()) AS age "
        "FROM kodi_shared.clients WHERE now_playing IS NOT NULL AND np_updated > NOW() - INTERVAL %d SECOND"
        % NOW_PLAYING_FRESH_SECONDS)
    return {r['device_id']: {'title': r['now_playing'], 'position': int(r['np_position'] or 0),
                             'total': int(r['np_total'] or 0), 'paused': r['np_paused'] == '1',
                             'age': int(r['age'] or 0)} for r in rows}


# -- "new in the library" notifications -----------------------------------------------------
def activity_available(conn):
    return bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'activity'", ()))


def last_activity_id(conn):
    return int(conn.scalar("SELECT IFNULL(MAX(id), 0) FROM kodi_shared.activity") or 0)


def additions_since(conn, last_id, limit=50):
    return conn.query("SELECT id, item, detail FROM kodi_shared.activity WHERE kind = 'added' "
                      "AND detail IN ('movie', 'episode') AND id > %s ORDER BY id LIMIT " + str(int(limit)), (int(last_id),))


# -- TV shows matched again from the PC dashboard ("Fix match") ---------------------------------
# The PC writes tvshow.nfo and a row in match_requests; one TV claims it and has Kodi read the show again.
MATCH_STALE_MINUTES = 20    # a TV switched off half-way: the request is given up and can be sent again


def match_supported(conn):
    return bool(conn.query("SHOW TABLES FROM kodi_shared LIKE 'match_requests'", ()))


def match_running(conn):
    v = conn.scalar("SELECT COUNT(*) FROM kodi_shared.match_requests WHERE status = 'running' "
                    "AND started_at > NOW() - INTERVAL %d MINUTE" % MATCH_STALE_MINUTES)
    return bool(v and int(v))


def expire_matches(conn):
    conn.query("UPDATE kodi_shared.match_requests SET status = 'failed', done_at = NOW(), "
               "result = 'The TV was switched off before it finished. Try again.' "
               "WHERE status = 'running' AND started_at < NOW() - INTERVAL %d MINUTE" % MATCH_STALE_MINUTES)


def next_match(conn, db_name):
    rows = conn.query("SELECT * FROM kodi_shared.match_requests "     # renames only exists since schema 11
                      "WHERE status IN ('pending', 'waiting') AND db_name = %s ORDER BY id LIMIT 1", (db_name,))
    return rows[0] if rows else None


def claim_match(conn, request_id, device_id, name):
    """True when this TV got it (one atomic UPDATE, so two TVs never run the same request)."""
    conn.query("UPDATE kodi_shared.match_requests SET status = 'running', device_id = %s, run_by = %s, "
               "started_at = NOW() WHERE id = %s AND status IN ('pending', 'waiting')", (device_id, name[:128], int(request_id)))
    return conn.affected_rows == 1


def finish_match(conn, request_id, ok, result, new_show_id=None):
    conn.query("UPDATE kodi_shared.match_requests SET status = %s, result = %s, new_show_id = %s, done_at = NOW() "
               "WHERE id = %s AND status IN ('pending', 'waiting', 'running')",
               ('done' if ok else 'failed', result[:255], new_show_id, int(request_id)))


def show_at(conn, db_name, path):
    """The TV show Kodi has for this folder now: {id, tmdb, episodes}, or None."""
    db_q = quote_ident(db_name)
    rows = conn.query("SELECT l.idShow AS id, (SELECT u.value FROM {0}.uniqueid u WHERE u.media_type = 'tvshow' "
                      "AND u.media_id = l.idShow AND u.type = 'tmdb' LIMIT 1) AS tmdb, "
                      "(SELECT COUNT(*) FROM {0}.episode e WHERE e.idShow = l.idShow) AS episodes "
                      "FROM {0}.tvshowlinkpath l JOIN {0}.`path` p ON p.idPath = l.idPath "
                      "WHERE p.strPath = %s ORDER BY l.idShow DESC LIMIT 1".format(db_q), (path,))
    if not rows:
        return None
    r = rows[0]
    return {'id': int(r['id']), 'tmdb': str(r['tmdb'] or ''), 'episodes': int(r['episodes'] or 0)}


def guard_room(conn, episodes):
    """Whether the mass-delete guard lets Kodi rebuild a show with this many episodes (it removes and adds them
    again): 'ok', 'wait' (not now, after other recent removals) or 'never' (more than the limit allows)."""
    allowed = conn.scalar("SELECT IF(allow_until > NOW(), 1, 0) FROM kodi_shared.guard_override WHERE id = 1")
    if allowed and int(allowed):
        return 'ok'
    need, answer = {'tvshow': 1, 'episode': int(episodes)}, 'ok'
    for r in conn.query("SELECT g.tbl, g.max_deletes, (SELECT COUNT(*) FROM kodi_shared.delete_log d WHERE d.tbl = g.tbl "
                        "AND d.blocked = 0 AND d.ts > NOW(3) - INTERVAL g.window_min MINUTE) AS used "
                        "FROM kodi_shared.guard_config g WHERE g.tbl IN ('tvshow', 'episode')"):
        limit = int(r['max_deletes'])
        if need[r['tbl']] > limit:
            return 'never'
        if need[r['tbl']] + int(r['used'] or 0) > limit:
            answer = 'wait'
    return answer


def watched_files(conn, db_name, show_id):
    db_q = quote_ident(db_name)
    return conn.query("SELECT p.strPath AS path, f.strFilename AS file, f.playCount AS plays, f.lastPlayed AS last "
                      "FROM {0}.episode e JOIN {0}.files f ON f.idFile = e.idFile JOIN {0}.`path` p ON p.idPath = f.idPath "
                      "WHERE e.idShow = %s AND f.playCount > 0".format(db_q), (int(show_id),))


def move_files(conn, db_name, renames):
    """The PC renamed these files ([{path, old, new}]): Kodi's record of each one (watched, resume point, date added)
    gets the new name, so Kodi finds it when it reads the folder again. Returns how many."""
    db_q = quote_ident(db_name)

    def find(path, name):
        return conn.scalar("SELECT f.idFile FROM {0}.files f JOIN {0}.`path` p ON p.idPath = f.idPath "
                           "WHERE p.strPath = %s AND f.strFilename = %s LIMIT 1".format(db_q), (path, name))
    found = [(r, find(r['path'], r['old']), find(r['path'], r['new'])) for r in renames]
    moving = {old for _, old, _ in found if old}
    n = 0
    for r, old, there in found:
        if old and (not there or there in moving):      # else Kodi already has a record with the new name
            conn.query('UPDATE {0}.files SET strFilename = %s WHERE idFile = %s'.format(db_q), (r['new'], int(old)))
            n += 1
    return n


def restore_watched(conn, db_name, rows):
    """Marks again as watched the files that lost it. Kodi keeps the watched state by file, so normally none did."""
    db_q, n = quote_ident(db_name), 0
    for r in rows:
        conn.query("UPDATE {0}.files f JOIN {0}.`path` p ON p.idPath = f.idPath SET f.playCount = %s, f.lastPlayed = %s "
                   "WHERE p.strPath = %s AND f.strFilename = %s AND IFNULL(f.playCount, 0) = 0".format(db_q),
                   (int(r['plays']), r['last'], r['path'], r['file']))
        n += conn.affected_rows
    return n
