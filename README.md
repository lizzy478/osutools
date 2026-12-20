<p align="center">
  <img src="res/osutools-256.png" width="128" alt="osutools icon">
</p>

<h1 align="center">osutools</h1>

<p align="center">
  Clean up your <b>osu!stable</b> Songs folder, check osu!'s map list, download the maps you hold certain<br>
  grades on and find the maps that give the most score.<br>
  For Windows. English and German. Made by lizzy (osu!: lizzy478).
</p>

---

![Clean Songs](docs/screenshot-clean.png)

## Features

### Clean the Songs folder
Every beatmap folder keeps the `.osu` files plus the audio and background they use. Everything else is removed:
leftover files, `Thumbs.db`, unused images and sounds.

- **Remove whole modes:** only play catch? Drop the osu!, taiko and mania difficulties from mixed sets in one go.
  Sets with no difficulty left are removed completely.
- **Star range per mode:** for example keep osu! difficulties (rated as catch converts) up to 3.2★
  and native catch difficulties up to 4.1★. Ratings come from your `osu!.db`.
  Optionally, difficulties you have a grade on are never deleted because of their stars: the range then only
  thins out maps you haven't played.
- **Remove by your own grade:** for example delete every difficulty you already have an SS on. The grades come
  from the scan in the *Grades* tab; difficulties that were not scanned are kept.
- **Pending / WIP / graveyard maps:** `osu!.db` only names candidates, since its status can be outdated.
  Every candidate difficulty is confirmed at the mirror first (same beatmap id, same file checksum, and that
  difficulty itself graveyard / WIP / pending: loved and ranked sets can hold such difficulties too); anything
  not confirmed is kept. Unsubmitted maps
  (your own editor work, for one) and maps with an unknown status are never touched.
- **Duplicate sets:** the same set in more than one folder (for example `123` next to `123 Artist - Title`, left
  over from importing an `.osz` twice) shows up twice in osu! and takes space for nothing. The copy with the most
  difficulties stays (then the one osu! knows, then the named folder); another copy only goes when every `.osu`
  file in it is also in the kept one. Copies with other difficulties are usually an old and an updated version
  of the set: osutools asks the mirror which copy is current and lists it. With "Also outdated copies" ticked, a
  copy that holds only older versions of difficulties the current copy has goes too; a copy with a difficulty
  that does not exist online (anymore) always stays.
  The same switch also finds the same `.osu` file twice in one folder under another name (`Myka's Hard` and
  `Myka_s Hard`), which osu! counts as two maps; the copy with the renamed name goes.
- **Choose what else goes:** videos, storyboards, hitsounds, beatmap skins and background images.
  Everything a storyboard, a hit object or a beatmap skin refers to is recognised and kept unless you tick it.
- **Broken sets:** sets whose audio file is missing are listed and can be downloaded again in one click.
- **Replays, screenshots, thumbnails…** frees space outside the Songs folder: the replays of your local scores
  (`Data\r`), your screenshots and osu!'s beatmap thumbnails (`Data\bt`: osu! makes them again from the
  background images in Songs, so not for sets whose backgrounds were removed). Tick what goes; the dialog shows how many files and how much space each holds, and the button says the total. With osu! closed
  they go to the Recycle Bin, never deleted for good. Before replays go, a full backup is made by default. Your
  local scores stay, but a replay that is gone can no longer be watched.
- **Safe by default:**
  - a **preview** (dry run) shows exactly what would be removed
  - files go to the **Recycle Bin** unless you choose otherwise. Before anything is moved, osutools checks
    that it fits: if the drive has no bin (USB stick, network drive), the bin is off or too small, or Windows would have to throw out older
    items to make room, it asks first. Nothing is deleted permanently without your yes
  - **Clean now** after a preview carries out exactly that preview's list (no second scan), and skips
    anything that changed in between
  - cleaning is refused while **osu! is running** (it keeps the map list in memory and would write it back on exit)
  - downloaded sets osu! has not imported yet (`.osz` in Songs) are not folders yet, so a clean can't see them:
    the question and the result say so. Start osu! (or press F5 in song select), then clean again
  - **osu!lazer** folders are detected and never touched

The window has five tabs: **Download beatmaps**, **Grades**, **Score farming**, **Clean Songs** and **Database**.
Language, the design (light, dark or cute pink), your osu! name, the Songs folder, osu! API access, backups, the log
and About are under **Settings** (top right); the
line under the tabs shows which Songs folder is used (click it to change). On the first start, and with
**Detect** in the settings, osutools looks for osu!stable: a running osu!, the install Windows knows from osu!'s
file types and `osu://` links, `%LOCALAPPDATA%\osu!`, and `osu!` or `Games\osu!` at the root of a local drive.
A Songs folder moved elsewhere is found through `BeatmapDirectory` in that install's `osu!.<user>.cfg`.
At the right end of that line osutools shows what osu! is up to: **osu! running since 13:54** and **N sets
waiting for import (F5)** (downloaded `.osz` osu! has not imported yet). Lists read from `osu!.db` say so when
osu! is running (grades, played marks and new maps of the session may be missing until it closes) and when
`osu!.db` does not match the Songs folder (folders osu! doesn't know yet, or listed ones that are gone: F5).
Rest the mouse on an option for a short explanation. Result lists scroll along while they fill.

### Database
![Database](docs/screenshot-database.png)

Checks osu!'s map list (`osu!.db`) against the Songs folder, **read-only**. The one change osutools can make to
`osu!.db` is the played / unplayed mark (see the end of this section).
It lists maps osu! knows that are gone, folders and files osu! does not know yet, difficulty files changed since
osu! read them, sets in more than one folder, the same difficulty file twice, and difficulties that are probably
old versions of an updated map. Most of it is fixed by pressing **F5** in osu!'s song select, duplicates by the
Clean tab. Without reading the file contents the check takes a few seconds.

**Check online** asks the mirror, one set at a time, about the sets the check found suspicious (changed files,
other versions, no beatmap id) and compares each difficulty file with the current version. **Replace outdated
sets** then downloads those sets again; the old folder goes to the Recycle Bin once the fresh `.osz` is saved.
The download brings back every difficulty of the set, also those of modes a clean removed. If the mirror's own
copy is older than the map's last update, osutools says so and leaves the set alone: osu!'s own update button
gets the current version then.

**Check all sets online** does the same for every set in `osu!.db`, one request at a time (about an hour for
30,000 sets). It can be cancelled any time: the answers are kept in `online_check.json` in the data folder, the
next run goes on where it stopped and later only asks about new or changed sets ("Ask about already checked sets
again" starts over). Answers that may have changed out there are asked again on every run: sets whose mirror copy
was too old (the mirror may have caught up), ranked, approved, loved and qualified sets the mirror has seen
updated online since their answer (one search by update date, a few requests), and unranked sets once their
answer is older than a week. Many old ranked maps differ from the online version only by the `BeatmapID` / `BeatmapSetID`
lines osu! added to them later; these are counted separately and not offered for replacing, since they play the
same and the mirror's copies don't have the new lines either.

**Compare the grades osu! shows with the scan** puts the grade osu! shows in song select (stored in `osu!.db`)
next to the scan from the Grades tab (its name and modes): maps where osu! shows another grade than your best
classic score, maps you have a score on but osu! shows no grade for (deleted and added again, for example), and
grades osu! shows without an online score (unranked maps, offline plays, or played after the last scan). Each
list can be saved as osu! collections ("OT: game S / stable A", "OT: game - / stable", "OT: game, not online").

**Played / unplayed:** osu! lists a map that was deleted and added again as unplayed, even when you hold a grade
on it, and counts a short failed attempt as played. "Mark maps with a grade as played" and "Mark maps without a
grade as unplayed" fix that by the grade osu! shows, like F3 "mark as played" does. A map with a grade keeps its
last played date; a map without one loses it, since osu!'s `unplayed=` search skips maps that have a date.
"Set a missing play date from your scores" gives graded maps without a date (under "Never" in Recently Played)
the date of your newest score on them, from the scan in the Grades tab; dates osu! already has stay. **Check played / unplayed** lists what would change; **Write to osu!.db** asks once more and then
changes only these fields, nothing else. osu! must be closed. The new file is written and compared
byte for byte in osutools' data folder first, the current `osu!.db` is copied to `backups` there, and only then
is it replaced in one step. To undo it, restore the backup in *Settings → Backups…* (or close osu! and copy it back as `osu!.db`).

**Let osu! rebuild osu!.db…** is the last resort when `osu!.db` is broken or osu!'s map list is badly off. With
osu! closed it copies `osu!.db` to the backups and moves it to the Recycle Bin; on its next start osu! builds a
new one from the Songs folder. Scores, collections and replays stay (they have their own files); played /
unplayed marks, last played dates, local offsets and other per-map settings are lost, star ratings are computed
again. To undo it, restore the backup in *Settings → Backups…*.

### Download beatmaps
![Download beatmaps](docs/screenshot-download.png)

Download every map you have, for example, an **S** or **A** on, which you don't have locally (anymore).
osu! itself only offers a rank filter to supporters. osutools asks the osu! API for your best score on each
beatmap you have played instead (see *Grades* below), and this tab picks the sets from that scan.

- Pick grades (SS, S, A, B, C, D). The modes are the ones scanned in the *Grades* tab.
- "Also by the grade osu!stable shows" adds maps where only osu!stable shows a wanted grade (see
  *stable / web differences* below), for example a map the website counts as A that stable shows as S.
- **Show missing** lists the sets with these grades that are not in your Songs folder. It only reads the scan
  results, so it takes a moment, not hours.
- Sets you still have, but from which a clean removed the difficulties with the chosen grades, are skipped by
  default. Tick "Also fetch sets from which these difficulties were deleted" to get them back complete: the
  fresh set is downloaded first, then the old folder goes to the Recycle Bin.
- Missing sets are downloaded **one after another** from [mirror.nekoha.moe](https://mirror.nekoha.moe/)
  and land in your Songs folder as `.osz`, ready for osu! to import.

The second source, **Mirror search**, looks for sets at the mirror instead: search text with the mirror's filters
(e.g. `stars>=6 ranked>=2015 length<120`, see the tooltip), statuses (ranked, approved, loved, qualified, pending,
WIP, graveyard) and modes. **Search** fetches every page of results one at a time (100 sets each, cancellable)
and lists the sets that are not in Songs yet, with their size. **Download** first asks once with the number of
sets, their total size, how many have a video and the free space on the drive.

The third source, **Collection**, imports someone else's collection file (a `collection.db` format file, often named after the collection; for example from a site where players
share their collections, like pp farm collections or one for a whole year). Choose the file with
**Choose collection...** or drop it onto the window, then tick the collections you want.

- **Check** compares their maps with your `osu!.db`. A collection names its maps only by the MD5 of the `.osu`
  file, so for each map you don't have, the mirror is asked which set it belongs to. One answer covers all
  difficulties of that set. The missing sets are listed with their size; maps the mirror doesn't know (old
  versions, never uploaded) are counted. Nothing is changed.
- **Download missing sets** works as above, with the same question first.
- **Take over as osu! collection** writes the ticked collections into osu!'s `collection.db` under their own names,
  with only the maps you have: in osu!, or downloaded and waiting in Songs as `.osz`. If a collection of the same
  name exists, osutools asks before it overwrites it. osu! must be closed; a backup is made first.

A **map list** from *Backups* (see below) loads here too. Its sets are known by their id, so **Check** asks the
mirror only about the sets that are not in your Songs folder, and the download brings their current version.
There is nothing to take over.

### Grades
![Grades](docs/screenshot-grades.png)

Your osu! name is set under **Settings** (filled in from `osu!.db` on the first start, the account osu!stable is logged in with). Pick modes (osu!, taiko, catch, mania, with or without converts) and press **Scan scores**.

- The scan runs at about one request per second, as the osu! API asks. With thousands of plays this takes a
  few hours, but it can be cancelled at any time and **continues where it stopped**. Later runs only check new
  maps and maps you played again since (recognised by your play count), so they take seconds to minutes.
  Maps osu! shows a grade for, where the scan found no online score last time, are asked again as well: the
  score may not have been online yet, and the play count does not always rise.
  "Check all scores again" does a complete new scan, if ever needed.
- The scan keeps every score you set on a map: grade, accuracy, standardised and classic score, mods, combo,
  full combo, misses, pp and date. Maps scanned by osutools before 0.19 are looked up once more by the next
  normal scan to fill these in (it continues where it stopped, like the first scan).
- Modes you never played are skipped automatically.
- After every finished scan, the grade counters on your profile (SS, S, A) are compared with a count of your best
  scores. If the difference changes between two scans, osutools lists the maps you played in between: one of
  them was counted wrong. Every check is kept in the cache file: **Counter check history** lists them all.
- **Show stable / web differences** lists the maps where osu!stable shows another grade than the website counts.
  The website counts the grade of your best *standardised* score, osu!stable shows the one of your best *classic*
  score, and the two can differ (mostly an EZ or HT score that leads only in classic). The scan stores both grades
  at no extra cost; scores checked with an older version need one "Check all scores again" to be included.
- **List maps** shows every scanned map with the grades you tick, best grade first, and marks the ones that
  are not in your Songs folder. Silver and gold grades are separate here, so you can find, say, the few
  gold S among many silver ones. With "Also by the grade osu!stable shows", maps count by either grade.
- **Passed only with these mods** lists the maps where every score you set uses the ticked mods (EZ, HT, NF):
  the ones still to pass without them. With **any**, each score needs at least one of them ("OT: with EZ HT NF");
  with **all**, each score needs all of them together ("OT: with EZ+NF"). **No full combo** lists the maps
  where none of your scores is a full combo, with your best combo and fewest misses ("OT: no FC"). **FC, no SS**
  is the other way round: maps where you have a full combo but no SS, often only a few 100s away from one. They
  come nearest to an SS first, with the accuracy, mods and grade of that full combo ("OT: FC no SS").
- **Click a map** in any of these lists (also in the Database tab's grade comparison) to see all your stored
  scores on it: date, mode, grade, accuracy, mods, combo / full combo, misses, pp, classic and standardised score.
  The one osu!stable shows (highest classic score) and the one the website counts are marked.
- **Save as osu! collection** writes the list shown into osu!'s `collection.db`: the differences as one
  collection per pair ("OT: stable S / web A"), a map list as one collection named after its grades
  ("OT: SS S"). Names start with `OT: ` (osu! allows 25 characters), your own collections are left as they are,
  and a new export replaces osutools' older collections of the same kind. When a list has become
  empty (say the last map without a full combo got one), the button removes its old collection instead. Only maps in your Songs folder can
  go in. osu! must be closed: it writes its collections back when it exits. The new file is written and checked
  in osutools' data folder first, the old `collection.db` is copied to `backups` there, and only then is it
  replaced in one step.
- The scan results are also used by *Clean Songs* (remove by grade, keep graded maps in the star filter).

### Score farming
![Score farming](docs/screenshot-farm.png)

Finds the maps in your `osu!.db` that give the most score under osu!stable's scoring (score v1), for
osu!, catch and taiko (both optionally with osu!standard converts). Mania is left out: there every map gives at most 1,000,000.

- The maximum score of every map is computed from its `.osu` file exactly as osu!stable counts a perfect play:
  combo bonus, slider ticks / droplets, spinners at full speed, every banana. The calculation follows osu!lazer's
  legacy score simulators. Checked against real osu!stable SS scores: 11,581 in catch (all match apart from
  bananas not caught, and a few tiny droplets on 33 of them), 1,397 of 1,398 osu! scores on maps without
  spinners (with HD, HR and DT), and taiko leaderboards: a taiko map, and SS scores on osu!standard converts
  without and with HR, FL, FL+HR and HD+HR+DT. Taiko converts follow osu!'s conversion (short sliders become
  notes, long ones drum rolls, spinners swells); where stable differs from lazer, stable's scores decided.
- The first search reads every `.osu` file once (about a minute and a half for 100,000 difficulties); the
  results are kept in `score_cache.txt` in osutools' data folder, so later searches only read new or changed
  maps and take seconds.
- Filters: up to n stars (osu!'s own rating for the mode, which osu! only computes for the mode you play),
  up to n minutes drain time, at least n million, only maps that count for ranked score (ranked, approved and
  loved; loved maps give no pp and are marked in the list), and HD / HR / DT / FL for their score multiplier.
- With a Grades scan of your name, the list is sorted by **gain**: what a perfect play would add to your best
  classic score on the map. Maps you have no score on count with their full score.
- **Exclude** narrows the list step by step:
  - **none**: every map.
  - **SS**: leaves out maps where a perfect play with the chosen mods can't beat your best score. A nomod SS
    stays in when HD is ticked, since HD still raises the score.
  - **FC**: also leaves out maps where you have a full combo with at least the chosen mods (and none of
    EZ / NF / HT / SO), where the gain would only be crumbs.
  - **any grade**: leaves out every map you already have a grade on in that mode, in `osu!.db` (local scores)
    or in the Grades scan (online scores): a list of new maps only. Sorting by gain is off here.

  SS and FC come from the Grades scan's scores, so they need a scan of your name.
- Below the list, osutools adds up the list: the score a perfect play on every map found would bring (with
  sorting by gain: what it would add over your best scores), counting all maps, also beyond the 2,000 shown.
  A second line gives the score in all your maps of the mode (with converts if ticked) that count for ranked
  score (ranked, approved, loved), without mods and whatever grades you have: compare it with the ranked
  score in the rankings on the osu! website to see which place it would reach.
- **Save as osu! collection** writes the list as "OT: farm catch" (or osu!, taiko), the same way as the Grades
  tab's collections. It takes every map found, also beyond the 2,000 shown in the list.

### Backups

*Settings → Backups…* lists the copies in osutools' `backups` folder: the old `osu!.db` / `collection.db`
saved before osutools replaces them, and the full backups and map lists made there.

- **Make a full backup now** copies `osu!.db`, `collection.db`, `scores.db`, osu!'s `.cfg` files, the replays of
  your local scores (`Data\r`), osu!'s chat logs (`Chat`, written when *Log private messages* is on) and
  osutools' settings, grades scans and online check results into a new dated folder (not the score farming
  cache, which is rebuilt from the .osu files in about a minute). Best with osu!
  closed, since osu! writes its files while it runs.
- **Back up the map list** saves every set in your Songs folder (set ids from `osu!.db` and the folder names) as
  a small text file, `all maps <date> <time>.txt`. If the Songs folder is ever lost, load it in *Download
  beatmaps → Collection* (or select it here and press **Restore selected…**), press **Check** and download the
  missing sets. Maps without a set id (very old or never uploaded) are kept by their MD5; the mirror may not
  know them. For a real backup, copy the file to another drive (**Open folder**).
- **Delete selected**, or **keep the newest 3 of each kind**, moves backups to the Recycle Bin. Map lists are
  never removed by the latter. Only files named like osutools' backups are listed and touched.
- **Restore selected…** puts a backup back while osu! is closed. Of a full backup you tick the parts: `osu!.db`,
  `collection.db`, `scores.db`, osu!'s settings (`.cfg`), replays and chat logs. Each file is checked before it replaces the
  current one, and the current one is backed up first (so a restore can be undone the same way); files that are
  already the same are left alone. Replays and chat logs are only added, never overwritten. osutools' own settings and scan
  results are not restored.

### Log

*Settings → Write a log of every search and list* writes what osutools does into `logs\osutools-<date>.log` in
its data folder, one file a day: each search, scan, check and download with its options, every line of its list
(with the beatmap id where a line shows one map) and its result. Off by default; **Open logs** opens the folder,
**Delete logs** moves them to the Recycle Bin (today's stays while logging is on).

### Update check

*Settings → Check for a new version at startup* (on by default): at startup, at most every two hours, osutools asks GitHub for
its latest release (`api.github.com/repos/lizzy478/osutools/releases/latest`). Only that request goes out, with
nothing about you or your osu! files. When there is a newer version, the right end of the Songs folder line shows
"osutools x.y.z is out"; a click opens the release page. Nothing is downloaded or installed by itself: unpack the
new zip over your osutools folder, your settings stay. Without an internet connection nothing happens.

## Requirements

- **Windows 10 or 11** (64-bit). Older versions are untested.
- **osu!stable** (the classic client). osu!lazer is not supported: it keeps its files in a database under hashed
  names, and changing them from outside would break it.
- For the grade scan and downloads: an internet connection and your own (free) osu! OAuth application (see below).

## Getting started

1. Download the latest release and unpack it anywhere. Keep `osutools.exe` and `raylib.dll` together.
2. Start `osutools.exe`. It finds your osu! installation by itself. Another Songs folder can be set under **Settings**, or dropped onto the window.
3. **Clean:** tick what you want to remove, press **Preview**, check the list, then **Clean now**.
4. **Grades:** check your osu! name under **Settings** (osutools fills it in from osu!), pick modes, press **Scan scores**.
5. **Download beatmaps:** pick grades, press **Show missing**, then **Download missing sets**.
   Start osu! (or press F5 in song select) to import them.
6. **Database:** press **Check osu!.db** to see what osu!'s map list and the Songs folder disagree on.
7. **Score farming:** pick a mode and filters, press **Find maps**, save the list as an osu! collection.

### osu! API access
The first time you scan your scores, osutools asks for an OAuth Client ID and Secret:

1. Open your [osu! account settings](https://osu.ppy.sh/home/account/edit#oauth), section **OAuth**.
2. Click **New OAuth Application**. Any name works, the callback URL can stay empty.
3. Copy the Client ID and Client Secret into osutools and press **Test & save**.

You can change it later under **Settings → API access**. The secret is stored in `osutools.ini`, encrypted with Windows DPAPI: only your Windows account on this PC can read it.

**Where osutools keeps its files:** `osutools.ini` (settings, API access), the scan results (`grades_<id>.json`),
the online check (`online_check.json`), the score farming cache (`score_cache.txt`) and the `backups` and `logs`
folders are stored next to `osutools.exe`, so the folder can be moved as a whole. If that folder
can't be written (for example under `C:\Program Files`) or osutools was started straight from the zip, they go
to `%LOCALAPPDATA%\osutools` instead. **Settings** shows which folder is used. Unpack the zip before the first start.

## FAQ

**After removing duplicates osu! shows fewer SS (or S, A …) than before. Did I lose grades?**
No. Your grades are stored on the osu! servers and your profile does not change. osu! counts every
difficulty file it finds, so a map that lay twice in your Songs folder was counted twice in song select
("Group by Rank Achieved"). With the copy gone, the in-game number matches your profile again.

**Why does osu! show other grades than my profile?**
osu!stable shows the grade of your highest *classic* score; the website counts your best score by the newer
standardised scoring. Usually they agree; when they don't (for example an SS with Easy next to a higher-scoring
S without mods), **Show stable / web differences** in the Grades tab lists those maps.

**Windows or my antivirus warns about osutools. Is it safe?**
osutools is not code-signed (signing certificates cost money every year). Your browser may block the
download as uncommon: choose *Keep* in its download list. Windows SmartScreen may then show "Windows
protected your PC" on the first start: click *More info → Run anyway*. Some antivirus
programs also flag it by heuristics: it deletes and moves files and downloads from the internet, which
looks suspicious to them. The full source code is in this repository, and every release lists the
SHA-256 of its zip, so you can check that your download is the published one. If your antivirus
reports it, please let us know which one; false positives can be reported to the vendor.

**Are my scores deleted when osutools deletes a map?**
No. Online scores stay on the servers. Local scores and replays live in osu!'s own files and belong to the
exact version of the map, so they show up again when that version comes back.

**Why do I have to press F5 in osu!, or close osu!?**
osu! keeps its map list (osu!.db) in memory and writes it only when it closes. After cleaning or downloading,
F5 in song select makes osu! read the Songs folder again. With osu! open, osutools may see the state from the
last time osu! closed. osutools reads osu!.db; the only change it makes to it is the played / unplayed mark and
play date in the Database tab, and only with osu! closed, after asking, and with a backup.

**osu! says "missing resources" on some maps.**
That happens when **Backgrounds** were deleted. The maps play normally; osu! only notices the missing image.

**The score scan takes hours.**
The osu! API allows about one request per second, so thousands of plays take a while. You can cancel at any
time; the next scan continues where it stopped, and later scans only check maps you played since.

**Cleaning sometimes takes 15 minutes, sometimes 10 seconds. Why?**
osutools reads every .osu file in your Songs folder, and your antivirus checks each file the first time it is
opened. It remembers files it has already checked, until it gets new virus definitions (Windows Defender gets
them regularly, often daily): then the next run waits for it to check all files again. A run right after that one,
for example **Clean now** after a **Preview (dry run)**, takes seconds again.

**Can I undo a cleanup?**
With **Move to the Recycle Bin** ticked (the default) everything can be restored from the Recycle Bin.
Downloaded maps can also simply be downloaded again. The summary says how much went to the Recycle Bin and
how much (only after you agreed) was deleted permanently.

**osutools says the cleanup is too big for the Recycle Bin.**
Windows' Recycle Bin has a maximum size per drive (often 5-10 % of it). Make it bigger (right-click the
Recycle Bin, Properties) or clean in parts, with fewer options at a time.

**What happens when the mirror is down?**
Nothing is deleted or changed because of it: whatever the mirror can't answer for stays as it is. After five
requests in a row without an answer (no connection, or the mirror failing with a server error) downloads,
searches and checks stop and say so in the list ("No connection to the mirror … stopped after 12 of 500
sets"), instead of trying every remaining set. Try again later.

## Command line tools (for developers)

Not part of the release zip, but built from source alongside the window: the same features without a window.
They use the API access saved by `osutools.exe`. Run any of them with `--help` for all options.

**`osuclean.exe`**: cleans the Songs folder. It only shows what it would do, unless you pass `--delete`.
```
osuclean --remove-modes taiko,mania --stars std=0-3.2 --stars catch=0-4.1
osuclean --delete --recycle --keep-storyboard --keep-skin
```
With `--recycle` nothing happens if the cleanup does not fit into the Recycle Bin, unless you pass
`--allow-evict` (older bin items may go) or `--allow-permanent`.

**`osugrades.exe`**: scans your scores and downloads missing sets.
```
osugrades --user <name> --modes catch --grades S,A --list
osugrades --user <name> --grades S,A --no-scan --download
```

## Building

osutools is written in [Odin](https://odin-lang.org/) and uses raylib/raygui and libcurl from Odin's vendor
collection (built with Odin dev-2026-11).

`bin\` always holds the debug build with the switches for automated screenshots; `dist\` only ever holds
optimised builds without them, which is what players get.

```
build.bat            debug build of all tools into bin\, with the switches (--shot, --songs, ...)
build.bat test       the same (older name)
build.bat package    release zip for players: dist\osutools-<version>.zip
build.bat release    the same as package
```

The release zip contains only `osutools.exe`, `raylib.dll` and the license texts. Release builds keep
only file names in error messages, no local paths.

The window version links raylib as a DLL (`-define:RAYLIB_SHARED=true`): libcurl uses the static C runtime and
the static raylib library the DLL one, which can't be mixed. `build.bat` copies `raylib.dll` next to the program.

| Folder | Contents |
|---|---|
| `src/osuclean` | the cleaner: `.osu`/`.osb` parsing, skin elements, star filter, install checks |
| `src/osudb` | `osu!.db` and `scores.db` readers (star ratings, set ids, local grades, local scores) |
| `src/collectiondb` | `collection.db` reader and writer |
| `src/safefile` | write, verify and swap in a file in one step, with a backup |
| `src/scorev1` | the maximum score v1 of a map (score farming), with its cache |
| `src/unranked` | confirms pending / WIP / graveyard difficulties at the mirror |
| `src/dbcheck` | the read-only check of `osu!.db` against the Songs folder |
| `src/osuapi`, `src/grades` | osu! API v2 client and the grade scan with its cache |
| `src/mirror`, `src/web` | downloads from the mirror, HTTP helpers |
| `src/config`, `src/secret` | `osutools.ini`, DPAPI encryption of the client secret |
| `src/version` | version number and author |
| `src/gui` | the window (raygui), translations in `i18n.odin` |
| `src/cli`, `src/gradescli` | the command line tools |
| `src/tools` | small developer tools (osu!.db inspector, icon builder, score v1 check) |

## Translations

All texts of the window live in [`src/gui/i18n.odin`](src/gui/i18n.odin), English and German side by side.
Adding a language means adding one more column. The build fails if a text is missing, so nothing stays
half translated. Contributions are welcome!

## Use at your own risk

osutools deletes files. It was written with care and tested on many real Songs folders, but beatmap folders
can contain almost anything: odd file names, unusual characters, hand-edited `.osu` files. So it comes
**without any warranty and without liability for lost data** (see the [license](LICENSE)).

To stay on the safe side:
- run a **preview** first and look through the list,
- keep **Move to the Recycle Bin** ticked (the default), so you can restore files,
- make a backup before cleaning a large collection for the first time.

## Credits

- Made by **lizzy** (osu!: lizzy478).
- Beta testing: **Crossie**.
- [mirror.nekoha.moe](https://mirror.nekoha.moe/) for the beatmap downloads. Thank you for running it!
  Please keep downloads sequential, as the mirror asks.
- The score v1 calculation is adapted from [osu!lazer](https://github.com/ppy/osu)'s legacy score simulators
  (MIT license).
- [raylib](https://www.raylib.com/) and [raygui](https://github.com/raysan5/raygui) (zlib license),
  [libcurl](https://curl.se/) (curl license), shipped with Odin's vendor collection.

osutools is a fan project and not affiliated with or endorsed by ppy or osu!.

## License

[MIT](LICENSE)
