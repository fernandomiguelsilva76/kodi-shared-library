-- Kodi Shared Library: control and safeguard schema.
-- Runs as root and is idempotent (safe to run again).
-- __KODI_HOST__, __KODI_PW__, __BACKUP_PW__ and __ROOT_PW__ are replaced by the installer.

CREATE DATABASE IF NOT EXISTS kodi_shared CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
USE kodi_shared;

CREATE TABLE IF NOT EXISTS meta (
  k VARCHAR(64) PRIMARY KEY,
  v VARCHAR(255)
) ENGINE=InnoDB;

-- Every TV registers here (Kodi version, database in use, last seen).
CREATE TABLE IF NOT EXISTS clients (
  device_id     VARCHAR(64) PRIMARY KEY,
  name          VARCHAR(128),
  ip            VARCHAR(64),
  kodi_version  VARCHAR(32),
  kodi_major    INT,
  db_name       VARCHAR(64),
  addon_version VARCHAR(32),
  first_seen    DATETIME,
  last_seen     DATETIME
) ENGINE=InnoDB;

-- What each TV is playing right now (sent by the add-on every minute while something plays).
ALTER TABLE clients
  ADD COLUMN IF NOT EXISTS now_playing VARCHAR(512) NULL,
  ADD COLUMN IF NOT EXISTS np_position INT NULL,
  ADD COLUMN IF NOT EXISTS np_total    INT NULL,
  ADD COLUMN IF NOT EXISTS np_paused   TINYINT NULL,
  ADD COLUMN IF NOT EXISTS np_updated  DATETIME NULL;

-- What the add-on reports about itself every few minutes (OK, or the problems it met), shown in the TV list.
ALTER TABLE clients
  ADD COLUMN IF NOT EXISTS addon_status VARCHAR(500) NULL,
  ADD COLUMN IF NOT EXISTS status_at    DATETIME NULL;

-- Video sources that EVERY TV must have (identical), so a library clean never removes content by mistake.
CREATE TABLE IF NOT EXISTS sources (
  path      VARCHAR(700) PRIMARY KEY,
  name      VARCHAR(255),
  added_by  VARCHAR(128),
  added_at  DATETIME
) ENGINE=InnoDB;

-- Coordinated library tasks: whichever TV is on runs the scan/clean, never two at once.
-- A TV takes a short lease (renewed while it works); if it is switched off, the lease expires.
CREATE TABLE IF NOT EXISTS tasks (
  task          VARCHAR(32) PRIMARY KEY,
  lease_owner   VARCHAR(64) NULL,
  lease_until   DATETIME NULL,
  last_started  DATETIME NULL,
  last_finished DATETIME NULL,
  last_by       VARCHAR(128) NULL,
  last_result   VARCHAR(255) NULL
) ENGINE=InnoDB;
INSERT IGNORE INTO tasks (task) VALUES ('scan'), ('clean');

-- Backups managed from the TVs. The TVs only write settings and requests; the PC agent
-- (Sync-KodiBackups.ps1, every 15 minutes) validates and carries them out, and publishes the list.
CREATE TABLE IF NOT EXISTS backup_settings (
  k VARCHAR(32) PRIMARY KEY,
  v VARCHAR(64) NOT NULL
) ENGINE=InnoDB;
INSERT IGNORE INTO backup_settings (k, v) VALUES ('enabled', '1'), ('time', '04:00'), ('keep', '30');

CREATE TABLE IF NOT EXISTS backups (
  name       VARCHAR(128) PRIMARY KEY,
  created    DATETIME,
  size_bytes BIGINT,
  reason     VARCHAR(64)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS backup_requests (
  id           INT AUTO_INCREMENT PRIMARY KEY,
  action       VARCHAR(16) NOT NULL,
  target       VARCHAR(128) NULL,
  requested_by VARCHAR(128),
  requested_at DATETIME NOT NULL,
  status       VARCHAR(16) NOT NULL DEFAULT 'pending',
  result       VARCHAR(255) NULL,
  done_at      DATETIME NULL,
  KEY k_status (status)
) ENGINE=InnoDB;

-- History of what happens to the library: added, watched, updates, cleans, backups, restores...
-- Posters of the library's movies and TV shows, by the title the history and the removals record
-- ("Title (2025)" for a movie, the show's name for a TV show). Watched titles are deleted on purpose and Kodi
-- removes their art with them, so the PC keeps this copy (agent every 15 minutes, and the dashboard) to show
-- the poster next to removed titles. Only addresses, no images.
CREATE TABLE IF NOT EXISTS art_cache (
  title  VARCHAR(255) NOT NULL PRIMARY KEY,
  kind   VARCHAR(16)  NOT NULL,
  poster VARCHAR(1024) NULL,
  fanart VARCHAR(1024) NULL,
  seen   DATETIME NOT NULL
) ENGINE=InnoDB;

-- List timings (setup 1.5.37 to 1.5.41, to find what made opening a TV show slow: MariaDB's encryption) are gone.
DROP TABLE IF EXISTS open_times;
DELETE FROM mysql.tables_priv WHERE Db = 'kodi_shared' AND Table_name = 'open_times';
FLUSH PRIVILEGES;

-- Trailers chosen on a TV or on the PC dashboard, by TMDB id (survives the movie being removed and added
-- again). The PC agent puts them back if a library refresh replaces them, and writes them to the .nfo.
CREATE TABLE IF NOT EXISTS trailer_choice (
  tmdb_id   VARCHAR(20) PRIMARY KEY,
  video_key VARCHAR(16) NOT NULL,
  chosen_by VARCHAR(100),
  chosen_at DATETIME NOT NULL
) ENGINE=InnoDB;

-- The same for TV shows (schema 13), one per show. Its own table: TMDB numbers movies and shows separately, so a
-- movie and a show can have the same id.
CREATE TABLE IF NOT EXISTS show_trailer_choice (
  tmdb_id   VARCHAR(20) PRIMARY KEY,
  video_key VARCHAR(16) NOT NULL,
  chosen_by VARCHAR(100),
  chosen_at DATETIME NOT NULL
) ENGINE=InnoDB;

-- TV shows matched again from the PC dashboard ("Fix match", schema 10). The PC writes the show's tvshow.nfo and
-- leaves the request here; a TV with Kodi open has Kodi read the show again (the PC never deletes Kodi data).
-- show_id is the show before the refresh, new_show_id after it: Kodi gives it a new number.
CREATE TABLE IF NOT EXISTS match_requests (
  id           INT AUTO_INCREMENT PRIMARY KEY,
  db_name      VARCHAR(64)  NOT NULL,
  show_id      INT          NOT NULL,
  path         VARCHAR(700) NOT NULL,
  title        VARCHAR(255) NULL,
  tmdb_id      VARCHAR(20)  NOT NULL,
  group_id     VARCHAR(40)  NULL,
  requested_at DATETIME     NOT NULL,
  status       VARCHAR(16)  NOT NULL DEFAULT 'pending',
  device_id    VARCHAR(64)  NULL,
  run_by       VARCHAR(128) NULL,
  started_at   DATETIME     NULL,
  done_at      DATETIME     NULL,
  new_show_id  INT          NULL,
  result       VARCHAR(255) NULL,
  KEY k_status (status)
) ENGINE=InnoDB;
-- Files the PC renamed for the request (schema 11), as JSON: the TV gives what Kodi knows of them (watched, resume
-- point) to the new names. These requests wait as 'waiting', which add-ons before 1.5.85 do not look for.
ALTER TABLE match_requests
  ADD COLUMN IF NOT EXISTS renames MEDIUMTEXT CHARACTER SET utf8mb4 NULL;

-- (removals are in delete_log). Filled by triggers on the video database through log_activity,
-- by the TVs and by the PC. Kept for a year.
CREATE TABLE IF NOT EXISTS activity (
  id     BIGINT AUTO_INCREMENT PRIMARY KEY,
  ts     DATETIME(3) NOT NULL,
  kind   VARCHAR(32) NOT NULL,
  item   VARCHAR(512),
  detail VARCHAR(255),
  client VARCHAR(255),
  KEY k_ts (ts),
  KEY k_kind (kind, ts)
) ENGINE=InnoDB;
-- Genres and running time of what was watched (log_watched): titles are often deleted once watched, and the
-- statistics still need them.
ALTER TABLE activity
  ADD COLUMN IF NOT EXISTS genre   VARCHAR(255) NULL,
  ADD COLUMN IF NOT EXISTS runtime INT NULL;

-- Which TV had each address, and when (written by the PC: agent and dashboard, setup 1.5.88). The history and the
-- removals record the address a TV had at the time, and the router can give the TV another one later.
-- source: 'seen' (from the TVs' check-ins) or 'manual' (an address from before this table, chosen in Statistics).
CREATE TABLE IF NOT EXISTS client_addresses (
  ip         VARCHAR(64) NOT NULL,
  device_id  VARCHAR(64) NOT NULL,
  first_seen DATETIME NOT NULL,
  last_seen  DATETIME NOT NULL,
  name       VARCHAR(128),
  source     VARCHAR(16) NOT NULL DEFAULT 'seen',
  PRIMARY KEY (ip, device_id, first_seen)
) ENGINE=InnoDB;

-- Free space of each disk that holds the library, one row a day (written by the PC: agent and dashboard), for the
-- forecast of when a disk is full and the change in the last 7 days (setup 1.5.46).
CREATE TABLE IF NOT EXISTS disk_space (
  day         DATE NOT NULL,
  drive       VARCHAR(8) NOT NULL,
  free_bytes  BIGINT NOT NULL,
  total_bytes BIGINT NOT NULL,
  PRIMARY KEY (day, drive)
) ENGINE=InnoDB;

-- Mass-delete guard limits (per library table, within a window of minutes).
-- MyISAM on purpose: it ignores ROLLBACK, so the record of a blocked attempt survives.
CREATE TABLE IF NOT EXISTS guard_config (
  tbl         VARCHAR(32) PRIMARY KEY,
  max_deletes INT NOT NULL,
  window_min  INT NOT NULL
) ENGINE=MyISAM;
INSERT IGNORE INTO guard_config (tbl, max_deletes, window_min) VALUES
  ('movie',      10, 30),
  ('tvshow',      5, 30),
  ('episode',   200, 30),
  ('musicvideo', 10, 30),
  ('files',     250, 30);

CREATE TABLE IF NOT EXISTS guard_override (
  id          TINYINT PRIMARY KEY,
  allow_until DATETIME NULL,
  set_by      VARCHAR(128)
) ENGINE=MyISAM;
INSERT IGNORE INTO guard_override (id, allow_until, set_by) VALUES (1, NULL, NULL);

CREATE TABLE IF NOT EXISTS delete_log (
  id          BIGINT AUTO_INCREMENT PRIMARY KEY,
  ts          DATETIME(3) NOT NULL,
  db_name     VARCHAR(64),
  tbl         VARCHAR(32),
  row_id      INT,
  info        VARCHAR(1024),
  client_host VARCHAR(255),
  blocked     TINYINT NOT NULL DEFAULT 0,
  KEY k_tbl_ts (tbl, ts),
  KEY k_blocked (blocked, id)
) ENGINE=MyISAM;

DELIMITER $$

-- Called by the BEFORE DELETE triggers on the library tables.
-- If more rows are deleted within the window than the limit allows, it raises an error:
-- Kodi rolls back the whole clean and nothing is deleted.
-- Cost: one indexed COUNT per deleted row; nothing runs on reads or scans.
DROP PROCEDURE IF EXISTS guard_check $$
CREATE DEFINER=`root`@`localhost` PROCEDURE guard_check(
  IN p_db VARCHAR(64), IN p_tbl VARCHAR(32), IN p_id INT, IN p_info VARCHAR(1024))
SQL SECURITY DEFINER
BEGIN
  DECLARE v_max   INT DEFAULT 10;
  DECLARE v_win   INT DEFAULT 30;
  DECLARE v_cnt   INT DEFAULT 0;
  DECLARE v_allow DATETIME DEFAULT NULL;
  DECLARE CONTINUE HANDLER FOR NOT FOUND BEGIN END;

  SELECT max_deletes, window_min INTO v_max, v_win FROM kodi_shared.guard_config WHERE tbl = p_tbl;
  SELECT allow_until INTO v_allow FROM kodi_shared.guard_override WHERE id = 1;

  IF v_allow IS NULL OR v_allow < NOW() THEN
    SELECT COUNT(*) INTO v_cnt FROM kodi_shared.delete_log
      WHERE tbl = p_tbl AND blocked = 0 AND ts > NOW(3) - INTERVAL v_win MINUTE;
    IF v_cnt >= v_max THEN
      INSERT INTO kodi_shared.delete_log (ts, db_name, tbl, row_id, info, client_host, blocked)
        VALUES (NOW(3), p_db, p_tbl, p_id, LEFT(p_info, 1024), USER(), 1);
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Kodi Shared Library: mass delete blocked. See the Shared Video Library add-on.';
    END IF;
  END IF;

  INSERT INTO kodi_shared.delete_log (ts, db_name, tbl, row_id, info, client_host, blocked)
    VALUES (NOW(3), p_db, p_tbl, p_id, LEFT(p_info, 1024), USER(), 0);
END $$

-- Temporary permission (60 minutes max) for an intentional large removal.
DROP PROCEDURE IF EXISTS allow_mass_delete $$
CREATE DEFINER=`root`@`localhost` PROCEDURE allow_mass_delete(IN p_minutes INT, IN p_by VARCHAR(128))
SQL SECURITY DEFINER
BEGIN
  DECLARE v_min INT DEFAULT 0;
  SET v_min = IFNULL(p_minutes, 0);
  IF v_min < 0 THEN SET v_min = 0; END IF;
  IF v_min > 60 THEN SET v_min = 60; END IF;
  UPDATE kodi_shared.guard_override
     SET allow_until = IF(v_min = 0, NULL, NOW() + INTERVAL v_min MINUTE),
         set_by = LEFT(p_by, 128)
   WHERE id = 1;
END $$

-- Adds one history entry. Never raises an error: it runs inside Kodi's own inserts and updates,
-- and a failure there must not break a library scan.
DROP PROCEDURE IF EXISTS log_activity $$
CREATE DEFINER=`root`@`localhost` PROCEDURE log_activity(IN p_kind VARCHAR(32), IN p_item VARCHAR(512), IN p_detail VARCHAR(255))
SQL SECURITY DEFINER
BEGIN
  DECLARE CONTINUE HANDLER FOR SQLEXCEPTION BEGIN END;
  IF p_item IS NOT NULL AND TRIM(p_item) <> '' THEN
    INSERT INTO kodi_shared.activity (ts, kind, item, detail, client)
      VALUES (NOW(3), LEFT(p_kind, 32), LEFT(p_item, 512), LEFT(p_detail, 255), USER());
  END IF;
END $$

-- A movie or episode watched (or marked unwatched), with its genres and running time in seconds. Called by the
-- TVs' watched trigger (add-on 1.5.21 or newer); never raises an error, like log_activity.
DROP PROCEDURE IF EXISTS log_watched $$
CREATE DEFINER=`root`@`localhost` PROCEDURE log_watched(IN p_kind VARCHAR(32), IN p_item VARCHAR(512), IN p_detail VARCHAR(255),
                                                        IN p_genre VARCHAR(1024), IN p_runtime VARCHAR(64))
SQL SECURITY DEFINER
BEGIN
  DECLARE CONTINUE HANDLER FOR SQLEXCEPTION BEGIN END;
  IF p_item IS NOT NULL AND TRIM(p_item) <> '' THEN
    INSERT INTO kodi_shared.activity (ts, kind, item, detail, client, genre, runtime)
      VALUES (NOW(3), LEFT(p_kind, 32), LEFT(p_item, 512), LEFT(p_detail, 255), USER(), NULLIF(LEFT(TRIM(p_genre), 255), ''),
              IF(TRIM(p_runtime) REGEXP '^[0-9]{1,7}$', CAST(TRIM(p_runtime) AS UNSIGNED), NULL));
  END IF;
END $$

DELIMITER ;

INSERT INTO meta (k, v) VALUES ('schema_version', '13') ON DUPLICATE KEY UPDATE v = '13';
INSERT IGNORE INTO meta (k, v) VALUES ('created', NOW());

-- TV account: can only touch Kodi's databases and the registry; it cannot change the guard.
CREATE USER IF NOT EXISTS 'kodi'@'__KODI_HOST__' IDENTIFIED BY '__KODI_PW__';
ALTER USER 'kodi'@'__KODI_HOST__' IDENTIFIED BY '__KODI_PW__';
GRANT ALL PRIVILEGES ON `MyVideos%`.* TO 'kodi'@'__KODI_HOST__';
GRANT ALL PRIVILEGES ON `MyMusic%`.*  TO 'kodi'@'__KODI_HOST__';
GRANT SELECT ON kodi_shared.* TO 'kodi'@'__KODI_HOST__';
GRANT INSERT, UPDATE, DELETE ON kodi_shared.clients TO 'kodi'@'__KODI_HOST__';
GRANT INSERT, UPDATE, DELETE ON kodi_shared.sources TO 'kodi'@'__KODI_HOST__';
GRANT UPDATE ON kodi_shared.tasks TO 'kodi'@'__KODI_HOST__';
GRANT UPDATE (v) ON kodi_shared.backup_settings TO 'kodi'@'__KODI_HOST__';
GRANT INSERT ON kodi_shared.backup_requests TO 'kodi'@'__KODI_HOST__';
GRANT INSERT, UPDATE ON kodi_shared.trailer_choice TO 'kodi'@'__KODI_HOST__';
GRANT INSERT, UPDATE ON kodi_shared.show_trailer_choice TO 'kodi'@'__KODI_HOST__';
GRANT UPDATE (status, device_id, run_by, started_at, done_at, new_show_id, result) ON kodi_shared.match_requests TO 'kodi'@'__KODI_HOST__';
GRANT EXECUTE ON kodi_shared.* TO 'kodi'@'__KODI_HOST__';

-- Local read-only account used by the backups.
CREATE USER IF NOT EXISTS 'kodi_backup'@'localhost' IDENTIFIED BY '__BACKUP_PW__';
ALTER USER 'kodi_backup'@'localhost' IDENTIFIED BY '__BACKUP_PW__';
GRANT SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT ON *.* TO 'kodi_backup'@'localhost';

-- The same local accounts also on 127.0.0.1: with skip-name-resolve (faster connections)
-- a TCP connection to 127.0.0.1 no longer counts as 'localhost'.
CREATE USER IF NOT EXISTS 'kodi_backup'@'127.0.0.1' IDENTIFIED BY '__BACKUP_PW__';
ALTER USER 'kodi_backup'@'127.0.0.1' IDENTIFIED BY '__BACKUP_PW__';
GRANT SELECT, SHOW VIEW, TRIGGER, LOCK TABLES, EVENT ON *.* TO 'kodi_backup'@'127.0.0.1';
CREATE USER IF NOT EXISTS 'root'@'127.0.0.1' IDENTIFIED BY '__ROOT_PW__';
ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY '__ROOT_PW__';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'127.0.0.1' WITH GRANT OPTION;

FLUSH PRIVILEGES;
