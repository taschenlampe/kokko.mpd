import QtQuick
import QtQuick.Effects
import qs.Commons
import qs.Ui

// The panel: queue, a local search, the library by albums/artists/genres, the
// music tree, stored playlists, the public station directory, and the settings --
// plus transport, so nothing has to be done twice.
//
// The panel owns no MPD state. The bar widget (hostWidget) holds the
// connection; this asks it questions (`query(kind, args, channel, cb)`) and
// sends it commands (`bare`, `mutation`). What it does own is where the user
// is: a stack of frames, one per list, which is what makes "back" mean
// something and what the breadcrumb shows.
//
//   j k ↑ ↓      move            enter / l   open, or play it
//   1 … 9        tab             h ← bs      back one frame
//   /            search          a           append (folder: all of it)
//   i            song details    d D         remove / clear (queue)
//   s            queue to list   r           rename a playlist
//   x            shuffle queue   z r c v     repeat random consume single
//   space p      play/pause      + -         volume
//   esc          close, or leave the prompt / details
Panel {
  id: root
  moduleName: "kokko.mpd"
  manageIpc: false

  property var hostWidget: null
  property Item anchorItem: null

  readonly property var host: root.hostWidget
  readonly property bool up: !!host && host.connected === true

  // How present the blurred cover behind the panel is, 0..1 (0 = off); the widget
  // owns the setting.
  readonly property real backdropLevel: {
    if (root.host === null || root.host.backdrop === undefined) return 0.6
    return Math.max(0, Math.min(1, Number(root.host.backdrop) / 100))
  }

  // Which look the player band shows (chosen in the settings tab or the plugin
  // settings) and what follows from it for the cover behind the panel. The hero
  // and anchor looks carry the cover inside the band, so the panel stays plain.
  readonly property string look: {
    var v = root.host ? String(root.host.coverLook || "") : ""
    return v === "" ? "classic" : v
  }

  // The phosphor look's layers. Glow and scanlines are light, and light on a
  // bright surface is a smudge -- so they follow the theme's own brightness
  // (Color.background), while everything structural (the numbered chips, the
  // accent fill under the playing row) stays at every brightness.
  // Is the surface bright? Rec. 601 luma of the panel background, the same
  // weighting the rest of the shell uses for contrast decisions.
  function isLightColor(c) {
    if (!c) return false
    return (0.299 * Number(c.r) + 0.587 * Number(c.g) + 0.114 * Number(c.b)) > 0.5
  }
  // Glow and scanlines belong to the phosphor look and to dark surfaces only: a
  // glow on white is a smudge, scanlines on white are dirt. Everything structural
  // in that look (numbered chips, the accent wash under the playing row) stays.
  function glowWanted(look, bg) {
    return String(look) === "phosphor" && !root.isLightColor(bg)
  }
  readonly property bool phosphor: root.look === "phosphor"
  readonly property bool phosphorGlow: root.glowWanted(root.look, root.bg)

  readonly property string backdropMode: root.look === "sharp" ? "sharp"
    : (root.look === "hero" || root.look === "anchor"
       || root.look === "minimal" || root.look === "split") ? "off"
    : "blur"

  readonly property color fg: Color.popups.text
  readonly property color bg: Color.popups.background
  readonly property color accent: Color.accent
  readonly property color dim: Qt.darker(fg, 1.35)
  readonly property color faint: Qt.rgba(fg.r, fg.g, fg.b, 0.28)
  // The footer's key hints were at the same 0.28 as placeholders and the
  // details' "esc closes"; the keys need to be read, so they get their own tone.
  readonly property color footerHint: Qt.rgba(fg.r, fg.g, fg.b, 0.45)
  readonly property color line: Qt.rgba(fg.r, fg.g, fg.b, 0.14)
  readonly property color selBg: Color.menu.selectedBackground
  readonly property color selFg: Color.menu.selectedText
  readonly property color rule: Qt.rgba(fg.r, fg.g, fg.b, 0.12)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // ----------------------------------------------------------- where we are
  // Which root the stack hangs off (the chips and the tab keys), and one frame
  // per list: the last is what is on screen, the rest is the way back.
  // Reassigned rather than mutated, because that is what notifies.
  property string tab: "queue"
  property var stack: []
  property var rows: []
  property int sel: 0
  property string infoText: ""
  property bool loading: false

  // "" | "search" | "save" | "rename"
  property string promptMode: ""
  property string promptText: ""
  // What a prompt acts on, captured when it opens. The rename prompt is the reason:
  // it can sit open while the list reloads (a database event, the reload timer, a
  // reconnect), and every reload puts the selection back on the first row -- so
  // re-deriving the name when the field is submitted once renamed row 0 while the
  // footer still showed the name the user had opened.
  property string promptTarget: ""
  // Which search the running debounce belongs to, captured when it is armed. A
  // delayed search has to be judged against the mode it was started in: Enter
  // closes the category field well inside the 250 ms, and a timer that then read
  // `promptMode` would run the global search instead of the scoped one.
  property string promptDebounceMode: ""
  // Free text for the local filter (Dateien, Playlists): MPD has no filter for paths
  // or playlist names, so those two lists narrow themselves.
  property string filterText: ""
  // The unfiltered list of the current frame, so the filter can be undone.
  property var allRows: []
  // True when the field was opened with `/` -- the explicit "I want to type"
  // gesture. Only then do digits go into the term while the field is still empty
  // (see the number keys in handleKey).
  property bool promptExplicit: false
  // Where the selection should land once the next list arrives ("first"/"last"),
  // set when the user leaves the search field with ↓ or ↑.
  // Set while the panel is opening: the next queue load lands on the playing track
  // instead of on row one.
  property bool jumpToCurrent: false

  property bool skipCarry: false
  // What the cursor is standing on while a queue reload is in flight, and the frame
  // the rows on screen were painted for. A queue is re-read whenever its length
  // moves -- every skip with `consume` on, every append from a bind, another client
  // -- and a load otherwise lands on row one. Mid-queue the skip timer brings the
  // cursor back, because something keeps playing; at the end of the queue nothing
  // plays afterwards, so that row was lost for good and the cursor sat on the first
  // entry. A reload of the frame that is already showing carries the selection.
  // The stars: the uris in MPD's `favorites` playlist. Nothing is stored in the
  // panel -- the widget owns the set (it owns the bridge, and the cards draw the
  // same star), so a star toggled on the hover card is filled here too instead of
  // waiting for the next frame load. A second copy would be a second truth.
  readonly property var favSet: (root.host && root.host.favSet) ? root.host.favSet : ({})
  property var carrySel: null
  property var loadedFrame: null
  // A skip with < or > leaves the row playing now in the middle of the list -- and only a
  // skip does that: a track change on its own never scrolls the list away from under
  // someone reading it. The new song arrives from MPD over the bridge, and waiting on the
  // host's own change signal did not take effect, so this waits the panel's usual settle
  // window instead (the reload timer uses the same 350 ms).
  Timer {
    id: skipTimer
    interval: 350
    onTriggered: {
      var at = root.currentIndex()
      if (at < 0) return
      if (root.skipCarry) root.sel = at
      root.centerOn(at)
    }
  }
  // Index the list should put in the middle. A plain positionViewAtIndex right
  // after a model change does nothing (the rows are not measured yet), so it is
  // done a moment later -- the list is ~20 rows, 120 ms is plenty.
  property int pendingCenter: -1
  property string pendingSelect: ""
  // Set while the pointer rests on a button that is only a glyph: the footer then
  // spells out what it does instead of the key hints.
  property string hoverHint: ""

  // Song details overlay: the row from the `songinfo` query, or null.
  property var detailRow: null
  property string detailTitle: ""
  property bool detailLoading: false
  // Which details request is still wanted. The query answers later, and the
  // user can close the overlay or leave the frame before it does -- an answer
  // from that generation must not reopen it (with the tags of whichever row
  // the cursor has moved on to).
  property int detailGeneration: 0

  readonly property var frame: stack.length > 0 ? stack[stack.length - 1] : null

  // Measured layout, published through `state`: the band slot's height and where
  // the list starts. Two looks whose bands differ by 22 px must put the list at the
  // same y in the settings tab -- a picture comparison is ambiguous, a number is not.
  readonly property real bandHeight: bandSlot.height
  readonly property real listY: list.y
  readonly property string frameMode: frame ? String(frame.mode || "") : ""
  readonly property string frameTitle: frame ? String(frame.title || "") : ""
  // The album a frame stands for. A track list's `title` is a label ("… —
  // tracks"), so the row guard cannot compare against it.
  readonly property string frameAlbum: frame ? String(frame.album || "") : ""
  // An album's own view goes quiet when every track on it credits one artist:
  // the frame says the album, the footer says the artist, so a second column per
  // row would repeat what is already on screen. A compilation names a different
  // artist per row and keeps its column -- there it is the answer.
  function albumQuietFor(rows) {
    if (root.frameMode !== "find" || root.frameAlbum === "") return false
    var list = rows || []
    if (list.length === 0) return false
    var artist = ""
    for (var i = 0; i < list.length; i++) {
      var a = String(list[i].artist || "")
      if (a === "") return false
      if (i === 0) artist = a
      else if (a !== artist) return false
    }
    return true
  }
  function albumArtistFor(rows) {
    var list = rows || []
    if (!root.albumQuietFor(list)) return ""
    return String((list[0] || {}).artist || "")
  }
  readonly property bool albumFrameQuiet: root.albumQuietFor(root.rows)
  // The queue's group heads, by row index (queueGroups). Empty in every other frame.
  readonly property var queueHeads: root.frameMode === "queue" ? root.queueGroups(root.rows) : []
  readonly property string albumFrameArtist: root.albumArtistFor(root.rows)
  readonly property string promptLabel: promptMode === "save" ? "Save queue as:"
    : (promptMode === "rename" ? "Rename playlist:"
    : (promptMode === "format" ? "Label-Format:"
    : (promptMode === "radio" ? "search stations:"
    : ((promptMode === "category" || promptMode === "filter")
       ? "filter in " + root.rootFrameFor(root.tab).title + ":" : "search:"))))
  readonly property string promptPlaceholder: promptMode === "search"
    ? "tracks, artists, albums …"
    : (promptMode === "format" ? "[%artist% - ][%title%|%filename%]"
    : (promptMode === "radio" ? "station name — e.g. laut.fm"
    : (promptMode === "category" ? "searches this category only"
    : (promptMode === "filter" ? "filters this list" : "type a name, enter confirms"))))

  // Passing the frame in rather than reading `frame` inside this handler: QML
  // re-evaluates dependent bindings *after* the change signal, so `root.frame`
  // here is still the previous one -- which loaded the list the user had just
  // left.
  onStackChanged: root.loadFrame(root.stack[root.stack.length - 1])
  onUpChanged: if (root.up) { root.loadFavorites(); root.loadFrame() }

  // Set when the settings tab starts a library scan, so the confirmation names
  // what happened instead of firing on every scan another client happens to run.
  property bool scanRequested: false

  Connections {
    target: root.host
    // A skip from any surface ends up here. The rule is the same everywhere: bring
    // the row playing now into the middle, and take the selection along only when it
    // was resting on the row that was playing before the skip.
    function onSkipHappened() {
      root.skipCarry = root.frameMode === "queue" && root.sel === root.currentIndex()
      skipTimer.restart()
    }
    function onConnectedChanged() { if (root.host && root.host.connected) root.loadFrame() }
    function onDatabaseRevisionChanged() {
      root.loadFrame()
      // A scan the panel started reports back here -- and the bridge only raises
      // this when the scan actually found something, so it is a real answer.
      if (root.scanRequested) { root.scanRequested = false; root.flash("music library updated") }
    }
    // The queue can change from anywhere (the bar, a bind, another client), so
    // re-read it when MPD says its length moved.
    function onQueueLengthChanged() { root.queueLengthMoved() }
    // MPD answers `findadd`/`searchadd` with a bare OK, so a filter that matches
    // nothing is silent there. The bridge turns that silence into an ack, and the
    // footer repeats it instead of leaving the optimistic "appended" standing.
    function onLastAckChanged() {
      if (root.host && String(root.host.lastAck || "") !== "") root.flash(String(root.host.lastAck))
    }
  }

  // ----------------------------------------------------------------- frames
  // The root tabs, in the order the digits and `tab` walk them: what a tab
  // is called and which key reaches it (the key is the position, 1-based). One
  // table, because four things read it -- the chips, the digits, the tab ring and
  // the breadcrumb title -- and four copies of an order is how `8` stopped being
  // the radio tab once already. Chip and breadcrumb say the same word on purpose:
  // the chip is where the mouse is, the breadcrumb where the eye is after a jump.
  //
  // `start` sits at the end although it is the first screen: putting it in front
  // would renumber every digit (`1` is the queue, and that is muscle memory), so
  // it is reached by `0` -- the one digit the 1-based range leaves free -- and by
  // the tab ring. It is also where an empty player opens (see onOpenChanged).
  readonly property var tabOrder: [
    { key: "queue", label: "Queue" },
    { key: "search", label: "Search" },
    { key: "albums", label: "Albums" },
    { key: "artists", label: "Artists" },
    { key: "genres", label: "Genres" },
    { key: "files", label: "Library" },
    { key: "playlists", label: "Playlists" },
    { key: "radio", label: "Radio" },
    { key: "settings", label: "Settings" },
    { key: "start", label: "Start" }
  ]

  // The table entry for a tab key, or null for anything the table does not know.
  function tabEntry(key) {
    var wanted = String(key)
    for (var i = 0; i < root.tabOrder.length; i++)
      if (root.tabOrder[i].key === wanted) return root.tabOrder[i]
    return null
  }

  function rootFrameFor(tab) {
    var entry = root.tabEntry(tab)
    var title = entry ? String(entry.label) : ""
    if (tab === "queue") return { mode: "queue", title: title }
    if (tab === "search") return { mode: "search", title: title }
    if (tab === "albums") return { mode: "list", tag: "album", filter: [], title: title }
    if (tab === "artists") return { mode: "list", tag: "artist", filter: [], title: title }
    if (tab === "genres") return { mode: "list", tag: "genre", filter: [], title: title }
    if (tab === "files") return { mode: "files", path: "", title: title }
    if (tab === "settings") return { mode: "settings", title: title }
    // The station directory: a browse root like the others, but nothing under it
    // comes from MPD (see loadFrame).
    if (tab === "radio") return { mode: "radio", title: title }
    if (tab === "start") return { mode: "start", title: title }
    return { mode: "playlists", title: title }
  }

  function setTab(name, explicit) {
    root.note("setTab " + name + " (was " + root.tab + ", stack " + root.stack.length + ")")
    // What the field holds before the view changes: the search tab carries the
    // term along, every other tab is done with it.
    var carried = root.tab === "search" ? root.promptText : ""
    // The prompt and the local filter belong to the view being left, so they are
    // torn down *before* the stack moves. The stack change loads the new frame in
    // the same breath (onStackChanged), and a cleanup that ran afterwards replaced
    // the rows the new view had just bound -- in the settings tab that put the
    // file list where the settings belong, and the settings became unreachable.
    root.closePrompt()
    root.tab = String(name)
    root.closeDetails()
    root.sel = 0
    root.stack = [root.rootFrameFor(root.tab)]
    if (root.tab === "search") {
      root.openPrompt("search", carried, false, explicit)
      if (carried.trim() !== "") root.applySearch(carried)
    }
  }

  function pushFrame(nextFrame) {
    root.stack = root.stack.concat([nextFrame])
    root.sel = 0
    root.closeDetails()
  }

  function popFrame() {
    if (root.stack.length <= 1) return false
    root.stack = root.stack.slice(0, root.stack.length - 1)
    root.sel = 0
    root.closeDetails()
    return true
  }

  // The stack *under* the root tab. The root is named by its chip in the header,
  // so repeating it here would put the same word twice in one line -- and it is
  // the chip that stays visible when a deep list pushes the title around.
  function breadcrumb() {
    var bits = []
    for (var i = 1; i < root.stack.length; i++) bits.push(String(root.stack[i].title || ""))
    return bits.join("  ›  ")
  }

  // ------------------------------------------------------------------- radio
  //
  // The station directory: radio-browser.info, asked through the bridge's
  // `radio_search` query. It is a query like the library ones -- same id, same
  // channel, same generation -- but it takes no MPD connection and sends no MPD
  // command, so this tab works with the player down and can never change it.
  //
  // Browsing is the same browser as the library: the root offers a country list
  // and a genre list (local data, no question asked), a country or a genre opens
  // that narrowing's stations, and `/` searches stations by name. Nothing here
  // appends or plays on its own -- only `a` and enter do, exactly as in the
  // library.

  // What a station row says: the station and what it is -- never the URL, which
  // is the one thing a person cannot read anything from.
  function stationTitle(row) {
    if (!row) return ""
    var name = String(row.name || "").trim()
    if (name !== "") return name
    // A name the directory forgot: the address at least identifies the station.
    var url = String(row.url || row.url_resolved || "")
    var host = url.replace(/^https?:\/\//i, "").split("/")[0]
    return host !== "" ? host : url
  }

  function stationSub(row) {
    if (!row) return ""
    var bits = []
    var rate = Number(row.bitrate || 0)
    if (rate > 0) bits.push(rate + " kbps")
    if (String(row.codec || "") !== "") bits.push(String(row.codec))
    if (String(row.country || "") !== "") bits.push(String(row.country))
    // The directory really does list one station per relay (Swiss Groove arrived
    // as relay1 and relay2). The rows are merged rather than repeated, and the
    // count says the merge happened.
    if (Number(row.streams || 1) > 1) bits.push(Number(row.streams) + " streams")
    return bits.join("  ·  ")
  }

  // A station row, as the list draws it. The directory sends ten fields and no
  // `type` -- and `type` is the one field the list knows a row by: the delegate
  // reads it (`rowType`) and every column switches on it (rowTitle, rowSub,
  // rowRight). Handed over as they arrived, the stations were drawn as blank
  // rows while the count above them said "50 stations" -- the answer was in the
  // list, nothing named it. So every station row is built here, and the fields
  // are the directory's own: name, url_resolved and url (the address that
  // plays), codec, bitrate (the number -- rowSub formats it), country,
  // countrycode, votes, streams, tags. `type` is *added*, nothing is
  // reformatted away, and it is set last so a row that carries its own `type`
  // cannot take the list's off it.
  function stationRow(row) {
    if (!row || typeof row !== "object") return null
    var out = { type: "radioStation" }
    for (var k in row) out[k] = row[k]
    out.type = "radioStation"
    // The address the row plays: whatever the directory resolved, or the raw
    // `url` when there is none -- the merged row kept its pick.
    out.url = String(row.url_resolved || row.url || "")
    return out
  }

  // One station, however many relays the directory lists: merged by name and
  // country, and the row that survives is the one with the most votes -- the
  // station the directory's own users listen to. Merging is case-insensitive:
  // the same station arrives spelled "Groove Salad" and "groove salad". What it
  // returns are station rows (`stationRow`), which is the only shape the list
  // can draw -- this is the one place a station becomes a row.
  function dedupeStations(list) {
    var out = []
    var at = ({})
    for (var i = 0; i < (list || []).length; i++) {
      var row = list[i]
      if (!row || typeof row !== "object") continue
      var url = String(row.url_resolved || row.url || "")
      if (url === "") continue
      var name = String(row.name || "").trim()
      // A missing name is not a station name: two nameless rows are two
      // different streams, not one station listed twice.
      var key = name === "" ? "url:" + url
        : "n:" + name.toLowerCase() + "|c:" + String(row.country || "").toLowerCase()
      var seen = at[key]
      if (seen === undefined) {
        var first = {}
        for (var k in row) first[k] = row[k]
        first.url = url
        first.streams = 1
        out.push(first)
        at[key] = out.length - 1
        continue
      }
      var kept = out[seen]
      var count = Number(kept.streams || 1) + 1
      if (Number(row.votes || 0) > Number(kept.votes || 0)) {
        for (var k2 in row) kept[k2] = row[k2]
        kept.url = url
      }
      kept.streams = count
    }
    // The merge runs on the directory's own objects; what leaves here are the
    // rows the list draws. Without the type every station came through as the
    // raw answer and the list stayed blank under a correct count.
    return out.map(root.stationRow)
  }

  // A stream is an address in the queue, not a file in the library: its `file`
  // is the http(s) URL itself. Everything the display does about streams starts
  // here (the widget has the same test for the bar, the card and the band).
  function isStream(row) {
    return !!row && /^https?:\/\//i.test(String(row.file || ""))
  }

  // Is what is playing right now a stream? The widget holds the song; the seek
  // keys ask here, because seeking a live stream is meaningless.
  function streamPlaying() {
    return !!(root.host && root.host.isStream === true)
  }

  // The radio frames together: they are the ones the directory answers and the
  // player does not (loadFrame, and the empty-list line).
  function radioFrame() {
    return String(root.frameMode).indexOf("radio") === 0
  }

  // The countries offered for browsing. A curated list, not a directory call:
  // the bridge has no op for `/json/countries`, the codes are the ones the
  // search takes, and a list of two hundred is not something to walk with j/k.
  function radioCountries() {
    return [
      { type: "radio", nav: "country", code: "AR", title: "Argentina" },
      { type: "radio", nav: "country", code: "AU", title: "Australia" },
      { type: "radio", nav: "country", code: "AT", title: "Austria" },
      { type: "radio", nav: "country", code: "BE", title: "Belgium" },
      { type: "radio", nav: "country", code: "BR", title: "Brazil" },
      { type: "radio", nav: "country", code: "CA", title: "Canada" },
      { type: "radio", nav: "country", code: "CZ", title: "Czechia" },
      { type: "radio", nav: "country", code: "DK", title: "Denmark" },
      { type: "radio", nav: "country", code: "FI", title: "Finland" },
      { type: "radio", nav: "country", code: "FR", title: "France" },
      { type: "radio", nav: "country", code: "DE", title: "Germany" },
      { type: "radio", nav: "country", code: "GR", title: "Greece" },
      { type: "radio", nav: "country", code: "HU", title: "Hungary" },
      { type: "radio", nav: "country", code: "IE", title: "Ireland" },
      { type: "radio", nav: "country", code: "IT", title: "Italy" },
      { type: "radio", nav: "country", code: "JP", title: "Japan" },
      { type: "radio", nav: "country", code: "MX", title: "Mexico" },
      { type: "radio", nav: "country", code: "NL", title: "Netherlands" },
      { type: "radio", nav: "country", code: "NZ", title: "New Zealand" },
      { type: "radio", nav: "country", code: "NO", title: "Norway" },
      { type: "radio", nav: "country", code: "PL", title: "Poland" },
      { type: "radio", nav: "country", code: "PT", title: "Portugal" },
      { type: "radio", nav: "country", code: "RO", title: "Romania" },
      { type: "radio", nav: "country", code: "RU", title: "Russia" },
      { type: "radio", nav: "country", code: "ES", title: "Spain" },
      { type: "radio", nav: "country", code: "SE", title: "Sweden" },
      { type: "radio", nav: "country", code: "CH", title: "Switzerland" },
      { type: "radio", nav: "country", code: "UA", title: "Ukraine" },
      { type: "radio", nav: "country", code: "GB", title: "United Kingdom" },
      { type: "radio", nav: "country", code: "US", title: "United States" }
    ]
  }

  // The tags offered for browsing, in the spelling the directory uses them.
  function radioGenres() {
    return ["80s", "90s", "ambient", "blues", "chillout", "classical", "country",
            "dance", "electronic", "folk", "funk", "hiphop", "house", "jazz",
            "lounge", "metal", "news", "oldies", "pop", "reggae", "rock", "soul",
            "talk", "techno", "top40", "world"].map(function (tag) {
      return { type: "radio", nav: "genre", value: tag, title: tag }
    })
  }

  // The three ways into the directory, as the rows of the browse root.
  function radioRowsFor(mode) {
    if (String(mode) === "radioCountries") return root.radioCountries()
    if (String(mode) === "radioGenres") return root.radioGenres()
    return [
      { type: "radio", nav: "countries", title: "By country",
        hint: "pick a country, then one of its stations" },
      { type: "radio", nav: "genres", title: "By genre",
        hint: "jazz, classical, talk … — stations by tag" },
      { type: "radio", nav: "search", title: "Search stations",
        hint: "enter opens the field — or press / anywhere in this tab" }
    ]
  }

  // The station search frame. One frame, replaced while the user keeps typing,
  // exactly like applySearch -- otherwise the way back collects one frame per
  // keystroke.
  function applyRadioSearch(term) {
    var trimmed = String(term || "").trim()
    var nextFrame = { mode: "radioStations", search: trimmed,
                      title: trimmed === "" ? "Radio" : "Radio: " + trimmed }
    var top = root.topFrame()
    if (top && String(top.mode) === "radioStations") {
      root.sel = 0
      root.closeDetails()
      root.stack = root.stack.slice(0, root.stack.length - 1).concat([nextFrame])
      return
    }
    if (trimmed === "") return
    root.pushFrame(nextFrame)
  }

  // A station is in nobody's library, so there is nothing for MPD to look up --
  // the pane can only repeat what the row already carries. That is worth doing
  // (bitrate, codec, country, votes, tags) instead of asking after a URL.
  function stationDetail(row) {
    if (!row) return null
    var out = { type: "radioStation" }
    if (root.stationTitle(row) !== "") out.name = root.stationTitle(row)
    var stream = String(row.url_resolved || row.url || "")
    if (stream !== "") out.url = stream
    if (String(row.tags || "") !== "") out.tags = String(row.tags)
    if (String(row.codec || "") !== "") out.codec = String(row.codec)
    var rate = Number(row.bitrate || 0)
    if (rate > 0) out.bitrate = rate + " kbps"
    if (String(row.country || "") !== "") out.country = String(row.country)
    if (Number(row.votes || 0) > 0) out.votes = Number(row.votes)
    if (Number(row.streams || 1) > 1) out.streams = Number(row.streams)
    if (String(row.homepage || "") !== "") out.homepage = String(row.homepage)
    return out
  }

  // ----------------------------------------------------------------- loading
  //
  // One generation per load: MPD answers asynchronously and the user can move
  // on (or the queue can change) before a reply lands, so a reply from an older
  // generation is dropped rather than painted over the frame that is showing.
  // Without this, rows and info came from different lists.
  property int loadGeneration: 0
  property int sentQueries: 0
  property int answeredLoads: 0
  property int staleAnswers: 0

  function loadFrame(which) {
    if (root.stack.length === 0) { root.stack = [root.rootFrameFor(root.tab)]; return }

    var f = (which !== undefined && which !== null) ? which : root.frame
    if (!f) return
    var mode = String(f.mode || "")

    // The carry belongs to the list that is being re-read: the queue (a row can
    // be consumed while it is re-read) and a saved playlist (a deleted row lets
    // the next one slide into its place). Every other load starts without it,
    // so a queue reload's cursor wish cannot land on another tab's list.
    var carrying = (mode === "queue" || mode === "plist") && root.loadedFrame === f
    if (!carrying) root.carrySel = null
    // A reload of the list that is on screen: remember the row under the cursor
    // before the new list replaces it. By song id, because positions move as soon as
    // `consume` takes a row out; the index is the fallback for a row that is gone
    // (a playlist row has no id, so there the index is the answer).
    if (carrying && root.rows.length > 0) {
      var under = root.rows[root.sel]
      root.carrySel = {
        id: (under && under.id !== undefined) ? Number(under.id) : -1,
        index: root.sel
      }
    }

    // The settings tab needs no server: reachable even while MPD is down. The
    // generation goes up here too -- otherwise the answer to a query from the tab
    // the user just left lands afterwards and paints its rows over these.
    if (mode === "settings") {
      root.loadGeneration = root.loadGeneration + 1
      root.loading = false
      // Bound, not copied: a changed value should show in the row immediately.
      root.rows = Qt.binding(function() { return root.settingRows })
      root.sel = root.firstSelectable(0)
      root.setInfo("")
      return
    }

    // The browse lists of the station directory need no server at all: they are
    // local data. Same two reasons as the settings branch -- the generation goes
    // up (so an answer from the view the user just left is dropped), and the rows
    // are bound rather than copied.
    if (mode === "radio" || mode === "radioCountries" || mode === "radioGenres") {
      root.loadGeneration = root.loadGeneration + 1
      root.loading = false
      root.rows = Qt.binding(function() { return root.radioRowsFor(mode) })
      root.sel = root.firstSelectable(0)
      root.setInfo("")
      return
    }

    // A station list is not MPD's either: the bridge asks the public directory
    // and sends no MPD command, so it is readable with the player down -- and
    // saying "no connection to MPD" over it would be a lie.
    if (!root.up && mode !== "radioStations") {
      // Same two reasons as the settings branch: the generation goes up, so an
      // answer from the load that was still in flight is dropped instead of
      // painted into a view that just said it has no connection -- and the
      // loading line is taken down, or the panel sits on "loading …" forever.
      root.loadGeneration = root.loadGeneration + 1
      root.loading = false
      root.carrySel = null
      root.rows = []
      root.setInfo("no connection to MPD")
      return
    }

    var gen = ++root.loadGeneration
    var term = String(f.term || "").trim()
    root.note("load frame=" + mode + " gen=" + gen + " tag=" + String(f.tag || "") + " term=" + term)

    if (mode === "search" && term === "") {
      // Same reason as the settings branch: drop anything still in flight.
      root.loadGeneration = root.loadGeneration + 1
      root.rows = []
      root.loading = false
      // No "type a term" line here: the field's placeholder and the empty list
      // already say it, and the footer keeps its hint.
      root.setInfo("")
      return
    }

    root.loading = true

    // The start screen is three questions, not one: it builds its rows itself and
    // paints them once every answer is in (see loadStart).
    if (mode === "start") { root.loadStart(gen); return }
    // A section of the start screen, without the cut: the same question, no limit
    // worth speaking of, the same rows.
    if (mode === "startList") { root.loadStartList(f, gen); return }

    function answer(list, error) {
      if (gen !== root.loadGeneration) { root.staleAnswers++; return }
      root.answeredLoads++
      if (error !== "") {
        root.loading = false
        // A reload that failed has no list to carry the cursor into.
        root.carrySel = null
        root.setInfo(error)
        return
      }
      // A search takes three steps, not one: the hits, then one `count` per
      // artist and album group, then the paint. The number beside a group is the
      // size of what `a` appends, and that is a different number from the hits
      // that put the group there -- a search for "southbound" showed "Thin Lizzy
      // 1 tracks" and appended all 137 (see loadSearch).
      if (mode === "search") { root.loadSearch(list || [], gen, f); return }
      // A station list is merged -- one row per station, not one per relay
      // (dedupeStations) -- and it comes back as station rows already
      // (`stationRow`), typed, because the list draws a row by its type: the
      // directory's own answer carried none, so the rows stayed blank while the
      // count said "50 stations".
      root.allRows = (mode === "radioStations") ? root.dedupeStations(list)
        : (list || [])
      root.presentRows(mode, f, list)
    }

    root.sentQueries++
    if (mode === "queue") { host.query("queue", { limit: 2000 }, "list", answer); return }
    if (mode === "search") { host.query("search", { term: term, limit: 800 }, "list", answer); return }
    if (mode === "list") {
      host.query("list", { tag: String(f.tag || "album"), filter: f.filter || [],
                           search: String(f.search || ""), limit: 3000 }, "list", answer)
      return
    }
    if (mode === "find") {
      host.query("find", { filter: f.filter || [], sort: String(f.sort || ""), limit: 3000 }, "list", answer)
      return
    }
    if (mode === "files") {
      host.query("lsinfo", { path: String(f.path || ""), limit: 2000 }, "list", answer)
      return
    }
    if (mode === "playlists") { host.query("listplaylists", { limit: 500 }, "list", answer); return }
    if (mode === "plist") {
      host.query("playlist", { name: String(f.name || ""), limit: 3000 }, "list", answer)
      return
    }
    if (mode === "radioStations") {
      // One question to the public directory through the bridge. No MPD
      // connection is taken for it and no MPD command is sent -- which is why
      // this frame loads without `root.up` (see above).
      host.query("radio_search",
                 { search: String(f.search || ""), country: String(f.country || ""),
                   tag: String(f.tag || ""), limit: 50 },
                 "radio", answer)
      return
    }

    root.loading = false
    root.rows = []
    root.setInfo("unknown view: " + mode)
  }

  // ----------------------------------------------------------------- stars
  // The list is loaded once, by the widget that owns it (see its favSet): the
  // panel only asks it to look again, which is what the delayed reload after a
  // toggle does as well.
  function loadFavorites() {
    if (!root.up) return
    if (root.host && root.host.loadFavorites) root.host.loadFavorites()
  }

  function isFavorite(row) {
    if (!row) return false
    var uri = String(row.file || "")
    if (uri === "") return false
    if (root.host && root.host.isFavorite) return root.host.isFavorite(uri) === true
    return root.favSet[uri] === true
  }

  // `f`: one star for the row under the cursor. An album row stars the record --
  // the filter, not the one track the row carries -- a track row stars the track.
  function toggleFavorite() {
    var row = root.rows[root.sel]
    if (!row || !root.isSelectable(row)) return
    var uri = String(row.file || "")
    if (row.type === "startAlbum") {
      // The album is a filter, so the album is the panel's business: only it
      // knows what a record row stands for.
      var on = !root.isFavorite(row)
      var filter = [["album", String(row.album || "")]]
      if (String(row.albumartist || "") !== "")
        filter.push(["albumartist", String(row.albumartist)])
      host.mutation("favoritefilter", { filter: filter, on: on })
      root.flash(on ? "album in favorites" : "album out of favorites")
      favTimer.restart()
      return
    }
    if (uri === "") return
    // One track: the widget sets it, so the click and the cards' star are the
    // same write and the same optimistic glyph.
    var state = host.toggleFavorite ? host.toggleFavorite(uri) : null
    if (state === null || state === undefined) { root.flash("not connected"); return }
    root.flash(state ? "in favorites" : "out of favorites")
  }

  // ------------------------------------------------------------------- start
  //
  // What an empty player opens on. Four sections, each answering a question a
  // person actually has with nothing queued:
  //
  //   new in the library   what did I just put in here (added-since, MPD 0.24)
  //   recently played      what did I play last (a 20-entry cache, no server)
  //   random               what have I forgotten (never one already above)
  //   genres              where else could I go (with the size of each)
  //
  // A section whose answer is empty is left out instead of drawn as a dead
  // heading. The recent list is the only thing stored, it is a cache, and it says
  // so in `kokko_mpd/recent.py` (RECENT_LIMIT).
  // How the screen is built: five switches and one row count, set in the settings
  // tab (tab 9) and owned by the widget (BarWidget.startNew ... startRows). The
  // fallbacks are manifest.json's defaults, so a host without them -- an older
  // widget, the test model -- draws the screen this always drew.
  readonly property bool startNewOn: !root.host || root.host.startNew !== false
  readonly property bool startRecentOn: !root.host || root.host.startRecent !== false
  readonly property bool startFavoritesOn: !root.host || root.host.startFavorites !== false
  readonly property bool startRandomOn: !root.host || root.host.startRandom !== false
  readonly property bool startGenresOn: !root.host || root.host.startGenres !== false
  readonly property int startRowCount: {
    var h = root.host
    var n = Number(h && h.startRows !== undefined && h.startRows !== null ? h.startRows : 3)
    if (isNaN(n)) n = 3
    return Math.max(1, Math.min(6, Math.round(n)))
  }
  // The one section that is not a list of albums: two genre rows are a choice,
  // three are a list. They stay at two whatever the number says.
  readonly property int startGenreRows: Math.min(2, root.startRowCount)
  // What the screen can hold, measured instead of assumed. The setting above says
  // how many rows a section *may* have; the list's own height says how many
  // sections there is room for. Without this, five sections of three rows came to
  // 565 px in a 360 px list under the player band, and the last section was cut
  // in half at the fold.
  property real startHeight: 0
  readonly property real startRowH: Style.space(27)
  readonly property real startHeaderH: Style.space(29)
  readonly property real startGapH: Style.space(1)
  // Before the first layout pass there is no height yet; this is what fits under
  // the player band, so the first paint is not the one that overflows.
  readonly property real startFallbackH: Style.space(360)
  // Genres are picked from a wider pool and then counted: 228 genre names in this
  // library include "Singer & Songwriter" with one track, and three of those are a
  // decoration, not a way in. The largest of eight candidates are the section.
  readonly property int startGenrePool: 8
  // Nothing switched on is a setting, not an empty library: the screen says where
  // the switch is instead of standing empty (see startRows).
  readonly property bool startAllOff: !root.startNewOn && !root.startRecentOn
    && !root.startFavoritesOn && !root.startRandomOn && !root.startGenresOn

  // YYYY-MM-DD, the form MPD's added-since takes.
  function isoDay(daysAgo) {
    var d = new Date(Date.now() - daysAgo * 86400000)
    function two(n) { return (n < 10 ? "0" : "") + n }
    return d.getFullYear() + "-" + two(d.getMonth() + 1) + "-" + two(d.getDate())
  }

  // "2 h ago" -- the recent cache keeps a moment, not a clock reading.
  function ago(at) {
    var secs = Math.floor(Date.now() / 1000) - Number(at || 0)
    if (!isFinite(secs) || secs < 0) return ""
    if (secs < 90) return "just now"
    var mins = Math.floor(secs / 60)
    if (mins < 60) return mins + " min ago"
    var hours = Math.floor(mins / 60)
    if (hours < 24) return hours + " h ago"
    var days = Math.floor(hours / 24)
    if (days === 1) return "yesterday"
    if (days < 14) return days + " days ago"
    return Math.floor(days / 7) + " weeks ago"
  }

  function loadStart(gen) {
    var year = (new Date()).getFullYear()
    var parts = { added: [], recent: [], released: [], albums: [], genres: [],
                  favs: [], picks: [], counts: [], genreNames: [], left: 0 }
    function one(slot, rows, error) {
      parts[slot] = (error === "" && rows) ? rows : []
      parts.left = parts.left - 1
      if (parts.left > 0) return
      if (gen !== root.loadGeneration) { root.staleAnswers = root.staleAnswers + 1; return }
      root.startPicksStage(gen, parts)
    }
    // One question, counted: `left` is how many answers this screen is still
    // waiting for, so a switched-off section cannot leave it waiting forever.
    function ask(slot, kind, args, channel) {
      parts.left = parts.left + 1
      host.query(kind, args, channel, function(rows, error) { one(slot, rows, error) })
    }
    // "New here" is the question people ask; the year answer is the fallback for
    // a library that was added in one go, where nothing is recent. On a server
    // before 0.24 the first one is refused and the second carries the section.
    //
    // Only what is switched on is asked (settings tab, 9). A section that is off
    // costs no round trip -- and the two `list ... limit 3000` behind Random and
    // Genres are the expensive ones on a library this size.
    if (root.startNewOn) {
      ask("added", "find", { added_since: root.isoDay(60), sort: "added", limit: 400 },
          "start:added")
    }
    if (root.startRecentOn)
      ask("recent", "recent", {}, "start:recent")
    if (root.startNewOn) {
      ask("released", "find", { regex: [["date", "^(" + (year - 1) + "|" + year + ")"]],
                                sort: "date", limit: 300 }, "start:released")
    }
    if (root.startRandomOn)
      ask("albums", "list", { tag: "album", limit: 3000 }, "start:albums")
    if (root.startGenresOn)
      ask("genres", "list", { tag: "genre", limit: 3000 }, "start:genres")
    // The list the user built. Asked last: the library questions keep their order,
    // so this one can be the slowest without holding the screen back.
    if (root.startFavoritesOn)
      ask("favs", "favorites", { limit: 400 }, "start:favorites")
    // Nothing switched on: no answers are coming, so paint now.
    if (parts.left === 0) root.paintStart(gen, parts)
  }

  // One row per album from a song list, walked from the front (`newestFirst`) or
  // from the back. The songs arrive sorted -- by Date ascending from the year
  // answer, by `added` descending from the library one -- so this only has to
  // know which end is the new one.
  function startAlbumsFrom(songs, limit, newestFirst) {
    var out = []
    var seen = ({})
    var list = songs || []
    var i = newestFirst ? 0 : list.length - 1
    var step = newestFirst ? 1 : -1
    while (i >= 0 && i < list.length && out.length < limit) {
      var s = list[i] || {}
      var album = String(s.album || "")
      if (album !== "") {
        var key = album + "\u0000" + String(s.albumartist || s.artist || "")
        if (seen[key] !== true) { seen[key] = true; out.push(root.startAlbumRow(s)) }
      }
      i += step
    }
    return out
  }

  // Stage two: the size of each genre (one `count` for all of them) and the album
  // behind each pick. `list album` answers with names only -- no artist, no file,
  // and without a file there is no cover -- so a pick costs one query.
  function startPicksStage(gen, parts) {
    var used = ({})
    function mark(row) {
      var album = String((row && row.album) || "")
      if (album === "") return
      used[album] = true
    }
    root.startAlbumsFrom(parts.added, root.startRowCount, true).forEach(mark)
    root.startAlbumsFrom(parts.released, root.startRowCount, false).forEach(mark)
    var recentRows = (parts.recent || []).slice(0, root.startRowCount)
    recentRows.forEach(mark)

    var allGenres = parts.genres || []
    var pool = []
    for (var g = 0; g < 60 && allGenres.length > 0 && pool.length < root.startGenrePool; g++) {
      var gname = String((allGenres[Math.floor(Math.random() * allGenres.length)] || {}).value || "")
      if (gname !== "" && pool.indexOf(gname) < 0) pool.push(gname)
    }
    parts.genrePool = pool
    parts.genreNames = []

    var all = parts.albums || []
    var names = []
    for (var i = 0; i < 80 && names.length < root.startRowCount && all.length > 0; i++) {
      var pick = String((all[Math.floor(Math.random() * all.length)] || {}).value || "")
      if (pick === "" || names.indexOf(pick) >= 0 || used[pick] === true) continue
      names.push(pick)
    }
    parts.picks = []
    var left = names.length + (pool.length > 0 ? 1 : 0)
    if (left === 0) { root.paintStart(gen, parts); return }

    if (pool.length > 0) {
      var filters = []
      for (var f = 0; f < pool.length; f++)
        filters.push({ tag: "genre", value: pool[f] })
      host.query("counts", { filters: filters }, "start:counts",
                 function(rows, error) {
        // The pool is asked for its size, then the three biggest are the section:
        // a genre with one track is a fact, not an invitation.
        var sizes = (error === "" && rows) ? rows : []
        var ranked = []
        for (var k = 0; k < pool.length; k++) {
          var n = Number(sizes[k])
          if (isFinite(n) && n > 0) ranked.push({ name: pool[k], tracks: n })
        }
        ranked.sort(function(a, b) { return b.tracks - a.tracks })
        ranked = ranked.slice(0, root.startGenreRows)
        for (var q = 0; q < ranked.length; q++) {
          parts.genreNames.push(ranked[q].name)
          parts.counts.push(ranked[q].tracks)
        }
        left = left - 1
        if (left === 0) root.paintStart(gen, parts)
      })
    }
    for (var j = 0; j < names.length; j++) (function(slot, albumName) {
      parts.picks[slot] = { value: albumName }
      host.query("find", { filter: [["album", albumName]], limit: 1 }, "start:pick" + slot,
        function(rows, error) {
          if (error === "" && rows && rows.length > 0) parts.picks[slot] = rows[0]
          left = left - 1
          if (left === 0) root.paintStart(gen, parts)
        })
    })(j, names[j])
  }

  function loadStartList(f, gen) {
    var section = String(f.section || "new")
    root.loading = true
    function answer(list, error) {
      if (gen !== root.loadGeneration) { root.staleAnswers++; return }
      root.loading = false
      if (error !== "") { root.setInfo(error); return }
      var rows = []
      if (section === "favorites") {
        // The whole playlist, newest first -- the same order the section shows,
        // so opening the door continues the list instead of reversing it.
        var favAll = list || []
        for (var fv = favAll.length - 1; fv >= 0; fv--) {
          var favTrack = root.startTrackRow(favAll[fv] || {})
          if (favTrack.file !== "") rows.push(favTrack)
        }
      } else if (section === "recent") {
        var cache = list || []
        for (var i = 0; i < cache.length; i++) {
          var rec = cache[i] || {}
          if (String(rec.album || "") === "") continue
          var row = root.startAlbumRow(rec)
          row.when = root.ago(rec.at)
          rows.push(row)
        }
      } else if (section === "released") {
        rows = root.startAlbumsFrom(list, 400, false)
      } else {
        rows = root.startAlbumsFrom(list, 400, true)
      }
      root.allRows = rows
      root.presentRows("startList", f, rows)
    }
    var year = (new Date()).getFullYear()
    if (section === "favorites") {
      host.query("favorites", { limit: 400 }, "list", answer)
      return
    }
    if (section === "recent") { host.query("recent", {}, "list", answer); return }
    if (section === "released") {
      host.query("find", { regex: [["date", "^(" + (year - 1) + "|" + year + ")"]],
                           sort: "date", limit: 600 }, "list", answer)
      return
    }
    host.query("find", { added_since: root.isoDay(60), sort: "added", limit: 600 },
               "list", answer)
  }

  function paintStart(gen, parts) {
    if (gen !== root.loadGeneration) { root.staleAnswers = root.staleAnswers + 1; return }
    var rows = root.startRows(parts)
    root.allRows = rows
    root.presentRows("start", root.frame, rows)
  }

  // How many rows a section may have and how many sections the screen may show.
  // The setting is a maximum; the list's height is the truth. Whole sections in
  // priority order -- a section with one row left is not a section, so the screen
  // drops the last ones instead of shrinking every one of them to nothing.
  function startFitting(sections) {
    var setting = root.startRowCount
    if (sections <= 0) return { per: setting, keep: 0 }
    var room = root.startHeight > 0 ? root.startHeight : root.startFallbackH
    function perFor(n) {
      if (n <= 0) return setting
      var space = room - n * root.startHeaderH
      if (space <= 0) return 0
      return Math.floor(space / (n * (root.startRowH + root.startGapH)))
    }
    // Two rows is the least a section can show and still be one -- unless the
    // setting itself asks for one, in which case compact is the point.
    var floorRows = Math.min(2, setting)
    var keep = sections
    while (keep > 1 && perFor(keep) < floorRows) keep = keep - 1
    var per = perFor(keep)
    if (per < 1) per = 1
    return { per: Math.min(setting, per), keep: keep }
  }

  function startRows(parts) {
    // Every section is built to the setting's maximum first; what the screen can
    // hold is decided afterwards, by startFitting.
    var sections = []
    function section(label, rows, door, tab, counted) {
      if (!rows || rows.length === 0) return
      sections.push({ label: label, rows: rows, door: door || null, tab: tab || "",
                      counted: counted !== false })
    }

    if (root.startNewOn) {
      var added = root.startAlbumsFrom(parts.added, root.startRowCount, true)
      if (added.length > 0) {
        section("New in the library", added,
                { mode: "startList", section: "new", title: "New in the library" })
      } else {
        var released = root.startAlbumsFrom(parts.released, root.startRowCount, false)
        if (released.length > 0) {
          section("New releases", released,
                  { mode: "startList", section: "released", title: "New releases" })
        }
      }
    }

    var recent = []
    var cache = root.startRecentOn ? (parts.recent || []) : []
    for (var r = 0; r < cache.length && recent.length < root.startRowCount; r++) {
      var rec = cache[r] || {}
      if (String(rec.album || "") === "") continue
      var row = root.startAlbumRow(rec)
      row.when = root.ago(rec.at)
      recent.push(row)
    }
    section("Recently played", recent,
            { mode: "startList", section: "recent", title: "Recently played" })

    // Favourites: the tracks the user starred, newest first (the playlist appends,
    // so the newest star is its last row). Track rows, not album rows -- `enter`
    // has to play exactly the track that was starred, and the album it came from
    // is what `l` opens (docs/mockups/fav-6 shows the album version as the one
    // that reads like a second "Recently played").
    var favs = []
    var favSrc = root.startFavoritesOn ? (parts.favs || []) : []
    for (var fav = favSrc.length - 1; fav >= 0 && favs.length < root.startRowCount; fav--) {
      var favRow = root.startTrackRow(favSrc[fav] || {})
      if (favRow.file !== "") favs.push(favRow)
    }
    section("Favorites", favs,
            { mode: "startList", section: "favorites", title: "Favorites" })

    // Genres before Random: when the room runs out, "what else is there" is worth
    // more than one more coincidence. Both stay behind their switch.
    var names = root.startGenresOn ? (parts.genreNames || []) : []
    var counts = parts.counts || []
    var genreRows = []
    for (var q = 0; q < names.length; q++) {
      var n = Number(counts[q])
      genreRows.push({ type: "startGenre", title: names[q], genre: names[q],
                       tracks: (isFinite(n) && n > 0) ? n : 0 })
    }
    section("Genres", genreRows, null, "genres", false)

    var picks = root.startRandomOn ? (parts.picks || []) : []
    var pickRows = []
    for (var p = 0; p < picks.length; p++) pickRows.push(root.startAlbumRow(picks[p] || {}))
    section("Random", pickRows)

    var fit = root.startFitting(sections.length)
    var rows = []
    for (var s = 0; s < sections.length && s < fit.keep; s++) {
      var sec = sections[s]
      var take = Math.min(fit.per, sec.rows.length)
      if (sec.tab === "genres") take = Math.min(take, root.startGenreRows)
      if (take <= 0) continue
      var arrow = (sec.door || sec.tab !== "") ? "  ›" : ""
      var title = sec.counted ? (sec.label + " · " + take + arrow) : (sec.label + arrow)
      rows.push({ type: "header", title: title, door: sec.door, tab: sec.tab })
      for (var i = 0; i < take; i++) rows.push(sec.rows[i])
    }

    // Every switch off is a setting, not an empty library -- so the screen says
    // where the switch is instead of standing empty. An empty *library* still
    // paints nothing: that is information, and no setting causes it.
    if (rows.length === 0 && root.startAllOff)
      rows.push({ type: "header", title: "every section is off — 9 opens the settings" })
    return rows
  }

  // One album row of the start screen. `album` and `albumartist` are what the
  // filters and the cover need; `title` is what the list draws.
  function startAlbumRow(song) {
    var album = String(song.album || song.value || "")
    // A `Date` of "0000" is a tag that exists and says nothing -- printed as a year
    // it reads like a bug in the screen.
    var year = String(song.date || "").slice(0, 4)
    if (!/[1-9]/.test(year)) year = ""
    return {
      type: "startAlbum", title: album, album: album,
      albumartist: String(song.albumartist || song.artist || ""),
      year: year,
      file: String(song.file || "")
    }
  }

  // One starred track on the start screen: the title is the track itself, the
  // second line is where it comes from, and `file` is the row -- so `enter`
  // plays that track, `a` appends it, `f` takes the star off again.
  function startTrackRow(song) {
    var file = String(song.file || "")
    var title = String(song.title || "")
    if (title === "" && file !== "")
      title = (root.host && root.host.basename) ? String(root.host.basename(file)) : file
    return {
      type: "startTrack", title: title,
      artist: String(song.artist || ""),
      album: String(song.album || ""),
      albumartist: String(song.albumartist || ""),
      time: String(song.time || ""),
      file: file
    }
  }

  // One level deeper from the start screen: an album's tracks, or a genre's albums.
  function openStartRow(row) {
    if (!row) return
    if (row.type === "startTrack") {
      // A starred track opens the record it came from: the row has no cover of
      // its own to show, and the album is what the user starred it from.
      var favAlbum = String(row.album || "")
      if (favAlbum === "") return
      var favFilter = [["album", favAlbum]]
      if (String(row.albumartist || "") !== "")
        favFilter.push(["albumartist", String(row.albumartist)])
      root.pushFrame({ mode: "find", title: favAlbum + " — tracks", sort: "track",
                       album: favAlbum, filter: favFilter })
      return
    }
    if (row.type === "startAlbum") {
      var album = String(row.album || "")
      var filter = [["album", album]]
      if (String(row.albumartist || "") !== "")
        filter.push(["albumartist", String(row.albumartist)])
      root.pushFrame({ mode: "find", title: album + " — tracks", sort: "track",
                       album: album, filter: filter })
    } else if (row.type === "startGenre") {
      root.pushFrame({ mode: "list", tag: "album", title: String(row.genre || ""),
                       filter: [["genre", String(row.genre || "")]] })
    }
  }

  // The hits of a search, painted once their group counts are back.
  //
  // The groups are what a search actually offers -- "that artist", "that album",
  // added in one go -- so the number on a group row has to be the size of the
  // append `a` performs, not the number of hits that produced the row. `count`
  // costs a few milliseconds and the pane asks only about the groups it draws
  // (thirty artists and thirty albums at most), so the list arrives complete
  // instead of growing a second number a moment later.
  function loadSearch(hits, gen, f) {
    var rows = root.groupHits(hits)
    var filters = []
    for (var i = 0; i < rows.length; i++) {
      if (String(rows[i].type) !== "group") continue
      filters.push({ tag: String(rows[i].kind || ""), value: String(rows[i].value || "") })
    }

    function paint() {
      root.allRows = rows
      root.presentRows("search", f, hits)
    }

    // Nothing to count: no hits, or hits whose artist/album tags are empty. The
    // tracks are the whole answer then, and they can go on screen at once.
    if (filters.length === 0) { paint(); return }

    host.query("counts", { filters: filters }, "counts", function(totals, error) {
      // A newer search has taken the screen: these numbers belong to a list
      // nobody is looking at any more, and painting them would replace the rows
      // that are. Same rule as every other answer.
      if (gen !== root.loadGeneration) { root.staleAnswers++; return }
      var counts = (error === "" && totals) ? totals : []
      var at = 0
      for (var r = 0; r < rows.length; r++) {
        if (String(rows[r].type) !== "group") continue
        var total = Number(counts[at])
        at++
        // A refused count stays absent, and rowRight then says how many hits the
        // row stands for -- which is true -- instead of a wrong track number.
        if (isFinite(total) && total > 0) rows[r].total = total
      }
      paint()
    })
  }

  // The last step of every load: the rows go on screen, the selection lands
  // where it was told to, and the footer says what is on screen. Its own
  // function because a search paints a step later than it loads (loadSearch).
  function presentRows(mode, f, list) {
    root.loading = false
    root.rows = root.allRows
    // A filter that is still set (Dateien/Playlists) applies to the list that just
    // arrived -- and then shows its own count instead of the frame's.
    if (root.filterText !== "") root.refreshFilteredRows()
    // Leaving the field with ↑ lands at the bottom of the list, with ↓ at the
    // top; the load itself only knows "first hit", so the wish rides along here.
    if (root.pendingSelect === "last") { root.sel = root.lastSelectable(); root.pendingSelect = "" }
    else if (root.carrySel !== null) {
      // The list was re-read under the cursor (see carrySel): it stays on its row
      // -- and the view follows it there, centred. Replacing the model array
      // leaves the list at the top; without this the cursor is right and the
      // screen shows row one.
      root.sel = root.carriedSelection()
      root.carrySel = null
      root.centerOn(root.sel)
      if (root.pendingSelect === "first") root.pendingSelect = ""
    }
    else {
      root.sel = root.firstSelectable(0)
      // A heading can be a door, and the first heading is the first row -- but
      // landing there would make `enter` open a list on a screen whose job is to
      // play something. The cursor starts on the first album.
      if ((mode === "start" || mode === "startList") && root.rows[root.sel]
          && String(root.rows[root.sel].type || "") === "header")
        root.sel = root.firstSelectable(root.sel + 1)
      if (root.pendingSelect === "first") root.pendingSelect = ""
    }
    root.loadedFrame = f
    // The radio answer is counted from the rows the list actually shows:
    // `dedupeStations` merges a station's relays into one row, so the directory's
    // own count said "3 stations" over two rows. Every other mode counts the
    // answer itself, as before.
    if (root.filterText === "")
      root.setInfo(root.infoFor(mode, f, mode === "radioStations" ? root.rows : list))

    // Opened on a long queue: put the selection on what is playing and scroll
    // there, so the list does not start somewhere the music is not.
    if (mode === "queue" && root.jumpToCurrent) {
      root.jumpToCurrent = false
      var here = root.currentIndex()
      if (here >= 0) {
        root.sel = here
        root.centerOn(here)
      }
    }

    // An artist (or genre) whose tracks carry no album tag has no album list to
    // show. Rather than leaving an empty frame -- a dead end right where the
    // user was looking for something to play -- fall back to the tracks.
    if (mode === "list" && root.rows.length === 0 && !f.search && (f.filter || []).length > 0) {
      var fallback = { mode: "find", title: String(f.title || "") + " — tracks",
                       sort: "track", filter: f.filter }
      root.stack = root.stack.slice(0, root.stack.length - 1).concat([fallback])
      return                        // the stack change loads the new frame
    }
  }

  function infoFor(mode, f, list) {
    var n = (list || []).length
    if (mode === "queue") return n + " entries"
    if (mode === "search") return n === 0
      ? "no hits for “" + String(f.term || "") + "” — try fewer words"
      : n + (n >= 800 ? "+" : "") + " hits for “" + String(f.term || "") + "”"
    if (mode === "list") return n + " entries"
    if (mode === "find") {
      // An album's own view says what it is: who made it, how much of it there
      // is, how long it runs. Every other track list just counts.
      if (f && String(f.album || "") !== "") {
        var bits = []
        var artist = root.albumFrameArtist
        if (artist !== "") bits.push(artist)
        bits.push(n + (n === 1 ? " track" : " tracks"))
        var total = 0
        for (var i = 0; i < n; i++) {
          var t = Number((list || [])[i].time || 0)
          if (isFinite(t) && t > 0) total += t
        }
        if (total > 0 && root.host) bits.push(root.host.formatTime(Math.round(total)))
        return bits.join("  ·  ")
      }
      return n + " tracks"
    }
    if (mode === "files") return String(f.path || "") === "" ? "Library — " + n + " entries" : String(f.path) + " — " + n
    // The start screen counts nothing: its sections count themselves, and a total
    // over four albums plus three picks plus four genres says nothing.
    if (mode === "start") return ""
    if (mode === "startList") {
      // A section of the start screen says how many rows it has -- in the word
      // the section itself uses: albums behind "New", favorites behind "Favorites".
      if (String((f || {}).section || "") === "favorites")
        return n + (n === 1 ? " favorite" : " favorites")
      return n + (n === 1 ? " album" : " albums")
    }
    if (mode === "playlists") return n + " Playlists"
    if (mode === "plist") return n + " tracks"
    if (mode === "radioStations") return n === 1 ? "1 station" : n + " stations"
    return n + " entries"
  }

  // ------------------------------------------------------- search grouping
  //
  // The flat hit list is what MPD answers; what a person wants from a search is
  // "that artist", "that album" -- something they can add in one go. So the
  // hits are tallied into artists and albums, and the loose songs come last.
  //
  // The tally carries the strongest match behind each group, and that decides
  // the group's place: a search for "southbound" is one Thin Lizzy title match
  // and sixteen Millie Jackson label matches, and the artist someone searched
  // for belongs above the coincidence of a pressing, whatever the hit counts say.
  function groupHits(list) {
    var songs = list || []
    var rows = []
    if (songs.length === 0) return rows

    function tally(key) {
      var order = []
      var counts = ({})
      var best = ({})       // strongest match behind each value: { rank, why }
      for (var i = 0; i < songs.length; i++) {
        var song = songs[i]
        var value = String(song[key] || "")
        if (value === "") continue
        // A hit the bridge could not place matched a tag nobody can read (a
        // MusicBrainz id). The current bridge drops those; this keeps an older
        // one from filling the groups with them ("abba" once produced six artists
        // out of UUID hex).
        if (String(song.match || "") === "" && song.rank !== undefined) continue
        if (counts[value] === undefined) { counts[value] = 0; order.push(value) }
        counts[value] = counts[value] + 1
        // A hit without a rank came from a bridge that does not rank: it sorts
        // last instead of jumping the queue it knows nothing about.
        var rank = Number(song.rank === undefined ? 99 : song.rank)
        var seen = best[value]
        if (seen === undefined || rank < seen.rank)
          best[value] = { rank: rank, why: root.groupNote(song, key) }
      }
      order.sort(function(a, b) {
        if (best[a].rank !== best[b].rank) return best[a].rank - best[b].rank
        if (counts[b] !== counts[a]) return counts[b] - counts[a]
        return a.toLowerCase() < b.toLowerCase() ? -1 : 1
      })
      return { order: order, counts: counts, best: best }
    }

    var artists = tally("artist")
    if (artists.order.length > 0) {
      rows.push({ type: "header", title: "Artists" })
      for (var a = 0; a < artists.order.length && a < 30; a++) {
        var name = artists.order[a]
        rows.push({ type: "group", kind: "artist", value: name,
                    count: artists.counts[name], rank: artists.best[name].rank,
                    why: artists.best[name].why })
      }
    }

    var albums = tally("album")
    if (albums.order.length > 0) {
      rows.push({ type: "header", title: "Albums" })
      for (var b = 0; b < albums.order.length && b < 30; b++) {
        var album = albums.order[b]
        // An album is its name -- the track's artist is not the album's identity.
        // Only a record whose tracks all credit the same artist has an artist that
        // can serve as a filter; a compilation (soundtrack, split, "Various
        // Artists") does not, and going in through one contributor would drop the
        // tracks of the others. `""` sends activate() down the album-only path --
        // the same filter the `+` on the row appends with (addOne).
        var artist = ""
        var seen = 0
        for (var s = 0; s < songs.length; s++) {
          if (String(songs[s].album || "") !== album) continue
          var credit = String(songs[s].artist || "")
          if (seen === 0) artist = credit
          else if (credit !== artist) { artist = ""; break }
          seen++
        }
        // The cover of the record. One hit of the album supplies it -- the same
        // `art` query the start screen uses, cached by album and album artist, so
        // a second search costs nothing. A group row is where a *record* stands in
        // this list, which is what a thumbnail is for (docs/mockups, round seven:
        // on every track row it was the same sleeve nine times while the second
        // column already named the album).
        var cover = root.coverFor(songs, album)
        rows.push({ type: "group", kind: "album", value: album, artist: artist,
                    count: albums.counts[album], rank: albums.best[album].rank,
                    why: albums.best[album].why,
                    file: cover.file, album: album, albumartist: cover.albumartist })
      }
    }

    rows.push({ type: "header", title: "Tracks — " + songs.length
      + (songs.length >= 800 ? "+" : "") + " hits" })
    for (var t = 0; t < songs.length && t < 300; t++) rows.push(songs[t])
    return rows
  }

  // Which file stands in for an album's cover: the first hit of it that has one.
  function coverFor(songs, album) {
    var list = songs || []
    for (var i = 0; i < list.length; i++) {
      var song = list[i]
      if (String(song.album || "") !== album) continue
      var file = String(song.file || "")
      if (file === "") continue
      return { file: file, albumartist: String(song.albumartist || "") }
    }
    return { file: "", albumartist: "" }
  }

  // The tag that made a hit a hit, spelled the way MPD spells it.
  function matchName(tag) {
    var names = ({ title: "Title", artist: "Artist", albumartist: "Album artist",
                   album: "Album", name: "Name", genre: "Genre",
                   composer: "Composer", performer: "Performer", date: "Date",
                   label: "Label", comment: "Comment", file: "Folder" })
    return String(names[tag] || tag)
  }

  // Why a row is in the results, when the reason is not on the row already.
  //
  // A search matches every tag there is, and the row shows title, artist and
  // album. "Southbound" on the Thin Lizzy track is the title and says itself;
  // the sixteen Millie Jackson tracks matched on `Label: Southbound` and read as
  // mistakes without that line -- their titles have nothing to do with the word
  // that was typed.
  // Why a **group** row is in the results.
  //
  // A group row prints one thing -- an artist name, an album name -- and the hit
  // behind it can have come from any tag. "Album artist contains “Abbado”" under
  // `Sergei Prokofiev` is the answer to "why is this here?"; a hit inside a longer
  // word says the word, because that is the whole reason and it is on no other
  // line ("Black Sabbath" for "abba").
  // A hit in the file path names the folder it sits in -- the whole path would
  // fill the line, and the folder is the part somebody recognises.
  function hitFileNote(row) {
    var folder = String(row.inword || "")
    return folder !== "" ? "Folder: " + folder : ""
  }

  // A hit inside a longer word says the word, because that is the whole reason
  // and it is on no other line.
  function insideWord(row) {
    var word = String(row.inword || "")
    return word !== "" ? "inside “" + word + "”" : ""
  }

  function groupNote(row, kind) {
    if (!row) return ""
    var tag = String(row.match || "")
    if (tag === "") return ""
    if (tag === "file") return root.hitFileNote(row)
    if (Number(row.pos) === 2) {
      var note = root.insideWord(row)
      if (note !== "") return note
    }
    // The group's own tag is its title; an album row prints its artist as well.
    if (tag === String(kind || "")) return ""
    if (tag === "artist" && String(kind || "") === "album") return ""
    // A title hit explains itself one section lower: that track is in the list.
    if (tag === "title") return ""
    var value = String(row[tag] || "")
    if (value === "") return ""
    if (value.length <= 44) return root.matchName(tag) + ": " + value
    var inword = String(row.inword || "")
    if (inword !== "") return root.matchName(tag) + " contains “" + inword + "”"
    return root.matchName(tag) + ": " + value.slice(0, 43) + "…"
  }

  function matchNote(row) {
    if (!row) return ""
    var tag = String(row.match || "")
    if (tag === "") return ""
    if (tag === "file") return root.hitFileNote(row)
    // A shown tag needs no note -- except a hit inside a longer word: "Black
    // Sabbath" is on the row, that the term sits in "Sabbath" is not.
    if (Number(row.pos) === 2) {
      var note = root.insideWord(row)
      if (note !== "") return note
    }
    if (tag === "title" || tag === "artist" || tag === "album"
        || tag === "albumartist") return ""
    var value = String(row[tag] || "")
    if (value === "") return ""
    return root.matchName(tag) + ": " + value
  }

  function isSelectable(row) {
    if (!row) return false
    if (String(row.type || "") !== "header") return true
    // A heading that opens something is a row of its own: "new in the library"
    // with three rows on screen is not the answer to "what is new".
    return !!row.door || !!row.tab
  }

  // The first rows as text, for `omarchy-shell kokko.mpd state` -- what the panel
  // is showing, without having to look at the screen.
  function peek(limit) {
    var count = Math.min(root.rows.length, Number(limit) || 8)
    var out = []
    for (var i = 0; i < count; i++) {
      var row = root.rows[i]
      out.push(String(row.type || "?") + "|" + root.rowTitle(row)
        + (row.count !== undefined ? " (" + row.count + ")" : ""))
    }
    return out
  }

  function firstSelectable(from) {
    for (var i = Math.max(0, from); i < root.rows.length; i++)
      if (root.isSelectable(root.rows[i])) return i
    return Math.max(0, root.rows.length - 1)
  }

  // Put a row in the middle of the list, once it can be measured.
  function centerOn(at) {
    if (at === undefined || at === null || at < 0) return
    root.pendingCenter = at
    centerTimer.restart()
  }

  // Where the music is, as an index into the rows at hand: the row carrying the
  // playing song's id. -1 when this list has nothing to do with the queue.
  function currentIndex() {
    if (!root.up || !root.host || !root.host.song) return -1
    var id = Number(root.host.song.id)
    for (var i = 0; i < root.rows.length; i++) {
      var row = root.rows[i]
      if (row && row.id !== undefined && Number(row.id) === id) return i
    }
    return -1
  }

  // Where the cursor goes after a queue reload: back to the same song when it is
  // still in the list, otherwise to the row that took its place (a consumed row is
  // gone, and its neighbour slid up into that index), otherwise to the last row.
  // The song is matched by id, never by index -- every skip with `consume` moves
  // the ones below it.
  function carriedSelection() {
    var carry = root.carrySel
    if (!carry) return root.firstSelectable(0)
    var id = Number(carry.id)
    if (id >= 0) {
      for (var i = 0; i < root.rows.length; i++) {
        var row = root.rows[i]
        if (row && row.id !== undefined && Number(row.id) === id) return i
      }
    }
    if (root.rows.length === 0) return 0
    var at = Number(carry.index)
    if (!isFinite(at) || at < 0) return root.firstSelectable(0)
    var wanted = Math.min(Math.floor(at), root.rows.length - 1)
    if (root.isSelectable(root.rows[wanted])) return wanted
    return root.firstSelectable(wanted)
  }

  // t: go to the playing track. From another tab it switches to the queue first --
  // asking for the current track should always work.
  function gotoCurrent() {
    if (root.frameMode !== "queue") {
      root.jumpToCurrent = true
      root.setTab("queue")
      return
    }
    var at = root.currentIndex()
    if (at < 0) { root.flash("no playing track in this list"); return }
    root.sel = at
    root.centerOn(at)
    root.flash("playing track — #" + (at + 1) + "/" + root.rows.length)
  }

  // The list itself, for tests/inspection (`state.panel.visible`).
  readonly property var listView: list

  // Does the key hint fit on its line? `truncated` is QML's own answer, so this
  // needs no screenshot and no guessing at character widths.
  readonly property bool hintTruncated: hintText.truncated

  Timer {
    id: centerTimer
    interval: 120
    repeat: false
    onTriggered: {
      if (root.pendingCenter < 0) return
      list.positionViewAtIndex(root.pendingCenter, ListView.Center)
      root.pendingCenter = -1
    }
  }

  function lastSelectable() {
    for (var i = root.rows.length - 1; i >= 0; i--)
      if (root.isSelectable(root.rows[i])) return i
    return Math.max(0, root.rows.length - 1)
  }

  // A mutation that changes what a list would show: send it, then re-read the
  // frame shortly after so the list reflects MPD rather than what we hoped.
  function mutateAndReload(op, args) {
    host.mutation(op, args)
    reloadTimer.restart()
  }

  // The star answers at once; the playlist is asked again a moment later. The
  // mutation and the query are two connections, and asking immediately can read
  // the playlist before the write has landed -- which is a star that vanishes.
  Timer {
    id: favTimer
    interval: 600
    repeat: false
    onTriggered: root.loadFavorites()
  }

  Timer {
    id: reloadTimer
    interval: 350
    repeat: false
    onTriggered: root.loadFrame()
  }

  // A queue length change (a track was consumed, an append, another client)
  // re-reads the queue -- but only while the panel is on screen: behind a closed
  // panel every track change would cost a 2000-row query for a list nobody is
  // looking at. The panel catches up when it opens (see panelOpened).
  function queueLengthMoved() {
    if (root.frameMode === "queue" && root.panelShowing()) reloadTimer.restart()
  }

  // Whether the panel is on screen at all.
  function panelShowing() {
    return !!(root.hostWidget && root.hostWidget.opened === true)
  }

  // What an opening panel does: land on the playing track, open on the start
  // screen when the queue is empty, and re-read the list that is on screen --
  // the catch-up for a queue that changed while the panel was closed.
  function panelOpened() {
    root.jumpToCurrent = true
    // An empty queue has nothing to come back to, so the panel lands on the start
    // screen -- that is what it is for. The rule is narrow on purpose: only from
    // the queue's own root frame (a panel closed somewhere deep is left there,
    // that is where the user was) and only when the queue is really empty, not
    // merely paused: a paused queue is still the way back to the music.
    var startHere = root.host && root.host.queueLength === 0
      && root.tab === "queue" && root.frameMode === "queue"
    if (startHere) root.setTab("start")
    else if (root.stack.length === 0) root.setTab(root.tab)
    else root.loadFrame()
  }

  function setInfo(text) { root.infoText = String(text || "") }

  function note(what) {
    if (root.host && root.host.debugProtocol) console.warn("kokko.mpd/panel: " + what)
  }

  // -------------------------------------------------------------- row fields
  function rowTitle(row) {
    if (!row) return ""
    if (row.type === "group" || row.type === "value") return String(row.value || "")
    if (row.type === "playlist") return String(row.playlist || "")
    if (row.type === "art") return String(row.path || "")
    // A station: the station. Never the URL it is reachable at.
    if (row.type === "radioStation") return root.stationTitle(row)
    // A stream in the queue: MPD gives it a `Name` (the station) and a `Title`
    // (what is running on it right now). The name wins -- it is the identity of
    // the row, the track on it changes per song.
    if (root.isStream(row) && String(row.name || "") !== "") return String(row.name)
    if (row.title) return String(row.title)
    if (row.file) return host.basename(row.file)
    if (row.directory) return String(row.directory).split("/").pop()
    return String(row.value || row.playlist || "")
  }

  // ------------------------------------------------------------- settings
  //
  // The settings tab is a local list -- no MPD query behind it -- so the rows are
  // built here from what the widget reports. Writing goes through the widget,
  // which asks the shell (the owner of shell.json) to change the key, and the
  // shell pushes the new value back: one writer, live, no restart.
  // The library path the bridge searches for cover files. A setting, but one
  // typed in shell.json rather than here: a path is no thing to hunt for with
  // -/+ and enter, so the row below only says what is in force.
  readonly property string musicRootText: {
    if (root.host === null) return ""
    var raw = root.host.musicRoot
    return String(raw === undefined || raw === null ? "" : raw).trim()
  }

  readonly property var settingRows: {
    var h = root.host
    if (h === null) return []
    return [
      // Grouped by surface, in the order the README introduces them. The header
      // rows carry the context, which is why the rows underneath need only a short
      // title -- "Size" instead of "Card size (desktop)". Headers are section
      // labels: the selection steps over them (firstSelectable, step), and the
      // delegate draws them as a dim caption instead of a row.
      { type: "header", title: "In the bar" },
      { type: "setting", kind: "text", key: "format", title: "Format",
        value: String(h.format),
        hint: "mpc placeholders — enter to edit, preview below" },

      { type: "header", title: "On hover" },
      { type: "setting", kind: "bool", key: "hoverCard", title: "Show the card",
        value: h.hoverCard === true,
        hint: "hover the bar label — only while the panel is closed" },

      { type: "header", title: "In the player" },
      { type: "setting", kind: "enum", key: "coverLook", title: "Cover look",
        value: String(h.coverLook || "classic"),
        options: ["classic", "sharp", "hero", "anchor", "vinyl", "minimal", "split", "phosphor"],
        hint: "enter or -/+ cycles through — applies at once" },
      { type: "setting", kind: "int", key: "backdrop", title: "Backdrop",
        min: 0, max: 100, step: 10, value: Number(h.backdrop), suffix: " %",
        hint: "0 turns it off; higher = more present behind the lists" },

      { type: "header", title: "On a new track" },
      { type: "setting", kind: "bool", key: "osdOnChange", title: "Show the card",
        value: h.osdOnChange === true,
        hint: "flashes on every new track — switch it off here" },
      { type: "setting", kind: "int", key: "osdDuration", title: "For how long",
        min: 1000, max: 20000, step: 500, value: Number(h.osdDuration), suffix: " ms",
        hint: "stays that long after a new track — enter shows it now" },
      { type: "setting", kind: "bool", key: "notifyTrack", title: "Notification",
        value: h.notifyTrack === true,
        hint: "desktop bubble (app MPD) — independent of the card" },

      { type: "header", title: "On the wallpaper" },
      { type: "setting", kind: "bool", key: "desktopWidget", title: "Show the card",
        value: h.desktopWidget === true || String(h.desktopWidget) === "true" },
      { type: "setting", kind: "enum", key: "desktopSize", title: "Size",
        value: String(h.desktopSize || "card"),
        options: ["card", "mini"],
        hint: "enter or -/+ cycles through — applies at once" },
      { type: "setting", kind: "enum", key: "desktopCorner", title: "Position",
        value: String(h.desktopCorner || "bottom-right"),
        options: ["bottom-right", "bottom-left", "top-right", "top-left", "center"],
        hint: "enter or -/+ cycles through — applies at once" },
      { type: "setting", kind: "enum", key: "desktopLayer", title: "Layer",
        value: String(h.desktopLayer || "desktop"),
        options: ["desktop", "above"],
        hint: "desktop = under the windows, above = always visible" },
      { type: "setting", kind: "bool", key: "desktopDimOnPause", title: "Dim when paused",
        value: h.desktopDimOnPause === true || String(h.desktopDimOnPause) === "true" },

      // The start screen is a fixed order of sections and one row count -- the
      // order is the story (new -> last -> your stars -> random -> genres), so it
      // is not a setting; what is worth switching is which parts of the story
      // this library tells, and how many rows each gets.
      { type: "header", title: "On the start screen" },
      { type: "setting", kind: "bool", key: "startNew", title: "New in the library",
        value: h.startNew === true,
        hint: "what entered the library lately — off also skips its two queries" },
      { type: "setting", kind: "bool", key: "startRecent", title: "Recently played",
        value: h.startRecent === true,
        hint: "the last records this player touched, from its own cache" },
      { type: "setting", kind: "bool", key: "startFavorites", title: "Favorites",
        value: h.startFavorites === true,
        hint: "the tracks you starred, newest first — the heading opens them all" },
      { type: "setting", kind: "bool", key: "startRandom", title: "Random",
        value: h.startRandom === true,
        hint: "a few records from the whole library — off skips the slowest query" },
      { type: "setting", kind: "bool", key: "startGenres", title: "Genres",
        value: h.startGenres === true,
        hint: "the biggest genres as doors into the genre tab" },
      { type: "setting", kind: "int", key: "startRows", title: "Rows per section",
        min: 1, max: 6, step: 1, value: Number(h.startRows),
        hint: "1–6 rows each — genres stay at two, 4+ scrolls the screen" },

      { type: "header", title: "Music library" },
      { type: "setting", kind: "info", key: "musicRoot", title: "Cover folder",
        value: root.musicRootText === "" ? "mpd.conf" : root.musicRootText,
        hint: "where cover files are looked for — empty = MPD's own mpd.conf; set musicRoot in shell.json for a remote server" },
      { type: "setting", kind: "action", action: "update", title: "Update",
        hint: "reads new and changed files — the everyday one" },
      { type: "setting", kind: "action", action: "rescan", title: "Rescan",
        hint: "re-reads everything, drops removed files — slow on a NAS" },

      { type: "header", title: "Player" },
      { type: "setting", kind: "action", action: "restart", title: "Restart MPD",
        hint: "for when MPD has stopped answering — the watchdog does this by itself; a wedged MPD ignores SIGTERM, so it can look idle until the unit's stop limit runs out (5 s here with a drop-in, 90 s without one)" },
    ]
  }

  // A value list ("enum" setting): -/+ walks it and wraps around, enter walks
  // forward. Writing goes the same way every other setting goes.
  // Library maintenance: MPD scans in the background, so the row starts it and
  // gets out of the way. The widget flashes what started and reports back when
  // the library really changed.
  function runLibraryAction(row) {
    if (!row || root.host === null) return
    if (String(row.action || "") === "restart") {
      // The one action MPD cannot be asked for: it is the thing that is not
      // answering. User-initiated only -- the watchdog owns the automatic kind.
      root.host.restartMpd()
      root.flash("restarting MPD …")
      return
    }
    var mode = String(row.action || "update") === "rescan" ? "rescan" : "update"
    root.scanRequested = true
    root.host.updateDatabase(mode, "")
    root.flash(mode === "rescan"
      ? "rescan started — re-reads everything, this can take a while"
      : "update started — MPD works through it in the background")
  }

  function stepEnum(row, delta) {
    var opts = row.options || []
    if (opts.length === 0) return
    var at = opts.indexOf(String(row.value))
    if (at < 0) at = 0
    root.writeSetting(row.key, opts[(at + delta + opts.length) % opts.length], row.title)
  }

  // One place that moves a value: numbers step inside their min/max, enum rows
  // walk their list. The keys (-/+), the steppers on the row and the row click
  // all go through here, so the three cannot drift apart.
  function stepSetting(row, delta) {
    if (!row || row.type !== "setting") return
    if (row.kind === "enum") { root.stepEnum(row, delta); return }
    if (row.kind !== "int") return
    var value = Number(row.value || 0)
    var next = value + Math.max(1, Number(row.step || 1)) * delta
    if (row.min !== undefined) next = Math.max(Number(row.min), next)
    if (row.max !== undefined) next = Math.min(Number(row.max), next)
    if (next === value) {
      root.note("setting " + row.key + " is at its limit")
      return
    }
    root.writeSetting(row.key, next, row.title)
  }

  function writeSetting(key, value, label) {
    if (root.host === null) return
    root.host.setSetting(key, value)
    var shown = (value === true) ? "on" : (value === false) ? "off" : String(value)
    root.flash(String(label || key) + ": " + shown)
    root.note("setting " + key + " = " + shown)
  }

  // What the pattern being typed would produce for the song that is playing.
  readonly property string formatPreview: {
    var pattern = root.promptText.trim()
    if (pattern === "") return "(empty)"
    var out = root.host !== null ? root.host.previewLabel(pattern) : ""
    return out === "" ? "(no playing track)" : out
  }

  // -------------------------------------------------------- queue grouping
  // The queue in groups: the rows of one record sit under one head that names
  // it (album, the record's artist, year, how many tracks, how long), and the
  // rows below say only what is theirs. A record is album + albumartist -- not
  // the track artist: "Hermitude, Wes Period" and "Hermitude" are one record, and
  // two records can share a title ("II", "Youth"). Without an albumartist tag the
  // track artist stands in. Streams form one group, loose tracks (no album tag)
  // another. The heads are drawn by the delegate above the first row of a run;
  // they are NOT rows, so a row index stays its MPD position (moveRow, carrySel).
  // The tail behind a name, when `artist` is `owner` plus guests: "Hermitude" +
  // ", Wes Period" -> "Wes Period". Empty when the name is the owner itself or
  // belongs to somebody else.
  function guestTail(owner, artist) {
    var o = String(owner || ""), a = String(artist || "")
    if (o === "" || a === "") return ""
    if (a.toLowerCase().indexOf(o.toLowerCase()) !== 0) return ""
    var rest = a.slice(o.length)
    var m = /^\s*(?:,|&|;|\/|\+|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing\b|\bwith\b)\s*/i.exec(rest)
    return (m && rest.slice(m[0].length).trim() !== "") ? rest.slice(m[0].length).trim() : ""
  }

  // The name without its guests, for comparing two credits: "Hermitude, Wes Period"
  // and "Hermitude, Bob Vylan" are both "Hermitude". Only the leading segment is
  // read -- which is why the *displayed* name is never this one, only the test.
  function artistRoot(name) {
    var n = String(name || "")
    var m = /^(.+?)\s*(?:,|\bfeat\.?|\bft\.?|\bfeaturing\b|\bx\b|&)\s+/i.exec(n)
    return (m ? m[1] : n).trim().toLowerCase()
  }

  // Two names on one record: the same name, or one is the other plus a guest tail.
  // That is what keeps a record together when its files carry no albumartist tag --
  // "Hermitude, Wes Period" and "Hermitude" are the same record, "ADULT." and
  // "Ladytron" are not, however equal their album titles.
  function sameArtistFamily(a, b) {
    var x = String(a || ""), y = String(b || "")
    if (x === "" || y === "") return false
    if (x.toLowerCase() === y.toLowerCase()) return true
    if (root.guestTail(x, y) !== "" || root.guestTail(y, x) !== "") return true
    // Two guest credits of one record: "Hermitude, Wes Period" and
    // "Hermitude, Bob Vylan" share a root, neither is a prefix of the other.
    return root.artistRoot(x) === root.artistRoot(y)
  }

  // The group a queue row belongs in, as a comparable key: streams, loose tracks
  // (no album tag, kept by artist) and records (album + the family of names).
  function queueGroupKey(row) {
    if (!row) return ""
    if (root.isStream(row)) return "\u0001radio"
    var album = String(row.album || "")
    if (album === "") return "\u0001loose\u0001" + String(row.artist || "").toLowerCase()
    return String(row.albumartist || "") + "\u0001" + album
  }

  // Do two queue rows belong to one record, both present?
  function sameQueueRecord(a, b) {
    if (!a || !b) return false
    if (root.queueGroupKey(a) === root.queueGroupKey(b)) return true
    if (String(a.album || "") === "" || String(a.album || "") !== String(b.album || "")) return false
    // Two tagged records are told apart by their tag (above); an untagged one joins
    // its album's family. One row tagged and one not is the messy case: the names
    // decide, since the tag cannot.
    var aa = String(a.albumartist || ""), ba = String(b.albumartist || "")
    if (aa !== "" && ba !== "") return aa === ba
    return root.sameArtistFamily(a.artist, b.artist)
  }

  // One entry per row index, set only where a run starts: { kind, title,
  // artist, year, count, seconds, file, album, albumartist }. A record that is in
  // the queue with one track gets no head (user decision "b"): a head over one
  // row says the album twice and doubles the height -- that row names its album in
  // the note behind the title instead (queueNote). Streams keep their head even
  // alone: "Radio" is what tells a stream row from a track.
  function queueGroups(rows) {
    var heads = []
    var list = rows || []
    var open = null
    for (var i = 0; i < list.length; i++) {
      var row = list[i]
      var kind = root.isStream(row) ? "radio"
        : (String(row.album || "") === "" ? "loose" : "album")
      var cont = open !== null && open.kind === kind
        && (kind === "radio" ? true
           : (kind === "loose" ? root.sameQueueRecord(list[i - 1], row)
              : root.sameQueueRecord(open, row)))
      if (!cont) {
        open = {
          kind: kind,
          title: kind === "radio" ? "Radio"
            : (kind === "loose" ? "Without album" : String(row.album || "")),
          // The record's artist: the albumartist tag, else the shortest of the
          // names in the run ("Hermitude" beats "Hermitude, Wes Period").
          artist: kind === "album" ? String(row.albumartist || row.artist || "") : "",
          // "0000" is a tag that says nothing, not a year.
          year: kind === "album" && /^[0-9]{4}$/.test(String(row.date || "").slice(0, 4))
                && String(row.date).slice(0, 4) !== "0000" ? String(row.date).slice(0, 4) : "",
          file: String(row.file || ""),
          album: String(row.album || ""),
          albumartist: String(row.albumartist || ""),
          count: 0,
          seconds: 0
        }
        heads[i] = open
      } else if (open.kind === "album" && open.albumartist === "") {
        var cand = String(row.artist || "")
        if (cand !== "" && cand.length < open.artist.length
            && root.guestTail(cand, open.artist) !== "") open.artist = cand
      }
      open.count++
      var t = Number(row.time)
      if (open.kind !== "radio" && isFinite(t) && t > 0) open.seconds += t
    }
    for (var j = 0; j < heads.length; j++)
      if (heads[j] && heads[j].kind !== "radio" && heads[j].count < 2) delete heads[j]
    return heads
  }

  // The record's artist for the row at `i`: from the head above it (the run it sits
  // in), so a note can be built against it even when the tag is missing.
  function queueOwnerAt(i) {
    var heads = root.queueHeads || []
    var at = Number(i)
    if (isNaN(at) || at < 0) return ""
    for (var j = Math.min(at, heads.length - 1); j >= 0; j--)
      if (heads[j]) return String(heads[j].artist || "")
    return ""
  }

  // The head's right-hand note: "11 tracks  ·  46:52", "2 streams".
  function queueHeadNote(head) {
    if (!head) return ""
    var n = Number(head.count) || 0
    if (head.kind === "radio") return n + (n === 1 ? " stream" : " streams")
    var bits = [n + (n === 1 ? " track" : " tracks")]
    if (Number(head.seconds) > 0) bits.push(host.formatTime(head.seconds))
    return bits.join("  ·  ")
  }

  // The head's line behind the title: "Hermitude  ·  2026".
  function queueHeadSub(head) {
    if (!head || head.kind !== "album") return ""
    var bits = []
    if (String(head.artist || "") !== "") bits.push(String(head.artist))
    if (String(head.year || "") !== "") bits.push(String(head.year))
    return bits.join("  ·  ")
  }

  // The artist column of a queue row: what the head does not already say. Empty
  // when the track is by the record's artist (the title then takes the room),
  // "feat. X" when the track artist is the record's artist plus guests, the full
  // name on a sampler, the ICY title on a stream, the artist on a loose track.
  //
  // `prev`/`next` are the rows around it: a track that is alone with its record
  // has no head above it (queueGroups), so it says artist and album itself.
  function queueNote(row, prev, next, ownerHint) {
    if (!row) return ""
    // A stream has no artist: the line behind its name is what is running on it.
    if (root.isStream(row)) return String(row.title || "")
    var artist = String(row.artist || "")
    var bits = []
    var album = String(row.album || "")
    // The record's artist: the tag, else the name the head of this run carries
    // (queueOwnerAt) -- so a guest row in an untagged record still reads "feat. X"
    // instead of repeating the whole name.
    var owner = String(row.albumartist || ownerHint || row.artist || "")
    // A track without an album tag has no head to name anyone: the artist is the
    // only thing the row can say about itself.
    if (album === "") return artist
    // A record that is in the queue with one track has no head either (queueGroups):
    // the row carries the album the head would have carried.
    if (!root.sameQueueRecord(prev, row) && !root.sameQueueRecord(row, next)) bits.push(album)
    if (artist !== "" && (owner === "" || artist.toLowerCase() !== owner.toLowerCase())) {
      if (owner !== "" && artist.toLowerCase().indexOf(owner.toLowerCase()) === 0) {
        var rest = artist.slice(owner.length)
        var m = /^\s*(?:,|&|;|\/|\+|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing\b|\bwith\b)\s*/i.exec(rest)
        if (m && rest.slice(m[0].length).trim() !== "") bits.push("feat. " + rest.slice(m[0].length).trim())
        else bits.push(artist)
      } else {
        bits.push(artist)                 // a sampler: the track's own name
      }
    }
    return bits.filter(function(b) { return b !== "" }).join("  ·  ")
  }

  // The right rail of a list row, shared by the rows and the queue's column
  // heads so both put TIME at the same x.
  function lengthWidthFor(w) {
    return Math.max(Style.space(40), Math.min(w * 0.05 + Style.space(12), Style.space(56)))
  }
  function glyphGutterFor(w) {
    return Math.max(Style.space(56), Math.min(w * 0.07, Style.space(76)))
  }

  // `prev` is the row above. The queue names artist and album once at the top of
  // a run and leaves the column empty under it -- the row above already said it.
  // Every other view passes nothing and gets the old answer: in a search the
  // repeated string is the only place the album is named, and in the album's own
  // view the frame says it (see frame.album below).
  function rowSub(row, prev, next) {
    if (!row) return ""
    if (row.type === "startAlbum") {
      // The artist, then the one thing the title cannot say: the year it came out,
      // or -- on a recently played row -- when it was here. The album itself is the
      // title, so repeating it would be a row that says one word twice.
      var startBits = []
      if (String(row.albumartist || "") !== "") startBits.push(String(row.albumartist))
      if (String(row.when || "") !== "") startBits.push(String(row.when))
      else if (String(row.year || "") !== "") startBits.push(String(row.year))
      return startBits.join("  ·  ")
    }
    // A genre row: the word is the title, the number is what it stands for.
    if (row.type === "startGenre") {
      var tracks = Number(row.tracks)
      return (isFinite(tracks) && tracks > 0) ? (tracks + " tracks") : ""
    }
    // A starred track on the start screen: the title is the track, so the second
    // line says where it comes from.
    if (row.type === "startTrack") {
      var favBits = []
      if (String(row.artist || "") !== "") favBits.push(String(row.artist))
      if (String(row.album || "") !== "") favBits.push(String(row.album))
      return favBits.join("  ·  ")
    }
    if (row.type === "setting") return String(row.hint || "")
    if (row.type === "radio") return String(row.hint || "")
    if (row.type === "radioStation") return root.stationSub(row)
    // A stream's second line is what is running on it -- MPD carries that in
    // `Title` from the ICY metadata. Never the URL it comes from.
    if (root.isStream(row)) return String(row.title || "")
    if (row.type === "group") {
      // The album's artist, then the tag that put the group here -- an artist
      // listed because its records carry `Label: Southbound` says so on its own
      // row, instead of looking like a mistake (matchNote).
      var why = String(row.why || "")
      var bits = []
      if (row.kind === "album" && String(row.artist || "") !== "") bits.push(String(row.artist))
      if (why !== "") bits.push(why)
      return bits.join("  ·  ")
    }
    if (row.type === "value" || row.type === "playlist") return ""
    if (row.type === "directory") return "Folder"
    if (root.frameMode === "queue") return root.queueNote(row, prev, next)
    // The album's own view, when every track on it credits one artist: the
    // number and the title say the rest, and the footer says the artist.
    if (root.albumFrameQuiet) return ""
    var bits = []
    var sayArtist = !!row.artist
    // The album is named on the row -- also when it is the same word as the track
    // (a single or an untagged rip), where the repetition is wanted. The one place
    // it stays away is the album's own view: the frame says which album it is, so
    // repeating it on each line would be noise.
    var sayAlbum = !!row.album && String(row.album) !== root.frameAlbum
    // A search answers with the same album on every hit of it. The row under the
    // one that said it is left with what changed, and a row that has nothing left
    // to say still says why it is in the results (matchNote, below) -- that part
    // is never dropped, it is the one thing the row cannot show twice.
    if (root.frameMode === "search" && prev) {
      if (String(row.artist || "") === String(prev.artist || "")) sayArtist = false
      if (String(row.album || "") === String(prev.album || "")) sayAlbum = false
    }
    if (sayArtist) bits.push(String(row.artist))
    if (sayAlbum) bits.push(String(row.album))
    // In a frame that stands for one album the genre is the same on every row and
    // explains nothing. In a list that fell back to tracks (an artist or a genre
    // whose albums carry no tag) the frame has no album and the genre stays.
    if (row.genre && root.frameMode === "find" && root.frameAlbum === "") bits.push(String(row.genre))
    // A hit that matched on a tag the row does not show gets that tag named:
    // without it, the row answers a word that appears nowhere on it. Said once:
    // eighty rows from one folder repeat the same reason eighty times, so the
    // note stays with the first row that carries it -- the rule the album column
    // one line up follows.
    var because = root.matchNote(row)
    if (because !== "" && prev
        && String(prev.match || "") === String(row.match || "")
        && String(prev.inword || "") === String(row.inword || "")) because = ""
    if (because !== "") bits.push(because)
    // No track number here: the list is already in track order and the number
    // usually leads the title anyway -- it was noise on every single row.
    return bits.join("  ·  ")
  }

  // The same line as it is drawn in the queue: built from the row's index, so the
  // note knows the artist its run carries (queueOwnerAt), and with a mark in front
  // -- two strings ten pixels apart read as one sentence.
  function rowNoteAt(i) {
    var rows = root.rows || []
    var row = rows[i]
    if (!row) return ""
    var note = root.queueNote(row, i > 0 ? rows[i - 1] : null,
                              i < rows.length - 1 ? rows[i + 1] : null,
                              root.queueOwnerAt(i))
    return note !== "" ? "\u00b7 " + note : ""
  }

  function rowRight(row) {
    if (!row) return ""
    if (row.type === "setting") {
      if (row.kind === "action") return "run"
      if (row.kind === "bool") return row.value === true ? "on" : "off"
      if (row.kind === "int") return String(row.value) + String(row.suffix || "")
      return String(row.value || "")
    }
    if (row.type === "group") {
      // What `a` appends, from MPD's own count -- the hits that put the row there
      // are a different number, and it was the one that misled: "Thin Lizzy
      // 1 tracks" appended all 137. Before the counts are back (or when MPD
      // refused one) the row says hits, which is what it is.
      var total = Number(row.total === undefined ? 0 : row.total)
      if (total > 0) return total + (total === 1 ? " track" : " tracks")
      var hits = Number(row.count || 0)
      return hits + (hits === 1 ? " hit" : " hits")
    }
    if (row.type === "radioStation") {
      // What the directory knows about the row: the votes decide the order and
      // they are the one number worth showing.
      var votes = Number(row.votes || 0)
      return votes > 0 ? votes + " votes" : ""
    }
    // A live stream has no length: MPD reports `time` as "0.000", and a clock
    // reading 0:00 next to a stream that has been playing for an hour is a lie.
    if (root.isStream(row)) return ""
    if (row.time) return host.formatTime(row.time)
    if (row.type === "value" || row.type === "directory" || row.type === "playlist") return "›"
    return ""
  }

  // The number on the record, two digits, or "" for a rip without the tag.
  function trackNo(row) {
    var raw = String(row && row.track !== undefined ? row.track : "")
    var n = raw.split("/")[0].trim()
    if (n === "" || isNaN(Number(n))) return ""
    return n.length < 2 ? "0" + n : n
  }

  function isActiveRow(row) {
    if (!row || !root.host || !row.id || !root.host.song) return false
    return Number(row.id) === Number(root.host.song.id)
  }

  // A row that is one track, not something that stands for several. The type
  // decides, never the presence of a `file`: a search's album group carries the
  // file its cover is looked up with, and reading that as "a song" kept the
  // search field open over the album it had just opened.
  function rowIsSong(row) {
    if (!row) return false
    var type = String(row.type || "")
    return type === "file" || type === "startTrack"
  }

  // --------------------------------------------------------------- actions
  // A browse row -- a country list, a genre list, the search entry, one country,
  // one genre -- is a level, not something to append. `enter` and a row click go
  // into it, and `+` does the same rather than standing there dead: the mouse half
  // of `a` has nothing to put in the queue from a row that only opens a list.
  function openRadioLevel(row) {
    if (!row) return
    if (row.nav === "countries") { root.pushFrame({ mode: "radioCountries", title: "Countries" }); return }
    if (row.nav === "genres") { root.pushFrame({ mode: "radioGenres", title: "Genres" }); return }
    if (row.nav === "search") { root.openPrompt("radio", "", true, true); return }
    if (row.nav === "country") {
      root.pushFrame({ mode: "radioStations", country: String(row.code || ""),
                       title: String(row.title || "") })
      return
    }
    if (row.nav === "genre") {
      root.pushFrame({ mode: "radioStations", tag: String(row.value || ""),
                       title: String(row.value || "") })
      return
    }
  }

  function activate(play) {
    var row = root.rows[root.sel]
    if (!row) return
    // A heading is a door where it has one: the section's full list, or the tab
    // that owns it (`Genres`). Headings without one keep doing nothing.
    if (row.type === "header") {
      if (row.door) { root.pushFrame(row.door); return }
      if (row.tab) { root.setTab(String(row.tab)); return }
      return
    }
    var mode = root.frameMode

    // Before the connection check: the settings tab works without MPD.
    if (mode === "settings") {
      // An information row: it carries a value and nothing to press. It says
      // where the value comes from instead of pretending to be a control.
      if (row.kind === "info") {
        root.flash(root.musicRootText === ""
          ? "Cover files: MPD's own mpd.conf — musicRoot is empty"
          : "Cover files: " + root.musicRootText)
        return
      }
      // An action row: it carries no value and no steppers, it does something
      // when it is taken.
      if (row.kind === "action") { root.runLibraryAction(row); return }
      if (row.kind === "bool") {
        root.writeSetting(row.key, row.value !== true, row.title)
        // The hover card needs a closed panel (it would only be noise over the
        // full view), so the switch alone shows nothing -- say what to do.
        if (row.key === "hoverCard")
          root.flash("card " + (row.value !== true ? "on" : "off") + " — close the panel, then hover the label")
        // Switching the track-change card on shows it once: "on" should not be a
        // word the user has to take on faith.
        else if (row.key === "osdOnChange" && row.value !== true)
          root.host.showOsd(false)
      }
      else if (row.kind === "text") root.openPrompt("format", String(row.value || ""), true)
      else if (row.kind === "enum") root.stepEnum(row, 1)
      // A number you cannot try out is a number nobody understands: show the
      // card for exactly as long as it is set.
      else if (row.kind === "int" && row.key === "osdDuration") {
        root.host.showOsd(false)
        root.flash("Card on track change — " + (Number(row.value) / 1000).toFixed(1) + " s")
      }
      // Any other number: a click means "more of it", and the −/+ steppers on the
      // row go both ways. Before this, a click on `Cover backdrop` did nothing.
      else if (row.kind === "int") root.stepSetting(row, 1)
      return
    }
    // The radio browse is not the player's business: these rows only open other
    // frames (a country list, a genre list, the search field), and every one of
    // them works with MPD down.
    if (row.type === "radio") { root.openRadioLevel(row); return }
    // Same as `a`: a station row can be on screen with the player down, and enter
    // appends *and* plays -- neither is the directory's business to promise.
    if (row.type === "radioStation" && !root.up) {
      root.flash("MPD is down — adding a station needs the player"); return
    }
    if (!root.up) return

    // The start screen is the launch pad: `enter` plays the album, `l` and a click
    // open it one level deeper. Appending has its own key (`a`), so the screen does
    // not need a third verb.
    if (mode === "start") {
      if (row.type === "startAlbum") {
        if (!play) { root.openStartRow(row); return }
        var startAlbum = String(row.album || "")
        var startFilter = [["album", startAlbum]]
        if (String(row.albumartist || "") !== "")
          startFilter.push(["albumartist", String(row.albumartist)])
        host.mutation("findplay", { filter: startFilter })
        root.flash("playing “" + startAlbum + "”")
        return
      }
      if (row.type === "startGenre") { root.openStartRow(row); return }
      if (row.type === "startTrack") {
        // One starred track: `enter` plays exactly it (not the record it came
        // from), `l` opens that record (openStartRow).
        if (!play) { root.openStartRow(row); return }
        var favUri = String(row.file || "")
        if (favUri === "") return
        host.addAndPlay(favUri)
        root.flash("playing “" + root.rowTitle(row) + "”")
        return
      }
      return
    }

    if (mode === "queue") { if (row.id !== undefined) host.playId(row.id); return }
    // A station is played the way a library track is: put the stream in the queue
    // and start it. Nothing plays by itself while browsing -- this is the one
    // click that does it.
    if (row.type === "radioStation") {
      var stationStream = String(row.url_resolved || row.url || "")
      if (stationStream === "") return
      host.addAndPlay(stationStream)
      root.flash("playing: " + root.stationTitle(row))
      return
    }
    if (mode === "playlists") {
      root.pushFrame({ mode: "plist", name: String(row.playlist || ""), title: String(row.playlist || "") })
      return
    }
    if (mode === "files") {
      if (row.type === "directory") {
        root.pushFrame({ mode: "files", path: String(row.directory || ""), title: String(row.directory || "").split("/").pop() })
        return
      }
      if (row.type === "playlist") { host.mutation("loadplaylist", { name: String(row.playlist || "") }); return }
    }
    if (row.type === "group") {
      // A search group: open the artist's albums or the album's tracks. What
      // appends the whole thing is the `+` on the row (or `a`).
      if (row.kind === "artist") {
        root.pushFrame({ mode: "list", tag: "album", title: String(row.value || ""),
                         filter: [["artist", String(row.value || "")]] })
        return
      }
      // An album found by search: go in through the artist's albums. Then one
      // step back out of the tracks lands on the artist's other albums -- which
      // is where somebody browsing an artist actually wants to be.
      var albumName = String(row.value || "")
      var byArtist = String(row.artist || "")
      if (byArtist !== "") {
        root.stack = root.stack.concat([
          { mode: "list", tag: "album", title: byArtist, filter: [["artist", byArtist]] },
          { mode: "find", title: albumName + " — tracks", sort: "track",
            album: albumName,
            filter: [["artist", byArtist], ["album", albumName]] }
        ])
        root.sel = 0
        root.closeDetails()
        return
      }
      root.pushFrame({ mode: "find", title: albumName + " — tracks", sort: "track",
                       album: albumName, filter: [["album", albumName]] })
      return
    }
    if (row.type === "value") {
      // A tag value: albums of that artist, albums in that genre, or the songs
      // of an album. The bridge wants filters as [tag, value] pairs, and the
      // filter grows as the stack does.
      var tag = String(root.frame.tag || "album")
      var value = String(row.value || "")
      var base = root.frame.filter || []
      if (tag === "album") {
        root.pushFrame({ mode: "find", title: value + " — tracks", sort: "track",
                         album: value, filter: base.concat([["album", value]]) })
        return
      }
      root.pushFrame({ mode: "list", tag: "album", title: value,
                       filter: base.concat([[tag, value]]) })
      return
    }
    if (rowIsSong(row) && row.file) host.addAndPlay(row.file)
  }

  // ------------------------------------------------------------ adding to the queue
  //
  // `a` on a row appends what that row stands for: a track, the whole album or
  // artist a search group represents, everything under a folder. `A` appends
  // everything the current list is. Both are single MPD commands (findadd /
  // searchadd) rather than one `add` per row, so adding an artist with 900 songs
  // is one round trip.
  function addRow() {
    root.addOne(root.rows[root.sel])
  }

  function addOne(row) {
    if (!row) return
    var type = String(row.type || "")
    if (type === "header") return
    // The radio browse is not the player's business (see activate): a browse row
    // opens the level it stands for whether or not MPD is up, which is the one
    // thing this tab promises while the player is down.
    if (type === "radio") { root.openRadioLevel(row); return }
    // A station row can be on screen while the player is down -- the directory is a
    // query, not MPD. Appending a stream is the player's business, so there is
    // something to say instead of going quiet (the browse row answers for the same
    // reason).
    if (type === "radioStation" && !root.up) {
      root.flash("MPD is down — adding a station needs the player"); return
    }
    if (!root.up) return
    var what = ""

    if (type === "startAlbum") {
      // One command for the album, not one `add` per track: the filter is the same
      // one the album's own view would use. The albumartist narrows it, because a
      // record's title alone can be shared by two artists.
      var albumFilter = [["album", String(row.album || "")]]
      if (String(row.albumartist || "") !== "")
        albumFilter.push(["albumartist", String(row.albumartist)])
      host.mutation("findadd", { filter: albumFilter })
      what = "Album “" + String(row.album || "") + "”"
    } else if (type === "startGenre") {
      host.mutation("findadd", { filter: [["genre", String(row.genre || "")]] })
      what = "everything in " + String(row.genre || "")
    } else if (type === "group") {
      if (row.kind === "artist") {
        host.mutation("findadd", { filter: [["artist", String(row.value || "")]] })
        what = "all tracks by " + String(row.value || "")
      } else {
        host.mutation("findadd", { filter: [["album", String(row.value || "")]] })
        what = "Album “" + String(row.value || "") + "”"
      }
    } else if (type === "value") {
      var tag = String(root.frame.tag || "")
      if (tag === "") { root.flash("this list cannot be appended as a filter"); return }
      host.mutation("findadd", { filter: (root.frame.filter || []).concat([[tag, String(row.value || "")]]) })
      what = String(row.value || "")
    } else if (type === "directory") {
      host.addUri(String(row.directory || ""))
      what = "Folder " + String(row.directory || "")
    } else if (type === "playlist") {
      host.mutation("loadplaylist", { name: String(row.playlist || "") })
      what = "Playlist " + String(row.playlist || "") + " (replaces the queue)"
    } else if (type === "radioStation") {
      // One `add` with the stream URL: the queue keeps playing, the station waits
      // its turn -- the same thing `a` does on a library row.
      host.addUri(String(row.url_resolved || row.url || ""))
      what = root.stationTitle(row)
    } else if (row.file) {
      host.addUri(String(row.file))
      what = root.rowTitle(row)
    }

    if (what !== "") root.flash("appended: " + what)
  }

  function addAll() {
    // There is no "all of it" for stations: each one is a stream, and `A` on a list
    // of them would put a hundred live streams in the queue. Nothing about that
    // needs the player, so the answer comes before the connection guard -- this is
    // the tab that is meant to work with MPD down.
    if (root.radioFrame()) { root.flash("a appends the selected station"); return }
    if (!root.up) return
    var mode = root.frameMode

    // Nothing on the start screen stands for a whole list: every row is one album or
    // one genre, and appending "all of it" would be the library.
    if (mode === "start") { root.flash("pick an album or genre — a appends it"); return }

    if (mode === "search") {
      var term = String(root.frame.term || "").trim()
      if (term === "") return
      host.mutation("searchadd", { term: term })
      root.flash("all hits for “" + term + "” appended")
      return
    }
    if (mode === "find") {
      var filter = root.frame.filter || []
      if (filter.length === 0) { root.flash("nothing to append"); return }
      host.mutation("findadd", { filter: filter })
      root.flash("all tracks of this list appended")
      return
    }
    if (mode === "list") {
      var base = root.frame.filter || []
      // A scoped search frame: its rows *are* the matches, so "A" appends those --
      // inside the category the user narrowed to. With a context filter (an artist
      // or a genre opened before) the frame stands for that narrowing: the bare
      // term would append library-wide hits while the list shows this artist's.
      // Without one -- the root Albums/Artists/Genres tab -- the term alone is the
      // whole scope, and that is what a tagged searchadd is for.
      var only = String(root.frame.search || "")
      if (only !== "") {
        if (base.length > 0) {
          host.mutation("findadd", { filter: base })
          root.flash("everything under this selection appended")
          return
        }
        host.mutation("searchadd", { term: only, tag: String(root.frame.tag || "album") })
        root.flash("all hits for “" + only + "” appended")
        return
      }
      if (base.length === 0) { root.flash("open an artist or album first, then A"); return }
      host.mutation("findadd", { filter: base })
      root.flash("everything under this selection appended")
      return
    }
    if (mode === "files") {
      var path = String(root.frame.path || "")
      if (path === "") { root.flash("open a folder first, then A"); return }
      host.addUri(path)
      root.flash("Folder " + path + " appended")
      return
    }
    if (mode === "plist") { root.flash("load a playlist: a on the list in the Playlists tab"); return }
    if (mode === "queue") { root.flash("in the queue, a appends single tracks"); return }
    root.flash("nothing to append here")
  }

  // A short confirmation in the footer: MPD answers `findadd` with a bare OK, and
  // "nothing happened" is the wrong reply to a keypress.
  property string flashText: ""

  function flash(text) {
    root.flashText = String(text)
    flashTimer.restart()
  }

  Timer {
    id: flashTimer
    interval: 3200
    repeat: false
    onTriggered: root.flashText = ""
  }

  // What the keys do right here, so nothing has to be remembered. `t` jumps to the
  // playing track from *every* view, so it is appended here instead of being
  // repeated in each list of keys -- but not while a field is open: there the
  // letters belong to the field, and `t` is just a letter.
  readonly property string hint: {
    if (root.promptMode !== "") return root.hintKeys
    // A filter that is still set says so -- otherwise "the list is short today"
    // looks like a bug.
    if (root.filterText !== "")
      return root.hintKeys + " · Filter: " + root.filterText + " · esc shows everything again"
    var keys = root.hintKeys
    // The two keys that are about the player rather than about this list travel
    // with every view.
    return keys === "" ? "" : keys + " · <> prev/next · t playing track"
  }

  // The keys of the current view, without the one key that is about the whole
  // player. See `hint` below.
  readonly property string hintKeys: {
    if (root.promptMode === "search")
      return (root.promptText === "" && !root.promptExplicit)
        ? "type to search · 1–9 switch tabs · ↓/↑ enters the list · / for digits · esc done"
        : "type to filter · ↓/↑ enters the list · enter plays the hit · ctrl+u clears · esc done"
    if (root.promptMode === "category")
      return "type to search in " + root.rootFrameFor(root.tab).title
        + " · ↓/↑ enters the list · enter shows them · esc back"
    if (root.promptMode === "radio")
      return "type a station name · ↓/↑ goes to the list · enter keeps the hits · esc done"
    if (root.promptMode === "filter")
      return "type to filter this list · ↓/↑ enters the list · ctrl+u clears · esc shows all"
    if (root.promptMode !== "") return "type · enter confirms · esc cancels"
    var mode = root.frameMode
    if (mode === "queue") return "enter plays · a appends · d removes · D clears · C keeps only the playing track"
    if (mode === "start") return "enter plays · l opens · a appends · f stars · r other picks · 0 is here"
    if (mode === "search") return "/ to type · enter opens · a appends · A all hits · h/esc back"
    if (mode === "list") return "enter goes in · a appends all of it · A appends the selection · h/esc back"
    if (mode === "find") return "enter plays · a appends · A whole list · f stars · h/esc back"
    if (mode === "files") return "enter opens/plays · a appends · A whole folder · ← back"
    if (mode === "playlists") return "enter opens · a loads · s saves the queue · r renames · d deletes"
    if (mode === "plist") return "enter plays · a appends · d removes the track · ← back"
    if (mode === "settings") return "enter/space toggles · -/+ change the value · 9 picks the tab · esc back"
    if (mode === "radio") return "enter opens/typing · / searches stations · 8 picks the tab"
    if (mode === "radioCountries" || mode === "radioGenres") return "enter shows its stations · h/esc back"
    if (mode === "radioStations") return "enter plays · a appends · i station info · / new search · h/esc back"
    return ""
  }

  function removeRow() {
    var row = root.rows[root.sel]
    if (!row || !root.up) return
    if (root.frameMode === "queue") {
      if (row.id !== undefined) host.removeId(row.id)
      return
    }
    if (root.frameMode === "playlists") {
      mutateAndReload("rmplaylist", { name: String(row.playlist || "") })
      return
    }
    if (root.frameMode === "plist") {
      var name = String(root.frame.name || "")
      if (name === "" || row.file === undefined) return
      mutateAndReload("playlistdelete", { name: name, pos: Number(root.sel) })
      return
    }
  }

  function moveRow(delta) {
    var row = root.rows[root.sel]
    if (!row || !root.up || root.frameMode !== "queue") return
    var from = Number(row.pos)
    var to = from + delta
    if (isNaN(from) || to < 0 || to >= root.rows.length) return
    host.moveSong(from, to)
    // Bring the model in step instead of reloading: a reload puts the selection
    // back on the first row (the loader does that for every list), and the next J/K
    // would then move whatever row happens to sit under the cursor rather than the
    // one the user is walking. MPD has taken the command; this is only the picture,
    // and in the queue a row index is its MPD position.
    var rows = (root.rows || []).slice()
    if (rows[from] && rows[to] && from !== to) {
      var swapped = rows[from]
      rows[from] = rows[to]
      rows[to] = swapped
      rows[from].pos = from
      rows[to].pos = to
      root.rows = rows
      root.allRows = rows
    }
    root.sel = Math.max(0, Math.min(root.rows.length - 1, root.sel + delta))
    // The model was just replaced, so the view is rebuilt; without this the
    // selection can walk off the bottom while the delegates come back. Same call
    // `step()` makes for the same reason.
    list.positionViewAtIndex(root.sel, ListView.Contain)
  }

  // Closing the overlay is also what invalidates a request still in flight: its
  // answer may only fill an overlay that is still wanted (see detailGeneration).
  function closeDetails() {
    root.detailGeneration = root.detailGeneration + 1
    root.detailRow = null
    root.detailLoading = false
  }

  function showDetails() {
    var row = root.rows[root.sel]
    if (!row) return
    if (root.detailRow !== null) { root.closeDetails(); return }
    // A start row stands for a collection, not a song: its `file` is only the track
    // the cover came from, and that track's tags would answer a question nobody
    // asked. Say which way the details are, instead of showing the wrong ones.
    if (row.type === "startAlbum" || row.type === "startGenre") {
      root.flash("open it first — i shows one track")
      return
    }
    // A station is in nobody's library: there is nothing for MPD to look up, and
    // the row already carries everything the pane can say. So this needs no
    // connection either -- and it invalidates any songinfo answer still in
    // flight, which would otherwise paint another row's tags over it.
    if (row.type === "radioStation") {
      root.detailGeneration = root.detailGeneration + 1
      root.detailLoading = false
      root.detailTitle = root.stationTitle(row)
      root.detailRow = root.stationDetail(row)
      return
    }
    if (!root.up) return
    var uri = String(row.file || root.host.songFile || "")
    if (uri === "") return
    var gen = ++root.detailGeneration
    root.detailLoading = true
    root.detailTitle = root.rowTitle(row)
    host.query("songinfo", { file: uri }, "detail", function(list, error) {
      // The overlay was closed or the frame left while MPD was answering: this
      // is no longer the row the user is looking at.
      if (gen !== root.detailGeneration) return
      root.detailLoading = false
      if (error !== "") { root.setInfo(error); return }
      root.detailRow = list.length > 0 ? list[0] : null
    })
  }

  // ------------------------------------------------------------------ prompt
  function openPrompt(mode, initial, focus, explicit) {
    root.promptMode = String(mode)
    root.promptText = String(initial || "")
    root.promptExplicit = explicit === true
    if (focus) Qt.callLater(function() { promptFocusTimer.restart() })
  }

  // 1..9 -> tab key, out of the one table the chips and the ring read too.
  function tabForNumber(value) {
    var index = Number(value) - 1
    return (index >= 0 && index < root.tabOrder.length) ? String(root.tabOrder[index].key) : ""
  }

  function closePrompt() {
    promptDebounce.stop()
    root.promptMode = ""
    root.promptText = ""
    root.promptTarget = ""
    root.clearLocalFilter()
  }

  // Which frames carry a list the local filter can narrow at all: the two views
  // MPD has no filter for (paths and playlist names, see openPromptForFrame).
  function filterableFrame() {
    var mode = root.frameMode
    return mode === "files" || mode === "playlists"
  }

  // Dropping the filter is one thing, showing the unfiltered list is another.
  // Only the view the filter belongs to gets its rows back: a frame without a
  // local filter (the settings list) has nothing to rebuild, and rebuilding it
  // from `allRows` is what handed the settings tab the file list.
  function clearLocalFilter() {
    if (root.filterText === "") return
    root.filterText = ""
    if (root.filterableFrame()) root.refreshFilteredRows()
  }

  // Leave the field but keep the term: the results stay on screen, the keys go to
  // the list (`a`, enter, j/k), and `/` comes back with the term still in the
  // field. Without the flush, a pending debounce would land after the fact and
  // wipe the list.
  function leavePrompt(flush) {
    promptDebounce.stop()
    // `flush` defaults to true: leaving the field normally applies a term the
    // list has not been asked for yet. Enter uses `false` when it opens the
    // group under the cursor -- those hits are on screen already, and re-running
    // the search would put the cursor back on the first heading, so the very
    // group the user meant would not open.
    if (flush !== false && root.promptMode === "search" && root.promptText.trim() !== "")
      root.applySearch(root.promptText)
    // An empty scoped field has nothing to scope: applying it again would only
    // rebuild the frame that is already there.
    if (root.promptMode === "category" && root.promptText.trim() !== "")
      root.applyCategorySearch(root.promptText)
    // The station search lives in the frame stack like the others: leaving the
    // field keeps the hits on screen instead of dropping back to the browse root.
    if (root.promptMode === "radio" && root.promptText.trim() !== "")
      root.applyRadioSearch(root.promptText)
    root.promptMode = ""
  }

  // Live search: every keystroke re-runs the query after a short pause, and the
  // bridge drops the query a newer one supersedes on the same channel -- so
  // typing eight letters costs one MPD search, not eight.
  function searchWhileTyping() {
    if (root.promptMode === "filter") { root.applyLocalFilter(root.promptText); return }
    if (root.promptMode !== "search" && root.promptMode !== "category"
        && root.promptMode !== "radio") return
    // What this search is, not what the mode may be by the time it runs.
    root.promptDebounceMode = root.promptMode
    promptDebounce.restart()
  }

  Timer {
    id: promptDebounce
    interval: 250
    repeat: false
    onTriggered: {
      // Only while the field still is the field this search was started in. A
      // pending search is either run for its own mode or dropped -- never
      // re-judged against a mode that changed in the meantime (submitPrompt,
      // closePrompt and leavePrompt all stop this timer as well).
      var mode = String(root.promptDebounceMode || "")
      if (mode === "" || mode !== root.promptMode) return
      if (mode === "category") { root.applyCategorySearch(root.promptText); return }
      if (mode === "radio") { root.applyRadioSearch(root.promptText); return }
      root.applySearch(root.promptText)
    }
  }

  // If no list arrives (the term did not change, nothing was re-queried), the
  // wish must not linger and steer some later load.
  Timer {
    id: pendingSelectGuard
    interval: 1500
    repeat: false
    onTriggered: root.pendingSelect = ""
  }

  // One search frame, reused: the top frame is replaced while the user keeps
  // typing, so the way back does not fill up with one frame per keystroke.
  function applySearch(term) {
    var trimmed = String(term || "").trim()
    var nextFrame = { mode: "search", term: trimmed,
                      title: trimmed === "" ? "Search" : "Search: " + trimmed }
    var top = root.stack.length > 0 ? root.stack[root.stack.length - 1] : null
    if (top && String(top.mode) === "search") {
      var next = root.stack.slice(0, root.stack.length - 1)
      next.push(nextFrame)
      root.sel = 0
      root.closeDetails()
      root.stack = next
      return
    }
    root.pushFrame(nextFrame)
  }

  function topFrame() {
    return root.stack.length > 0 ? root.stack[root.stack.length - 1] : null
  }

  // The scoped search: "the albums whose name contains this". Same behaviour as the
  // global one -- the top frame is replaced while typing, so the way back does not
  // collect one frame per keystroke.
  function applyCategorySearch(term) {
    var top = root.topFrame()
    var tag = (top && String(top.mode) === "list") ? String(top.tag || "album") : "album"
    var trimmed = String(term || "").trim()
    var base = root.rootFrameFor(root.tab).title
    // The narrowing the user has walked into (an artist, a genre) belongs to the
    // search: without it the field answered with the whole library while the frame
    // underneath still stood on that artist. A search frame carries the filter it
    // was built with, so typing on keeps it as well.
    var context = (top && top.filter) ? top.filter.slice() : []
    var nextFrame = { mode: "list", tag: tag, filter: context, search: trimmed,
                      title: trimmed === "" ? base : base + " · " + trimmed }
    if (top && String(top.mode) === "list" && top.search !== undefined) {
      root.sel = 0
      root.closeDetails()
      root.stack = root.stack.slice(0, root.stack.length - 1).concat([nextFrame])
      return
    }
    // Nothing typed and nothing to re-scope: Enter (or arrow-down) on an empty
    // scoped field must not push a second, identical-looking frame.
    if (trimmed === "") return
    root.pushFrame(nextFrame)
  }

  // The local filter: keeps the loaded list and shows the matching rows. Simple
  // substring, case-insensitive, over title and subtitle -- what a person sees.
  function refreshFilteredRows() {
    var needle = root.filterText.trim().toLowerCase()
    if (needle === "") {
      root.rows = root.allRows
      root.setInfo(root.infoFor(root.frameMode, root.frame || {}, root.allRows))
      return
    }
    var out = []
    for (var i = 0; i < root.allRows.length; i++) {
      var row = root.allRows[i]
      if (String(row.type || "") === "header") { out.push(row); continue }
      var hay = (String(root.rowTitle(row)) + " " + String(root.rowSub(row))).toLowerCase()
      if (hay.indexOf(needle) !== -1) out.push(row)
    }
    root.rows = out
    root.sel = root.firstSelectable(0)
    root.setInfo(out.length + " of " + root.allRows.length)
  }

  function applyLocalFilter(term) {
    root.filterText = String(term || "")
    root.refreshFilteredRows()
  }

  // What `/` opens here: a scoped search in the library tabs, a plain filter where
  // MPD has nothing to filter (paths, playlist names), and the global search
  // everywhere else -- which is what `/` did before.
  function openPromptForFrame(explicit) {
    var top = root.topFrame()
    var mode = top ? String(top.mode || "") : ""
    if (mode === "list") {
      root.openPrompt("category", String(top.search || ""), true, explicit)
      return
    }
    if (mode === "files" || mode === "playlists") {
      root.openPrompt("filter", root.filterText, true, explicit)
      return
    }
    // In the station directory `/` searches the directory -- from the browse root
    // and from a station list alike, and with the term it already carries.
    if (String(mode).indexOf("radio") === 0) {
      root.openPrompt("radio", String(top.search || ""), true, explicit)
      return
    }
    root.setTab("search", true)
  }

  function submitPrompt() {
    var text = root.promptText.trim()
    // Done typing: the scoped search keeps its result list, the station search
    // and the filter keep what they show, and in every case the field goes away.
    // Enter in the *list* then opens the row, exactly as in every other view.
    if (root.promptMode === "category" || root.promptMode === "filter"
        || root.promptMode === "radio") {
      // leavePrompt, not a bare reset: it stops the pending delayed search and
      // runs it for the mode it was started in. Clearing the mode alone left the
      // timer to fire against an empty mode, and the scoped search became a
      // global one.
      root.leavePrompt()
      return
    }
    if (root.promptMode === "search") {
      if (text === "") return
      root.applySearch(text)
      // The field stays up: a correction costs nothing, esc leaves it.
      return
    }
    if (root.promptMode === "save") {
      if (text === "" || !root.up) return
      mutateAndReload("saveplaylist", { name: text })
      root.setInfo("Queue saved as “" + text + "”")
      root.closePrompt()
      return
    }
    if (root.promptMode === "rename") {
      var row = root.rows[root.sel]
      // The name from the moment the prompt opened -- not from the row that
      // happens to be selected now (a reload in between would have moved it).
      var from = root.promptTarget
      if (text === "" || from === "" || !root.up) { root.promptTarget = ""; return }
      mutateAndReload("renameplaylist", { name: from, to: text })
      root.setInfo("“" + from + "” is now “" + text + "”")
      root.closePrompt()
      return
    }
    if (root.promptMode === "format") {
      if (text === "") return
      var srow = root.rows[root.sel]
      root.writeSetting("format", text, srow ? srow.title : "Label format")
      root.closePrompt()
      return
    }
    root.closePrompt()
  }

  Timer {
    id: promptFocusTimer
    interval: 30
    repeat: false
    onTriggered: keyCatcher.forceActiveFocus()
  }

  // -------------------------------------------------------------------- keys
  function handleKey(event) {
    var key = event.key
    var text = String(event.text || "")
    var shift = (event.modifiers & Qt.ShiftModifier) !== 0
    var ctrl = (event.modifiers & Qt.ControlModifier) !== 0

    // The prompt owns the keyboard while it is up.
    if (root.promptMode !== "") {
      if (key === Qt.Key_Escape) { root.closePrompt(); event.accepted = true; return }
      if (key === Qt.Key_Tab) { root.cycleTab(shift ? -1 : 1); event.accepted = true; return }
      // ↓/↑ leave the field and take over the list: "done typing, now picking".
      // The term stays, so `/` brings the field back where it was, and everything
      // the list offers (a, enter, i, j/k) works from here on.
      if ((root.promptMode === "search" || root.promptMode === "category"
           || root.promptMode === "filter" || root.promptMode === "radio")
          && (key === Qt.Key_Down || key === Qt.Key_Up)) {
        var wasMode = root.promptMode
        var goLast = (key === Qt.Key_Up)
        var hadTerm = root.promptText.trim() !== ""
        root.leavePrompt()
        root.sel = goLast ? root.lastSelectable() : root.firstSelectable(0)
        // The re-run above answers later and resets the selection to the top hit;
        // the wish has to survive that.
        if (hadTerm && wasMode !== "filter") { root.pendingSelect = goLast ? "last" : "first"; pendingSelectGuard.restart() }
        event.accepted = true
        return
      }
      if (ctrl && text === "u") { root.promptText = ""; root.searchWhileTyping(); event.accepted = true; return }
      if (key === Qt.Key_Return || key === Qt.Key_Enter) {
        // Live search makes the old "run it once more" pointless: Enter takes the
        // row that is selected -- the top hit while the field is fresh. Playing a
        // track keeps the field (the next search is one key away); opening a group
        // leaves it, because from there on the keys belong to the new list.
        if (root.promptMode === "search") {
          var row = root.rows[root.sel]
          // Opening a group leaves the field, because from there on the keys
          // belong to the new list. Closing it in place (no flush) keeps the
          // cursor on the group: the hits came from the term already typed.
          if (!rowIsSong(row)) root.leavePrompt(false)
          root.activate()
        } else {
          root.submitPrompt()
        }
        event.accepted = true
        return
      }
      if (key === Qt.Key_Backspace) {
        root.promptText = root.promptText.substring(0, Math.max(0, root.promptText.length - 1))
        root.searchWhileTyping()
        event.accepted = true
        return
      }
      // Numbers stay tab switches while the field is empty and was not asked for
      // with `/`: pressing 2 to peek at the search and then 3 to move on used to
      // end up as the search term "23". A term that begins with a digit goes
      // through `/` -- the explicit "I want to type" gesture. What counts as a
      // tab number is not spelled out here but asked of the table: `9` is the
      // settings tab, and it was typed into the field here instead of opening it.
      if (!root.promptExplicit && root.promptText === "" && text.length === 1
          && root.tabForNumber(text) !== "") {
        root.closePrompt()
        root.setTab(root.tabForNumber(text))
        event.accepted = true
        return
      }
      if (text.length === 1 && text >= " ") {
        // `/` is the gesture that opens the field, not a character. In an empty
        // field it means "I really do want to type -- digits included"; in a
        // filled one it stays a literal, so terms like "AC/DC" work.
        if (text === "/" && root.promptText === "") {
          root.promptExplicit = true
        } else {
          root.promptText += text
        }
        root.searchWhileTyping()
        event.accepted = true
      }
      return
    }

    // The details overlay owns it next.
    if (root.detailRow !== null) {
      if (key === Qt.Key_Escape || text === "i" || key === Qt.Key_Return || key === Qt.Key_Enter) {
        root.closeDetails()
        event.accepted = true
      }
      return
    }

    if (ctrl && text === "u") { root.step(-8); event.accepted = true; return }
    if (ctrl && text === "d") { root.step(8); event.accepted = true; return }

    if (key === Qt.Key_Escape) {
      // In the order of what is on top: the details overlay, then a set filter,
      // then one frame back, then closing the panel. Closing the whole panel from
      // three levels deep is not what somebody pressing `esc` means.
      if (root.detailRow !== null) { root.closeDetails(); event.accepted = true; return }
      if (root.filterText !== "") {
        root.filterText = ""
        root.refreshFilteredRows()
        event.accepted = true
        return
      }
      if (root.popFrame()) { event.accepted = true; return }
      root.filterText = ""
      root.setInfo("")
      host.close()
      event.accepted = true
      return
    }
    if (key === Qt.Key_Tab) { root.cycleTab(shift ? -1 : 1); event.accepted = true; return }
    // The digits reach a tab through the same table the chips are drawn from, so
    // a tab cannot be reachable by mouse and not by key. Both spellings count: the
    // character (a top row digit) and the key code (the numeric keypad), and the
    // table decides how far the range goes instead of a `9` written out here.
    var tabDigit = (text.length === 1 ? Number(text) : 0)
    if (!(tabDigit >= 1 && tabDigit <= root.tabOrder.length) && key >= Qt.Key_1
        && key <= Qt.Key_1 + root.tabOrder.length - 1)
      tabDigit = key - Qt.Key_1 + 1
    if (tabDigit >= 1 && tabDigit <= root.tabOrder.length) {
      var tabKey = root.tabForNumber(String(tabDigit))
      if (tabKey !== "") { root.setTab(tabKey); event.accepted = true; return }
    }
    // `0` reaches the tenth tab. The range above is 1-based and stops at nine, and
    // the start screen is the one tab that had to go somewhere without renumbering
    // the other nine. While a field is open the digit belongs to the field -- that
    // branch runs earlier, so this one only ever sees a list with the keys.
    if (text === "0" || key === Qt.Key_0) { root.setTab("start"); event.accepted = true; return }

    // Settings tab: -/+ step a number, space flips a switch. Before the global
    // volume/play bindings, which own those keys everywhere else.
    if (root.frameMode === "settings") {
      var srow = root.rows[root.sel]
      // One branch for both numeric kinds, through the same stepSetting() the
      // steppers on the row call. The sign arrives as text or as a key code (a
      // numpad sends the code), and this runs before the volume bindings -- so a
      // `-` on a settings row can never move the volume.
      var dir = (text === "-" || key === Qt.Key_Minus) ? -1
        : (text === "+" || text === "=" || key === Qt.Key_Plus || key === Qt.Key_Equal) ? 1 : 0
      if (dir !== 0 && srow && srow.type === "setting"
          && (srow.kind === "int" || srow.kind === "enum")) {
        root.stepSetting(srow, dir)
        event.accepted = true
        return
      }
      // Delegate to activate(): one place that knows what a row does, so extra
      // effects (the OSD preview, the "close the panel first" hint) cannot be
      // skipped by a key block that writes on its own.
      if (srow && (key === Qt.Key_Space || key === Qt.Key_Return || key === Qt.Key_Enter || text === "p")) {
        root.activate()
        event.accepted = true
        return
      }
    }

    if (key === Qt.Key_Slash) { root.openPromptForFrame(true); event.accepted = true; return }
    if (text === "i" && root.frameMode !== "playlists") { root.showDetails(); event.accepted = true; return }

    if (key === Qt.Key_Down || text === "j") { root.step(1); event.accepted = true; return }
    if (key === Qt.Key_Up || text === "k") { root.step(-1); event.accepted = true; return }
    if (key === Qt.Key_PageDown) { root.step(10); event.accepted = true; return }
    if (key === Qt.Key_PageUp) { root.step(-10); event.accepted = true; return }
    if (text === "t") { root.gotoCurrent(); event.accepted = true; return }
    // The ncmpcpp convention: > is the next track, < the previous one. (mpc's own
    // CLI spells them `next` and `prev`; the angle brackets are ncmpcpp's.) They
    // belong to the player, not to the list, so they work in every view.
    if (text === ">" || key === Qt.Key_Greater) {
      if (root.host) {
        root.host.nextTrack()
      }
      event.accepted = true
      return
    }
    if (text === "<" || key === Qt.Key_Less) {
      if (root.host) {
        // MPD's next/previous always start playing; a paused player should only
        // switch. Both commands go over the same connection, so the pause lands
        // right after the switch -- one event loop, effectively silent.
        root.host.previousTrack()
      }
      event.accepted = true
      return
    }
    if (text === "g") { root.sel = 0; root.centerOn(0); event.accepted = true; return }
    if (text === "G" || key === Qt.Key_End) {
      root.sel = Math.max(0, root.rows.length - 1)
      root.centerOn(root.sel)
      event.accepted = true
      return
    }

    if (key === Qt.Key_Return || key === Qt.Key_Enter || text === "l") {
      // On the start screen the two keys mean different things: one plays the
      // album, the other opens it.
      root.activate(key === Qt.Key_Return || key === Qt.Key_Enter)
      event.accepted = true
      return
    }
    if (key === Qt.Key_Backspace || key === Qt.Key_Left || text === "h") {
      if (!root.popFrame() && text === "h") root.setTab("queue")
      event.accepted = true
      return
    }

    if (text === "a") { root.addRow(); event.accepted = true; return }
    if (text === "A") { root.addAll(); event.accepted = true; return }
    if (text === "d") { root.removeRow(); event.accepted = true; return }
    if (text === "D") { if (root.frameMode === "queue") host.clearQueue(); event.accepted = true; return }
    // Keep only what is playing: MPD's `crop`, the counterpart to clearing.
    if (text === "C") { if (root.frameMode === "queue") host.cropQueue(); event.accepted = true; return }
    if (text === "x") {
      // A shuffle reorders everything, so unlike a single move the model cannot be
      // patched in place. Reload -- and let the selection land on what is playing,
      // which after a shuffle is where the eye wants to be.
      if (root.frameMode === "queue") {
        root.jumpToCurrent = true
        mutateAndReload("shuffle", {})
      }
      // Accepted in every frame, as it always was: `x` is a queue key, and the
      // other tabs should not fall through to the keys below with it.
      event.accepted = true
      return
    }
    if (text === "J") { root.moveRow(1); event.accepted = true; return }
    if (text === "K") { root.moveRow(-1); event.accepted = true; return }
    if (text === "s" && root.frameMode !== "search") { root.openPrompt("save", "", true, true); event.accepted = true; return }
    // The start screen's own reshuffle: the picks are random per load, so this just
    // asks again -- one key, and the section is different music.
    if (text === "r" && root.frameMode === "start") { root.loadFrame(); event.accepted = true; return }
    if (text === "f") { root.toggleFavorite(); event.accepted = true; return }
    // `F`: the star of what is *playing*, from any tab -- the band's glyph and the
    // two cards have this key. `f` stays the row under the cursor, so the two are
    // never the same wish by accident.
    if (text === "F") {
      var favState = root.host && root.host.toggleFavorite ? root.host.toggleFavorite() : null
      if (favState === null || favState === undefined) root.flash("not connected")
      else root.flash(favState ? "in favorites" : "out of favorites")
      event.accepted = true
      return
    }
    if (text === "r" && root.frameMode === "playlists") {
      var row = root.rows[root.sel]
      root.promptTarget = row ? String(row.playlist || "") : ""
      root.openPrompt("rename", root.promptTarget, true, true)
      event.accepted = true
      return
    }
    if (key === Qt.Key_Space || text === "p") { host.toggleTrack(); event.accepted = true; return }
    if (text === "z") { host.toggleOption("repeat"); event.accepted = true; return }
    if (text === "R") { host.toggleOption("random"); event.accepted = true; return }
    if (text === "c") {
      // `repeat` and `consume` contradict each other: the bar keeps the queue safe
      // by turning `consume` off whenever both are on (BarWidget.qml, the state
      // handler). Flipping consume on under a running loop was therefore undone by
      // the next state event -- the key looked dead. Asking for consume is asking
      // for the other half, so say it and stop the loop in the same breath; the
      // order matters, `repeat` first, so no event ever reports both as on.
      if (root.host && root.host.repeatOn) {
        root.host.setOption("repeat", 0)
        root.host.setOption("consume", 1)
        root.flash("consume on — repeat off")
      } else {
        root.host.toggleOption("consume")
      }
      event.accepted = true
      return
    }
    if (text === "v") { host.toggleOption("single"); event.accepted = true; return }
    if (key === Qt.Key_Plus || text === "+") { host.nudgeVolume(5); event.accepted = true; return }
    if (key === Qt.Key_Minus || text === "-") { host.nudgeVolume(-5); event.accepted = true; return }
    // Seeking is for a recording. A live stream has no timeline to move in, so
    // while one plays these two keys do nothing at all -- the same reason the band
    // draws no progress line for it (one measured stream: duration 0.000).
    if (key === Qt.Key_Comma) {
      if (!root.streamPlaying())
        host.bare("seek " + Math.max(0, Math.round(root.host.elapsed - 5)))
      event.accepted = true
      return
    }
    if (key === Qt.Key_Period) {
      if (!root.streamPlaying()) host.bare("seek " + Math.round(root.host.elapsed + 5))
      event.accepted = true
      return
    }
  }

  function step(delta) {
    if (root.rows.length === 0) return
    var at = root.sel
    var dir = delta > 0 ? 1 : -1
    for (var i = 0; i < Math.abs(delta); i++) {
      var next = at + dir
      // Section labels are not rows you can land on.
      while (next >= 0 && next < root.rows.length && !root.isSelectable(root.rows[next])) next += dir
      if (next < 0 || next >= root.rows.length) break
      at = next
    }
    root.sel = at
    list.positionViewAtIndex(root.sel, ListView.Contain)
  }

  function cycleTab(delta) {
    // Every tab the digits reach, in the same order -- radio and settings included.
    // A ring of seven sent `tab` from radio straight back to the queue (`indexOf`
    // found nothing, so -1 + 1 became 0) and made the README's `1`…`9`, `tab` cell
    // a lie. The ring reads the same table as the digits and the chips do, so the
    // two encodings of the order cannot drift apart again.
    var keys = []
    for (var i = 0; i < root.tabOrder.length; i++) keys.push(String(root.tabOrder[i].key))
    var at = keys.indexOf(root.tab)
    root.setTab(keys[(at + delta + keys.length) % keys.length])
  }

  // The band shows what is playing; the header thumbnail what is selected.
  readonly property string bandArt: root.host && root.host.hasSong ? root.host.artPath : ""

  // ------------------------------------------------------------------ window
  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.hostWidget
    bar: root.bar
    open: root.hostWidget ? root.hostWidget.opened === true : false
    focusTarget: keyCatcher
    centerOnBar: true
    contentWidth: panel.fittedContentWidth(Style.space(900))
    contentHeight: panel.cappedContentHeight(Style.space(610))

    onOpenChanged: if (open) {
      root.panelOpened()
      Qt.callLater(function() { if (keyCatcher) keyCatcher.forceActiveFocus() })
    }

    Item {
      id: keyCatcher
      anchors.fill: parent
      focus: true
      Keys.onPressed: function(event) { root.handleKey(event) }

      // The panel's own floor. Up to now the opaque part came from the backdrop's
      // gradient -- so in the looks that carry the cover inside the band (hero,
      // anchor) the panel had no floor at all and everything behind it showed
      // through. A plain rectangle, in the same colour the gradients end in, so the
      // blurred looks are unchanged and the flat ones are opaque.
      Rectangle {
        anchors.fill: parent
        color: root.bg
      }

      // ------------------------------------------ the cover behind the panel
      // Two treatments live in Backdrop.qml: the blurred cover (the classic look)
      // and the sharp, dimmed one (musify's trick). Which one shows, and whether any
      // shows at all, follows the look setting -- the hero and anchor looks
      // carry their own cover and leave the panel plain.
      Backdrop {
        id: backdrop
        anchors.fill: parent
        mode: root.backdropMode
        level: root.backdropLevel
        source: root.host ? root.host.artPath : ""
      }

      // ----------------------------------------------------------- header
      Item {
        id: header
        anchors { top: parent.top; left: parent.left; right: parent.right }
        height: Style.space(40)

        Row {
          anchors { left: parent.left; verticalCenter: parent.verticalCenter }
          spacing: Style.space(12)

          Text {
            text: "MPD"
            color: root.accent
            font.family: root.fontFamily
            font.pixelSize: Style.font.subtitle
            font.bold: true
            height: header.height
            verticalAlignment: Text.AlignVCenter
          }

          Column {
            anchors.verticalCenter: parent.verticalCenter
            spacing: 0

            Text {
              text: root.breadcrumb()
              color: root.fg
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              width: Math.min(implicitWidth, Style.space(360))
            }

            // Only when it matters: an address and a version number are not worth
            // a line of their own, a connection that is not up is.
            Text {
              visible: !root.up
              text: root.host && root.host.lastError !== ""
                ? root.host.lastError : "connecting …"
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }
        }

        Row {
          anchors { right: parent.right; verticalCenter: parent.verticalCenter }
          spacing: Style.space(8)

          // The chips carry the tab names, not the digits: a row of nine bare
          // numbers says nothing about what any of them opens. The nine digits
          // still switch tabs -- that is what the table above is for -- and the
          // chip says which one it is while the pointer rests on it, because the
          // footer's key hints have no room for another entry.
          Repeater {
            model: root.tabOrder

            delegate: Item {
              required property var modelData
              required property int index
              readonly property string chipKey: modelData.key
              readonly property string chipHint: modelData.label + " — key " + (index + 1)
              implicitWidth: chipText.implicitWidth + Style.space(16)
              implicitHeight: Style.space(24)

              Rectangle {
                anchors.fill: parent
                radius: Style.cornerRadius
                color: root.tab === modelData.key
                  ? (root.phosphorGlow ? root.accent : root.selBg) : "transparent"
                border.width: root.tab === modelData.key ? 0 : Math.max(1, Style.normalBorderWidth)
                border.color: root.line
              }

              Text {
                id: chipText
                anchors.centerIn: parent
                // In the phosphor look the chip carries its digit, the way the
                // status line of the terminal player off which this look is built
                // does: one glyph more, and the keys stop being secret knowledge.
                text: (root.phosphor ? String((index + 1) % 10) + " " : "") + modelData.label
                color: root.tab === modelData.key
                  ? (root.phosphorGlow ? root.bg : root.selFg) : root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                hoverEnabled: true
                onClicked: root.setTab(chipKey)
                // The glyph buttons in the band do the same: the footer explains
                // what the pointer is on. Cleared only while the hint is still
                // this chip's, so moving on to a band button cannot wipe its text.
                onEntered: root.hoverHint = chipHint
                onExited: if (root.hoverHint === chipHint) root.hoverHint = ""
              }
            }
          }
        }
      }

      Rectangle {
        id: headerRule
        anchors { top: header.bottom; left: parent.left; right: parent.right }
        height: 1
        color: root.rule
      }

      // ---------------------------------------------------------- now playing
      // The band is its own file per look (Band*.qml). Values are bound in
      // wireBand(); the two things the band wants to say (a footer line, a hover
      // explanation) come back as signals.
      // The band carries its own height, and the looks differ: 74 px (classic),
      // 100 (sharp), 104 (hero), 126 (anchor). In the settings tab that pushed the
      // rows below it down or up on every look change -- and the pointer had to
      // follow the very value it was changing. There the band gets a slot as tall
      // as the tallest look, so the list never moves; the leftover room stays as
      // backdrop. Everywhere else each look keeps its own height.
      Item {
        id: bandSlot
        anchors { top: headerRule.bottom; topMargin: Style.space(7)
                  left: parent.left; right: parent.right }
        height: root.frameMode === "settings"
          ? Style.space(126)
          : (nowBand.item ? nowBand.item.implicitHeight : 0)

        Loader {
                    // The band's text needs its own layer. With a cover backdrop the artwork runs
                    // straight through the title and the meta line; the sharp look is only the loudest
                    // case, and at native size the quiet ones are just as hard to read. The scrim is
                    // the panel colour at strength where the text sits and fades out before the
                    // artwork below it. Declared before the band, so the band's own plate and cover
                    // stay on top of it.
                    Rectangle {
                      anchors { top: parent.top; left: parent.left; right: parent.right }
                      height: Math.max(parent.height, Style.space(126))
                      gradient: Gradient {
                        GradientStop { position: 0.0; color: root.bg }
                        GradientStop { position: 0.45; color: Util.alpha(root.bg, 0.62) }
                        GradientStop { position: 1.0; color: Util.alpha(root.bg, 0.0) }
                      }
                    }
          
          id: nowBand
          anchors { top: parent.top; left: parent.left; right: parent.right }
          sourceComponent: root.bandComponent()

          onLoaded: root.wireBand(item)
        }
      }

      // ------------------------------------------------------------- list
      // The queue's column heads: the same x as the rows below (lengthWidthFor,
      // glyphGutterFor), so each column says what it holds. Three, since the
      // artist column is gone: what the head does not say rides behind the title.
      Item {
        id: columnHeads
        visible: root.frameMode === "queue" && root.rows.length > 0
        anchors { top: bandSlot.bottom; topMargin: visible ? Style.space(6) : 0
                  left: parent.left; right: parent.right }
        height: visible ? Style.space(20) : 0

        Text {
          x: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter
          text: "#"
          color: root.dim; opacity: 0.62
          font.family: root.fontFamily; font.pixelSize: Style.font.caption
          font.letterSpacing: 1.5
        }
        Text {
          x: Style.space(8) + Style.space(18) + Style.space(10)
          anchors.verticalCenter: parent.verticalCenter
          text: "TITLE"
          color: root.dim; opacity: 0.62
          font.family: root.fontFamily; font.pixelSize: Style.font.caption
          font.letterSpacing: 1.5
        }
        Text {
          anchors { right: parent.right; verticalCenter: parent.verticalCenter
                    rightMargin: Style.space(6) + root.glyphGutterFor(columnHeads.width) + Style.space(8) }
          text: "TIME"
          color: root.dim; opacity: 0.62
          font.family: root.fontFamily; font.pixelSize: Style.font.caption
          font.letterSpacing: 1.5
        }
        Rectangle {
          anchors { left: parent.left; right: parent.right; bottom: parent.bottom
                    leftMargin: Style.space(8); rightMargin: Style.space(8) }
          height: 1
          color: root.fg
          opacity: 0.12
        }
      }

      ListView {
        id: list
        anchors { top: columnHeads.bottom; topMargin: Style.space(6)
                  left: parent.left; right: parent.right
                  bottom: footer.top; bottomMargin: Style.space(6) }
        clip: true
        model: root.rows
        spacing: Style.space(1)
        // What the screen can hold, measured: the band and the footer take what
        // they take, and the start screen's section count depends on it.
        onHeightChanged: root.startHeight = height

        delegate: Item {
          id: slot
          required property var modelData
          required property int index
          width: list.width
          height: queueHead.height + rowItem.height

          // The group head above the first row of a run (queueGroups): cover,
          // album, the record's artist and year, and on the right what the run
          // holds. Not a row -- it cannot be selected and the keys walk past it.
          readonly property var head: root.frameMode === "queue"
            ? (root.queueHeads[slot.index] || null) : null
          property string headThumb: ""
          function loadHeadThumb() {
            slot.headThumb = ""
            var h = slot.head
            if (!h || h.kind !== "album" || !root.host || h.file === "") return
            var file = h.file
            slot.artFor(file, h.album, h.albumartist,
              function() { return !!slot.head && slot.head.file === file },
              function(path) { slot.headThumb = path })
          }
          // One art fetch, shared by the head and the album row: the host hands
          // art out of its cache by song uri, so a second ask costs nothing. An
          // answer that lands after the item was recycled is dropped by `still`,
          // which compares the file it was asked for; `apply` puts the path in
          // the item's own slot.
          function artFor(file, album, albumartist, still, apply) {
            root.host.artFor(file, album, albumartist, function(path) {
              if (!still()) return
              apply(String(path || ""))
            })
          }
          // A delegate torn down in the same breath as its data leaves the id
          // null for one handler call -- the head went with it, nothing to load.
          onHeadChanged: if (slot) slot.loadHeadThumb()
          Component.onCompleted: slot.loadHeadThumb()

          Item {
            id: queueHead
            visible: slot.head !== null
            width: parent.width
            height: visible ? Style.space(34) : 0

            // A rule between two records; none above the first one.
            Rectangle {
              visible: slot.index > 0
              anchors { left: parent.left; right: parent.right; top: parent.top
                        leftMargin: Style.space(8); rightMargin: Style.space(8) }
              height: 1
              color: root.fg
              opacity: 0.10
            }

            Rectangle {
              id: headCover
              anchors { left: parent.left; leftMargin: Style.space(8)
                        verticalCenter: parent.verticalCenter; verticalCenterOffset: Style.space(1) }
              width: Style.space(24)
              height: width
              radius: Style.cornerRadius
              clip: true
              color: slot.headThumb !== "" ? "transparent" : Util.alpha(root.fg, 0.06)
              Image {
                anchors.fill: parent
                visible: status === Image.Ready
                source: slot.headThumb !== "" ? "file://" + slot.headThumb : ""
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
                sourceSize.width: 60
                sourceSize.height: 60
              }
              Text {
                anchors.centerIn: parent
                visible: slot.headThumb === ""
                text: !slot.head ? "" : (slot.head.kind === "radio" ? "\U000F0439"
                  : (slot.head.kind === "loose" ? "\U000F0387" : "\U000F0025"))
                color: root.accent
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle
              }
            }

            Text {
              id: headTitle
              anchors { left: headCover.right; leftMargin: Style.space(10)
                        verticalCenter: headCover.verticalCenter }
              width: Math.min(implicitWidth, parent.width * 0.5)
              text: slot.head ? String(slot.head.title || "") : ""
              color: root.fg
              font.family: root.fontFamily
              font.pixelSize: Style.font.subtitle
              font.weight: Font.Bold
              font.letterSpacing: 0.6
              elide: Text.ElideRight
            }

            Text {
              anchors { left: headTitle.right; leftMargin: Style.space(10)
                        right: headNote.left; rightMargin: Style.space(12)
                        verticalCenter: headCover.verticalCenter }
              // The mark belongs to the head, not to the string the tests read.
              readonly property string sub: root.queueHeadSub(slot.head)
              text: sub === "" ? "" : "\u00b7 " + sub
              visible: text !== ""
              color: root.dim
              opacity: 0.75
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              elide: Text.ElideRight
            }

            Text {
              id: headNote
              anchors { right: parent.right; verticalCenter: headCover.verticalCenter
                        rightMargin: Style.space(6) + root.glyphGutterFor(slot.width) + Style.space(8) }
              text: root.queueHeadNote(slot.head)
              color: root.dim
              opacity: 0.62
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
            }

            // The wheel scrolls the list over a head as it does over a row.
            MouseArea {
              anchors.fill: parent
              acceptedButtons: Qt.NoButton
              onWheel: function(wheel) { root.step(wheel.angleDelta.y > 0 ? -3 : 3) }
            }
          }

        Item {
            id: rowItem
            y: queueHead.height
              // Two glyph buttons on every one of ~90 rows is a lot of noise down the right
              // edge. They stay quiet until the pointer is on the row or the row is selected.
              readonly property bool glyphsHot: rowHover.hovered || rowItem.selected
              HoverHandler { id: rowHover }
            readonly property var modelData: slot.modelData
            readonly property int index: slot.index
            width: slot.width
            height: rowItem.startRow ? Style.space(27)
              : (rowItem.sectionHeader ? Style.space(30)
                : (rowItem.isHeader ? Style.space(22) : Style.space(26)))

            readonly property string rowType: String(rowItem.modelData.type || "")
            readonly property bool isHeader: rowItem.rowType === "header"
            readonly property bool isSettingRow: rowItem.rowType === "setting"
            // The right rail. The length is a share of the row with a floor and a
            // ceiling, so a short queue row and a wide panel do not put the clock in
            // a different place each time; the gutter behind it is three square
            // slots, wide enough for the glyphs and narrow enough to stay a margin.
            readonly property real lengthWidth: root.lengthWidthFor(rowItem.width)
            readonly property real glyphGutter: root.glyphGutterFor(rowItem.width)
            readonly property real glyphSlot: rowItem.glyphGutter / 3
            // The settings label column: a fixed share so the hints line up down
            // the tab instead of starting wherever the longest label ends.
            readonly property real labelWidth: Math.max(Style.space(140), Math.min(rowItem.width * 0.18, Style.space(180)))
            // A section head is structure, not a row: quiet, and one opacity for
            // every head (the setting and the delegate read the same number).
            readonly property real sectionHeadOpacity: rowItem.sectionHeader ? 0.62 : 0.9
            // An album row of the start screen carries a cover: the one thing the title
            // cannot say, and the difference between "a list of words" and "what the
            // library has". The host hands out art from its cache by song uri, so a
            // second open costs nothing; an answer that lands after the row was
            // recycled is dropped by comparing the file it was asked for.
            readonly property bool startRow: rowItem.rowType === "startAlbum"
              || rowItem.rowType === "startTrack"
            // The album rows of a search: a record stands there, so it carries the
            // cover (round seven of the mockups). Only in the search -- the album
            // rows of a find frame are its result, not a list of records.
            readonly property bool searchAlbumRow: root.frameMode === "search"
              && rowItem.rowType === "group"
              && String((rowItem.modelData || {}).kind || "") === "album"
            property string thumb: ""
            function loadThumb() {
              rowItem.thumb = ""
              var r = rowItem.modelData
              if (!(rowItem.startRow || rowItem.searchAlbumRow) || !r || !root.host) return
              var file = String(r.file || "")
              if (file === "") return
              slot.artFor(file, String(r.album || ""), String(r.albumartist || ""),
                function() { return (rowItem.startRow || rowItem.searchAlbumRow)
                  && String((rowItem.modelData || {}).file || "") === file },
                function(path) { rowItem.thumb = path })
            }
            Component.onCompleted: rowItem.loadThumb()
            onModelDataChanged: rowItem.loadThumb()
            // A heading over a group of rows: the sections of the settings tab and
            // the three the search builds (Artists / Albums / Tracks). It is drawn
            // as a quiet label with a rule above it -- the accent belongs to what
            // plays, not to structure.
            readonly property bool sectionHeader: rowItem.isHeader
              && (root.frameMode === "settings" || root.frameMode === "search"
                  || root.frameMode === "start")
            // The mark belongs to the list, so it only shows while the list really
            // holds the keyboard. With a prompt up the field owns it (see the head of
            // handleKey: `+`, `a` and `A` are letters there), and a marked row would
            // promise the action those keys do only once the list has them -- the
            // first hit already wore the mark while `+` did nothing. `sel` keeps its
            // value, every key path (addRow, addAll, d, D, C) is untouched: the one
            // truth for "who has the keys" is the prompt state itself, and only the
            // drawing waits for the hand-over (↓/↑ out of the field).
            readonly property bool doorRow: rowItem.isHeader
              && (!!(rowItem.modelData || {}).door || !!(rowItem.modelData || {}).tab)
            readonly property bool selected: index === root.sel
              && (!rowItem.isHeader || rowItem.doorRow)
              && root.promptMode === ""

            Rectangle {
              anchors.fill: parent
              color: rowItem.selected ? root.selBg : "transparent"
              radius: Style.cornerRadius
            }

            // The playing row in the phosphor look: an accent wash from the left
            // gutter into nothing, so the eye finds the track from anywhere down
            // the list. Structural, so it stays on a light theme too.
            Rectangle {
              anchors.fill: parent
              visible: root.phosphor && !rowItem.isHeader
                && root.isActiveRow(rowItem.modelData)
              radius: Style.cornerRadius
              gradient: Gradient {
                orientation: Gradient.Horizontal
                GradientStop { position: 0.0; color: Util.alpha(root.accent, 0.20) }
                GradientStop { position: 0.55; color: Util.alpha(root.accent, 0.04) }
                GradientStop { position: 1.0; color: Util.alpha(root.accent, 0.0) }
              }
            }

            // The queue's number gutter: a hairline between the number and the
            // title, so the column reads as one edge down the whole record.
            Rectangle {
              visible: root.frameMode === "queue" && !rowItem.isHeader
              x: Style.space(8) + Style.space(18) + Style.space(4)
              width: 1
              y: -list.spacing
              height: rowItem.height + list.spacing
              color: root.fg
              opacity: 0.16
            }

            // The row that is playing right now. The colour + bold on the title
            // alone is easy to miss while scrolling a long queue, and it is the
            // same tone the keyboard selection uses -- so this bar is a second,
            // independent mark. Square on purpose: a one-sided edge should not be
            // rounded, and it has to stay visible when the row is also selected.
            Rectangle {
              anchors { top: parent.top; bottom: parent.bottom }
              x: root.frameMode === "queue" ? Style.space(8) + Style.space(18) + Style.space(3) : 0
              width: Math.max(2, Style.space(2))
              color: root.accent
              visible: !rowItem.isHeader && root.isActiveRow(rowItem.modelData)
            }

            // The rule between two groups in the settings tab. Only from the second
            // group on: above the first one a line would cut the list off from the
            // band, and there is nothing above it to separate from.
            Rectangle {
              id: groupRule
              visible: rowItem.sectionHeader && index > 0
              x: Style.space(8)
              y: 0
              width: parent.width - Style.space(16)
              height: 1
              color: root.fg
              opacity: 0.14
            }

            // A section label: artists / albums / tracks. Same type as the group
            // heads of the settings: 11 px, tracked out, at 0.62 -- structure, not
            // content, so it stays below the rows' newly raised title step.
            Text {
              visible: rowItem.isHeader
              anchors { left: parent.left; leftMargin: Style.space(8); verticalCenter: parent.verticalCenter }
              anchors.verticalCenterOffset: rowItem.sectionHeader && index > 0 ? Style.space(3) : 0
              text: rowItem.isHeader ? String(rowItem.modelData.title || "") : ""
              color: rowItem.sectionHeader ? root.dim : root.accent
              opacity: rowItem.sectionHeadOpacity
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              font.bold: !rowItem.sectionHeader
              // Capitalisation is a display choice, not data: the row keeps "In the
              // bar" (so the README and the search tab stay untouched) and reads as
              // a heading here.
              font.capitalization: rowItem.sectionHeader ? Font.AllUppercase : Font.MixedCase
              font.letterSpacing: rowItem.sectionHeader ? 1.7 : 0
            }

            // A head that already carries a right-hand note keeps it there, in the
            // quieter caption tone -- the title is the heading, this only qualifies
            // it.
            Text {
              visible: rowItem.isHeader
                && String((rowItem.modelData || {}).hint || "") !== ""
              anchors { right: parent.right; rightMargin: Style.space(8)
                        verticalCenter: parent.verticalCenter }
              text: rowItem.isHeader ? String((rowItem.modelData || {}).hint || "") : ""
              color: root.fg
              opacity: 0.30
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              width: Math.min(implicitWidth, parent.width * 0.45)
            }

            // The row's click target: declared before the `+` so the button keeps
            // its own clicks (a row-wide MouseArea after it would swallow them).
            MouseArea {
              anchors.fill: parent
              enabled: !rowItem.isHeader || rowItem.doorRow
              cursorShape: Qt.PointingHandCursor
              onClicked: function(mouse) {
                if (rowItem.isHeader && !rowItem.doorRow) return
                root.sel = rowItem.index
                if (rowItem.doorRow) { root.activate(); return }
                // In the settings tab a click means "change this", like any switch.
                if (root.frameMode === "settings") root.activate()
              }
              onDoubleClicked: if (!rowItem.isHeader) { root.sel = rowItem.index; root.activate() }
              onWheel: function(wheel) { root.step(wheel.angleDelta.y > 0 ? -3 : 3) }
            }

            // The cover of a start row, left of its text. Square-ish and small: it is
            // there to be recognised, not to be looked at.
            Rectangle {
              id: thumbFrame
              visible: (rowItem.startRow || rowItem.searchAlbumRow) && rowItem.thumb !== ""
              anchors { left: parent.left; leftMargin: Style.space(8)
                        verticalCenter: parent.verticalCenter }
              width: Style.space(24)
              height: width
              radius: Style.cornerRadius
              clip: true
              color: "transparent"
              Image {
                anchors.fill: parent
                source: rowItem.thumb !== "" ? "file://" + rowItem.thumb : ""
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
                sourceSize.width: 60
                sourceSize.height: 60
              }
            }

            // The row's text: a flexible title with the meta inline behind it. Both
            // stop at the length column, so neither can run under the clock or the
            // glyph gutter.
            Item {
              id: rowText
              visible: !rowItem.isHeader && !rowItem.isSettingRow
              anchors { left: parent.left
                        leftMargin: Style.space(8)
                          + (rowItem.startRow || rowItem.searchAlbumRow ? Style.space(32) : 0)
                        right: lengthText.left
                        rightMargin: Style.space(8)
                        verticalCenter: parent.verticalCenter }
              height: Style.space(18)

              // The number on the record, where the row *is* a track of the album
              // the frame stands for -- there it is information. Anywhere else it
              // leads the title already or lies about the order.
              Text {
                id: trackNoText
                readonly property bool queueRow: root.frameMode === "queue"
                readonly property string no: queueRow
                  ? (root.isActiveRow(rowItem.modelData) ? "▶"
                     : (root.isStream(rowItem.modelData) ? "·" : root.trackNo(rowItem.modelData)))
                  : (root.frameAlbum === "" ? "" : root.trackNo(rowItem.modelData))
                visible: no !== ""
                text: no
                width: (visible || queueRow) ? Style.space(18) : 0
                anchors { left: parent.left; verticalCenter: parent.verticalCenter }
                color: root.isActiveRow(rowItem.modelData) ? root.accent
                  : (rowItem.selected ? root.selFg : root.dim)
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              Text {
                id: titleText
                readonly property real trackOffset: trackNoText.width > 0
                  ? trackNoText.width + Style.space(10) : 0
                // The meta keeps a share of the line even when the title is long;
                // it is the answer to "why is this here" in the search.
                readonly property real metaRoom: metaText.visible
                  ? Math.min(metaText.implicitWidth,
                      Math.max(0, rowText.width - trackOffset) * 0.45) + Style.space(10)
                  : 0
                anchors { left: parent.left; leftMargin: trackOffset
                          verticalCenter: parent.verticalCenter }
                text: root.rowTitle(rowItem.modelData)
                color: root.isActiveRow(rowItem.modelData) ? root.accent
                  : (rowItem.selected ? root.selFg : root.fg)
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle
                font.weight: Font.DemiBold
                elide: Text.ElideRight
                // In the queue the artist column starts at a fixed x; an empty cell
                // gives its room to the title (rule b of the phosphor round).
                width: Math.min(implicitWidth, Math.max(0, rowText.width - trackOffset - metaRoom))
              }

              // `artist · album` (and the search's reason) on the same line, ten
              // pixels behind the title. One line, plain text, elided on the right --
              // the old column cut the reason mid-word and read as broken data.
              Text {
                id: metaText
                // Right behind the title, never in a cell of its own: the queue's
                // note (queueNote) is a continuation of the name, and an empty one
                // leaves the whole width to the title.
                x: titleText.x + titleText.width + Style.space(10)
                width: Math.max(0, rowText.width - x)
                anchors.verticalCenter: parent.verticalCenter
                // In the queue the note follows the name (rowNoteAt adds its mark).
                text: root.frameMode === "queue" ? root.rowNoteAt(rowItem.index)
                  : root.rowSub(rowItem.modelData,
                      rowItem.index > 0 ? root.rows[rowItem.index - 1] : null,
                      rowItem.index < root.rows.length - 1 ? root.rows[rowItem.index + 1] : null)
                visible: text !== ""
                color: rowItem.selected ? root.selFg : root.dim
                // The queue's note is information, not a footnote: readable.
                opacity: root.frameMode === "queue" ? 0.62 : 0.40
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                elide: Text.ElideRight
                textFormat: Text.PlainText
                wrapMode: Text.NoWrap
              }
            }

            // The length column: a fixed share of the row, right-aligned, at the
            // quiet 0.50 -- and the accent on the track that plays, like the title.
            Text {
              id: lengthText
              visible: !rowItem.isHeader && !rowItem.isSettingRow
              anchors { right: glyphRail.left; rightMargin: Style.space(8)
                        verticalCenter: parent.verticalCenter }
              width: rowItem.lengthWidth
              horizontalAlignment: Text.AlignRight
              text: root.rowRight(rowItem.modelData)
              color: root.isActiveRow(rowItem.modelData) ? root.accent
                : (rowItem.selected ? root.selFg : root.dim)
              opacity: root.isActiveRow(rowItem.modelData) ? 1.0 : 0.50
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
            }

            // In the settings tab the row is a label column, a hint that takes the
            // free space, and the value on the right. The label column is a share of
            // the row, so the hints start on one line down the whole tab.
            Item {
              id: settingsText
              visible: rowItem.isSettingRow
              anchors { left: parent.left; leftMargin: Style.space(8)
                        right: settingValueRow.left; rightMargin: Style.space(12)
                        verticalCenter: parent.verticalCenter }
              height: Style.space(18)

              Text {
                id: settingLabel
                anchors { left: parent.left; verticalCenter: parent.verticalCenter }
                width: rowItem.labelWidth
                text: root.rowTitle(rowItem.modelData)
                color: rowItem.selected ? root.selFg : root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle
                font.weight: Font.DemiBold
                elide: Text.ElideRight
              }

              Text {
                id: settingHint
                anchors { left: settingLabel.right; leftMargin: Style.space(8)
                          right: parent.right; verticalCenter: parent.verticalCenter }
                text: root.rowSub(rowItem.modelData,
                                  rowItem.index > 0 ? root.rows[rowItem.index - 1] : null)
                color: rowItem.selected ? root.selFg : root.dim
                opacity: 0.35
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                elide: Text.ElideRight
                textFormat: Text.PlainText
                wrapMode: Text.NoWrap
              }
            }

            // Value and controls, right-aligned: a switch for a boolean, the value
            // text plus `−`/`+` for a number or an enum. The steppers stay the same
            // calls as the -/+ keys (stepSetting); only their tone changes.
            Row {
              id: settingValueRow
              visible: rowItem.isSettingRow
              anchors { right: parent.right; rightMargin: Style.space(8)
                        verticalCenter: parent.verticalCenter }
              spacing: Style.space(12)

              Text {
                id: settingValueText
                visible: rowItem.modelData.kind !== "bool"
                width: visible ? implicitWidth : 0
                text: root.rowRight(rowItem.modelData)
                color: rowItem.selected ? root.selFg : root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
              }

              // `−`: the mouse half of the - key. Glyph checked against the font
              // (U+2212 in JetBrainsMono Nerd Font), not guessed.
              Item {
                id: stepMinus
                opacity: (rowItem.glyphsHot || minusArea.containsMouse) ? 0.70 : 0.30
                visible: rowItem.modelData.kind === "int" || rowItem.modelData.kind === "enum"
                width: Style.space(20)
                height: Style.space(18)

                Rectangle {
                  anchors.fill: parent
                  radius: Style.cornerRadius
                  color: minusArea.containsMouse ? root.accent : "transparent"
                  border.width: Math.max(1, Style.normalBorderWidth)
                  border.color: rowItem.selected ? root.selFg : root.line
                }

                Text {
                  anchors.centerIn: parent
                  text: "−"
                  color: minusArea.containsMouse ? root.bg : (rowItem.selected ? root.selFg : root.fg)
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  font.bold: true
                }

                MouseArea {
                  id: minusArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: function(mouse) { root.sel = rowItem.index; root.stepSetting(rowItem.modelData, -1) }
                }
              }

              // `+`: the mouse half of the + key (U+002B).
              Item {
                id: stepPlus
                opacity: (rowItem.glyphsHot || plusArea.containsMouse) ? 0.70 : 0.30
                visible: stepMinus.visible
                width: Style.space(20)
                height: Style.space(18)

                Rectangle {
                  anchors.fill: parent
                  radius: Style.cornerRadius
                  color: plusArea.containsMouse ? root.accent : "transparent"
                  border.width: Math.max(1, Style.normalBorderWidth)
                  border.color: rowItem.selected ? root.selFg : root.line
                }

                Text {
                  anchors.centerIn: parent
                  text: "+"
                  color: plusArea.containsMouse ? root.bg : (rowItem.selected ? root.selFg : root.fg)
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  font.bold: true
                }

                MouseArea {
                  id: plusArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: function(mouse) { root.sel = rowItem.index; root.stepSetting(rowItem.modelData, 1) }
                }
              }

              // The boolean is a switch now. It has no MouseArea of its own: the
              // row's click is the click, so the switch cannot fire a second time.
              Switch {
                id: settingSwitch
                visible: rowItem.isSettingRow && rowItem.modelData.kind === "bool"
                checked: rowItem.modelData.value === true
                foreground: root.fg
                accentColor: root.accent
              }
            }

            // The glyph gutter: three fixed slots for the row's actions (the bin,
            // the star, `+`), so the eye has one edge instead of three glyphs at
            // whatever offset their neighbours happen to need. Quiet at rest -- a
            // wall of stars and pluses on 2000 rows is noise -- and fully there when
            // the pointer is on the row or the row is the one that plays (then in
            // the accent). The hit areas are the slots; nothing was made smaller.
            Item {
              id: glyphRail
              visible: !rowItem.isHeader && !rowItem.isSettingRow
              anchors { right: parent.right; rightMargin: Style.space(6)
                        verticalCenter: parent.verticalCenter }
              width: rowItem.glyphGutter
              height: rowItem.glyphSlot

              // The bin, where something can actually be thrown away: a queue entry
              // or a song inside a stored playlist. Glyph checked against the font
              // (U+F01B4 in JetBrainsMono Nerd Font), not guessed.
              Item {
                id: trashButton
                x: 0
                width: rowItem.glyphSlot
                height: rowItem.glyphSlot
                visible: root.frameMode === "queue" || root.frameMode === "plist"
                opacity: (rowItem.glyphsHot || root.isActiveRow(rowItem.modelData)
                  || trashArea.containsMouse) ? 1.0 : 0.0

                Rectangle {
                  anchors.fill: parent
                  radius: Style.cornerRadius
                  color: trashArea.containsMouse ? root.accent : "transparent"
                  border.width: Math.max(1, Style.normalBorderWidth)
                  border.color: rowItem.selected ? root.selFg : root.line
                }

                Text {
                  anchors.centerIn: parent
                  text: "󰆴"
                  color: root.isActiveRow(rowItem.modelData) ? root.accent
                    : (trashArea.containsMouse ? root.bg
                      : (rowItem.selected ? root.selFg : root.fg))
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                }

                MouseArea {
                  id: trashArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: function(mouse) { root.sel = rowItem.index; root.removeRow() }
                }
              }

              // `f`: the star. Filled in the accent when it is set; otherwise it
              // appears with the row's other glyphs and takes the accent while the
              // row is the one that plays.
              Item {
                id: starButton
                readonly property bool on: root.isFavorite(rowItem.modelData)
                x: rowItem.glyphSlot
                width: rowItem.glyphSlot
                height: rowItem.glyphSlot
                visible: String((rowItem.modelData || {}).file || "") !== ""
                opacity: (rowItem.glyphsHot || root.isActiveRow(rowItem.modelData)
                  || starArea.containsMouse) ? 1.0 : 0.0

                Text {
                  anchors.centerIn: parent
                  text: "★"
                  color: starButton.on || root.isActiveRow(rowItem.modelData) ? root.accent
                    : (rowItem.selected ? root.selFg : root.dim)
                  opacity: starButton.on || root.isActiveRow(rowItem.modelData) ? 1.0 : 0.45
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }

                MouseArea {
                  id: starArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: function(mouse) { root.sel = rowItem.index; root.toggleFavorite() }
                }
              }

              // `+`: append what this row stands for -- the track, the album, the
              // artist, the folder. The mouse half of `a`.
              Item {
                id: addButton
                x: rowItem.glyphSlot * 2
                width: rowItem.glyphSlot
                height: rowItem.glyphSlot
                visible: true
                opacity: (rowItem.glyphsHot || root.isActiveRow(rowItem.modelData)
                  || addArea.containsMouse) ? 1.0 : 0.0

                Rectangle {
                  anchors.fill: parent
                  radius: Style.cornerRadius
                  color: addArea.containsMouse ? root.accent : "transparent"
                  border.width: Math.max(1, Style.normalBorderWidth)
                  border.color: rowItem.selected ? root.selFg : root.line
                }

                Text {
                  anchors.centerIn: parent
                  text: "+"
                  color: root.isActiveRow(rowItem.modelData) ? root.accent
                    : (addArea.containsMouse ? root.bg
                      : (rowItem.selected ? root.selFg : root.fg))
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }

                MouseArea {
                  id: addArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: function(mouse) { root.sel = rowItem.index; root.addOne(rowItem.modelData) }
                }
              }
            }
        }
        }
      }

      Text {
        anchors.centerIn: list
        visible: root.rows.length === 0
        // Constrained: an unconstrained centred line runs over the card's edge.
        width: list.width - Style.space(40)
        horizontalAlignment: Text.AlignHCenter
        elide: Text.ElideRight
        text: {
          if (root.loading) return "loading …"
          // The station directory answers without MPD, so a radio frame keeps its
          // own message rather than being told the player is down.
          if (!root.up && !root.radioFrame()) return "no connection to MPD"
          // Connected but deaf: the bridge's greeting probe says so (HEALTH_INTERVAL).
          // The row that fixes it is the Player group in the settings tab.
          if (root.host && root.host.connected && root.host.mpdHealthy === false)
            return "MPD has stopped answering — restart it in the settings tab (9)"
          if (root.frameMode === "search" && String(root.frame.term || "").trim() === "") return "type — it searches while you type"
          if (root.frameMode === "queue") return "queue is empty — a appends the selected track"
          if (root.frameMode === "playlists") return "no saved playlists — s saves the queue"
          return root.infoText
        }
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }

      // ------------------------------------------------------- song details
      Item {
        id: details
        anchors.fill: list
        visible: root.detailRow !== null || root.detailLoading
        z: 10

        Rectangle {
          anchors.fill: parent
          color: Util.alpha(root.bg, 0.98)
          radius: Style.cornerRadius
          border.width: Math.max(1, Style.normalBorderWidth)
          border.color: root.line
        }

        Text {
          id: detailsTitle
          anchors { top: parent.top; left: parent.left; right: parent.right; margins: Style.space(10) }
          text: root.detailTitle
          color: root.accent
          font.family: root.fontFamily
          font.pixelSize: Style.font.subtitle
          font.bold: true
          elide: Text.ElideRight
        }

        Text {
          anchors.centerIn: parent
          visible: root.detailLoading
          text: "loading …"
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }

        Flickable {
          anchors { top: detailsTitle.bottom; topMargin: Style.space(8)
                    left: parent.left; right: parent.right; bottom: parent.bottom
                    margins: Style.space(10) }
          visible: root.detailRow !== null
          contentWidth: width
          contentHeight: detailColumn.implicitHeight + Style.space(8)
          clip: true

          Column {
            id: detailColumn
            width: parent.width
            spacing: Style.space(1)

            Repeater {
              model: root.detailRow !== null ? root.detailPairs() : []

              delegate: Row {
                id: detailLine
                required property var modelData
                spacing: Style.space(8)

                Text {
                  text: modelData.label
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  width: Style.space(140)
                  elide: Text.ElideRight
                }

                Text {
                  text: modelData.value
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  width: detailColumn.width - Style.space(150)
                  wrapMode: Text.WrapAnywhere
                }
              }
            }
          }
        }

        Text {
          anchors { right: parent.right; bottom: parent.bottom; margins: Style.space(10) }
          text: "esc closes"
          color: root.faint
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      // The list is clipped by the footer, so its last row ends mid-height. Instead of
      // pretending the list stops on a whole row, the bottom fades into the panel: the
      // cut reads as "there is more", and the small key hints in the footer get a solid
      // floor instead of sitting on the artwork. It reaches the panel's bottom and is
      // declared before the footer, so the footer's own text stays on top.
      Rectangle {
        anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
        height: Style.space(78)
        gradient: Gradient {
          GradientStop { position: 0.0; color: Util.alpha(root.bg, 0.0) }
          GradientStop { position: 0.55; color: Util.alpha(root.bg, 0.96) }
          GradientStop { position: 1.0; color: root.bg }
        }
      }
      
      // ------------------------------------------------------------ footer
      Item {
        id: footer
        anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
        height: Style.space(40)

        Rectangle {
          anchors { top: parent.top; left: parent.left; right: parent.right }
          height: 1
          color: root.rule
        }

        // One line for what is going on: the prompt while one is up, otherwise
        // what the list is and what the keys do right here -- so `a` and `A`
        // do not have to be remembered.
        Item {
          id: statusRow
          anchors { top: parent.top; topMargin: Style.space(7); left: parent.left; right: parent.right }
          height: Style.space(22)

          Row {
            id: promptRow
            anchors.fill: parent
            spacing: Style.space(8)
            visible: root.promptMode !== ""

            Text {
              id: promptLabelText
              text: root.promptLabel
              color: root.accent
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              height: Style.space(22)
              verticalAlignment: Text.AlignVCenter
            }

            Rectangle {
              id: promptField
              // What is left between the label and the readout. A fixed width here
              // (row minus a constant) pushed the readout out of the card.
              width: Math.max(Style.space(120),
                promptRow.width - promptLabelText.width - promptInfoText.width
                - promptRow.spacing * 2 - Style.space(8))
              height: Style.space(22)
              color: "transparent"
              border.width: Math.max(1, Style.normalBorderWidth)
              border.color: root.accent
              radius: Style.cornerRadius

              Text {
                anchors { left: parent.left; leftMargin: Style.space(6); verticalCenter: parent.verticalCenter }
                // Constrained, or a long term spills over the field's border.
                width: parent.width - Style.space(12)
                text: root.promptText === "" ? root.promptPlaceholder : root.promptText
                color: root.promptText === "" ? root.faint : root.fg
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
              }
            }

            Text {
              id: promptInfoText
              // The hits when there are any; the keys otherwise. The hint line
              // below this row is hidden while a prompt is up, so the one place
              // it can appear is here.
              // While the label format is being edited this slot shows what the
              // pattern does to the current song.
              text: root.promptMode === "format"
                ? "→ " + root.formatPreview
                : (root.infoText !== "" ? root.infoText : root.hint)
              color: root.promptMode === "format" ? root.accent
                : (root.infoText !== "" ? root.dim : root.faint)
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              height: Style.space(22)
              verticalAlignment: Text.AlignVCenter
              elide: Text.ElideRight
              width: Math.min(implicitWidth, promptRow.width * 0.38)
            }
          }

          Row {
            anchors.fill: parent
            spacing: Style.space(10)
            visible: root.promptMode === ""

            Text {
              id: statusInfo
              text: root.flashText !== "" ? root.flashText : root.infoText
              color: root.flashText !== "" ? root.accent : root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              height: Style.space(22)
              verticalAlignment: Text.AlignVCenter
              elide: Text.ElideRight
              width: Math.min(implicitWidth, statusRow.width * 0.42)
            }

            Text {
              id: hintText
              // The pointer explains a glyph button; otherwise the keys.
              text: root.hoverHint !== "" ? root.hoverHint : root.hint
              color: root.hoverHint !== "" ? root.accent : root.footerHint
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              height: Style.space(22)
              verticalAlignment: Text.AlignVCenter
              elide: Text.ElideRight
              // Everything the info line does not need. It used to take a flat 58 %
              // whether the info needed it or not, which is why the end of the key
              // hints kept disappearing ("t playing track" among them).
              width: Math.max(Style.space(140), statusRow.width - statusInfo.width - Style.space(12))
            }
          }
        }

      }

      // ----------------------------------------------- phosphor scanlines
      // The one thing that makes the phosphor look look like a screen: a hairline
      // every third pixel over the whole panel. Drawn last, on top of every other
      // layer, and taking no input at all -- no MouseArea, no hover, so clicks and
      // keys reach what they did before. Off on a light theme, where it would be
      // grey dirt on white.
      // A Repeater of hairlines rather than a Canvas: one line every third pixel,
      // ~250 thin rectangles, all static and clipped by the panel. It takes no
      // input -- no MouseArea, no hover -- so clicks and keys reach what they did
      // before.
      Column {
        id: scanlines
        anchors.fill: parent
        visible: root.phosphorGlow
        spacing: 2
        Repeater {
          model: Math.ceil(scanlines.height / 3)
          Rectangle {
            width: scanlines.width
            height: 1
            color: "#000000"
            opacity: 0.085
          }
        }
      }
    }
  }

  // Tags in a stable, readable order: what a person looks for first, the ids
  // and formats last.
  function detailPairs() {
    var row = root.detailRow
    if (!row) return []
    var order = ["artist", "albumartist", "title", "album", "track", "disc", "date",
                 "genre", "composer", "performer", "name", "time", "duration",
                 "file", "last-modified", "format", "added"]
    var pairs = []
    var seen = ({})
    for (var i = 0; i < order.length; i++) {
      var key = order[i]
      if (row[key] === undefined || row[key] === "") continue
      seen[key] = true
      pairs.push({ label: labelFor(key), value: String(row[key]) })
    }
    for (var key2 in row) {
      if (seen[key2] || key2 === "type") continue
      if (row[key2] === "" || row[key2] === undefined) continue
      pairs.push({ label: labelFor(key2), value: String(row[key2]) })
    }
    return pairs
  }

  // ---------------------------------------------------------------- the band
  //
  // Which band component to load. Everything unknown falls back to the classic
  // band, so a wrong value in the setting cannot leave the panel without a player.
  function bandComponent() {
    if (root.look === "sharp") return bandScharf
    if (root.look === "hero") return bandHero
    if (root.look === "anchor") return bandAnker
    if (root.look === "vinyl") return bandVinyl
    if (root.look === "minimal") return bandMinimal
    if (root.look === "split") return bandSplit
    if (root.look === "phosphor") return bandPhosphor
    return bandKlassisch
  }

  // The band gets its values as bindings -- a plain assignment would freeze at the
  // first song -- and talks back through its two signals.
  function wireBand(b) {
    if (!b) return
    b.host = Qt.binding(function() { return root.host })
    b.fontFamily = Qt.binding(function() { return root.fontFamily })
    b.vizBars = Qt.binding(function() { return root.host ? root.host.vizBars : [] })
    b.vizCount = Qt.binding(function() { return root.host ? root.host.vizCount : 12 })
    b.message.connect(function(text) { root.flash(String(text)) })
    b.hint.connect(function(text) { root.hoverHint = String(text) })
  }

  Component { id: bandKlassisch; BandKlassisch {} }
  Component { id: bandScharf; BandScharf {} }
  Component { id: bandHero; BandHero {} }
  Component { id: bandAnker; BandAnker {} }
  Component { id: bandVinyl; BandVinyl {} }
  Component { id: bandMinimal; BandMinimal {} }
  Component { id: bandSplit; BandSplit {} }
  Component { id: bandPhosphor; BandPhosphor {} }

  function labelFor(key) {
    var names = {
      artist: "Artists", albumartist: "Album artist", title: "Title", album: "Album",
      track: "Track", disc: "Disc", date: "Date", genre: "Genre", composer: "Composer",
      performer: "Performer", name: "Name", time: "Length", duration: "Length (s)",
      file: "File", "last-modified": "Modified", format: "Format", added: "Added"
    }
    return names[key] !== undefined ? names[key] : key
  }
}
