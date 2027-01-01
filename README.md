# Kodi Shared Library

One video library for every Kodi in the house. Watch a movie on one TV, delete it with Janitor,
and it is gone from every TV. Watched state and resume points are shared too.

It uses Kodi's built-in MySQL/MariaDB support, plus an installer and an add-on that remove the
manual steps and add safeguards so nothing gets deleted by mistake.

| Part | Where | What it does |
|---|---|---|
| `KodiSharedLibrary-Setup-x.y.z.exe` | Windows PC (the one serving NFS) | Installs and tunes MariaDB, creates the safeguards, firewall rule and daily backups, writes a config file into the NFS share |
| **Shared Video Library** add-on (`service.sharedlibrary`) | Every Kodi | Sets the TV up by itself, keeps sources and versions in step, reports blocked deletions, falls back to the local library when the server is down |
| **Kodi Shared Library Repository** (`repository.kodisharedlibrary`) | Every Kodi | Installs and updates the add-on |

Tested target: Kodi 21 (Omega) on Google TV / Android TV, Windows 10/11 PC. Works with Kodi 19+.

## Installation

### 1. PC (once)

1. Download `KodiSharedLibrary-Setup-x.y.z.exe` from [Releases](../../releases/latest) and run it.
   Windows SmartScreen may warn because the installer is not signed: *More info > Run anyway*.
2. When asked, pick the folder(s) your NFS server shares with the TVs (for example `D:\Media`).
3. A console window shows each step. MariaDB is installed with `winget` if it is not there yet.

Tip: give the PC a fixed IP in your router (DHCP reservation).

### 2. Each TV (once per TV, start with the TV that has the most complete library)

1. Kodi > Settings > System > Add-ons > enable **Unknown sources**.
2. Install the repository, either way:
   - **From the NFS share:** Add-ons > *Install from zip file* > your NFS movies folder >
     `repository.kodisharedlibrary-*.zip`, or
   - **From the web:** Settings > File manager > *Add source* > `https://fernandomiguelsilva76.github.io/kodi-shared-library/`,
     then Add-ons > *Install from zip file* > that source > `repository.kodisharedlibrary-*.zip`.
3. Add-ons > *Install from repository* > **Kodi Shared Library Repository** > Services > **Shared Video Library**.
4. Open **Shared Video Library** (Add-ons > Program add-ons) > **Set up this TV**, then let Kodi restart.

On the **first TV**, the add-on copies your sources' content settings to the shared library and offers a
scan; when the scan ends, that TV's watched state is restored.
On the **next TVs**, the library is already there; each TV merges its own watched state into it
(a play count is never lowered).

## Automatic library update and clean (no TV is the "master")

The add-on replaces add-ons like *Library Auto Update* and Kodi's own *Update library on startup*.
One switch in the add-on settings, **Update the library when Kodi starts**, controls it: when on, the add-on
turns Kodi's own setting off (so the two never run together) and offers once to disable Library Auto Update.

- **Update** (adds new movies/episodes): as soon as Kodi starts, with Kodi's usual progress bar, and every 6 hours.
- **Clean** (removes entries whose files are gone, e.g. deleted on the PC or replaced by Radarr/Sonarr): every 24 hours.
- Each TV that is on tries to take the job through the shared database; only one gets it, the others see it
  was done recently and skip. If the TV doing it is switched off, its lease expires after 30 minutes and
  another TV takes over.
- Scans started by hand, by Radarr/Sonarr (*Connect > Kodi*) or by other add-ons count too, so no TV repeats them.
- A clean only runs when every source is reachable and the TV has exactly the shared sources;
  the mass-delete guard still applies.
- Nothing starts while something is playing.
- **TV shows with no episodes** (add-on 1.5.82): when a show's folder is deleted, Kodi's clean removes its episodes but
  usually leaves the show itself, with 0 episodes. *Library updates > TV shows with no episodes* lists them, since when
  they are empty (from the removals recorded in the last year) and whether the folder is gone. You choose which ones to
  remove; after that first time you can also let a TV remove them by itself, after a clean, when they have been empty for
  30, 60 or 90 days (off by default). Only shows whose folder is gone from a source that answers are removed (Kodi could
  add the others again). The ones you choose go at once (add-on 1.5.86): you have just confirmed them, so past the limit of
  the mass-delete guard it is paused for each removal and put back right after. The automatic removal never pauses it:
  up to 4 after a clean, and the rest another time Kodi is on. No files are deleted.
  If a show comes back later, your rating and the posters you chose for it are lost.

Settings (per TV): Add-ons > My add-ons > Services > Shared Video Library > Configure. Leaving the defaults
on every TV is fine.

**Library**: from the dashboard, browse the movies and TV shows (with posters, watched or not, episodes
watched) and the recently added items.

**Backups from the TV**: the dashboard's *Backups* shows the copies kept on the PC and lets you back up now,
set the daily backup time (or turn it off), choose how many copies to keep, and delete a copy. The PC agent
(every 15 minutes, and at startup) carries the requests out and checks every value a TV sends. Restoring is only
done on the PC, because it replaces the library of every TV. Needs the PC setup 1.3.0 or newer.

**History**: on the TV (dashboard > *History*) and on the PC dashboard: everything added, removed (or blocked),
watched or marked unwatched, every library update and clean, backups, restores, safeguard changes and TVs joining,
with who did it and when. Kept for a year. (Before add-on 1.5.7 new movies and shows were not recorded, because Kodi adds a title in
two steps; the PC setup 1.5.7 fills in the last two weeks.) Titles added in the last 7 days and not watched are
marked *New* in the PC dashboard (also a filter) and *NEW* in the add-on's Library. Additions and watched changes are recorded by MariaDB itself, so changes
made by Radarr, Sonarr, Janitor or by hand are included. Needs the PC setup 1.3.3 or newer.

**PC dashboard extras** (setup 1.4.0):
- *Statistics*: hours watched, watched and added per month, watched per TV (a TV keeps its name when its address changes; for addresses from before setup 1.5.88, choose the TV there), most watched genres of the last 12 months (TV shows and movies apart; each show or movie counts once in each of its genres, setup 1.5.87), movies waiting longest. What was watched is counted from the history, so it stays in the statistics after the file is deleted (genres and hours need add-on and setup 1.5.21 or newer).
- *Last 7 days* and *Disk space* (setup 1.5.46), in Statistics: what was added, watched and removed in the last week, the change in free space, and for each disk of the library when it is full at the current pace (measured every day; the forecast appears after 7 days).
- *Up next* (setup 1.5.46), on the main page and the phone: the next episode in the library of each TV show watched in the last 60 days.
- *Posters* (setup 1.5.47): *Continue watching* and *Up next* are rows of posters, and the *Library* can show posters or a list (the choice is remembered in the browser).
- *New version*: when a new version is released, a **New version** button appears at the top; it shows what changes and installs it (downloads the installer from GitHub and opens it). To check now, use **Check for updates** in the **⋯** menu at the top of the page.
- *Download history* (setup 1.5.51; movies from the library's own record since 1.5.54, as movies removed from Radarr lose their Radarr history), in Downloads: the movies and episodes that arrived in the library (and new movie files a TV has not added yet, since 1.5.56) and the downloads that failed, sorted by any column, for the last 7 days to a year, with movie / TV show / failed filters.
- *Add a download* (setup 1.5.63), in Downloads, for what Radarr/Sonarr's indexers do not find. Paste a link, search
  and pick the movie or TV show (it is added to Radarr/Sonarr if missing; choose the season and episode) and press
  Download. The search runs as you type, and starts by itself from the file name in the link when it has one
  ("The.Cycle.2026..." or "Show.S02E10...", which also fills in the season and episode, and the quality of a
  torrent); when exactly one result has that title and year it is chosen at once. A link already on its way is
  pointed out. The list below shows each one
  until it is in the library.
  - **Magnet or .torrent link:** pushed to Radarr/Sonarr, which send it to their own download client and import it.
    The quality you pick is only the name Radarr/Sonarr see (their quality profile still decides).
  - **Video page** (RTP Play and the other sites [yt-dlp](https://github.com/yt-dlp/yt-dlp) knows): downloaded on
    this PC by yt-dlp (fetched from its official releases the first time, checked against its published checksum,
    updated daily), then imported by Radarr/Sonarr. Videos the site protects with DRM (RTP Play's series, for example) cannot be downloaded; the list says so. With ffmpeg on the PC (on the PATH or in
    `C:\ProgramData\KodiSharedLibrary\tools`) it takes the best video and audio; without it, the best single file.
  - **File hosts** (Rapidgator, Nitroflare, 1fichier, Mega and others; all the parts, one per line): handed to
    [JDownloader 2](https://jdownloader.org) through its Folder Watch extension (install JDownloader and turn the
    extension on; add your premium accounts there). JDownloader downloads and extracts; once the video has stopped
    changing for 2 minutes, Radarr/Sonarr import it. Captchas, if any, are answered in JDownloader. A multi-host
    account (Real-Debrid, AllDebrid and the like) added in JDownloader's Account Manager covers most hosts.
  - **Managing them:** each one shows its progress and, in red as *Problem*, any error. The ✕ removes it here and
    stops it: a torrent is removed from Radarr/Sonarr's queue and the download client, a file-host download from
    JDownloader, a video download stops yt-dlp. Removing it in Radarr/Sonarr's queue or in JDownloader removes it
    from the list too. For JDownloader this needs its local API: Settings > Advanced Settings, search
    `deprecatedapi`, tick *RemoteAPI: Deprecated Api Enabled* (leave it for this PC only) and restart it.
    Two links for the same title are two separate entries and never mix.
  - **Where they are saved:** *Change folder*, under the box, opens a folder picker (the disks of this PC, their
    folders, *New folder*, and shortcuts to JDownloader's download folder and Downloads). The choice is kept. Pick a folder on a disk of this PC (for example
    `D:\Downloads`); the app makes a `Kodi Shared Library` folder inside it, with one folder per download named after
    the title (`The Cycle (2026) - 27e2ef`). Without a choice they go to `C:\ProgramData\KodiSharedLibrary\downloads`.
    Do not change a download's folder in JDownloader: the app would not see it arrive. Radarr/Sonarr must run on this
    PC to import from there. One that fails to import stays there, for Radarr/Sonarr's Manual Import.
  - **Archives** (.rar, .zip, .7z, in parts or not) are extracted by JDownloader into the same folder. Nothing is
    imported while it extracts; a failed extraction (a wrong or missing password, a broken part) shows as a problem.
    The leftover archives are deleted with the folder once the video is in the library.
- *Groups* (setup 1.5.49): the menu shows one group of cards at a time (Home, Library, Statistics, Downloads, Cleanup & files, TVs, Backups, History, Settings) instead of one long page.
- *Suggested cleanup*: movies and fully watched TV shows last watched more than 30/90/180/365 days ago, with the space
  they take. Removing moves the files to the Recycle Bin (a movie's own folder when it is alone in it, otherwise just its
  files), asks the TVs for a library clean and, optionally, stops monitoring them in Radarr/Sonarr.
- *Downloads*: Radarr and Sonarr upcoming releases and downloads in progress, plus the movies in Radarr still waiting for a download (monitored, no file yet), each with a small poster (Settings: address and API key, kept in a
  folder only administrators can read). The TVs show a notification when something new arrives in the library.
- *File health*: missing files, duplicate movies, movies without subtitles, video files the library does not know.
- *Phone access*: a read-only version of the dashboard for phones on the home network, protected by a PIN
  (Settings > Phone access). It runs in the background on port 8790; the full dashboard opens from the Start menu.

**Posters, details and ratings** (setup 1.5.0): the dashboard's *Library* and *Continue watching* show the posters
Kodi already scraped (TMDB images are asked in a small size; local `poster.jpg` files are served from the shared
folder). The list sorts by title, rating, year, date added, last watched or progress (the *Sort* menu, or click a
column header; click again to reverse), remembered in that browser. Click a title for its details: fanart, ratings (with links to IMDb/TMDB), plot, cast, trailer, seasons.
*Refresh ratings* (in the Library, or *Refresh ratings now* in Settings, which also shows the last and next refresh; and, unless turned off, the PC agent once a week) updates the ratings in the library: movies from
Radarr (IMDb and TMDB), TV shows from TMDB when a free TMDB key is saved in Settings (themoviedb.org > Settings > API).
It only updates or adds ratings in Kodi's `rating` table, never deletes, and refuses Kodi versions it was not written
for. The change shows on every TV at once.
Kodi shows one rating per title: *Rating shown in Kodi* (Settings) makes it the IMDb one by default (TMDB when a
title has no IMDb rating, as most TV shows), or TMDB first, or leaves the scraper's choice. The PC agent applies it to
new titles on each run.

**Choosing the trailer** (setup 1.5.3, needs the TMDB key): in a movie's details, *Choose trailer* lists the
YouTube videos TMDB has for it (trailers first, official first, English then Portuguese, best quality), each with a
preview that plays on the page. *Use this* saves it for every TV (Kodi plays it with its YouTube add-on), writes it to
the movie's `.nfo` when there is one, and the PC agent puts it back if a library refresh replaces it.
TV shows have it too (setup and add-on 1.5.91): one trailer per show. When TMDB has none for the show, the list has the
ones of its seasons. It is written to `tvshow.nfo` only when that file has the show's data, not when it is the one
*Fix match* makes. Needs Kodi 21.
Trailers that do not play in your country (setup and add-on 1.5.93): both lists mark them and put them last. When the one
Kodi's scraper picked is blocked, the PC agent replaces it with the first of the list that plays, for every TV, also for
titles already in the library; a trailer you chose is never replaced. It asks YouTube without a key, in a way that is not
an official API: if that stops working, nothing is marked or replaced.
*Search YouTube* (setup and add-on 1.5.95), in both lists, finds trailers TMDB does not have; it is offered first when none
of TMDB's plays in your country. You always choose, with a preview: a search also finds other videos.

**Fixing a TV show** (setup and add-on 1.5.84; file by file since 1.5.85; needs the TMDB key): when a show has the wrong name, or episodes are
missing or have the wrong number, open its details and choose *Fix match*. Pick the right series (it searches TMDB) and
the episode order: TMDB keeps several for some shows (its own seasons, absolute, DVD...), and each one shows how many of
your files it matches.
Kodi takes the episode number from the file name only, so a file numbered another way (Sonarr follows TheTVDB, Kodi
follows TMDB) needs another name. For each of those files the dashboard suggests the right episode, by the title in the
name or by what the number means in the other orders; *Change* picks another one. After you confirm, the PC changes only
the number, in the video and in its subtitles, `.nfo` and pictures, and *Put the old names back* undoes it. Sonarr stops
monitoring just those episodes (optional), because it would take them as missing and download them again. The start page
says when a library update left episodes out.
*Fix match* writes the choice to `tvshow.nfo` in the show's folder (one written by
another program is kept as `tvshow.nfo.before-fix-match`) and one of the TVs, with nothing playing, has Kodi read the
show again. What you watched is kept. Kodi removes and adds the episodes again, so they show
up in the History and may be announced as new. Not for shows kept in several folders, shows with more episodes than the
mass-delete guard lets through, or shows that do not use Kodi's *TMDb TV Shows* scraper. If Sonarr also writes
`tvshow.nfo` files, it can undo the choice.

**Choosing the trailer on the TV** (add-on and setup 1.5.4): in Kodi's *Movies*, or *TV shows* since 1.5.91, open a title's context menu
(menu key, or long press OK) > **Choose trailer** (and **Watch trailer**, 1.5.6, to play the one in use); or in the add-on: *Library > Movies* (or *TV shows*) *>* a title *> Choose trailer*.
The same list as on the PC, a full-screen preview (stop it to come back to the list), and *Use this trailer on every
TV*. The choice is kept in the shared database (`kodi_shared.trailer_choice`, `show_trailer_choice` for TV shows), so the PC agent puts it back after a
refresh and writes it to the `.nfo`. The TVs use the TMDB key saved in the PC dashboard, which the PC shares with
them through the shared database.

**Dashboard on the PC**: Start menu > Kodi Shared Library > **Kodi Shared Library Dashboard** opens a page in
your browser (this PC only, `http://localhost:8790`) with the library (searchable), the TVs, the library updates,
the safeguards and the backups, including **restore** with confirmation. It asks for administrator rights, needs no
internet, and runs all the time: setup 1.5.13 starts it when you sign in to Windows (and again within 5 minutes
if it ever stops), so the Start menu entry just opens the page. A copy started by hand stops with *Stop the dashboard* (in the **⋯** menu) or
an hour after its page was closed (an open page, even in a background
tab, keeps it running). The phone version is restarted within 5 minutes if it ever stops. Both write when they
start and stop, and why, to `dashboard.log` in `C:\ProgramData\KodiSharedLibrary`. Restore puts back the library only; the
TVs, safeguards and schedules stay as they are.

**Dashboard**: open the add-on (Add-ons > Program add-ons > Shared Video Library) to see the TVs (on/off, Kodi
version, last check-in), the library totals, when the last update and clean ran and on which TV, and the safeguards.

Needs the PC setup 1.1.0 or newer (it adds the shared task table; running it again keeps everything else).

**Janitor** keeps working as before: it removes watched items (file and library entry) and, with the shared
library, the removal shows up on every TV at once. If Janitor deletes automatically (as a service), enable
that on one TV only; when you run it by hand, nothing changes.

## Safeguards

| Risk | Safeguard |
|---|---|
| A library clean while the NFS share is offline removes everything | `BEFORE DELETE` triggers in MariaDB block more than *N* removals within 30 minutes (10 movies, 5 TV shows, 200 episodes, 250 files). The whole clean is rolled back and every TV is told. Works even if the add-on is uninstalled. |
| One TV lacks a source the others have, so its clean deletes that content | The add-on keeps one shared list of sources and adds any missing source to every TV. Setup refuses to continue with different sources. |
| Kodi auto-updates on one TV only (Play Store) and the libraries split | Every TV registers its Kodi version; mismatches are shown on screen. Turn off Play Store auto-update for Kodi and update all TVs together. |
| `advancedsettings.xml` / `sources.xml` damaged by the add-on | Files that don't parse are never touched; every change keeps a timestamped `.bak`, and is written atomically. |
| Something goes wrong anyway | Daily backup (04:00 and 30 copies by default, set from the TVs) and a safety backup before any restore. Start menu > Kodi Shared Library > **Restore a backup**. |
| Automatic clean after a scan | Setup turns Kodi's `cleanonupdate` off; cleaning is done by the coordinated, checked task above. |

Need to remove many items on purpose? Add-on > **Allow a mass removal (15 min)**.

## If the server is unreachable

Kodi does not fall back to its local library on its own, so the library looks empty
(files are still playable via Videos > Files, and nothing is deleted).
When Kodi starts and the server cannot be reached, the add-on first waits up to 2 minutes for it (right after
switching the TV on, the network often comes up a little after Kodi), and only then offers to **use the TV's local
library for now**. When the server is back it offers to switch back, carrying over what you watched meanwhile.

Kodi opens the shared library only once, when it starts. If the network was not ready then, its library stays empty
even after the network is back; the add-on notices (the server has titles, Kodi shows none) and offers to close Kodi
so it opens with the library (on Android TV Kodi cannot restart itself: open it again).
The add-on turns on Kodi's own **Wait for network** (Settings > System > Power saving, 30 seconds), which helps when
the network is known but not connected yet. On Android TV it does not help when the TV has no network at all when
Kodi starts (Kodi then skips the wait). To avoid it: open Kodi once the TV shows it is connected, keep the TV's
network on in standby, or use a network cable.

## Going back to the local library

Add-on > **Switch this TV back to the local library**. The current watched state is carried over to the
local library, and the shared library stays as it is for the other TVs. After that you may disable or uninstall the add-on.

Just disabling the add-on is **not** enough: `advancedsettings.xml` would still point Kodi at the shared server.

## Performance

- MariaDB is tuned for Kodi: `optimizer_search_depth=1` (Kodi's library views have many joins) and
  `skip-name-resolve` (no reverse DNS lookup per connection).
- The triggers only run on deletes (one indexed count per deleted row); browsing, playback and scans are not affected.
- The add-on service connects once every 5 minutes for a few small queries, checks the triggers once an hour,
  and never shows dialogs while something is playing.
- Prefer wired Ethernet for the PC; Wi-Fi TVs are fine.
- **Subtitles** (add-on Settings > Playback): when a video starts, the add-on picks the subtitle track in your order
  of languages (default: Portuguese (Portugal), Portuguese (Brazil), English); Kodi has a single preferred language
  and often takes the Brazilian track. Forced tracks are skipped; nothing changes when Kodi's subtitle language is
  None or the audio is Portuguese; a track you pick by hand stays. A fixed **subtitle offset** for each TV can be set
  there too: it is only set on videos that still have no offset, so Kodi's own per-video offset (kept in the shared
  library) is never doubled.
  When an MKV has several Portuguese tracks whose names do not say which is which, the add-on reads their region
  (pt-PT, pt-BR) from the file; Kodi 21 ignores it.
  When you change the track during a video, the add-on goes back 1 second so the new subtitles show at once: Kodi 21
  would otherwise take a few seconds (Kodi 22 does this by itself). It does the same when a video starts, if it had to
  set the track or turn the subtitles on, so the first ones are not missed.
  None of this applies to YouTube videos, such as trailers.
- **Video buffer** (add-on Settings > Playback, or This TV > Check the video buffer and network): *Automatic* (the default) picks the size from the TV's memory and
  measures how fast the TV reads the heaviest film in the library from the shared folder. The result is shown there
  (Last check, Check now) and in the Network column of the PC dashboard's TV list, sent after each check and when Kodi closes; a TV that reads slower than that film plays is flagged,
  because no buffer size fixes that (use a cable, or raise the NFS server's maximum transfer size, e.g. 32768 in
  haneWIN).

## Uninstalling

Uninstalling from Windows removes the backup task and firewall rule. MariaDB, the library databases and the backups
(`C:\ProgramData\KodiSharedLibrary`, Administrators only) are kept on purpose.

## Development

```
python -m unittest discover -s tests -v   # offline tests (fake MySQL server, XML handling, guard SQL)
python build.py                           # add-on zips + Kodi repository site in dist/site
```

Pushing to `main` publishes the Kodi repository to GitHub Pages. Pushing a tag `vX.Y.Z` also builds
the Windows installer and creates a GitHub release. Bump the add-on version in `addon.xml` so TVs pick up updates.

The icon is drawn in `tools/icon.svg` (generated by `tools/make_icon_svg.py`). To turn it into the PNG icons,
run `python tools/render_icon.py` and open http://localhost:8765/ in any browser.
