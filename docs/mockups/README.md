# Queue mockups

Design proposals for the queue, **composited onto the real panel** rather than
drawn from scratch: the screenshot in `docs/panel-queue.png` keeps its header,
chips, transport and footer; only the list region is re-drawn. So the fonts
(JetBrainsMono Nerd Font), the palette and the row grid are the panel's own, and
what changes on screen is exactly the list.

The queue in the first three pictures is the one from the screenshot (two ADULT.
albums, `#130/147`, the playing track in the middle of the second one). The mixed
one uses real tracks from the library.

## The four

| file | idea | what it costs |
|---|---|---|
| `queue-1-said-once.png` | artist · album printed **once per run**, a thin rule in the gutter spans it | nothing — same rows, same heights, no new row type |
| `queue-2-mini-album.png` | an **album band**: name, artist, `tracks · total time`, then its tracks | one row per album (~33 px) |
| `queue-3-past-collapsed.png` | bands **plus** the played past: albums behind the playhead collapse to a single dim line, tracks above it dim | negative — a 147-entry queue gets shorter |
| `queue-4-mixed.png` | the same bands in a queue of **different artists** — runs of one stay plain rows | nothing; the list self-balances |

## The rule that keeps it from becoming noise

Group **consecutive runs**, not albums, and only from a run length of 2 (or 3).
A run of one keeps today's flat row with `artist · album` inline — which is what
`a` on a search hit produces, and the normal case for this player. `A B A` is two
groups for `A`; that is the truth about the queue and needs no special case.

A queue of albums ends up almost all bands, a shuffled queue almost none, and
both look like `queue-4-mixed.png` does in parts: bands and plain rows in the
same list — which is already how the search tab draws headers, groups and tracks.

## Visual language

- The band is **bold fg** with a hairline above, uppercase — the search tab's
  group row plus a rule. The accent stays what it is today: the playing row and
  its bar. Accent on every band would dilute the one thing that has to be seen
  at a glance.
- The band carries artist + `n · total`. Its tracks give up the second column
  entirely — that column is what the band replaced.
- Rows keep their existing metrics: 26 px + 1 px spacing, title 40 %, sub 44 %,
  duration at the right third, the two glyph buttons only on hover / on the
  playing row.

## Implementation notes

- `header` and `group` rows already exist and are already skipped by
  `isSelectable()`, `firstSelectable()` and `step()`; the delegate already draws
  `header` (dim caption) and `group` (bold accent title, sub, right count). A
  band is a `group` row with a rule, not a new list.
- The one real trap: `moveRow()` assumes **row index == MPD position** ("in the
  queue a row index is its MPD position"). With bands in the list that is false —
  move over `row.pos`, never over the delegate index.
- Queue rows already carry `pos`, `album`, `artist`, `albumartist`, `track`,
  `time`; nothing new has to travel from the bridge.

## Second round: the cover in the band

Prompted by a proposal that puts a mini cover and track numbers into the header.
Same base, same grid; the covers are the real ones, pulled through the bridge's
`art` query and therefore already in `~/.cache/kokko-mpd`.

| file | idea | verdict |
|---|---|---|
| `queue-5-inline-cover.png` | cover inline in the band, numbered tracks indented under it, year on the right | three left edges (cover 29, name 63, titles 98); the year says less than a count |
| `queue-6-split-gutter.png` | 30 px gutter: cover on the band row, track numbers under it, a rule as bracket, name and titles share one edge | the cleanest of the two — at the price of indenting every row by 30 px |
| `queue-7-cover-sizes.png` | the same band with a 16 / 20 / 24 / 30 px cover | 16 px is invisible, 20 px is a smudge, 24 px is the minimum, 30 px overflows the 26 px row |
| `queue-8-numbers.png` | band without a cover, track numbers in a narrow lead column | numbers are free information inside a run, but they cost a 4-character indent |

The strongest argument against the cover is already on screen: the panel's own
header shows the *playing* album at 127 px, 60 px above the list. A 24 px copy of
the same artwork under it is the weakest thing in both designs; for every other
album the thumbnail is a colour cue, not a cover.

Each distinct album costs one `art` query the first time it is seen (cached
afterwards, keyed by directory + album + albumartist — the same key a band would
group by).

## Third round: one design, a mixed queue

The recommended variant, on the same mixed queue as `queue-4`, plus a comparison
with the same queue under the plain band treatment.

| file | what it is |
|---|---|
| `queue-9-mixed-final.png` | bands, track numbers, played albums collapsed, past dimmed — the proposal |
| `queue-11-mixed-nested.png` | the same, but the band sits on the outer edge and its tracks are nested (one narrower indent, singles untouched) |
| `queue-10a-bands.png` | the same queue with bands only (`queue-4` treatment), for reference |
| `queue-10-compare.png` | `queue-10a` above, `queue-9` below — same queue, two treatments |

`queue-10-compare.png` is the argument: both panels hold the same queue. In the
lower one the played album collapsed to a single line, so the playhead sits four
rows higher and eight tracks after it are in the window instead of three. Same
window, more of what is coming.

What changes on screen, in one sentence per rule:

- a run of one stays a plain row with `artist · album` in the second column;
- a run of two or more gets a band: uppercase, bold `fg`, 1px rule above, `n · total`
  on the right;
- inside a band the second column is empty — the band already said it;
- the played part of the queue is dimmed, and albums entirely behind the playhead
  collapse to `› NAME  ·  n played · total`;
- numbers only inside a band (the gutter), singles keep the outer edge.

## Fourth round: search and the album view

The same language, applied to the two views that repeat the most.

`queue-12-search.png` — search, on the real panel (`docs/panel-suche.png` as the base):

- the three section labels (`Artists`, `Albums`, `Tracks — 34 hits`) go **dim,
  uppercase, letterspaced** with a rule above — the settings-tab header, not the
  accent. The accent stays what it is for the queue: the playing row.
- group rows stay as they are: bold `fg`, artist in the second column, count on
  the right. They already read as bands.
- the hits below them drop the repetition: `artist · album` is printed once per
  run of the same album, not on all 34 rows of Black Sabbath.

`queue-13-album.png` — one album, on the queue base with the breadcrumb added:

- rows are `number · title · duration` and nothing else; the album is the frame,
  so the second column has nothing left to say and the artist moves to the footer
  (`ADULT. · 10 tracks · 48:54`) where the entry count was;
- a multi-disc album gets a dim `DISC 2` line where the band would be — the same
  row type one level down;
- the playing track keeps the accent, the plate and the bar.

Caveats, so nobody builds on a lie: the chips in `queue-13` still show *Queue*
as the active tab (they come from the queue screenshot), and the breadcrumb is
drawn by hand — in the app it is `breadcrumb()`, so an album frame already puts
the album name up there.

## What the code says about these pictures

Two review passes over `Panel.qml` (read-only). The pictures stand; the notes
below are what a build has to get right. The first one was a bug that existed
until it was fixed: the album view is quiet now, the rest of this is still ahead.

### Search

- `rowSub(row)` (`Panel.qml:1109`) gets only the row. "Said once" needs the row
  before it — pass the index (or a flag set while building), but do not hang the
  flag on the row itself: the track rows in the Tracks section are the raw song
  objects from the bridge (`Panel.qml:821`).
- `matchNote()` (`841`) returns "" on purpose for a match on title, artist or
  album, *because* that value is already on the row (`834–840`). Suppress the
  album and an album match loses its only visible reason — the run rule has to
  leave that one alone.
- `groupHits()` groups by `album` alone (`793`, `813`). A run key must be
  album + artist; when the artist changes inside one album (compilation), the
  artist stays on the row.
- The right column of a group is `total`, MPD's track count (`1154–1162`), not
  the hit count — two different numbers that look alike.
- The section labels draw with `accent` (`2378`); dimming them needs its own
  flag, `settingsHeader` (`2363`) is settings-only.

### The album view

- An album opens as `mode: "find"` with `title: value + " — tracks"`
  (`1310–1313`), and `frameTitle` is that whole string (`144`). The suppression
  at `1135` compared exactly — so it **never fired**: the album name sat on every
  row of the album view, plus `genre` (`1136`). Three rows of noise per track,
  for a string compare. *Fixed:* the frame now carries `album`, the guard
  compares that, the genre is dropped in an album frame, and `case 17` builds
  its frame the way `activate()` does instead of by hand.
- The frame carries the album filter, not the artist (`1310–1313`); the footer's
  artist has to be derived from the rows. They do carry it: `albumartist` is in
  `SONG_FIELDS` (`kokko_mpd/records.py`, the find path in `kokko_mpd/library.py`).
- There is no total time anywhere: sum `row.time` and skip rows without it.
- `track` and `disc` are in the rows but deliberately never displayed (`1141–1142`)
  — the gutter and a `DISC 2` line are possible without touching the bridge.
- Untouched: the accent belongs to `isActiveRow` (`1178–1181`), which keys on the
  song id, not the row index; and the `find` filter stays as it is — filtering on
  `albumartist` or `disc` would silently drop albums with missing tags.

## Start screen: four proposals (2026-11-13)

Not composited this time: `src/startpage.py` writes four HTML pages at the panel's own
size (1120x740, the panel at device scale 1.25), in the running theme's colours with
JetBrainsMono Nerd Font; the covers are the real ones from the bridge cache.
`chromium --headless --screenshot` renders them. None of it is plugin code.

| file | idea | what it costs |
|---|---|---|
| `start-1-hero.png` | a **hero** (newest album, big cover, `enter` plays) over new / recently played / for you / genres, closed by "Überrasch mich" | one hero row (~112 px) and one row of genre chips |
| `start-2-continue.png` | **weiterhören** as the anchor: last track, progress, `enter` resumes; the same sections, tighter | one card (~76 px), no hero |
| `start-3-dense.png` | **no anchor**: four sections, 26 px rows, stars visible, every heading a door (`→ alle 12`) | the least air, the most on one screen |
| `start-4-favorites.png` | the **album view** with the star: `★` per track, the album as a pill | one glyph column, one row height |

Shared by all four: `enter` **plays** (the row's album, or `l` opens it), `a` appends,
`f` stars, `r` reshuffles the picks. Headings carry `→ alle N` and are doors into the
full list, because three rows are not the answer to "what is new".

What the pictures assume and the code does not have yet: `added-since` (MPD 0.24) for
"neu in der Bibliothek", a 20-entry recently-played cache, a `favorites` playlist, and
genre counts. The bridge's `SONG_FIELDS` does not carry `added` today.

## Fifth round: the star in the band, Favorites on the start screen (2026-11-15)

The star exists on the panel's rows and on both cards. These seven pages ask where it
goes on the band, and how a Favorites section would sit on the start screen.
`src/favorites.py` writes them; rendered with headless chromium at the panel's own
size (1120x740), in the running theme (`#05182e` / `#f6dcac` / `#faa968`), in the
look that is switched on (`anchor`, 130 px cover), with the real covers.

| file | what it shows |
|---|---|
| `fav-1-band-title.png` | the band with the star at the right end of the text column |
| `fav-2-band-row.png` | the same band with the star as an eighth glyph in the transport row |
| `fav-3-band-minimal.png` | the thin look (`minimal`): star as a fourth glyph, progress before the buttons |
| `fav-4-start-after-recent.png` | Favorites between "Recently played" and "Random" |
| `fav-5-start-under-new.png` | Favorites directly under "New in the library" |
| `fav-6-start-albums.png` | Favorites as **album** rows (deduped), for comparison |
| `fav-7-band-compare.png` | the two title-line placements on one sheet (drawn at 1120x470) |

What the pictures decide, read off the pixels:

- **The transport row is the wrong place.** `fav-2` says why in one look: the meta line
  loses its tail (`#…`), the spectrum drops from twelve bars to eight, and the row grows
  a glyph that is not a verb about playback. A star belongs to the title.
- **Title line, but attached.** `fav-7` puts the two title-line placements side by side:
  at the column's end (A) the star floats ~150 px away from a short title; directly after
  the title (B) it reads as part of it, and only moves when the title length changes.
- **The thin look needs a different answer.** With no calm column (`fav-3`), the star
  joins the three transport glyphs -- the alternative is a glyph floating between the
  meta line and the progress bar.
- **Track rows, not album rows.** `fav-6` and `fav-4` hold the same favourites: as albums
  the section is a second "Recently played" (same row shape, same cover) and `enter` plays
  a record the user only starred one track of. As tracks (`fav-4`) every row in the
  section carries a filled star, which is what the section is about.
- **Position is a taste question, not a layout one.** `fav-4` and `fav-5` both fit under
  the fold with 3 + 2 + 3 + 2 + 2 rows; the section after "Recently played" keeps
  `New` where it is, and the section under `New` puts the user's own list first.

The star column at the right of the rows is the panel's own (it is drawn today);
`fav-1`, `fav-4` and `fav-5` draw it dim, with the accent only where the uri is in
`favorites`.

## Sixth round: one search, two answers (2026-11-15)

`src/search-abba.py` asks the running bridge for "abba" and draws the same panel twice
at 1120x740 in the theme that is on -- rows, order and group counts are the library's
own, nothing is typed by hand. `search-abba-old.png` is what the panel shows today:
60 hits, seven artists, the top of the list is Black Sabbath (34) because "S**abba**th"
is a substring. `search-abba-new.png` is the proposed rule: a hit that matches in the
middle of a longer word is dropped when a better hit exists, which leaves 24 hits and
four artists (ABBA, Frida -- her track sits on an album credited to ABBA -- and the two
spellings of the Prokofiev/Abbado credit).

The pictures are the argument for the rule, and the record of what it costs: "Cabbage"
and "Jabba the Hutt" are no longer found by searching "abba" (they are still found by
their own words).

## Seventh round: a mini cover in the search results (2026-11-15)

The queue's round argued against a cover per row, with a reason that does not hold in a
search: the panel's header shows the *playing* album at 127 px, so a 24 px copy under it
is the same picture twice. A search hit is a different record than the one playing, so
the picture is new information here.

`src/search-covers.py` asks the live bridge for "a-ha" (80 hits, one artist, seven
albums) and draws four panels; the covers come from the same `art` query the panel uses.

| file | stance |
|---|---|
| `search-cover-a-none.png` | what the search does today |
| `search-cover-b-every-row.png` | 22 px cover on every track row, titles indented |
| `search-cover-c-albums.png` | cover on the album rows only, tracks unchanged |
| `search-cover-d-first-of-run.png` | C plus a cover where an album run starts |

B answers itself on this data: nine visible tracks of one album carry the same sleeve
nine times while the second column already says `· 25`. C turns the album section into a
rack of records -- seven rows, seven sleeves, the tracks below untouched. D adds the
cover to the run start, which is worth little in a search: hits of one album rarely sit
in a run, and every row pays the indent for the occasional picture.

An artist row cannot carry one -- it stands for several records.
