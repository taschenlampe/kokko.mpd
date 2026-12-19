#!/usr/bin/env node
/*
 * Panel state regression: the prompt/filter/tab state machine of Panel.qml.
 *
 * Why this shape: the state that breaks lives in Panel.qml, and qmllint only
 * checks that the file parses -- it cannot press a key. So the functions that
 * carry the state are cut out of Panel.qml byte for byte (bracket matching, the
 * same way the independent verification did it: extract -> run with node) and
 * executed here against a small model of the QML semantics they rely on.
 *
 *     node tests/test_panel_state.js
 *     PANEL_QML=/tmp/panel_before.qml node tests/test_panel_state.js   # other revision
 *
 * MODELLED, not measured -- everything else is production code:
 *   1. `root.stack = [...]` runs onStackChanged synchronously. The handler is
 *      extracted from Panel.qml (onStackChanged), the synchronicity is the
 *      model's; QML does exactly that.
 *   2. Qt.binding(fn) marks a property as bound, and a later plain assignment
 *      destroys that binding (QML semantics).
 *   3. Timers: restart() arms, stop() cancels, fire() runs the timer's
 *      onTriggered, taken verbatim from Panel.qml.
 *   4. host.query/mutation/setSetting and the other widget methods only record
 *      what the panel asks for. No bridge, no MPD, no socket.
 *   5. The key events handed to the extracted handleKey are shaped here (key
 *      code + text); the routing inside handleKey is the production one.
 *   6. settingRows is a list the test owns; in QML it is a readonly property and
 *      re-evaluated on read.
 *   7. The row delegate: `rowType`, `isHeader` and `selected` are taken verbatim
 *      from Panel.qml and evaluated once per row with the ListView's modelData and
 *      index -- the same three properties the mark is drawn from. Nothing about
 *      the selection is re-written here.
 */
"use strict";

const fs = require("fs");
const path = require("path");
const crypto = require("crypto");

const PANEL = process.env.PANEL_QML
  ? path.resolve(process.env.PANEL_QML)
  : path.join(__dirname, "..", "Panel.qml");
const SRC = fs.readFileSync(PANEL, "utf8");

// The tab table, verbatim from Panel.qml: the chips, the digits and the tab ring
// all read this one array, so the test reads it too instead of keeping a copy
// that could agree with itself and disagree with the panel.
const TAB_ORDER = (function () {
  const m = /^  readonly property var tabOrder: \[([\s\S]*?)\n  \]$/m.exec(SRC);
  if (!m) throw new Error("Panel.qml has no tabOrder table");
  return new Function("return [" + m[1] + "];")();
})();
function freshTabOrder() {
  return TAB_ORDER.map(function (t) { return { key: t.key, label: t.label }; });
}

// The three sizes of the start screen, read from Panel.qml for the same reason as
// the tab table: a copy in the model could agree with itself and disagree with the
// panel.
const START_SIZES = (function () {
  const out = {};
  ["startGenrePool"]
    .forEach(function (name) {
    const m = new RegExp("^  readonly property int " + name + ": (\\d+)$", "m").exec(SRC);
    if (!m) throw new Error("Panel.qml has no int property " + name);
    out[name] = Number(m[1]);
  });
  return out;
})();

// --------------------------------------------------------------- extraction
// Verbatim: the text between the opening and the matching closing brace, with
// strings and line comments skipped while counting.

function braceEnd(text, open) {
  let depth = 0;
  let i = open;
  let quote = null;
  while (i < text.length) {
    const ch = text[i];
    if (quote !== null) {
      if (ch === "\\") { i += 2; continue; }
      if (ch === quote) quote = null;
    } else if (ch === "\"" || ch === "'") {
      quote = ch;
    } else if (ch === "/" && text.slice(i, i + 2) === "//") {
      const nl = text.indexOf("\n", i);
      i = nl < 0 ? text.length : nl;
      continue;
    } else if (ch === "{") {
      depth++;
    } else if (ch === "}") {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  throw new Error("unbalanced braces");
}

function lineOf(index) {
  return SRC.slice(0, index).split("\n").length;
}

function grabFunction(name) {
  const m = new RegExp("^  function " + name + "\\(", "m").exec(SRC);
  if (!m) throw new Error("Panel.qml has no function " + name);
  const open = SRC.indexOf("{", m.index);
  const end = braceEnd(SRC, open);
  return { text: SRC.slice(m.index, end + 1), from: lineOf(m.index), to: lineOf(end) };
}

// The `onTriggered:` handler of a Timer, verbatim (the property lines above it
// are dropped, the body is used as it stands).
function grabTimerHandler(id) {
  const at = SRC.indexOf("id: " + id);
  if (at < 0) throw new Error("Panel.qml has no timer " + id);
  const decl = SRC.lastIndexOf("Timer {", at);
  if (decl < 0) throw new Error("no Timer declaration before " + id);
  const open = SRC.indexOf("{", decl + "Timer".length);
  const end = braceEnd(SRC, open);
  const block = SRC.slice(open + 1, end);
  const h = block.indexOf("onTriggered:");
  if (h < 0) throw new Error("timer " + id + " has no onTriggered");
  return {
    text: block.slice(h + "onTriggered:".length).trim(),
    from: lineOf(decl),
    to: lineOf(end)
  };
}

// A one-line handler of the root item, e.g. `onStackChanged: root.loadFrame(...)`.
function grabRootHandler(name) {
  const m = new RegExp("^  " + name + ": (.+)$", "m").exec(SRC);
  if (!m) throw new Error("Panel.qml has no " + name);
  return m[1].trim();
}

// One `<name>: <expression>` binding out of a QML file, verbatim. The
// expression may wrap onto the following line (the QML breaks it where it would
// get long), so it is run on while the line so far ends with an operator or the
// next line opens with one. The type list covers what the panel and its
// components declare; the name has to match exactly, so a longer property that
// starts with the same word is not picked up.
function grabBindingFrom(source, name) {
  const m = new RegExp("^[ \\t]+(?:readonly )?property (?:bool|string|real|color|int) "
    + name + ": (.+)$", "m").exec(source);
  if (!m) throw new Error("no property binding " + name);
  let text = m[1].trim();
  const rest = source.slice(m.index + m[0].length).split("\n");
  for (let i = 1; i < rest.length; i++) {
    const line = rest[i].trim();
    if (line === "") break;
    const continues = /^(&&|\|\||\?|:|\.|\+)/.test(line) || /(&&|\|\||\?|\+|\()$/.test(text);
    if (!continues) break;
    text += " " + line;
  }
  return text;
}

// The row delegate's bindings, taken out of Panel.qml.
function grabRowBinding(name) {
  return grabBindingFrom(SRC, name);
}

// Evaluate a QML expression with the names it reads (Style, Qt, rowItem ...).
// The point of the layout checks below: the expectation is the expression, not
// a second copy of the number it happens to produce today.
function evalExpr(expr, scope) {
  const names = Object.keys(scope);
  const fn = new Function(names.join(", "), "return (" + expr + ");");
  return fn.apply(null, names.map(function (name) { return scope[name]; }));
}

const FUNCTIONS = [
  "rootFrameFor", "tabEntry", "tabForNumber", "setTab", "pushFrame", "popFrame", "topFrame",
  "loadFrame", "loadSearch", "presentRows",
  // The start screen: five answers, two stages, one list.
  "loadStart", "startPicksStage", "paintStart", "startRows", "startAlbumRow",
  "startAlbumsFrom", "isoDay", "ago", "openStartRow", "startFitting",
  // The stars.
  "loadFavorites", "isFavorite", "toggleFavorite",
  "startTrackRow",
  // The doors behind the headings.
  "loadStartList",
  "breadcrumb",
  "infoFor", "groupHits", "coverFor", "matchName", "hitFileNote", "insideWord",
  "matchNote", "groupNote",
  "isSelectable",
  "firstSelectable", "lastSelectable", "carriedSelection",
  "rowIsSong", "activate", "addRow", "addOne", "addAll", "openPrompt",
  "closePrompt", "leavePrompt", "clearLocalFilter", "filterableFrame",
  "searchWhileTyping", "applySearch",
  "applyCategorySearch", "refreshFilteredRows", "applyLocalFilter",
  "openPromptForFrame", "submitPrompt", "rowTitle", "rowSub", "rowRight",
  // The queue in groups: heads by record, the artist column, the shared rail.
  "queueGroupKey", "queueGroups", "sameQueueRecord", "sameArtistFamily", "guestTail", "artistRoot",
  "queueOwnerAt", "rowNoteAt", "queueHeadNote", "queueHeadSub", "queueNote",
  "lengthWidthFor", "glyphGutterFor",
  // The phosphor look: glow and scanlines only on a dark surface.
  "isLightColor", "glowWanted",
  "albumQuietFor", "albumArtistFor", "trackNo", "centerOn",
  "mutateAndReload",
  // The settings rows: -/+ on the row under the cursor. writeSetting and note
  // stay stubs (the host boundary, and where the "at its limit" line is read).
  "stepEnum", "stepSetting",
  "mutateAndReload", "removeRow",
  // The panel's own visibility decides whether a queue change is worth a read.
  "panelShowing", "queueLengthMoved", "panelOpened",
  "handleKey",
  // The tab ring: the digits and `tab` are two encodings of one order, and the
  // ring once held seven of the nine tabs.
  "cycleTab",
  // The station directory: its own frames, its own rows, and the two helpers the
  // stream display hangs on.
  "isStream", "radioFrame", "radioRowsFor", "radioCountries", "radioGenres",
  "dedupeStations", "stationTitle", "stationSub", "applyRadioSearch",
  "stationRow", "stationDetail", "streamPlaying", "openRadioLevel", "showDetails",
  "closeDetails", "detailPairs", "labelFor"
];

const MISSING = [];
const EXTRACTED = FUNCTIONS.map(function (name) {
  try {
    return grabFunction(name);
  } catch (e) {
    // A function a given revision does not have (a fix may add one). The model
    // then simply has no such call -- fine as long as nothing that is present
    // calls it.
    MISSING.push(name);
    return { text: "", from: 0, to: 0 };
  }
});
const STACK_HANDLER = grabRootHandler("onStackChanged");
const DEBOUNCE_HANDLER = grabTimerHandler("promptDebounce");
// The queue reload timer: its body is Panel.qml's, armed and fired by the model.
const RELOAD_HANDLER = grabTimerHandler("reloadTimer");
// The row delegate's own bindings, verbatim (see grabRowBinding). The mark the
// list draws is `selected`; `rowType`/`isHeader` are the two it reads.
const ROW_TYPE = grabRowBinding("rowType");
const ROW_IS_HEADER = grabRowBinding("isHeader");
const ROW_SELECTED = grabRowBinding("selected");
// The two rail widths and the section head's alpha, also verbatim -- but these
// arrived with a layout change: a Panel.qml without them must read as a failed
// check below, not as a crash that takes every later check with it. Same for the
// switch, whose file may be missing entirely in an older checkout.
function grabOptical(source, name) {
  try { return grabBindingFrom(source, name); } catch (err) { return ""; }
}
const ROW_LENGTH_WIDTH = grabOptical(SRC, "lengthWidth");
const ROW_GLYPH_GUTTER = grabOptical(SRC, "glyphGutter");
const ROW_SECTION_HEAD_OPACITY = grabOptical(SRC, "sectionHeadOpacity");
// The footer's key-hint tone and the switch beside the other components.
const FOOTER_HINT = grabOptical(SRC, "footerHint");
const SWITCH = path.join(__dirname, "..", "Switch.qml");
const SWITCH_SRC = fs.existsSync(SWITCH) ? fs.readFileSync(SWITCH, "utf8") : "";
const SWITCH_TRACK_WIDTH = grabOptical(SWITCH_SRC, "trackWidth");
const SWITCH_TRACK_HEIGHT = grabOptical(SWITCH_SRC, "trackHeight");

const BUILD = new Function(
  "root", "host", "Qt", "settingRows", "timers", "promptDebounce",
  "promptFocusTimer", "pendingSelectGuard", "reloadTimer", "centerTimer", "favTimer",
  "Style",
  EXTRACTED.map(function (f) { return f.text; }).filter(Boolean).join("\n\n")
    + "\nreturn { " + FUNCTIONS.filter(function (n) { return MISSING.indexOf(n) < 0; })
        .map(function (n) { return n + ": " + n; }).join(", ") + " };"
);

function sha(text) {
  return crypto.createHash("sha256").update(text).digest("hex").slice(0, 12);
}

// --------------------------------------------------------------- tiny asserts
let checks = 0;
let failures = 0;

function group(title) {
  console.log("\n=== " + title + " ===");
}

function check(label, ok, detail) {
  checks++;
  if (!ok) failures++;
  console.log("  " + (ok ? "ok   " : "FAIL ") + label
    + (detail !== undefined && detail !== "" ? "   [" + detail + "]" : ""));
}

// --------------------------------------------------------------- panel model
function QtStub() {
  const keys = ["Escape", "Tab", "Down", "Up", "Return", "Enter", "Backspace",
    "Slash", "Space", "Plus", "Minus", "Equal", "Comma", "Period", "Greater",
    "Less", "End", "Left", "PageUp", "PageDown"];
  const Qt = {
    ShiftModifier: 0x02000000,
    ControlModifier: 0x04000000,
    binding: function (fn) { return { __binding: true, fn: fn }; },
    callLater: function (fn) { Qt.__later.push(fn); },
    rgba: function () { return {}; },
    __later: []
  };
  keys.forEach(function (k, i) { Qt["Key_" + k] = 1000 + i; });
  for (let d = 0; d <= 9; d++) Qt["Key_" + d] = 2000 + d;
  return Qt;
}

function makePanel(opts) {
  opts = opts || {};
  const queries = [];
  const mutations = [];
  const flashes = [];
  const infos = [];
  const notes = [];
  const settingWrites = [];
  const calls = [];

  // MODELLED: model 2 in the header.
  let rowsValue = [];
  let rowsBound = false;

  const settingRows = opts.settingRows || [
    { type: "header", title: "In the bar" },
    { type: "setting", kind: "bool", key: "hoverCard", title: "Show the card", value: true },
    { type: "header", title: "In the player" },
    { type: "setting", kind: "int", key: "backdrop", title: "Backdrop", value: 60 }
  ];

  const Qt = QtStub();

  const root = {
    tab: "queue",
    // The panel's one table of root tabs, read from Panel.qml (see TAB_ORDER).
    tabOrder: freshTabOrder(),
    sel: 0,
    infoText: "",
    loading: false,
    promptMode: "",
    promptText: "",
    promptTarget: "",
    promptExplicit: false,
    promptDebounceMode: "",
    filterText: "",
    allRows: [],
    detailRow: null,
    jumpToCurrent: false,
    skipCarry: false,
    carrySel: null,
    loadedFrame: null,
    favSet: ({}),
    // Panel.qml measures the list; the model gets a height the test can set.
    startHeight: 0,
    startRowH: 27,
    startHeaderH: 29,
    startGapH: 1,
    startFallbackH: 360,
    scanRequested: false,
    pendingSelect: "",
    pendingCenter: -1,
    loadGeneration: 0,
    detailGeneration: 0,
    sentQueries: 0,
    answeredLoads: 0,
    staleAnswers: 0,
    // Panel.qml now reads the shape from the widget (`host.startRows`,
    // `host.startNew` ...), with manifest defaults as the fallback. The model
    // gives the fake host those keys, so a test can switch a section off.
    startGenrePool: START_SIZES.startGenrePool,
    settingRows: settingRows,
    note: function (t) { notes.push(String(t)); },
    flash: function (t) { flashes.push(String(t)); },
    setInfo: function (t) { infos.push(String(t)); root.infoText = String(t || ""); },
    // The host boundary under stepSetting/stepEnum: what the panel would write.
    writeSetting: function (key, value, label) {
      settingWrites.push({ key: String(key), value: value, title: String(label || "") });
    },
    stepEnum: function () {},
    stepSetting: function () {},
    runLibraryAction: function () {},
    showDetails: function () {},
    removeRow: function () {},
    moveRow: function () {},
    step: function () {},
    centerOn: function () {},
    gotoCurrent: function () {},
    currentIndex: function () { return -1; }
  };

  Object.defineProperty(root, "rows", {
    get: function () { return rowsValue; },
    set: function (v) {
      if (v !== null && typeof v === "object" && v.__binding === true) {
        rowsBound = true;
        rowsValue = v.fn();
        return;
      }
      rowsBound = false;
      rowsValue = v;
    }
  });
  Object.defineProperty(root, "rowsBoundToSettingRows", {
    get: function () { return rowsBound; }
  });

  let stackValue = [];
  const onStackChanged = new Function("root", STACK_HANDLER);
  Object.defineProperty(root, "stack", {
    get: function () { return stackValue; },
    set: function (v) {
      stackValue = v;
      onStackChanged(root);            // MODELLED: synchronous, as in QML
    }
  });
  Object.defineProperty(root, "frame", {
    get: function () { return stackValue.length > 0 ? stackValue[stackValue.length - 1] : null; }
  });
  Object.defineProperty(root, "frameMode", {
    get: function () { return root.frame ? String(root.frame.mode || "") : ""; }
  });
  Object.defineProperty(root, "frameTitle", {
    get: function () { return root.frame ? String(root.frame.title || "") : ""; }
  });
  Object.defineProperty(root, "frameAlbum", {
    get: function () { return root.frame ? String(root.frame.album || "") : ""; }
  });
  // Panel.qml: readonly property bool albumFrameQuiet: root.albumQuietFor(root.rows)
  Object.defineProperty(root, "albumFrameQuiet", {
    get: function () { return root.albumQuietFor(root.rows); }
  });
  Object.defineProperty(root, "albumFrameArtist", {
    get: function () { return root.albumArtistFor(root.rows); }
  });
  // Panel.qml: readonly property bool up: !!host && host.connected === true
  Object.defineProperty(root, "up", {
    get: function () { return host.connected === true; }
  });
  // Panel.qml: readonly property bool startNewOn: !root.host || root.host.startNew !== false
  //   (and the other four, the same way) plus startRowCount / startGenreRows /
  //   startAllOff. Modelled as getters on the same fake host the panel reads.
  ["New", "Recent", "Favorites", "Random", "Genres"].forEach(function (name) {
    Object.defineProperty(root, "start" + name + "On", {
      get: function () { return !host || host["start" + name] !== false; }
    });
  });
  Object.defineProperty(root, "startRowCount", {
    get: function () {
      var n = Number(host && host.startRows !== undefined ? host.startRows : 3);
      if (isNaN(n)) n = 3;
      return Math.max(1, Math.min(6, Math.round(n)));
    }
  });
  Object.defineProperty(root, "startGenreRows", {
    get: function () { return Math.min(2, root.startRowCount); }
  });
  Object.defineProperty(root, "startAllOff", {
    get: function () {
      return !root.startNewOn && !root.startRecentOn && !root.startFavoritesOn
        && !root.startRandomOn && !root.startGenresOn;
    }
  });
  // Panel.qml: readonly property var favSet: (root.host && root.host.favSet)
  //   ? root.host.favSet : ({})
  // The panel keeps no set of its own any more: the widget owns the stars.
  Object.defineProperty(root, "favSet", {
    get: function () { return (host && host.favSet) ? host.favSet : {}; }
  });

  const host = {
    connected: true,
    __pending: [],
    song: {},
    songFile: "",
    format: "%artist% - %title%",
    hoverCard: true,
    coverLook: "classic",
    elapsed: 0,
    query: function (kind, args, channel, cb) {
      queries.push({ kind: kind, args: args, channel: channel });
      // A search asks twice -- the hits, then one `count` per group -- so the
      // answers are a queue, not a slot: each `answer()` delivers the oldest
      // question still open, in the order the panel asked.
      if (cb) host.__pending.push(cb);
    },
    mutation: function (op, args) { mutations.push({ op: op, args: args }); },
    addUri: function (uri) { mutations.push({ op: "add", args: { uri: uri } }); },
    addAndPlay: function (uri) { mutations.push({ op: "addplay", args: { uri: uri } }); },
    basename: function (p) { return String(p).split("/").pop(); },
    formatTime: function (t) {
      // BarWidget.qml:174 -- m:ss, floored, never negative.
      var total = Math.max(0, Math.floor(Number(t) || 0));
      var m = Math.floor(total / 60), sec = total % 60;
      return m + ":" + (sec < 10 ? "0" + sec : String(sec));
    },
    previewLabel: function () { return ""; },
    showOsd: function () {},
    setSetting: function () {},
    updateDatabase: function () {},
    close: function () {},
    clearQueue: function () {},
    cropQueue: function () {},
    toggleTrack: function () {},
    repeatOn: false,
    // What the panel asked the bar to setopt: [name, value], the value being "0",
    // "1" or "toggle". `c` has to choose between an absolute pair and a toggle.
    options: [],
    setOption: function (name, value) { host.options.push([String(name), String(value)]); },
    toggleOption: function (name) { host.options.push([String(name), "toggle"]); },
    nudgeVolume: function () {},
    bare: function () {},
    nextTrack: function () {},
    previousTrack: function () {},

    // BarWidget.qml, the owner of MPD's `favorites` playlist: the set, the
    // question and the write. Copied on every toggle, the way a QML var property
    // only notifies when it is assigned -- an edit in place leaves the glyph.
    favSet: {},
    favLoads: 0,
    favToggles: [],
    loadFavorites: function () { host.favLoads++; },
    isFavorite: function (uri) { return host.favSet[String(uri || "")] === true; },
    toggleFavorite: function (uri) {
      var key = String(uri === undefined || uri === null ? host.songFile : uri);
      if (!host.connected || key === "") return null;
      var on = !host.isFavorite(key);
      var next = {};
      Object.keys(host.favSet).forEach(function (k) { next[k] = host.favSet[k]; });
      next[key] = on;
      host.favSet = next;
      host.favToggles.push({ uri: key, on: on });
      return on;
    }
  };
  root.host = host;

  // Panel.qml: panelShowing() asks the widget whether the panel is on screen.
  // The open/close state is the test's to set.
  root.hostWidget = { opened: opts.opened === true };

  const timers = {};
  ["promptDebounce", "promptFocusTimer", "pendingSelectGuard", "reloadTimer",
   "flashTimer", "skipTimer", "centerTimer", "favTimer"].forEach(function (id) {
    timers[id] = {
      id: id, running: false,
      restart: function () { timers[id].running = true; },
      stop: function () { timers[id].running = false; }
    };
  });

  const panel = BUILD(root, host, Qt, settingRows, timers, timers.promptDebounce,
                      timers.promptFocusTimer, timers.pendingSelectGuard,
                      timers.reloadTimer, timers.centerTimer, timers.favTimer,
                      { space: function (n) { return n; } });
  Object.keys(panel).forEach(function (k) { root[k] = panel[k]; });

  // Record what the panel asks for, without changing what it does.
  const realSearch = root.applySearch;
  const realCategory = root.applyCategorySearch;
  root.applySearch = function (t) {
    calls.push("applySearch(" + t + ")");
    return realSearch.call(root, t);
  };
  root.applyCategorySearch = function (t) {
    calls.push("applyCategorySearch(" + t + ")");
    return realCategory.call(root, t);
  };

  // MODELLED (header note 3): the timer body is Panel.qml's, armed/cancelled by
  // the model.
  const timerHandlers = {
    promptDebounce: new Function("root", "promptDebounce", "promptFocusTimer",
                                 DEBOUNCE_HANDLER.text),
    reloadTimer: new Function("root", RELOAD_HANDLER.text)
  };

  function event(key, text) {
    return {
      key: key, text: text, modifiers: 0, accepted: false
    };
  }

  // MODELLED (header note 7): the row delegate is asked the way the ListView asks
  // it -- one delegate per row, with `modelData` and `index`, its three bindings
  // taken verbatim from Panel.qml and re-evaluated on read like QML bindings are.
  const rowTypeExpr = new Function("root", "rowItem", "return (" + ROW_TYPE + ");");
  const isHeaderExpr = new Function("root", "rowItem", "return (" + ROW_IS_HEADER + ");");
  const selectedExpr = new Function("root", "rowItem", "index",
                                    "return (" + ROW_SELECTED + ");");

  function rowItemAt(modelData, index) {
    const rowItem = { modelData: modelData, index: index };
    Object.defineProperty(rowItem, "rowType", {
      get: function () { return rowTypeExpr(root, rowItem); }
    });
    Object.defineProperty(rowItem, "isHeader", {
      get: function () { return isHeaderExpr(root, rowItem); }
    });
    Object.defineProperty(rowItem, "selected", {
      get: function () { return selectedExpr(root, rowItem, index); }
    });
    return rowItem;
  }

  const SHAPE = { "/": "Slash", " ": "Space", "+": "Plus", "-": "Minus", "=": "Equal" };

  return {
    root: root, host: host, Qt: Qt, timers: timers, settingRows: settingRows,
    queries: queries, mutations: mutations, flashes: flashes, infos: infos,
    notes: notes, settingWrites: settingWrites,
    calls: calls,
    key: function (keyCode, text) {
      const e = event(keyCode, text === undefined ? "" : text);
      root.handleKey(e);
      return e;
    },
    press: function (ch) {
      const code = SHAPE[ch] !== undefined ? Qt["Key_" + SHAPE[ch]] : 0;
      return this.key(code, ch);
    },
    type: function (str) {
      for (let i = 0; i < str.length; i++) this.press(str[i]);
    },
    enter: function () { return this.key(Qt.Key_Return, ""); },
    escape: function () { return this.key(Qt.Key_Escape, ""); },
    fire: function (id) {
      const t = timers[id];
      if (!t || !t.running) return false;
      t.running = false;
      timerHandlers[id](root, timers.promptDebounce, timers.promptFocusTimer);
      return true;
    },
    answer: function (list, error) {
      const cb = host.__pending.shift();
      if (!cb) throw new Error("nothing was asked");
      cb(list || [], error === undefined ? "" : error);
    },
    // The counts answer a search waits for: one total per group row it drew,
    // in order. A number the test cares about is passed in; the rest get a
    // made-up but stable count, so a test about something else is not about
    // group numbers by accident.
    counts: function (totals) {
      const asked = queries[queries.length - 1];
      const want = asked && asked.kind === "counts" ? asked.args.filters.length : 0;
      const out = [];
      for (let i = 0; i < want; i++) out.push(totals && totals[i] !== undefined ? totals[i] : 1);
      return this.answer(out);
    },
    callsReset: function () { calls.length = 0; },
    rowItem: function (index) { return rowItemAt(root.rows[index], index); },
    marked: function (index) { return rowItemAt(root.rows[index], index).selected === true; },
    // Every row that wears the mark. In QML one per delegate; here all of them.
    markedRows: function () {
      const out = [];
      root.rows.forEach(function (row, i) {
        if (rowItemAt(row, i).selected === true) out.push(i);
      });
      return out;
    },
    rowsTitles: function () {
      return root.rows.map(function (r) { return root.rowTitle(r); });
    },
    frames: function () {
      return root.stack.map(function (f) {
        return String(f.mode || "") + (f.tag ? "/" + f.tag : "")
          + (f.search !== undefined ? "[search=" + f.search + "]" : "")
          + " filter=" + JSON.stringify(f.filter || []);
      });
    }
  };
}

// --------------------------------------------------------------- the cases
group("case 4: Enter before the 250 ms make the category search global");
{
  const P = makePanel();
  P.key(0, "3");                                   // the `3` key: the albums tab
  check("the albums tab is loaded", P.root.tab === "albums", P.root.tab);
  P.press("/");                                    // `/`: the scoped field
  check("`/` opens the category prompt", P.root.promptMode === "category", P.root.promptMode);
  P.type("iam");
  check("typing arms the 250 ms timer", P.timers.promptDebounce.running === true);
  P.callsReset();
  P.enter();                                       // Enter, well inside those 250 ms
  check("the field is closed", P.root.promptMode === "", JSON.stringify(P.root.promptMode));
  check("no global search ran", P.calls.filter(function (c) {
    return c.indexOf("applySearch") === 0; }).length === 0, P.calls.join(", "));
  check("the scoped search ran for the mode it was started in",
        P.calls.filter(function (c) { return c === "applyCategorySearch(iam)"; }).length === 1,
        P.calls.join(", "));
  check("the pending timer was dealt with", P.fire("promptDebounce") === false);
  check("the frame is a scoped list, not a global search frame",
        P.root.frameMode === "list" && P.root.frame.tag === "album"
          && P.root.frame.search === "iam",
        P.frames()[P.frames().length - 1]);

  // The same, one step further: the timer must never be re-judged against a mode
  // that changed in the meantime -- it is either run for its own mode or dropped.
  const Q = makePanel();
  Q.key(0, "3");
  Q.press("/");
  Q.type("iam");
  check("timer armed again", Q.timers.promptDebounce.running === true);
  Q.root.promptMode = "";        // MODELLED: some other path clears the mode
  Q.callsReset();
  const fired = Q.fire("promptDebounce");
  check("a stale armed timer is dropped instead of re-judged",
        fired === true && Q.calls.length === 0, Q.calls.join(", "));

  // Controls: the ordinary paths keep working.
  const R = makePanel();
  R.key(0, "3");
  R.press("/");
  R.type("iam");
  R.callsReset();
  R.fire("promptDebounce");      // 250 ms pass, nobody presses Enter
  check("waiting the 250 ms still runs the scoped search",
        R.calls.join(", ") === "applyCategorySearch(iam)"
          && R.root.frameMode === "list", R.calls.join(", "));

  const S = makePanel();
  S.key(0, "3");
  S.press("/");
  S.enter();                     // Enter with an empty scoped field
  check("Enter on an empty scoped field adds no frame",
        S.frames().length === 1 && S.calls.length === 0, S.frames().join(" | "));
}

group("case 5: a local filter must not overwrite the settings list");
{
  const LISTING = [
    { type: "directory", directory: "Rock" },
    { type: "file", file: "Rock/01.flac", artist: "Alice", album: "Rock" },
    { type: "file", file: "Jazz/02.mp3", artist: "Bob", album: "Jazz" }
  ];
  function onFilesTab() {
    const P = makePanel();
    P.key(0, "6");                       // the `6` key: the files tab
    P.answer(LISTING);                   // the bridge answers the lsinfo query
    return P;
  }

  const P = onFilesTab();
  check("the files tab is loaded with its list", P.root.rows.length === 3
        && P.root.frameMode === "files", P.rowsTitles().join(", "));
  P.press("/");
  check("`/` opens the local filter", P.root.promptMode === "filter", P.root.promptMode);
  P.type("flac");
  check("typing narrows the loaded list",
        P.root.filterText === "flac" && P.root.rows.length === 1,
        P.rowsTitles().join(", "));
  P.enter();
  check("Enter closes the field and keeps the filter",
        P.root.promptMode === "" && P.root.filterText === "flac", P.root.filterText);

  P.key(0, "9");                         // the `9` key: the settings tab
  check("the settings tab is loaded", P.root.frameMode === "settings", P.root.frameMode);
  check("its rows are the settings rows",
        P.rowsTitles().join(", ") === "In the bar, Show the card, In the player, Backdrop",
        P.rowsTitles().join(", "));
  check("rows are bound to settingRows, not replaced by the old list",
        P.root.rowsBoundToSettingRows === true, String(P.root.rowsBoundToSettingRows));
  check("the filter of the old view is gone",
        P.root.filterText === "", JSON.stringify(P.root.filterText));

  // The two halves of the fix, apart from each other: cleaning up a prompt may
  // not hand the view that is showing now the rows of the view before.
  const Q = makePanel();
  Q.key(0, "9");
  const before = Q.rowsTitles().join(", ");
  Q.root.filterText = "flac";            // MODELLED: a filter left over from files
  Q.root.closePrompt();
  check("a cleanup does not rebind the rows of the current view",
        Q.rowsTitles().join(", ") === before && Q.root.rowsBoundToSettingRows === true,
        Q.rowsTitles().join(", "));

  // Control: without a filter the settings tab always worked.
  const R = onFilesTab();
  R.key(0, "9");
  check("control: no filter, same result",
        R.root.frameMode === "settings" && R.root.rowsBoundToSettingRows === true,
        R.rowsTitles().join(", "));
}

group("case 6: a scoped search keeps the narrowing it was started in");
{
  const ALBUMS = [{ type: "value", value: "Kiss & Swallow" },
                  { type: "value", value: "The Alternative" }];
  function insideAnArtist() {
    const P = makePanel();
    P.key(0, "4");                          // the `4` key: the artists tab
    P.answer([{ type: "value", value: "IamX" }]);
    P.root.sel = 0;
    P.root.activate();                      // open the artist
    P.answer(ALBUMS);                       // the artist's albums
    return P;
  }

  const P = insideAnArtist();
  check("the artist's albums are the frame at hand",
        P.frames()[1] === "list/album filter=[[\"artist\",\"IamX\"]]", P.frames().join(" | "));
  P.press("/");
  check("`/` opens the scoped field on top of it", P.root.promptMode === "category",
        P.root.promptMode);
  P.type("grea");
  P.fire("promptDebounce");                 // 250 ms: the delayed search runs
  const top = P.root.frame;
  check("the search frame keeps the artist",
        JSON.stringify(top.filter) === "[[\"artist\",\"IamX\"]]", JSON.stringify(top.filter));
  check("it is still a scoped search in the album category",
        top.mode === "list" && top.tag === "album" && top.search === "grea",
        JSON.stringify({ mode: top.mode, tag: top.tag, search: top.search }));

  P.queries.length = 0;
  P.root.loadFrame();
  const asked = P.queries[0];
  check("the query carries the narrowing and the term together",
        asked.kind === "list" && JSON.stringify(asked.args.filter) === "[[\"artist\",\"IamX\"]]"
          && asked.args.search === "grea", JSON.stringify(asked.args));

  // One more keystroke replaces the frame in place; the narrowing has to survive
  // that as well.
  P.type("t");
  P.fire("promptDebounce");
  check("typing on keeps it",
        JSON.stringify(P.root.frame.filter) === "[[\"artist\",\"IamX\"]]"
          && P.root.frame.search === "great", JSON.stringify(P.root.frame.filter));

  P.mutations.length = 0;
  P.root.addAll();
  check("appending the rows stays inside the artist",
        P.mutations.length === 1 && P.mutations[0].op === "findadd"
          && JSON.stringify(P.mutations[0].args.filter) === "[[\"artist\",\"IamX\"]]",
        JSON.stringify(P.mutations[0]));

  // Control: from the root Albums tab there is no narrowing, and the term alone is
  // the whole scope -- that is what searchadd with a tag is for.
  const Q = makePanel();
  Q.key(0, "3");
  Q.press("/");
  Q.type("grea");
  Q.fire("promptDebounce");
  check("control: the root category has no filter to carry",
        JSON.stringify(Q.root.frame.filter) === "[]", JSON.stringify(Q.root.frame.filter));
  Q.mutations.length = 0;
  Q.root.addAll();
  check("control: appending there is still a scoped search",
        Q.mutations[0] && Q.mutations[0].op === "searchadd"
          && Q.mutations[0].args.term === "grea" && Q.mutations[0].args.tag === "album",
        JSON.stringify(Q.mutations[0]));

  // Control: a genre opened from the Genres tab is the same mechanism.
  const R = makePanel();
  R.key(0, "5");
  R.answer([{ type: "value", value: "Ambient" }]);
  R.root.sel = 0;
  R.root.activate();
  R.answer([{ type: "value", value: "Selected Works" }]);
  R.press("/");
  R.type("work");
  R.fire("promptDebounce");
  check("control: a genre is carried the same way",
        JSON.stringify(R.root.frame.filter) === "[[\"genre\",\"Ambient\"]]"
          && R.root.frame.search === "work", JSON.stringify(R.root.frame.filter));
}

group("case 7: a compilation album opens with all of its tracks");
{
  // MODELLED: how a filter selects songs. The bridge builds `(tag == 'value')`
  // clauses from these pairs (kokko_mpd/filters.py: clause) or passes `tag value`
  // on MPD < 0.21 (legacy_pairs); the matcher below is the reading of that, not
  // its run.
  function matches(filter, song) {
    var out = true;
    (filter || []).forEach(function (pair) {
      if (String(song[pair[0]] || "") !== String(pair[1])) out = false;
    });
    return out;
  }
  function setOf(filter, songs) {
    return songs.filter(function (s) { return matches(filter, s); })
      .map(function (s) { return s.file; }).join(", ");
  }

  const SONGS = [
    { type: "file", file: "c/01.mp3", artist: "Alice", album: "Best Of", title: "One" },
    { type: "file", file: "c/02.mp3", artist: "Bob", album: "Best Of", title: "Two" },
    { type: "file", file: "c/03.mp3", artist: "Carol", album: "Best Of", title: "Three" },
    { type: "file", file: "s/01.mp3", artist: "Alice", album: "Solo", title: "Only" }
  ];

  function grouped(P) {
    P.root.tab = "search";
    P.root.stack = [{ mode: "search", term: "bo", title: "Search: bo" }];
    P.root.rows = P.root.groupHits(SONGS);
    return P.root.rows;
  }

  const P = makePanel();
  const ROWS = grouped(P);
  const bestOf = ROWS.filter(function (r) { return r.kind === "album" && r.value === "Best Of"; })[0];
  const solo = ROWS.filter(function (r) { return r.kind === "album" && r.value === "Solo"; })[0];
  check("the compilation row names no single artist", bestOf.artist === "",
        JSON.stringify(bestOf));
  check("the single-artist row keeps its artist", solo.artist === "Alice", JSON.stringify(solo));

  P.root.sel = ROWS.indexOf(bestOf);
  P.root.activate();
  const opened = P.root.frame;
  check("opening the compilation reaches every track of the album",
        setOf(opened.filter, SONGS) === "c/01.mp3, c/02.mp3, c/03.mp3",
        JSON.stringify(opened.filter) + " -> " + setOf(opened.filter, SONGS));

  P.mutations.length = 0;
  P.root.addOne(bestOf);
  const appended = P.mutations[0].args.filter;
  check("opening and appending the same row agree",
        setOf(appended, SONGS) === setOf(opened.filter, SONGS),
        JSON.stringify(appended) + " -> " + setOf(appended, SONGS));

  // The single-artist album has to behave exactly as before: in through the
  // artist (that is where the other albums of that artist sit), and on to the
  // album's tracks.
  const Q = makePanel();
  const ROWS2 = grouped(Q);
  const soloRow = ROWS2.filter(function (r) { return r.kind === "album" && r.value === "Solo"; })[0];
  Q.root.sel = ROWS2.indexOf(soloRow);
  Q.root.activate();
  check("a single-artist album still opens through its artist",
        Q.frames().slice(1).join(" | ")
          === "list/album filter=[[\"artist\",\"Alice\"]] | find filter=[[\"artist\",\"Alice\"],[\"album\",\"Solo\"]]",
        Q.frames().slice(1).join(" | "));
  check("and reaches exactly that album's tracks",
        setOf(Q.root.frame.filter, SONGS) === "s/01.mp3", setOf(Q.root.frame.filter, SONGS));
  Q.mutations.length = 0;
  Q.root.addOne(soloRow);
  check("appending it reaches the same tracks",
        setOf(Q.mutations[0].args.filter, SONGS) === "s/01.mp3",
        setOf(Q.mutations[0].args.filter, SONGS));

  // Control: an album whose tracks carry no artist tag at all keeps working.
  const N = makePanel();
  const untagged = [{ type: "file", file: "u/01.mp3", album: "Untagged" },
                    { type: "file", file: "u/02.mp3", album: "Untagged" }];
  const row = N.root.groupHits(untagged).filter(function (r) { return r.kind === "album"; })[0];
  N.root.tab = "search";
  N.root.stack = [{ mode: "search", term: "untag", title: "Search: untag" }];
  N.root.rows = [row];
  N.root.sel = 0;
  N.root.activate();
  check("control: an album without any artist tag is unchanged",
        JSON.stringify(N.root.frame.filter) === "[[\"album\",\"Untagged\"]]",
        JSON.stringify(N.root.frame.filter));
}

group("case 8: the mark only shows while the list really has the keys");
{
  // The user's report: `/`, then "queen" -- the hits arrive and the first one is
  // marked although the keys are still in the field, where `+`, `a` and `A` are
  // letters. The mark may only be drawn for the state the keys actually follow:
  // while a prompt is up the field owns them (handleKey), so no row is marked --
  // whatever `sel` happens to be (MODEL: the row delegate's `selected` binding is
  // Panel.qml's, asked per row through rowItemAt).
  const HITS = [
    { type: "file", file: "q/01.mp3", artist: "Queen", album: "A Night at the Opera",
      title: "Bohemian Rhapsody" },
    { type: "file", file: "q/02.mp3", artist: "Queen", album: "News of the World",
      title: "We Will Rock You" }
  ];

  // The bridge answers a search in two steps: the hits, then one `count` per
  // group the pane will draw (the number that `a` appends). Both answers belong
  // to every search the tests below trigger.
  function deliver(P) {
    P.answer(HITS);
    P.counts([12, 10, 11]);          // artist Queen, the two albums
    return P;
  }

  // `/` is not the only way in: `2` opens the search tab with its field up.
  function typing() {
    const P = makePanel();
    P.key(0, "2");                   // the `2` key: the search tab
    P.type("queen");
    P.fire("promptDebounce");        // 250 ms: the hits are queried
    deliver(P);                      // and they arrive while the field is up
    return P;
  }

  const P = typing();
  check("the field is up with the term in it",
        P.root.promptMode === "search" && P.root.promptText === "queen",
        P.root.promptMode + " / " + P.root.promptText);
  check("the hits are on screen and sel sits on the first of them",
        P.root.rows.length === 8 && P.root.sel === P.root.firstSelectable(0),
        P.rowsTitles().join(", ") + "  sel=" + P.root.sel);

  // (a) prompt open, term typed, sel = 0-ish: no row wears the mark.
  check("(a) no row is marked while the field owns the keys",
        P.markedRows().length === 0, "marked: " + JSON.stringify(P.markedRows()));
  check("(a) not even the row sel points at", P.marked(P.root.sel) === false,
        "sel=" + P.root.sel + " -> marked=" + P.marked(P.root.sel));

  // The keys really are in the field: `+` lands in the term instead of acting.
  const F = typing();
  F.mutations.length = 0;
  F.press("+");
  check("control: in the field `+` is text, not an action",
        F.root.promptText === "queen+" && F.mutations.length === 0,
        F.root.promptText + " / " + JSON.stringify(F.mutations));

  // (b) ↓ hands the keys to the list (Panel.qml's own jump out of the field):
  // now, and only now, the mark appears -- on the first hit.
  P.key(P.Qt.Key_Down, "");
  check("↓ took the keys out of the field", P.root.promptMode === "",
        JSON.stringify(P.root.promptMode));
  deliver(P);
  check("(b) the first hit wears the mark once the list has the keys",
        P.markedRows().length === 1 && P.marked(P.root.sel) === true
          && P.root.sel === P.root.firstSelectable(0),
        "marked: " + JSON.stringify(P.markedRows()) + "  sel=" + P.root.sel + "  ("
          + P.rowsTitles()[P.root.sel] + ")");
  // The action on that row is the one it always was -- the fix is the drawing.
  P.mutations.length = 0;
  P.press("a");
  check("control: `a` appends what the marked row stands for",
        P.mutations.length === 1 && P.mutations[0].op === "findadd"
          && JSON.stringify(P.mutations[0].args.filter) === "[[\"artist\",\"Queen\"]]",
        JSON.stringify(P.mutations[0]));

  // (c) the field comes back (`/`, with the term still in it) -> the mark goes
  // again. The check runs after the query that `/` starts has answered, so it is
  // the reload landing under an open field that is being judged, not an empty list.
  P.press("/");
  check("`/` brings the field back with the term", P.root.promptMode === "search"
        && P.root.promptText === "queen", P.root.promptMode + " / " + P.root.promptText);
  deliver(P);
  check("(c) no row is marked again while the field is back",
        P.markedRows().length === 0,
        "marked: " + JSON.stringify(P.markedRows()) + "  sel=" + P.root.sel);

  // The other direction of the same rule: esc in the field closes it, the keys go
  // to the list, and the mark is drawn again.
  P.escape();
  check("control: esc closes the field and the mark is back",
        P.root.promptMode === "" && P.markedRows().length === 1
          && P.marked(P.root.sel) === true,
        "marked: " + JSON.stringify(P.markedRows()));

  // The scoped search (Alben/Kuenstler/Genres) obeys the same rule.
  const Q = makePanel();
  Q.key(0, "3");                     // the albums tab
  Q.answer([{ type: "value", value: "Kiss & Swallow" }, { type: "value", value: "The Alternative" }]);
  Q.press("/");
  Q.type("kiss");
  Q.fire("promptDebounce");
  Q.answer([{ type: "value", value: "Kiss & Swallow" }]);
  check("control: the scoped field is open on a narrowed list",
        Q.root.promptMode === "category" && Q.root.rows.length === 1
          && Q.root.sel === 0, Q.rowsTitles().join(", "));
  check("the scoped list is unmarked while the field is up",
        Q.markedRows().length === 0, "marked: " + JSON.stringify(Q.markedRows()));
  Q.key(Q.Qt.Key_Down, "");
  Q.answer([{ type: "value", value: "Kiss & Swallow" }]);
  check("and marked again after ↓",
        Q.root.promptMode === "" && Q.markedRows().length === 1,
        "marked: " + JSON.stringify(Q.markedRows()));

  // The local filter of Dateien/Playlists is the third kind of field.
  const R = makePanel();
  R.key(0, "6");                     // the files tab
  R.answer([{ type: "directory", directory: "Rock" },
            { type: "file", file: "Rock/01.flac", artist: "Alice", album: "Rock" },
            { type: "file", file: "Jazz/02.mp3", artist: "Bob", album: "Jazz" }]);
  R.press("/");
  R.type("flac");
  check("control: the local filter narrowed the loaded list",
        R.root.promptMode === "filter" && R.root.rows.length === 1,
        R.rowsTitles().join(", "));
  check("the filtered list is unmarked while the field is up",
        R.markedRows().length === 0, "marked: " + JSON.stringify(R.markedRows()));
  R.key(R.Qt.Key_Down, "");
  check("and marked again after ↓",
        R.root.promptMode === "" && R.markedRows().length === 1 && R.marked(R.root.sel),
        "marked: " + JSON.stringify(R.markedRows()));

  // Control: a tab without a prompt is untouched -- there the mark is the
  // selection, and it is always legitimate.
  const S = makePanel();
  S.key(0, "1");                     // the queue tab
  S.answer([{ type: "file", file: "a/01.mp3", id: 7, title: "One" },
            { type: "file", file: "a/02.mp3", id: 8, title: "Two" }]);
  check("control: with no prompt the loaded list keeps its mark",
        S.root.promptMode === "" && S.root.sel === 0 && S.markedRows().join(",") === "0",
        "marked: " + JSON.stringify(S.markedRows()));
}

group("the search ranks by where the term matched, and says why");
{
  // The report: searching "southbound" (a Thin Lizzy song) put sixteen Millie
  // Jackson tracks above it -- their records carry `Label: Southbound` (the Stax
  // imprint) -- and the artist row said "1 tracks" while `a` appended 137. The
  // bridge ranks the hits and marks the match (kokko_mpd/library.py: rank);
  // what is judged here is the pane: keeps that order, puts the searched artist
  // above the coincidence, names the tag, and says how much `a` appends.
  function hit(file, artist, album, title, match, rank, label) {
    var row = { type: "file", file: file, artist: artist, album: album, title: title,
                match: match, rank: rank };
    if (label !== undefined) row.label = label;
    return row;
  }
  const MILLIE = hit("Pop/MJ/01.mp3", "Millie Jackson", "A Moment's Pleasure",
                     "Never Change Lovers in the Middle of the Night", "label", 4, "Southbound");
  const MILLIE2 = hit("Pop/MJ/02.mp3", "Millie Jackson", "A Moment's Pleasure",
                      "Seeing You Again", "label", 4, "Southbound");
  const LIZZY = hit("Rock/TL/04.mp3", "Thin Lizzy", "Bad Reputation",
                    "Southbound", "title", 0);

  const P = makePanel();
  P.root.tab = "search";
  P.root.stack = [{ mode: "search", term: "southbound", title: "Search: southbound" }];
  // MPD's order, ranks attached by the bridge: Millie's hits come first.
  const ROWS = P.root.groupHits([MILLIE, MILLIE2, LIZZY]);
  const artists = ROWS.filter(function (r) { return r.kind === "artist"; });
  check("the searched artist outranks the label coincidence, though it has fewer hits",
        artists.map(function (r) { return r.value; }).join(", "),
        "Thin Lizzy, Millie Jackson");
  check("the label group carries the tag that put it there",
        artists[1].why === "Label: Southbound", artists[1].why);
  check("the title group needs no line",
        artists[0].why === "", artists[0].why);
  check("a label hit's row says why it is here",
        P.root.rowSub(MILLIE).indexOf("Label: Southbound") >= 0, P.root.rowSub(MILLIE));
  check("the title hit's row does not",
        P.root.rowSub(LIZZY).indexOf("Label:") < 0, P.root.rowSub(LIZZY));
  const albums = ROWS.filter(function (r) { return r.kind === "album"; });
  check("the album of the title match leads the albums",
        albums.map(function (r) { return r.value; }).join(", "),
        "Bad Reputation, A Moment's Pleasure");
  check("an album group says why too",
        albums[1].why === "Label: Southbound", albums[1].why);

  // The number beside a group is what `a` appends, and it arrives in a second
  // answer: the pane must not paint a number it is about to replace.
  const L = makePanel();
  L.key(0, "2");
  L.type("southbound");
  L.fire("promptDebounce");
  L.answer([LIZZY, MILLIE, MILLIE2]);
  check("nothing is painted before the counts are back",
        L.root.rows.length === 0, "rows: " + L.root.rows.length);
  const asked = L.queries.filter(function (q) { return q.kind === "counts"; })[0];
  const wanted = "artist=Thin Lizzy | artist=Millie Jackson | album=Bad Reputation | album=A Moment's Pleasure";
  check("the counts ask about the groups on screen, one filter each",
        !!asked && asked.channel === "counts"
          && (asked.args.filters || []).map(function (f) { return f.tag + "=" + f.value; }).join(" | ") === wanted,
        asked ? asked.args.filters.map(function (f) { return f.tag + "=" + f.value; }).join(" | ") : "(not asked)");
  L.counts([137, 125, 8, 9]);
  const said = L.root.rows.filter(function (r) { return r.type === "group"; })
    .map(function (r) { return L.root.rowRight(r); }).join(", ");
  check("the painted rows say what `a` appends",
        said === "137 tracks, 125 tracks, 8 tracks, 9 tracks", said);
  check("the title hit is the first row of the list",
        L.root.rowTitle(L.root.rows[L.root.rows.length - 3]) === "Southbound",
        L.rowsTitles().join(", "));

  // A count MPD refused (or has not been asked) leaves the row saying how many
  // hits it stands for -- true, if less useful, and never a wrong track number.
  const alone = P.root.groupHits([MILLIE]);
  check("a group without a count says hits, not tracks",
        P.root.rowRight(alone[1]) === "1 hit", P.root.rowRight(alone[1]));
  check("a counted group says tracks, in the right number",
        P.root.rowRight({ type: "group", kind: "artist", value: "X", count: 1, total: 1 }) === "1 track",
        "1 track");

  // A counts answer that arrives after a newer search belongs to a list that is
  // no longer on screen; painting it would replace the rows that are.
  const S = makePanel();
  S.key(0, "2");
  S.type("southbound");
  S.fire("promptDebounce");
  S.answer([LIZZY, MILLIE]);            // the old hits; their counts are in flight
  S.type("x");                          // a newer search, before the counts land
  S.fire("promptDebounce");
  S.answer([137, 125, 8, 9]);           // the old counts come back first
  check("a stale counts answer paints nothing",
        S.root.rows.length === 0 && S.root.staleAnswers === 1,
        "rows: " + S.root.rows.length + " stale: " + S.root.staleAnswers);
  S.answer([LIZZY]);                    // the newer hits
  S.counts([137, 8]);
  check("the newer search paints its own rows",
        S.root.rows.filter(function (r) { return r.type === "group"; }).length === 2
          && S.root.rows[1].value === "Thin Lizzy",
        S.rowsTitles().join(", "));
}

group("case 9: the ninth tab is reachable from an open, empty search field");
{
  // The hint promises "1-9 switch tabs" and the settings hint says "9 picks the
  // tab" (both read from Panel.qml), and tabForNumber maps the nine numbers --
  // but the number shortcut once stopped at 7. With a field open and empty,
  // `9` was typed into it: the settings tab could not be reached from the search
  // tab at all, and the field showed a term nobody typed.
  const P = makePanel();
  P.key(0, "2");                       // the `2` key: the search tab, field up
  check("the search field is open and empty",
        P.root.promptMode === "search" && P.root.promptText === ""
          && P.root.promptExplicit === false,
        P.root.promptMode + " / " + JSON.stringify(P.root.promptText)
          + " explicit=" + String(P.root.promptExplicit));
  P.key(0, "9");
  check("`9` switches to the settings tab",
        P.root.tab === "settings" && P.root.frameMode === "settings",
        "tab=" + P.root.tab + " frame=" + P.root.frameMode);
  check("... and the field did not take the digit", P.root.promptText === "",
        JSON.stringify(P.root.promptText));

  // tabForNumber and the shortcut have to agree on the range -- one of them
  // knowing eight tabs while the other stops at seven is exactly the bug.
  check("every number tabForNumber knows is a tab the key opens",
        [1, 2, 3, 4, 5, 6, 7, 8, 9].every(function (n) {
          const Q = makePanel();
          Q.key(0, String(n));
          return Q.root.tab === Q.root.tabForNumber(String(n));
        }), [1, 2, 3, 4, 5, 6, 7, 8, 9].map(function (n) {
          const Q = makePanel();
          Q.key(0, String(n));
          return n + ":" + Q.root.tab;
        }).join(", "));

  // The other half of the rule is untouched: `/` says "I really do want to type",
  // and in that field a digit stays a digit -- the 9 included.
  const Q = makePanel();
  Q.key(0, "2");
  Q.press("/");                        // the explicit gesture
  check("`/` marks the field explicit",
        Q.root.promptExplicit === true && Q.root.promptText === "",
        String(Q.root.promptExplicit));
  Q.key(0, "9");
  check("with an explicit field `9` is text, not a tab switch",
        Q.root.promptText === "9" && Q.root.tab === "search",
        JSON.stringify(Q.root.promptText) + " tab=" + Q.root.tab);

  // Control: with no field open the `9` always worked, and still does.
  const R = makePanel();
  R.key(0, "9");
  check("control: `9` with no field open picks the settings tab",
        R.root.tab === "settings" && R.root.frameMode === "settings", R.root.tab);
}

// The station directory arrives with its own functions. Against a source that
// does not have them -- the unfixed revision -- the five cases below report what
// is missing and stand down instead of dying on the first call, so the run still
// names the lines that fail. That report is the counter-proof: it shows the
// cases test the change, not the harness.
const RADIO_FNS = ["isStream", "radioFrame", "radioRowsFor", "radioCountries",
                   "radioGenres", "dedupeStations", "stationTitle", "stationSub",
                   "applyRadioSearch", "stationDetail", "streamPlaying",
                   "openRadioLevel"];
const RADIO_MISSING = (function () {
  const probe = makePanel();
  return RADIO_FNS.filter(function (n) { return typeof probe.root[n] !== "function" });
})();
function radioCase(title, run) {
  if (RADIO_MISSING.length > 0) {
    check(title + " -- the radio functions are in this source", false,
      "missing: " + RADIO_MISSING.join(", "));
    return;
  }
  run();
}

// The bug the radio cases did not see: the list draws a row by its `type` (the
// delegate's `rowType`, and rowTitle/rowSub/rowRight all switch on it), and the
// station directory's answer carries no such field. Handed to the list as it
// arrived -- which is what the loading branch did -- every station became a
// blank row while the count read "50 stations" over it. So the guard is not
// "dedupeStations returns something" but "every row a radio query puts into the
// list is typed", and it is run on every way a station can land in `rows`: the
// browse lists, a country, a genre and the free text search.
function untypedRows(rows) {
  return (rows || []).filter(function (r) {
    return String((r && r.type) || "") === "";
  });
}
// What a person saw: rows the list holds but draws with nothing in them.
function blankRows(P, rows) {
  return (rows || []).filter(function (r) {
    return P.root.rowTitle(r) === "" && P.root.rowSub(r) === ""
      && P.root.rowRight(r) === "";
  });
}
function typesOf(rows) {
  return (rows || []).map(function (r) { return String((r && r.type) || "(untyped)") });
}

function case10RadioTab() {
  // The radio tab is the eighth tab: `8` picks it, tabForNumber knows it, and
  // the header chips carry it -- the keyboard and the mouse have to agree on the
  // range, which is what case 9 already had to fix once.
  const P = makePanel();
  check("tabForNumber knows nine tabs, the eighth radio and the ninth settings",
        P.root.tabForNumber("8") === "radio" && P.root.tabForNumber("9") === "settings",
        "8 -> " + P.root.tabForNumber("8") + ", 9 -> " + P.root.tabForNumber("9"));

  P.key(0, "8");
  check("`8` opens the radio tab", P.root.tab === "radio", P.root.tab);
  check("the browse root is up", P.root.frameMode === "radio", P.root.frameMode);
  const titles = P.rowsTitles();
  check("it offers a country list, a genre list and a station search",
        titles.indexOf("By country") >= 0 && titles.indexOf("By genre") >= 0
          && titles.indexOf("Search stations") >= 0, titles.join(", "));
  check("a browse list asks the server nothing", P.queries.length === 0,
        JSON.stringify(P.queries));
  // And every row of it is typed: the list draws a row by its `type`, so an
  // untyped browse row would be a blank line here just as the stations were.
  check("every row of the browse root carries a type",
        P.root.rows.length === 3 && untypedRows(P.root.rows).length === 0,
        typesOf(P.root.rows).join(", "));

  check("every number tabForNumber knows is a tab the key opens",
        [1, 2, 3, 4, 5, 6, 7, 8, 9].every(function (n) {
          const Q = makePanel();
          Q.key(0, String(n));
          return Q.root.tab === Q.root.tabForNumber(String(n));
        }), [1, 2, 3, 4, 5, 6, 7, 8, 9].map(function (n) {
          const Q = makePanel();
          Q.key(0, String(n));
          return n + ":" + Q.root.tab;
        }).join(", "));

  // The chips are the mouse way in; a tab the keyboard has and the header does
  // not is a tab half the users cannot reach. They are drawn from the same table
  // the digits are (TAB_ORDER), so what is checked is the agreement, not a copy
  // of the row: the Repeater reads the table, and the chips name their tabs.
  check("the header chips are drawn from the tab table (the mouse way in)",
        /Repeater \{\s*\n\s*model: root\.tabOrder/.test(SRC), "chip row in Panel.qml");
  check("every chip names its tab instead of numbering it",
        TAB_ORDER.every(function (t) {
          return String(t.label) !== "" && !/^[0-9]+$/.test(String(t.label));
        }), TAB_ORDER.map(function (t) { return t.label; }).join(" · "));
  // The names took the digits out of the header, so the chip has to say which key
  // reaches it -- the footer's hint line has no room for another entry (that is
  // what hintTruncated watches). The pointer is already on the chip it asks about.
  check("a chip names its key while the pointer rests on it",
        /hoverHint = chipHint/.test(SRC) && /index \+ 1/.test(SRC),
        "hover hint in the chip delegate");

  // Control: with an empty search field the digit switches tabs instead of being
  // typed into it -- the rule case 9 established, now with the eighth digit.
  const Q = makePanel();
  Q.key(0, "2");
  Q.key(0, "8");
  check("control: `8` from an open, empty search field switches tabs",
        Q.root.tab === "radio" && Q.root.promptText === "",
        Q.root.tab + " / " + JSON.stringify(Q.root.promptText));
}
group("case 10: the eighth tab is the station directory");
radioCase("the eighth tab is the station directory", case10RadioTab);

// The swap, nailed down: the eighth tab is the station directory, the ninth the
// settings list. Eight and nine are the only two digits that ever moved, so the
// check names them pair by pair -- an edit that turns the two back, or renumbers
// one and not the other, fails here instead of quietly in the panel.
group("the tab digits: 8 is the station directory, 9 the settings");
{
  const P = makePanel();
  check("tabForNumber maps 8 to radio and 9 to settings",
        P.root.tabForNumber("8") === "radio" && P.root.tabForNumber("9") === "settings",
        "8 -> " + P.root.tabForNumber("8") + ", 9 -> " + P.root.tabForNumber("9"));

  const EIGHT = makePanel();
  EIGHT.key(0, "8");
  check("`8` opens the station directory",
        EIGHT.root.tab === "radio" && EIGHT.root.frameMode === "radio",
        "tab=" + EIGHT.root.tab + " frame=" + EIGHT.root.frameMode);

  const NINE = makePanel();
  NINE.key(0, "9");
  check("`9` opens the settings",
        NINE.root.tab === "settings" && NINE.root.frameMode === "settings",
        "tab=" + NINE.root.tab + " frame=" + NINE.root.frameMode);

  // The key code, not just the text: a numpad or a layout that hands the digit
  // over as a code has to land on the same tab.
  const CODE8 = makePanel();
  CODE8.key(CODE8.Qt.Key_8, "");
  check("the key code 8 opens the station directory too",
        CODE8.root.tab === "radio", CODE8.root.tab);

  const CODE9 = makePanel();
  CODE9.key(CODE9.Qt.Key_9, "");
  check("the key code 9 opens the settings too",
        CODE9.root.tab === "settings", CODE9.root.tab);

  // The header chips are the mouse way in. They walk the same table in the same
  // order the keys do -- 8 (radio) before 9 (settings), right after the library --
  // so the two encodings of the order cannot drift apart unnoticed.
  const chip8 = TAB_ORDER.findIndex(function (t) { return t.key === "radio"; });
  const chip9 = TAB_ORDER.findIndex(function (t) { return t.key === "settings"; });
  check("the table reaches radio at 8 and settings at 9, radio first",
        chip8 === 7 && chip9 === 8 && chip8 < chip9,
        "radio at index " + chip8 + ", settings at index " + chip9 + " (Panel.qml tabOrder)");
  check("the chips are that table, so the mouse reaches them too",
        /model: root\.tabOrder/.test(SRC), "chip row in Panel.qml");
}

// The header says where you are twice, and the two must not say the same word:
// the chip names the root tab, the breadcrumb the way under it. A breadcrumb that
// repeats the root was the first draft of the named chips, and it read as a stutter.
group("the breadcrumb names the way under the root tab, not the tab");
{
  const P = makePanel();
  P.key(0, "3");
  check("on a root list the breadcrumb is empty",
        P.root.breadcrumb() === "", JSON.stringify(P.root.breadcrumb()));
  check("the chip is what names the tab there",
        P.root.rootFrameFor("albums").title === "Albums",
        P.root.rootFrameFor("albums").title);

  P.root.pushFrame({ mode: "list", title: "Random Access Memories" });
  check("one level down it is the album, with no tab name in front of it",
        P.root.breadcrumb() === "Random Access Memories",
        JSON.stringify(P.root.breadcrumb()));

  P.root.pushFrame({ mode: "list", title: "1999" });
  check("deeper it keeps the whole way under the root",
        P.root.breadcrumb() === "Random Access Memories  ›  1999",
        JSON.stringify(P.root.breadcrumb()));

  // And the stack itself is untouched: what the breadcrumb shows is a display
  // decision, `back` still walks all of it.
  check("the root frame is still on the stack behind it",
        P.root.stack.length === 3 && P.root.stack[0].title === "Albums",
        JSON.stringify(P.root.stack.map(function (f) { return f.title; })));
}

function case11DedupeStations() {
  // The measured case: the directory returns the same station twice, once per
  // relay URL. Two rows that play the same programme are noise, not choice.
  const STATIONS = [
    { name: "SWISS GROOVE", country: "Switzerland", countrycode: "CH",
      url_resolved: "http://relay1.example/stream", codec: "MP3", bitrate: 128,
      votes: 341, lastcheckok: 1, tags: "funk,soul" },
    { name: "SWISS GROOVE", country: "Switzerland", countrycode: "CH",
      url_resolved: "http://relay2.example/stream", codec: "MP3", bitrate: 320,
      votes: 341, lastcheckok: 1, tags: "funk,soul" },
    { name: "Jazz Radio", country: "France", countrycode: "FR",
      url_resolved: "http://jazz.example/live", codec: "AAC", bitrate: 192,
      votes: 900, lastcheckok: 1, tags: "jazz" },
    { name: "groove salad", country: "The United States Of America", countrycode: "US",
      url_resolved: "http://gs.example/aac", codec: "AAC", bitrate: 128,
      votes: 5000, lastcheckok: 1, tags: "ambient" },
    { name: "Groove Salad", country: "The United States Of America", countrycode: "US",
      url_resolved: "http://gs.example/relay2", codec: "AAC", bitrate: 64,
      votes: 3, lastcheckok: 1, tags: "ambient" }
  ];
  const P = makePanel();
  const out = P.root.dedupeStations(STATIONS);

  check("the two Swiss Groove relays are one row",
        out.filter(function (r) { return /swiss groove/i.test(r.name) }).length === 1,
        out.map(function (r) { return r.name }).join(", "));
  check("... and the two Groove Salad spellings are one row as well",
        out.filter(function (r) { return /groove salad/i.test(r.name) }).length === 1,
        out.map(function (r) { return r.name }).join(", "));
  check("five entries become three stations", out.length === 3,
        out.map(function (r) { return r.name }).join(", "));

  const gs = out.filter(function (r) { return /groove salad/i.test(r.name) })[0];
  check("the surviving row is the one with the votes",
        gs.votes === 5000 && gs.url_resolved === "http://gs.example/aac",
        JSON.stringify(gs));
  const single = out.filter(function (r) { return /swiss groove/i.test(r.name) })[0];
  check("the alternatives are counted, not listed", single.streams === 2,
        "swiss groove streams=" + single.streams);
  check("a station the directory lists once says nothing about alternatives",
        out.filter(function (r) { return /jazz radio/i.test(r.name) })[0].streams === 1,
        "jazz radio streams="
          + out.filter(function (r) { return /jazz radio/i.test(r.name) })[0].streams);
  check("every surviving row is playable",
        out.every(function (r) { return String(r.url_resolved).indexOf("http") === 0 }),
        out.map(function (r) { return r.url_resolved }).join(", "));

  // Two stations without a name are not the same station.
  const nameless = [
    { name: "", country: "Germany", url_resolved: "http://a.example/1", votes: 1 },
    { name: "", country: "Germany", url_resolved: "http://b.example/2", votes: 2 }
  ];
  check("two stations without a name stay two rows",
        P.root.dedupeStations(nameless).length === 2,
        P.root.dedupeStations(nameless).length + " row(s)");
  check("an empty answer stays empty", P.root.dedupeStations([]).length === 0,
        String(P.root.dedupeStations([]).length));

  // ... and what it hands over are rows the list can draw. This is the class of
  // bug case 11 could not see before: it checked the merge, not the shape. The
  // directory's answer has no `type`, so rows that came straight out of it were
  // drawn blank under a correct count (the reported "50 stations", empty list).
  check("every row it returns is a typed station row, not the raw answer",
        untypedRows(out).length === 0, typesOf(out).join(", "));
  check("... and each one is drawn with the station in it, not blank",
        blankRows(P, out).length === 0,
        out.map(function (r) { return JSON.stringify(P.root.rowTitle(r)) }).join(", "));
  check("a nameless station's row is typed too",
        untypedRows(P.root.dedupeStations(nameless)).length === 0,
        typesOf(P.root.dedupeStations(nameless)).join(", "));
}
group("case 11: one station, however many relays the directory lists");
radioCase("one station, however many relays the directory lists", case11DedupeStations);

function case12BrowseDirectory() {
  const STATIONS = [
    { name: "Deutschlandfunk", country: "Germany", countrycode: "DE",
      url_resolved: "http://dlf.example/live", codec: "MP3", bitrate: 128,
      votes: 700, lastcheckok: 1, tags: "news" },
    { name: "laut.fm lofi", country: "Germany", countrycode: "DE",
      url_resolved: "http://lofi.example/stream", codec: "MP3", bitrate: 128,
      votes: 5100, lastcheckok: 1, tags: "lofi" }
  ];

  // `8` -> "By country" -> Germany -> its stations. The same browser as the
  // library: enter goes in, h comes back out.
  const P = makePanel();
  P.key(0, "8");
  P.root.sel = P.rowsTitles().indexOf("By country");
  P.root.activate();
  check("`By country` opens a country list", P.root.frameMode === "radioCountries",
        P.root.frameMode);
  check("the country rows carry the two-letter code the search needs",
        P.root.rows.length > 0 && P.root.rows.every(function (r) {
          return String(r.code || "").length === 2;
        }), JSON.stringify(P.root.rows.slice(0, 3)));
  check("... and every country row is typed (the list draws by type)",
        untypedRows(P.root.rows).length === 0,
        typesOf(P.root.rows.slice(0, 3)).join(", ") + " ... "
          + P.root.rows.length + " rows");
  check("a country row shows the country, not the code",
        P.root.rowTitle(P.root.rows[0]) === "Argentina"
          && P.root.rowTitle(P.root.rows[0]) !== P.root.rows[0].code,
        P.root.rowTitle(P.root.rows[0]));

  let de = -1;
  P.root.rows.forEach(function (r, i) { if (r.code === "DE") de = i; });
  check("Germany is in the list", de >= 0, "index " + de);
  P.root.sel = de;
  P.root.activate();
  check("picking one opens its stations", P.root.frameMode === "radioStations",
        P.root.frameMode);
  const asked = P.queries[P.queries.length - 1];
  check("the question is a radio_search with the country and no text",
        asked.kind === "radio_search" && asked.channel === "radio"
          && asked.args.country === "DE" && asked.args.search === ""
          && asked.args.tag === "",
        JSON.stringify(asked));

  P.answer(STATIONS);
  check("the answer becomes the station list", P.root.rows.length === 2,
        P.rowsTitles().join(", "));
  check("the frame says how many stations it found", /2 stations/.test(P.root.infoText),
        P.root.infoText);
  // The count and the list have to be the same story: the reported bug was a
  // correct "50 stations" over rows the list could not draw. `rows` and
  // `allRows` are the two lists the delegate draws from.
  check("every station row the country answer put in the list is typed",
        untypedRows(P.root.rows).length === 0 && untypedRows(P.root.allRows).length === 0,
        typesOf(P.root.rows).join(", "));
  check("... so the list shows the stations, not blank rows",
        blankRows(P, P.root.rows).length === 0
          && P.rowsTitles().join(", ") === "Deutschlandfunk, laut.fm lofi",
        P.root.rows.map(function (r) {
          return JSON.stringify(P.root.rowTitle(r)) + " / "
            + JSON.stringify(P.root.rowSub(r));
        }).join("   "));
  P.press("h");
  check("h goes back to the countries", P.root.frameMode === "radioCountries",
        P.root.frameMode);

  // The genre path, from the same root.
  const Q = makePanel();
  Q.key(0, "8");
  Q.root.sel = Q.rowsTitles().indexOf("By genre");
  Q.root.activate();
  check("`By genre` opens a genre list", Q.root.frameMode === "radioGenres",
        Q.root.frameMode);
  const jazz = Q.rowsTitles().indexOf("jazz");
  check("jazz is in the genre list", jazz >= 0, Q.rowsTitles().slice(0, 8).join(", "));
  Q.root.sel = jazz;
  Q.root.activate();
  const genreAsk = Q.queries[Q.queries.length - 1];
  check("a genre narrows the same query by tag",
        genreAsk.kind === "radio_search" && genreAsk.args.tag === "jazz",
        JSON.stringify(genreAsk.args));
  // The genre's stations are the same path and must come out as the same rows.
  Q.answer(STATIONS);
  check("the genre's stations land as typed rows as well",
        Q.root.rows.length === 2 && untypedRows(Q.root.rows).length === 0
          && Q.rowsTitles().join(", ") === "Deutschlandfunk, laut.fm lofi",
        typesOf(Q.root.rows).join(", ") + " | " + Q.rowsTitles().join(", "));

  // The free text search: `/` in the radio tab is a station search, and it runs
  // while typing like the other two fields.
  const R = makePanel();
  R.key(0, "8");
  R.press("/");
  check("`/` opens a station search field", R.root.promptMode === "radio",
        R.root.promptMode);
  R.type("laut.fm");
  check("typing arms the delayed search", R.timers.promptDebounce.running === true);
  R.fire("promptDebounce");
  const textAsk = R.queries[R.queries.length - 1];
  check("the term goes out as the search text",
        textAsk.kind === "radio_search" && textAsk.args.search === "laut.fm",
        JSON.stringify(textAsk.args));
  R.answer([STATIONS[1]]);
  check("the hits land in a station list under the browse root",
        R.root.frameMode === "radioStations" && R.root.rows.length === 1
          && R.frames().length === 2, R.frames().join(" | "));
  // The free text search is the third way into the directory and the third way a
  // station reaches the list -- the same guard applies to it.
  check("a search hit is a typed station row too",
        untypedRows(R.root.rows).length === 0
          && R.root.rowTitle(R.root.rows[0]) === "laut.fm lofi",
        typesOf(R.root.rows).join(", ") + " | "
          + JSON.stringify(R.root.rowTitle(R.root.rows[0])));
  check("a station search asks no MPD question",
        R.queries.every(function (q) { return q.kind === "radio_search"; }),
        JSON.stringify(R.queries.map(function (q) { return q.kind; })));

  // `+` on a browse row means what `+` means everywhere -- take this row -- and
  // on a country or a genre that is the level behind it, not a queue full of live
  // streams. The button is not a dead glyph there.
  const T = makePanel();
  T.key(0, "8");
  T.root.sel = T.rowsTitles().indexOf("By genre");
  T.root.addRow();
  check("`+` on a browse row opens the level instead of filling the queue",
        T.root.frameMode === "radioGenres" && T.mutations.length === 0,
        T.root.frameMode + " mutations=" + JSON.stringify(T.mutations));

  // Browsing and searching never touch the queue -- nothing plays by itself.
  check("no station was appended or played while browsing",
        P.mutations.length === 0 && Q.mutations.length === 0 && R.mutations.length === 0,
        JSON.stringify(P.mutations.concat(Q.mutations, R.mutations)));

  // The directory is not MPD: the list is readable with the player down, and the
  // tab does not claim otherwise.
  const S = makePanel();
  S.host.connected = false;
  S.key(0, "8");
  S.root.sel = S.rowsTitles().indexOf("By country");
  S.root.activate();
  S.root.sel = S.root.rows.map(function (r) { return r.code }).indexOf("DE");
  S.root.activate();
  check("a station list is readable while MPD is down",
        S.root.frameMode === "radioStations"
          && S.queries[S.queries.length - 1].kind === "radio_search",
        S.root.frameMode);
  S.answer(STATIONS);
  check("... and it shows the stations it got",
        S.root.rows.length === 2 && !/no connection/.test(S.root.infoText),
        S.root.infoText);
}
group("case 12: browsing the directory, level by level");
radioCase("browsing the directory, level by level", case12BrowseDirectory);

function case13StationRow() {
  const STATION = { type: "radioStation", name: "Groove Salad [SomaFM]",
                    url_resolved: "https://ice5.somafm.com/groovesalad-128-aac",
                    url: "https://ice5.somafm.com/groovesalad-128-aac",
                    codec: "AAC", bitrate: 128, country: "The United States Of America",
                    countrycode: "US", votes: 5000, streams: 2, tags: "ambient" };
  const P = makePanel();
  P.root.tab = "radio";
  P.root.stack = [{ mode: "radioStations", title: "Radio" }];
  P.root.rows = [STATION];
  P.root.sel = 0;

  check("the row is the station name", P.root.rowTitle(STATION) === "Groove Salad [SomaFM]",
        P.root.rowTitle(STATION));
  check("the URL is nowhere in it",
        P.root.rowTitle(STATION).indexOf("http") < 0
          && P.root.rowSub(STATION).indexOf("http") < 0,
        P.root.rowTitle(STATION) + " | " + P.root.rowSub(STATION));
  check("the second line carries bitrate, codec, country and the relay count",
        P.root.rowSub(STATION) === "128 kbps  ·  AAC  ·  The United States Of America  ·  2 streams",
        P.root.rowSub(STATION));
  check("the right column names what the row has instead",
        P.root.rowRight(STATION) === "5000 votes", P.root.rowRight(STATION));

  // `a` appends the stream URL -- one `add`, and the queue keeps playing.
  P.mutations.length = 0;
  P.root.addRow();
  check("`a` appends the stream URL",
        P.mutations.length === 1 && P.mutations[0].op === "add"
          && P.mutations[0].args.uri === STATION.url_resolved,
        JSON.stringify(P.mutations[0]));
  check("... and appending does not touch what is playing",
        P.mutations.filter(function (m) { return m.op === "playid" || m.op === "addplay" }).length === 0,
        JSON.stringify(P.mutations));

  // Enter on the row plays it: `add` and then `play`, exactly like a library row.
  P.mutations.length = 0;
  P.root.activate();
  check("enter adds the station and plays it",
        P.mutations.length === 1 && P.mutations[0].op === "addplay"
          && P.mutations[0].args.uri === STATION.url_resolved,
        JSON.stringify(P.mutations[0]));

  // `A` would append a whole library selection; there is no such thing here.
  P.mutations.length = 0;
  P.root.addAll();
  check("`A` on a station list appends nothing by itself",
        P.mutations.length === 0 && P.flashes.length > 0,
        JSON.stringify(P.mutations) + " flashes=" + JSON.stringify(P.flashes));

  // The station pane is local: a station is in nobody's library, so there is
  // nothing for MPD to look up and the URL is not the thing to show.
  const Q = makePanel();
  Q.root.tab = "radio";
  Q.root.stack = [{ mode: "radioStations", title: "Radio" }];
  Q.root.rows = [STATION];
  Q.root.sel = 0;
  Q.queries.length = 0;
  Q.root.showDetails();
  check("`i` on a station asks nobody and shows what the row has",
        Q.queries.length === 0 && Q.root.detailRow !== null
          && Q.root.detailTitle === "Groove Salad [SomaFM]",
        JSON.stringify(Q.queries) + " title=" + Q.root.detailTitle);
  const fields = Q.root.detailPairs().map(function (p) { return p.label + "=" + p.value });
  check("the pane names the station and its stream",
        fields.indexOf("Name=Groove Salad [SomaFM]") >= 0
          && fields.some(function (f) { return f.indexOf("ice5.somafm.com") >= 0 }),
        fields.join(", "));
}
group("case 13: a station row shows the station, and appends rather than plays");
radioCase("a station row shows the station, and appends rather than plays", case13StationRow);

function case14StreamDisplay() {
  // What MPD really answers for a stream (measured): `file` is the URL, `Name`
  // is the station, `Title` is the running track, and there is no artist, no
  // album and no length (`time` arrives as "0.000").
  const STREAM = { type: "file", file: "https://ice5.somafm.com/groovesalad-128-aac",
                   name: "Groove Salad [SomaFM]", title: "Sine - The Return",
                   time: "0.000" };
  const FILE = { type: "file", file: "Music/01.mp3", artist: "Alice", album: "Solo",
                 title: "One", time: "212" };
  const P = makePanel();

  check("a stream is recognised by its file, not by a tag",
        P.root.isStream(STREAM) === true && P.root.isStream(FILE) === false,
        String(P.root.isStream(STREAM)) + " / " + String(P.root.isStream(FILE)));
  check("the queue row is the station", P.root.rowTitle(STREAM) === "Groove Salad [SomaFM]",
        P.root.rowTitle(STREAM));
  check("the second line is what is on the station",
        P.root.rowSub(STREAM) === "Sine - The Return", P.root.rowSub(STREAM));
  check("a stream has no clock: the row keeps the time column empty",
        P.root.rowRight(STREAM) === "", JSON.stringify(P.root.rowRight(STREAM)));
  check("control: an ordinary file row is unchanged",
        P.root.rowTitle(FILE) === "One" && P.root.rowSub(FILE) === "Alice  ·  Solo"
          && P.root.rowRight(FILE) === "3:32", [P.root.rowTitle(FILE), P.root.rowSub(FILE),
          P.root.rowRight(FILE)].join(" | "));

  // Without ICY metadata the stream still has its name, and never the URL.
  const BARE = { type: "file", file: "http://jazz.example:8000/live", name: "Jazz Radio" };
  check("a stream without ICY metadata still shows its name",
        P.root.rowTitle(BARE) === "Jazz Radio", P.root.rowTitle(BARE));
  check("... and its second line stays empty instead of the URL",
        P.root.rowSub(BARE) === "", JSON.stringify(P.root.rowSub(BARE)));

  // Seeking a live stream is meaningless: the keys go quiet while one plays.
  const Q = makePanel();
  const bares = [];
  Q.host.bare = function (command) { bares.push(String(command)) };
  Q.host.elapsed = 42;
  Q.host.isStream = true;
  Q.key(Q.Qt.Key_Comma, ",");
  Q.key(Q.Qt.Key_Period, ".");
  check("`,` and `.` send no seek while a stream plays", bares.length === 0,
        JSON.stringify(bares));
  Q.host.isStream = false;
  Q.key(Q.Qt.Key_Comma, ",");
  check("control: on a file the same key still seeks",
        bares.length === 1 && bares[0] === "seek 37", JSON.stringify(bares));
}
group("case 14: a stream is named, not addressed");
radioCase("a stream is named, not addressed", case14StreamDisplay);

// ---------------------------------------------------------------- case 15
// The digits and `tab` are two encodings of one order, so they have to agree: the
// ring held seven entries, `indexOf("radio")` therefore found nothing, `-1 + 1`
// became 0, and tab from the radio (or the settings) tab dropped the user back on
// the queue -- while the README's `1`…`9`, `tab` cell promised the cycle. Nothing
// covered `cycleTab`, which is why the renumbering missed it.
function case15TabRing() {
  // The table itself, not a copy: nine hard-coded names is exactly how the ring
  // once held seven of the tabs. `start` is the tenth and is reached by `0`.
  const TABS = TAB_ORDER.map(function (t) { return String(t.key); });
  const wrong = [];
  TABS.forEach(function (tab, i) {
    const P = makePanel();
    P.root.tab = tab;
    P.root.cycleTab(1);
    const want = TABS[(i + 1) % TABS.length];
    if (P.root.tab !== want) wrong.push(tab + " -> " + P.root.tab + " (want " + want + ")");
  });
  check("one step from every tab lands on the next, in the digit order",
        wrong.length === 0, wrong.length === 0 ? TABS.length + " tabs agree" : wrong.join(", "));

  // The shape the user hit: the eighth tab, then the tab key.
  const K = makePanel();
  K.key(0, "8");
  K.root.cycleTab(1);
  check("`8` then tab lands on settings, not back on the queue",
        K.root.tab === "settings", K.root.tab);

  const S = makePanel();
  S.root.tab = "settings";
  S.root.cycleTab(1);
  check("... and from settings it wraps to the last tab, the start screen",
        S.root.tab === TABS[TABS.length - 1], S.root.tab);

  const T = makePanel();
  T.root.tab = "queue";
  const seen = {};
  for (var i = 0; i < TABS.length; i++) { seen[T.root.tab] = true; T.root.cycleTab(1); }
  check("... every step touches every tab and comes back to the start",
        T.root.tab === "queue" && Object.keys(seen).length === TABS.length,
        Object.keys(seen).sort().join(", ") + " -> " + T.root.tab);

  // The digits stay where they were: `1` is still the queue, and the tenth tab is
  // the one the 1-based range cannot reach -- so it gets `0`.
  const D = makePanel();
  D.key(0, "1");
  check("`1` is still the queue after the tenth tab was added",
        D.root.tab === "queue", D.root.tab);
  const Z = makePanel();
  Z.key(D.Qt.Key_0, "0");
  check("`0` opens the start screen", Z.root.tab === "start", Z.root.tab);
}

group("case 15: `tab` walks every tab");
case15TabRing();

// ---------------------------------------------------------------- case 16
// The radio tab is the one sold as working with the player down, and its count has
// to be the count of the list it shows. `+`/`A` on a browse row ran the connection
// guard before the radio branch, and the info line was built from the directory's
// raw answer -- three relays of one station read "3 stations" over two rows.
function case16RadioWithPlayerDown() {
  const P = makePanel();
  P.host.connected = false;
  P.key(0, "8");
  check("the radio tab opens with MPD down",
        P.root.tab === "radio" && P.root.frameMode === "radio",
        P.root.tab + " / " + P.root.frameMode);

  P.root.sel = P.rowsTitles().indexOf("By genre");
  P.root.addRow();
  check("`+` on a browse row opens the level with MPD down",
        P.root.frameMode === "radioGenres" && P.mutations.length === 0,
        P.root.frameMode + " mutations=" + JSON.stringify(P.mutations));

  P.flashes.length = 0;
  P.root.addAll();
  check("`A` in a radio frame answers instead of going silent",
        P.flashes.length > 0, JSON.stringify(P.flashes));

  // Three relays, two stations: the list merges them, so the count must too.
  const R = makePanel();
  R.key(0, "8");
  R.root.sel = R.rowsTitles().indexOf("By country");
  R.root.activate();
  R.root.sel = R.root.rows.map(function (r) { return r.code }).indexOf("DE");
  R.root.activate();
  check("a country opens its station list", R.root.frameMode === "radioStations",
        R.root.frameMode);
  R.answer([
    { type: "radioStation", name: "Swiss Groove", url_resolved: "https://a/1",
      url: "https://a/1", country: "Switzerland", bitrate: 128, votes: 10, streams: 2 },
    { type: "radioStation", name: "Swiss Groove", url_resolved: "https://a/2",
      url: "https://a/2", country: "Switzerland", bitrate: 128, votes: 4, streams: 2 },
    { type: "radioStation", name: "Byte FM", url_resolved: "https://b/1",
      url: "https://b/1", country: "Germany", bitrate: 96, votes: 1, streams: 1 }
  ]);
  check("three relays are two rows", R.root.rows.length === 2, R.root.rows.length + " rows");
  check("... and the info line counts the rows the list shows",
        R.root.infoText === "2 stations", JSON.stringify(R.root.infoText));

  // A station row can be on screen while the player is down: the directory is a
  // query, not MPD. Appending a stream is the player's business, so `a` has to say
  // that instead of going quiet -- the browse row answers for the same reason.
  R.host.connected = false;
  check("... and the panel knows the player is down", R.root.up === false, String(R.root.up));
  R.flashes.length = 0;
  R.mutations.length = 0;
  R.root.sel = R.root.rows.map(function (r) { return String(r.name) }).indexOf("Byte FM");
  R.root.addRow();
  check("`a` on a station with MPD down says why instead of going silent",
        R.flashes.length > 0 && R.mutations.length === 0,
        JSON.stringify(R.flashes) + " mutations=" + JSON.stringify(R.mutations));

  R.flashes.length = 0;
  R.mutations.length = 0;
  R.root.activate();
  check("`enter` on a station with MPD down says the same thing",
        R.flashes.length > 0 && R.mutations.length === 0,
        JSON.stringify(R.flashes) + " mutations=" + JSON.stringify(R.mutations));
}

group("case 16: the radio tab with the player down, and the count it shows");
radioCase("the radio tab with the player down, and the count it shows", case16RadioWithPlayerDown);

group("language: the panel's strings are English");
{
  // A source scan, not an extraction: the panel's string literals with the
  // comments removed -- the same scope the review's language sweep used. German is
  // romanised in this project (there is not a single umlaut in the whole file), so
  // the search is for word stems and for the German opening quote U+201E.
  const code = SRC.split("\n").map(function (ln) {
    const at = ln.indexOf("//");
    return at < 0 ? ln : ln.slice(0, at);
  }).join("\n");
  const literals = [];
  const re = /"((?:[^"\\]|\\.)*)"/g;
  let m;
  while ((m = re.exec(code)) !== null) literals.push(m[1]);

  const stems = ["ersetz", "verbind", "warte", "beendet", "loesch", "waehl", "oeffn",
                 "abbrech", "schliess", "umbenenn", "hinzufueg", "kuenstler",
                 "sammlung", "einstellung", "wiedergabe", "lautstaerke", "zufall"];
  const german = [];
  literals.forEach(function (l) {
    const low = l.toLowerCase();
    stems.forEach(function (s) {
      if (low.indexOf(s) >= 0) german.push(s + " in " + JSON.stringify(l));
    });
  });
  check("no German word stem in a string literal", german.length === 0, german.join("; "));
  check("the German opening quote U+201E is gone from the file",
        SRC.indexOf("\u201e") < 0,
        String(SRC.split("\u201e").length - 1) + " occurrence(s)");
  check("no umlaut or sharp s anywhere in the file",
        !/[\u00e4\u00f6\u00fc\u00c4\u00d6\u00dc\u00df]/.test(SRC));
  check("the three spots read English now",
        literals.indexOf(" (replaces the queue)") >= 0
          && literals.indexOf("connecting \u2026") >= 0
          && literals.indexOf("Album \u201c") >= 0,
        "album flash quote, playlist flash, connection line");
}

// ---------------------------------------------------------------- case 17
// The queue row and the album view. The user's decision: a queue row names the
// track's album even when it is the same word as the track -- the repetition is
// wanted there. The one place it must stay away is the album's own view, where
// every row already sits under that album: repeating it on each line would be
// noise, and that guard stays.
//
// The frame is built the way `activate()` builds it -- a label in `title`, the
// album in `album`. The first version of this case wrote the bare album name as
// the title, which no code path produces, so the guard looked green while the
// real view repeated the album on every row (Panel.qml, rowSub).
group("case 17: the queue names the album, the album view does not repeat it");
{
  const SINGLE = { type: "file", file: "d/01.flac", artist: "Dopplereffekt",
                   album: "Athanatos", title: "Athanatos" };
  const OTHER = { type: "file", file: "d/02.flac", artist: "Dopplereffekt",
                  album: "Tetrahymena", title: "Cellular" };
  const NOALBUM = { type: "file", file: "d/03.flac", artist: "Dopplereffekt",
                    title: "Untitled" };
  const TAGGED = { type: "file", file: "d/04.flac", artist: "Dopplereffekt",
                   album: "Athanatos", genre: "Electro", title: "Delta" };

  // In the queue a track that is alone with its record has no group head
  // (decision "b"), so the row names the album itself -- the same word as the
  // track included. Inside a run of two or more the head says it instead.
  const P = makePanel();
  P.root.stack = [{ mode: "queue", title: "Queue" }];
  check("a lone queue row names the album although it equals the title",
        P.root.rowSub(SINGLE) === "Athanatos", P.root.rowSub(SINGLE));
  check("... and gets no head of its own",
        P.root.queueGroups([SINGLE])[0] === undefined, JSON.stringify(P.root.queueGroups([SINGLE])));
  check("control: a row whose album differs from the title is untouched",
        P.root.rowSub(OTHER) === "Tetrahymena", P.root.rowSub(OTHER));
  check("control: a row with no album tag grows no album",
        P.root.rowSub(NOALBUM) === "Dopplereffekt", P.root.rowSub(NOALBUM));

  // Inside the album's own view (`find` under that album) every row already
  // stands under it: the second line has to leave the album out -- the one place
  // it is suppressed.
  const Q = makePanel();
  Q.root.stack = [{ mode: "find", title: "Athanatos — tracks", album: "Athanatos",
                    sort: "track", filter: [["album", "Athanatos"]] }];
  check("the album view does not repeat the album on every row",
        Q.root.rowSub(SINGLE) === "Dopplereffekt", Q.root.rowSub(SINGLE));
  check("... and it does not repeat the genre either",
        Q.root.rowSub(TAGGED) === "Dopplereffekt", Q.root.rowSub(TAGGED));

  // The same rule for a second album view: the guard keys on what the frame
  // stands for, not on the track, so it holds for whatever album is open.
  const R = makePanel();
  R.root.stack = [{ mode: "find", title: "Tetrahymena — tracks", album: "Tetrahymena",
                    sort: "track", filter: [["album", "Tetrahymena"]] }];
  check("... and it holds for another album's view as well",
        R.root.rowSub(OTHER) === "Dopplereffekt", R.root.rowSub(OTHER));
  check("control: the other album is not suppressed by the open one",
        R.root.rowSub(SINGLE) === "Dopplereffekt  ·  Athanatos", R.root.rowSub(SINGLE));

  // The queue in groups: a head where a record starts, nothing in between. A
  // record is album + albumartist (the track artist stands in when the tag is
  // missing): "Hermitude, Wes Period" is the same record as "Hermitude", and the
  // same title by another artist is another record.
  const RUN1 = { type: "file", file: "q/01.flac", artist: "ADULT.",
                 album: "The Way Things Fall", title: "Heartbreak" };
  const RUN2 = { type: "file", file: "q/02.flac", artist: "ADULT.",
                 album: "The Way Things Fall", title: "Idle (Second Thoughts)" };
  const NEXTALBUM = { type: "file", file: "q/03.flac", artist: "ADULT.",
                      album: "Anxiety Always", title: "The Cold Call" };
  const SAMEALBUM = { type: "file", file: "q/04.flac", artist: "Ladytron",
                      album: "The Way Things Fall", title: "Mu-Tron" };
  const LOOSE1 = { type: "file", file: "q/05.flac", artist: "ADULT.", title: "One" };
  const LOOSE2 = { type: "file", file: "q/06.flac", artist: "ADULT.", title: "Two" };
  const heads = P.root.queueGroups([RUN1, RUN2, NEXTALBUM, SAMEALBUM, LOOSE1, LOOSE2]);
  const at = Object.keys(heads).map(Number);
  check("a head where a run of two or more starts, none over a lone track",
        JSON.stringify(at) === "[0,4]", JSON.stringify(at));
  check("the run's head counts its rows",
        heads[0].count === 2 && heads[4].count === 2,
        JSON.stringify([heads[0].count, heads[4].count]));
  check("a lone track names its album in the note, since no head does",
        P.root.rowSub(NEXTALBUM, RUN2, SAMEALBUM) === "Anxiety Always",
        P.root.rowSub(NEXTALBUM, RUN2, SAMEALBUM));
  check("the same album title by another artist is another record",
        P.root.rowSub(SAMEALBUM, NEXTALBUM, LOOSE1) === "The Way Things Fall",
        P.root.rowSub(SAMEALBUM, NEXTALBUM, LOOSE1));
  check("inside a run the row says nothing the head says",
        P.root.rowSub(RUN2, RUN1, NEXTALBUM) === "", JSON.stringify(P.root.rowSub(RUN2, RUN1, NEXTALBUM)));
  check("loose tracks share one head without an album",
        heads[4].kind === "loose" && heads[4].title === "Without album", JSON.stringify(heads[4]));

  const EIGHT1 = { type: "file", file: "e/01.mp3", artist: "Hermitude, Wes Period",
                   albumartist: "Hermitude", album: "EIGHT", date: "2026-02-13",
                   title: "All That", time: "308.4" };
  const EIGHT5 = { type: "file", file: "e/05.mp3", artist: "Hermitude",
                   albumartist: "Hermitude", album: "EIGHT", date: "2026",
                   title: "Movement", time: "333" };
  const VA1 = { type: "file", file: "v/01.mp3", artist: "Kraftwerk",
                albumartist: "Various Artists", album: "Electri_City", title: "Tour", time: "200" };
  const VA2 = { type: "file", file: "v/02.mp3", artist: "DAF",
                albumartist: "Various Artists", album: "Electri_City", title: "Mussolini", time: "220" };
  const ST1 = { type: "file", file: "https://radio.example/a.aac", name: "Record Phonk",
                title: "ENSKA - Summer Dream", time: "0.000" };
  const ST2 = { type: "file", file: "http://radio.example/b", name: "No.1 PHONK RADIO",
                title: "Pharmacist - OVERDO$E" };
  const mixed = P.root.queueGroups([ST1, ST2, EIGHT1, EIGHT5, VA1, VA2]);
  check("guests do not split the record: one head over both EIGHT rows",
        Object.keys(mixed).join(",") === "0,2,4" && mixed[2].count === 2,
        Object.keys(mixed).join(","));
  check("the head says record, artist, year -- and what the run holds",
        mixed[2].title === "EIGHT" && P.root.queueHeadSub(mixed[2]) === "Hermitude  ·  2026"
          && P.root.queueHeadNote(mixed[2]) === "2 tracks  ·  10:41",
        [mixed[2].title, P.root.queueHeadSub(mixed[2]), P.root.queueHeadNote(mixed[2])].join(" | "));
  const BSIDE = { type: "file", file: "z/1.mp3", artist: "Sneaker Pimps", album: "B-Side", date: "0000" };
  check("a Date tag of 0000 is no year in the head",
        P.root.queueHeadSub(P.root.queueGroups([BSIDE, BSIDE])[0]) === "Sneaker Pimps",
        P.root.queueHeadSub(P.root.queueGroups([BSIDE, BSIDE])[0]));
  check("streams form one radio group, counted as streams, no clock",
        mixed[0].kind === "radio" && P.root.queueHeadNote(mixed[0]) === "2 streams",
        P.root.queueHeadNote(mixed[0]));

  // The note behind the title (option 2): what the head does not say, and nothing
  // else. No column, so a row that has nothing to add leaves the width to the title.
  check("note: a guest reads feat. X",
        P.root.rowSub(EIGHT1, ST2, EIGHT5) === "feat. Wes Period", P.root.rowSub(EIGHT1, ST2, EIGHT5));
  check("note: the record's own artist says nothing",
        P.root.rowSub(EIGHT5, EIGHT1, VA1) === "", JSON.stringify(P.root.rowSub(EIGHT5, EIGHT1, VA1)));
  check("note: a sampler names each track's artist",
        P.root.rowSub(VA1, EIGHT5, VA2) === "Kraftwerk" && P.root.rowSub(VA2, VA1, null) === "DAF",
        [P.root.rowSub(VA1, EIGHT5, VA2), P.root.rowSub(VA2, VA1, null)].join(" | "));
  // A record whose files carry no albumartist tag: the family test keeps it in one
  // piece, and the head keeps the shortest name as the record's artist.
  const UNTAGGED = [
    { type: "file", file: "e/01.flac", artist: "Hermitude, Wes Period", album: "EIGHT",
      date: "2026", title: "All That", time: "308" },
    { type: "file", file: "e/02.flac", artist: "Hermitude, Bob Vylan", album: "EIGHT",
      date: "2026", title: "Light Up", time: "162" },
    { type: "file", file: "e/05.flac", artist: "Hermitude", album: "EIGHT",
      date: "2026", title: "Movement", time: "333" }
  ];
  const uHeads = P.root.queueGroups(UNTAGGED);
  check("an untagged record does not split at its guests",
        Object.keys(uHeads).join(",") === "0" && uHeads[0].count === 3,
        Object.keys(uHeads).join(",") + " count=" + (uHeads[0] && uHeads[0].count));
  check("... and its head names the record's artist, not the longest credit",
        uHeads[0].artist === "Hermitude", uHeads[0].artist);
  check("... the guest row reads feat. X against that artist",
        P.root.queueNote(UNTAGGED[0], null, UNTAGGED[1], "Hermitude") === "feat. Wes Period",
        P.root.queueNote(UNTAGGED[0], null, UNTAGGED[1], "Hermitude"));
  check("... and the record's own row says nothing",
        P.root.queueNote(UNTAGGED[2], UNTAGGED[1], null, "Hermitude") === "",
        JSON.stringify(P.root.queueNote(UNTAGGED[2], UNTAGGED[1], null, "Hermitude")));
  check("two names on one album are one family only when one is the other plus guests",
        P.root.sameArtistFamily("Hermitude", "Hermitude, Wes Period") === true
          && P.root.sameArtistFamily("ADULT.", "Ladytron") === false
          && P.root.sameArtistFamily("Earth, Wind & Fire", "Earth, Wind & Fire feat. X") === true,
        JSON.stringify([P.root.sameArtistFamily("Hermitude", "Hermitude, Wes Period"),
                        P.root.sameArtistFamily("ADULT.", "Ladytron")]));

  check("note: a record with one row carries its album, since no head does",
        P.root.rowSub(EIGHT1) === "EIGHT  ·  feat. Wes Period", P.root.rowSub(EIGHT1));
  const ST_ALONE = P.root.queueGroups([ST1]);
  check("a lone stream keeps its radio head",
        ST_ALONE[0] && ST_ALONE[0].kind === "radio", JSON.stringify(ST_ALONE));
  check("note: a stream shows what is on it, never its URL",
        P.root.rowSub(ST1) === "ENSKA - Summer Dream", P.root.rowSub(ST1));
  const MATE = { artist: "Hermitude", albumartist: "Hermitude", album: "X" };
  const inRun = function (artist) {
    return P.root.queueNote({ artist: artist, albumartist: "Hermitude", album: "X" }, null, MATE);
  };
  check("note: a name that only starts like the owner is not a guest",
        inRun("Hermitudes") === "Hermitudes", inRun("Hermitudes"));
  check("note: 'feat.' and '&' are separators too",
        inRun("Hermitude feat. Kameron") === "feat. Kameron"
          && inRun("Hermitude & Bob Vylan") === "feat. Bob Vylan",
        [inRun("Hermitude feat. Kameron"), inRun("Hermitude & Bob Vylan")].join(" | "));

  // A search has its own rule: it says the album once and then only what
  // changed -- never nothing, though, when the row is in the results for a
  // reason the row cannot show (matchNote).
  const SEARCH = makePanel();
  SEARCH.root.stack = [{ mode: "search", title: "Search" }];
  const OTHERALBUM = { type: "file", file: "q/07.flac", artist: "ADULT.",
                       album: "Anxiety Always", title: "The Cold Call" };
  const LABELHIT = { type: "file", file: "q/08.flac", artist: "ADULT.",
                     album: "The Way Things Fall", title: "Heartbreak",
                     match: "label", label: "Stax" };
  check("a search says the album once, then only what changed",
        SEARCH.root.rowSub(RUN1, null) === "ADULT.  ·  The Way Things Fall"
          && SEARCH.root.rowSub(RUN2, RUN1) === "",
        [SEARCH.root.rowSub(RUN1, null), SEARCH.root.rowSub(RUN2, RUN1)]);
  check("a hit on another album of the same artist keeps the album",
        SEARCH.root.rowSub(OTHERALBUM, RUN1) === "Anxiety Always",
        SEARCH.root.rowSub(OTHERALBUM, RUN1));
  check("a hit whose reason is a tag keeps that reason",
        SEARCH.root.rowSub(LABELHIT, RUN1) === "Label: Stax",
        SEARCH.root.rowSub(LABELHIT, RUN1));

  // An album's own view: the frame says the album, the footer says who and how
  // long, so the row keeps number, title and time -- unless the tracks credit
  // different artists, where the column is the only place the artist can be.
  const ALBUM_ROWS = [
    { type: "file", file: "a/01.flac", artist: "ADULT.", album: "The Way Things Fall",
      track: "1", title: "Heartbreak", time: "240" },
    { type: "file", file: "a/02.flac", artist: "ADULT.", album: "The Way Things Fall",
      track: "2", title: "Idle (Second Thoughts)", time: "269" }
  ];
  const ALBUM = makePanel();
  ALBUM.root.stack = [{ mode: "find", title: "The Way Things Fall — tracks",
                        album: "The Way Things Fall", sort: "track",
                        filter: [["album", "The Way Things Fall"]] }];
  ALBUM.root.rows = ALBUM_ROWS;
  check("an album by one artist leaves the second column empty",
        ALBUM.root.rowSub(ALBUM_ROWS[0]) === "", JSON.stringify(ALBUM.root.rowSub(ALBUM_ROWS[0])));
  check("its footer says artist, count and running time",
        ALBUM.root.infoFor("find", ALBUM.root.frame, ALBUM_ROWS)
          === "ADULT.  ·  2 tracks  ·  8:29",
        ALBUM.root.infoFor("find", ALBUM.root.frame, ALBUM_ROWS));
  check("the gutter carries the number on the record",
        ALBUM.root.trackNo(ALBUM_ROWS[1]) === "02", ALBUM.root.trackNo(ALBUM_ROWS[1]));
  check("a rip without a track tag grows no number",
        ALBUM.root.trackNo({ title: "x" }) === "", JSON.stringify(ALBUM.root.trackNo({ title: "x" })));
  check("a track tag of 4/12 is the number 4",
        ALBUM.root.trackNo({ track: "4/12" }) === "04", ALBUM.root.trackNo({ track: "4/12" }));

  const COMPILATION = makePanel();
  COMPILATION.root.stack = [{ mode: "find", title: "Mixed — tracks", album: "Mixed",
                              sort: "track", filter: [["album", "Mixed"]] }];
  COMPILATION.root.rows = [ALBUM_ROWS[0],
                           { type: "file", file: "a/03.flac", artist: "Ladytron",
                             album: "Mixed", track: "3", title: "Mu-Tron", time: "177" }];
  check("a compilation keeps the artist on the row",
        COMPILATION.root.rowSub(COMPILATION.root.rows[1]) === "Ladytron",
        COMPILATION.root.rowSub(COMPILATION.root.rows[1]));
  check("... and its footer claims no single artist",
        COMPILATION.root.infoFor("find", COMPILATION.root.frame, COMPILATION.root.rows)
          === "2 tracks  ·  6:57",
        COMPILATION.root.infoFor("find", COMPILATION.root.frame, COMPILATION.root.rows));

  // A queue that was re-read under the cursor. Replacing the model array leaves
  // the list at the top, so the cursor keeps its song but lands off screen --
  // what looks like "the focus jumped somewhere" when a track ends.
  const CARRY = makePanel();
  CARRY.root.stack = [{ mode: "queue", title: "Queue" }];
  const QUEUE_BEFORE = [
    { id: 11, file: "c/01.flac", artist: "A", album: "One", title: "a" },
    { id: 12, file: "c/02.flac", artist: "A", album: "One", title: "b" },
    { id: 13, file: "c/03.flac", artist: "A", album: "One", title: "c" }
  ];
  CARRY.root.allRows = QUEUE_BEFORE;
  CARRY.root.rows = QUEUE_BEFORE;
  CARRY.root.sel = 2;
  // `next` with consume took the row above: the cursor's song is still there.
  CARRY.root.carrySel = { id: 13, index: 2 };
  CARRY.root.allRows = [QUEUE_BEFORE[0], QUEUE_BEFORE[2]];
  CARRY.root.presentRows("queue", CARRY.root.frame, CARRY.root.allRows);
  check("a re-read queue keeps the cursor on its song",
        CARRY.root.sel === 1, CARRY.root.sel);
  check("... and centres the view on it",
        CARRY.root.pendingCenter === 1, CARRY.root.pendingCenter);

  // A frame that only falls back to tracks -- an artist or a genre whose albums
  // carry no tag -- stands for no album, so the album and the genre stay on the
  // row: there they are the answer, not the repetition.
  const F = makePanel();
  F.root.stack = [{ mode: "find", title: "Dopplereffekt — tracks", sort: "track",
                    filter: [["artist", "Dopplereffekt"]] }];
  check("a fallback track list still names album and genre per row",
        F.root.rowSub(TAGGED) === "Dopplereffekt  ·  Athanatos  ·  Electro",
        F.root.rowSub(TAGGED));
}

group("case 18: a queue reload keeps the cursor on its row");
{
  // The report behind this: the queue is open, a track at the very bottom is
  // playing, `next` is pressed. With `consume` on MPD drops the played row, the
  // queue's length moves, the panel re-reads it -- and the cursor sat on row one
  // afterwards, because a load always landed on the first row and the skip timer had
  // no playing row left to bring it back to.
  const entry = function (n) {
    return { type: "file", file: "q/" + n + ".mp3", id: 100 + n, pos: n - 1,
             artist: "A", album: "X", title: "T" + n, time: "100" };
  };
  const ROWS = [1, 2, 3, 4, 5, 6].map(entry);
  const opened = function () {
    const P = makePanel();
    P.root.stack = [P.root.rootFrameFor("queue")];
    P.answer(ROWS);
    return P;
  };

  // An append from somewhere else (a bind, another client) grows the queue: the
  // cursor must stay on its song, not on row one.
  const P = opened();
  P.root.sel = 4;
  P.root.loadFrame();                       // what onQueueLengthChanged starts
  P.answer(ROWS.concat([entry(7)]));
  check("an append leaves the cursor on the same song", P.root.sel === 4,
        "sel=" + P.root.sel);
  check("... still the row it was on", P.root.rows[P.root.sel].title === "T5",
        P.root.rows[P.root.sel].title);

  // The skip at the end of the queue: the row under the cursor is consumed, the
  // list is one shorter, and nothing plays afterwards.
  const Q = opened();
  Q.root.sel = 5;                           // the last row, T6
  Q.root.loadFrame();
  Q.answer(ROWS.slice(0, 5));               // T6 played and was consumed
  check("a consumed row does not throw the cursor to the top", Q.root.sel === 4,
        "sel=" + Q.root.sel);
  check("... the cursor sits where its row was",
        Q.root.rows[Q.root.sel].title === "T5", Q.root.rows[Q.root.sel].title);

  // The row keeps its place even when a row above it disappears: the cursor follows
  // the song by id, not the index.
  const R = opened();
  R.root.sel = 4;                           // T5
  R.root.loadFrame();
  R.answer([ROWS[0]].concat(ROWS.slice(2)));   // T1, then T3..T6 -- T2 was consumed
  check("a row removed above the cursor moves it along",
        R.root.rows[R.root.sel].title === "T5",
        "sel=" + R.root.sel + " " + R.root.rows[R.root.sel].title);

  // Control: a queue frame the user has just opened is not a reload of the one on
  // screen -- it lands on the first row, as it always did (and `t` is the way to
  // the playing track).
  const S = opened();
  S.root.sel = 4;
  S.root.loadFrame({ mode: "queue", title: "Queue" });   // a frame of its own
  S.answer(ROWS);
  check("control: opening the queue afresh still lands on row one", S.root.sel === 0,
        "sel=" + S.root.sel);
}

// ---------------------------------------------------------------- case 19
// The start screen: six answers, two stages, one list. Six because "what did I
// just put in here" (added-since) and "what came out" (the Date tag) are two
// questions, "what did I play" is answered by the cache, not by the server, and
// the sixth is the one list nobody else filled: the stars.
{
  group("case 19: the start screen builds its list from six answers");
  // The picks are random by design. The test needs a fixed order to know which
  // count belongs to which genre, so the dice are loaded for this block.
  const realRandom = Math.random;
  let rnd = 0;
  Math.random = function () { return (rnd++ % 3) / 3; };
  const P = makePanel();
  P.root.startHeight = 600;                       // a panel with room for everything
  P.root.setTab("start");
  check("the frame is the start frame", P.root.frameMode === "start", P.root.frameMode);
  check("it asks six questions, one per source", P.queries.length === 6,
        P.queries.map(function (q) { return q.kind; }).join(","));
  check("the library question is added-since, sorted by it",
        P.queries[0].kind === "find"
          && String(P.queries[0].args.added_since || "").length === 10
          && P.queries[0].args.sort === "added",
        JSON.stringify(P.queries[0].args.added_since) + " " + P.queries[0].args.sort);
  check("the recent one is the cache, not a query to MPD",
        P.queries[1].kind === "recent", P.queries[1].kind);
  check("the fallback section still asks for the Date tag",
        P.queries[2].kind === "find"
          && JSON.stringify(P.queries[2].args.regex || []).indexOf("date") > 0
          && P.queries[2].args.sort === "date",
        JSON.stringify(P.queries[2].args));
  // The stars are asked last, on their own channel, so a slow answer cannot hold
  // the five library questions back.
  check("the stars are the sixth question",
        P.queries[5].kind === "favorites" && P.queries[5].channel === "start:favorites",
        P.queries[5].kind + " ch=" + P.queries[5].channel);

  // The five answers: songs added lately, the recent cache, songs released lately,
  // album names, genre names.
  P.answer([{ album: "New One", albumartist: "B", date: "2026-05-01", file: "b/1.mp3" },
            { album: "New One", albumartist: "B", date: "2026-05-01", file: "b/2.mp3" },
            { album: "Fresh Two", albumartist: "C", date: "2026-04-01", file: "c/1.mp3" }]);
  const nowSecs = Math.floor(Date.now() / 1000);
  P.answer([{ album: "Last Played", albumartist: "D", file: "d/1.mp3", at: nowSecs - 7200 },
            { album: "Older Play", albumartist: "E", file: "e/1.mp3", at: nowSecs - 86400 * 3 }]);
  P.answer([]);
  P.answer([{ value: "Pick A" }, { value: "Pick B" }]);
  P.answer([{ value: "Ambient" }, { value: "Blues" }, { value: "Techno" }]);
  P.answer([]);                                   // no stars in this library

  check("nothing is painted while the counts are still out", P.root.rows.length === 0,
        "rows=" + P.root.rows.length);
  // Six stage-one answers, then the three of stage two: one `counts` for the whole
  // genre pool and one `find` per pick.
  check("the genre sizes are one query, and the picks follow",
        P.queries.length === 9, P.queries.length + "");

  P.answer([105, 257, 12]);                       // one count per genre
  P.answer([{ album: "Pick A", albumartist: "F", date: "1999", file: "f/1.mp3" }]);
  P.answer([{ album: "Pick B", albumartist: "G", date: "2001", file: "g/1.mp3" }]);

  const titles = P.rowsTitles();
  check("new in the library comes first, one row per album",
        titles[0] === "New in the library · 2  ›" && titles[1] === "New One"
          && titles[2] === "Fresh Two", titles.join(" | "));
  check("recently played follows, with when it was played",
        titles[3] === "Recently played · 2  ›" && titles[4] === "Last Played",
        P.root.rowSub(P.root.rows[4]));
  check("... the row says how long ago", P.root.rowSub(P.root.rows[4]),
        "D  ·  2 h ago");
  check("random never repeats an album that is already above",
        P.root.rows.filter(function (r) { return r.type === "startAlbum"; })
          .map(function (r) { return r.album; })
          .join(",") === "New One,Fresh Two,Last Played,Older Play,Pick A,Pick B",
        P.root.rows.filter(function (r) { return r.type === "startAlbum"; })
          .map(function (r) { return r.album; }).join(","));
  // The pool answers 105 / 257 / 12; the section takes the two biggest, not the
  // first two it was handed.
  const genreRows = P.root.rows.filter(function (r) { return r.type === "startGenre"; });
  check("genres come last, and the section takes the biggest of the pool",
        genreRows.length === 2 && genreRows[0].genre === "Blues"
          && genreRows[1].genre === "Ambient",
        genreRows.map(function (r) { return r.genre; }).join(","));
  check("... with the number behind each",
        P.root.rowSub(genreRows[0]) === "257 tracks"
          && P.root.rowSub(genreRows[1]) === "105 tracks",
        P.root.rowSub(genreRows[0]) + " / " + P.root.rowSub(genreRows[1]));
  check("the mark lands on the first album, not on a heading", P.root.sel === 1,
        "sel=" + P.root.sel);

  // `enter` is the launch pad: it plays the album. `l` opens it.
  P.root.sel = 1;
  P.enter();
  check("enter plays the album in one findplay",
        P.mutations.length === 1 && P.mutations[0].op === "findplay"
          && JSON.stringify(P.mutations[0].args.filter)
             === JSON.stringify([["album", "New One"], ["albumartist", "B"]]),
        JSON.stringify(P.mutations));
  check("... and says so", P.flashes[P.flashes.length - 1], "playing “New One”");

  const O = makePanel();
  O.root.setTab("start");
  O.answer([{ album: "New One", albumartist: "B", date: "2026", file: "b/1.mp3" }]);
  O.answer([]);
  O.answer([]);
  O.answer([]);
  O.answer([{ value: "Ambient" }]);
  O.answer([]);                                   // no stars
  O.answer([9]);
  O.root.sel = 1;
  O.press("l");
  check("l opens the album's tracks instead",
        O.root.frameMode === "find" && O.root.frameAlbum === "New One",
        O.frames().join(" > "));
  check("... and plays nothing", O.mutations.length === 0, "mutations=" + O.mutations.length);

  // An answer with nothing in it leaves its section out instead of drawing a heading.
  const E = makePanel();
  E.root.setTab("start");
  E.answer([]); E.answer([]); E.answer([]); E.answer([]); E.answer([]); E.answer([]);
  check("an empty library paints no headings at all", E.root.rows.length === 0,
        "rows=" + E.root.rows.length);

  // `r` asks again -- that is the reshuffle.
  const R = makePanel();
  R.root.setTab("start");
  R.answer([]); R.answer([]); R.answer([]); R.answer([]); R.answer([]); R.answer([]);
  const before = R.queries.length;
  R.press("r");
  check("r asks the six questions again", R.queries.length === before + 6,
        before + " -> " + R.queries.length);
  Math.random = realRandom;
}

// ---------------------------------------------------------------- case 20
// `repeat` and `consume` exclude each other: the bar turns consume off on every
// state event while repeat is on, so the queue survives the loop. Turning consume
// *on* from here used to bounce back on the next event -- `c` looked dead. Asking
// for consume is asking for the other half, so the panel says so: repeat off,
// consume on, and the two commands in that order (a state event must never see
// both as on, or the bar's rule would undo the second command).
{
  group("case 20: consume and repeat exclude each other");
  const P = makePanel();
  P.host.repeatOn = true;
  P.press("c");
  check("c under a running loop turns repeat off, then consume on",
        JSON.stringify(P.host.options) === JSON.stringify([["repeat", "0"], ["consume", "1"]]),
        JSON.stringify(P.host.options));
  check("... and the footer says so",
        P.flashes[P.flashes.length - 1] === "consume on — repeat off",
        P.flashes[P.flashes.length - 1]);

  const Q = makePanel();
  Q.host.repeatOn = false;
  Q.press("c");
  check("c without a loop is still the plain toggle",
        JSON.stringify(Q.host.options) === JSON.stringify([["consume", "toggle"]]),
        JSON.stringify(Q.host.options));
  check("... and it does not claim to have changed repeat", Q.flashes.length === 0,
        "flashes=" + Q.flashes.length);
}

// ---------------------------------------------------------------- case 21
// The star is a row in MPD's `favorites` playlist, not a setting -- and the set
// lives in the widget, not in the panel: the hover card and the card on the
// wallpaper draw the same star, so a copy here would disagree with whatever a
// card just toggled. The panel keeps only what is its own -- the album row (a
// filter, not one track) and the footer -- and delegates the list, the glyph
// question and the single-track write to the widget.
{
  group("case 21: the star is the widget's playlist, not a panel copy");
  const P = makePanel();
  P.root.loadFavorites();
  check("loadFavorites asks the widget", P.host.favLoads === 1,
        "favLoads=" + P.host.favLoads);
  check("... and sends no query of its own", P.queries.length === 0,
        "queries=" + P.queries.length);
  P.host.favSet = { "b/1.mp3": true };
  check("a uri the widget's set names is starred", P.root.isFavorite({ file: "b/1.mp3" }) === true,
        "favorite");
  check("... and one it does not is not", P.root.isFavorite({ file: "c/1.mp3" }) === false,
        "not favorite");
  check("a row without a file is never starred", P.root.isFavorite({ title: "x" }) === false,
        "no file");
  check("the glyph reads the widget's own set, not a copy", P.root.favSet === P.host.favSet,
        "favSet is the host's");

  P.root.rows = [{ type: "file", file: "c/1.mp3", title: "T" }];
  P.root.sel = 0;
  P.press("f");
  check("f on a track hands the write to the widget, once",
        JSON.stringify(P.host.favToggles) === JSON.stringify([{ uri: "c/1.mp3", on: true }]),
        JSON.stringify(P.host.favToggles));
  check("... and the panel sends no favorite mutation of its own", P.mutations.length === 0,
        "mutations=" + P.mutations.length);
  check("... the glyph answers at once (the widget's optimistic copy)",
        P.root.isFavorite({ file: "c/1.mp3" }) === true, "starred");
  check("... and the footer says so", P.flashes[P.flashes.length - 1] === "in favorites",
        P.flashes[P.flashes.length - 1]);
  check("... and the star goes off again on a second press",
        (function () {
          P.press("f");
          var last = P.host.favToggles[P.host.favToggles.length - 1];
          return last.uri === "c/1.mp3" && last.on === false
            && P.root.isFavorite({ file: "c/1.mp3" }) === false;
        })(), JSON.stringify(P.host.favToggles));

  const A = makePanel();
  A.root.rows = [{ type: "startAlbum", album: "One", albumartist: "A", file: "a/1.mp3" }];
  A.root.sel = 0;
  A.press("f");
  check("f on an album row stars the record by its filter",
        JSON.stringify(A.mutations[0]) === JSON.stringify(
          { op: "favoritefilter",
            args: { filter: [["album", "One"], ["albumartist", "A"]], on: true } }),
        JSON.stringify(A.mutations[0]));
  check("... it says album", A.flashes[A.flashes.length - 1] === "album in favorites",
        A.flashes[A.flashes.length - 1]);
  check("... and the playlist is asked again later, not at once",
        A.host.favLoads === 0 && A.timers.favTimer.running === true,
        "favLoads=" + A.host.favLoads + " timer=" + A.timers.favTimer.running);
  A.root.loadFavorites();                       // what favTimer does 600 ms later
  check("... the reload goes to the widget", A.host.favLoads === 1,
        "favLoads=" + A.host.favLoads);

  // A header is not a thing to star.
  const H = makePanel();
  H.root.rows = [{ type: "header", title: "Genres" }];
  H.root.sel = 0;
  H.press("f");
  check("f on a heading sends nothing", H.mutations.length === 0 && H.host.favToggles.length === 0,
        "mutations=" + H.mutations.length + " toggles=" + H.host.favToggles.length);

  // `F` is the band's key: the playing track, wherever the cursor stands. `f`
  // stays the row under the cursor, so the two can never be confused.
  const K = makePanel();
  K.host.songFile = "p/1.mp3";
  K.root.rows = [{ type: "file", file: "other/9.mp3", title: "Not this one" }];
  K.root.sel = 0;
  K.press("F");
  check("F stars what is playing, not the row under the cursor",
        JSON.stringify(K.host.favToggles) === JSON.stringify([{ uri: "p/1.mp3", on: true }]),
        JSON.stringify(K.host.favToggles));
  check("... and the footer says so", K.flashes[K.flashes.length - 1] === "in favorites",
        K.flashes[K.flashes.length - 1]);

  // A dead connection is said out loud instead of a star that goes nowhere.
  const D = makePanel();
  D.host.connected = false;
  D.root.rows = [{ type: "file", file: "c/1.mp3", title: "T" }];
  D.root.sel = 0;
  D.press("f");
  check("f while disconnected says so", D.flashes[D.flashes.length - 1] === "not connected",
        D.flashes[D.flashes.length - 1]);
  check("... and writes nothing", D.host.favToggles.length === 0,
        "toggles=" + D.host.favToggles.length);
}

// ---------------------------------------------------------------- case 22
// Three rows are not the answer to "what is new" when twelve albums are. A heading
// with a door is a row you can stand on: `enter` opens the section's own list.
{
  group("case 22: a heading with a door opens its full list");
  const P = makePanel();
  P.root.rows = [
    { type: "header", title: "New in the library · 3  ›",
      door: { mode: "startList", section: "new", title: "New in the library" } },
    { type: "startAlbum", album: "One", albumartist: "A", file: "a/1.mp3" }
  ];
  check("a heading with a door can be stood on",
        P.root.isSelectable(P.root.rows[0]) === true, "selectable");
  check("a heading without one cannot",
        P.root.isSelectable({ type: "header", title: "Random" }) === false, "not selectable");

  P.root.sel = 0;
  P.enter();
  check("enter opens the section's list",
        P.root.frameMode === "startList" && P.root.frame.section === "new",
        P.root.frameMode + "/" + (P.root.frame && P.root.frame.section));
  check("... and asks the same question without the cut",
        P.queries[0].kind === "find" && String(P.queries[0].args.added_since).length === 10,
        JSON.stringify(P.queries[0].args).slice(0, 60));
  P.answer([{ album: "A", albumartist: "X", file: "a/1.mp3" },
            { album: "B", albumartist: "Y", file: "b/1.mp3" }]);
  check("... the answer is albums", P.root.rows.map(function (r) { return r.album; }).join(","),
        "A,B");
  check("... and the frame counts them",
        P.root.infoFor("startList", P.root.frame, P.root.rows), "2 albums");

  const G = makePanel();
  G.root.rows = [{ type: "header", title: "Genres  ›", tab: "genres" }];
  G.root.sel = 0;
  G.enter();
  check("the genres heading opens the genres tab", G.root.tab === "genres", G.root.tab);

  const R = makePanel();
  R.root.rows = [{ type: "header", title: "Random · 2" }];
  R.root.sel = 0;
  const before = R.root.frameMode;
  R.enter();
  check("a heading without a door does nothing", R.root.frameMode === before,
        before + " -> " + R.root.frameMode);
}

// ---------------------------------------------------------------- case 23
// Favourites on the start screen -- the one section nobody else filled. Track
// rows, newest first: the playlist appends, so its last entry is the star that was
// set most recently. `enter` plays that track (not the record it came from), `l`
// opens the record, `a` appends the track, `f` takes the star off. The heading is
// a door like the others and opens the whole playlist in the same order.
{
  group("case 23: Favourites on the start screen");
  const realRandom = Math.random;
  Math.random = function () { return 0 };      // the picks are random by design
  const P = makePanel();
  P.root.setTab("start");
  P.answer([{ album: "New One", albumartist: "B", date: "2026", file: "b/1.mp3" }]);
  P.answer([]);
  P.answer([]);
  P.answer([]);
  P.answer([]);
  // The playlist in MPD's order: the first star is the oldest.
  P.answer([{ type: "favorite", file: "f/1.mp3", title: "Bananie",
              artist: "Jaga Jazzist", album: "One-Armed Bandit", albumartist: "Jaga Jazzist" },
            { type: "favorite", file: "f/2.mp3", title: "Povo",
              artist: "Freddie Hubbard", album: "Pulp Fusion", albumartist: "Freddie Hubbard" }]);

  const titles = P.rowsTitles();
  check("the section follows Recently played and comes before Random",
        titles.join(" | ") === "New in the library · 1  › | New One | Favorites · 2  › | Povo | Bananie",
        titles.join(" | "));
  check("newest star first, not playlist order",
        P.root.rows[3].file === "f/2.mp3" && P.root.rows[4].file === "f/1.mp3",
        P.root.rows.slice(3).map(function (r) { return r.title; }).join(","));
  check("a starred row is a track row with its artist and album",
        P.root.rowSub(P.root.rows[3]) === "Freddie Hubbard  ·  Pulp Fusion",
        P.root.rowSub(P.root.rows[3]));
  check("the cursor still lands on the first album, not on a heading", P.root.sel === 1,
        "sel=" + P.root.sel);

  // `enter` plays the starred track itself -- one command, that uri.
  P.root.sel = 3;
  P.enter();
  check("enter plays the starred track, not its album",
        JSON.stringify(P.mutations[0]) === JSON.stringify({ op: "addplay", args: { uri: "f/2.mp3" } }),
        JSON.stringify(P.mutations));
  check("... and says which track", P.flashes[P.flashes.length - 1] === "playing “Povo”",
        P.flashes[P.flashes.length - 1]);

  // `l` opens the album the track came from.
  const L = makePanel();
  L.root.setTab("start");
  L.root.rows = [{ type: "startTrack", title: "Povo", artist: "Freddie Hubbard",
                   album: "Pulp Fusion", albumartist: "Freddie Hubbard", file: "f/2.mp3" }];
  L.root.sel = 0;
  L.press("l");
  check("l opens the track's album",
        L.root.frameMode === "find" && L.root.frameAlbum === "Pulp Fusion",
        L.root.frameMode + "/" + L.root.frameAlbum);

  // `a` appends the track (its own uri), `f` takes the star off through the widget.
  const A = makePanel();
  A.root.rows = [{ type: "startTrack", title: "Povo", album: "Pulp Fusion", file: "f/2.mp3" }];
  A.root.sel = 0;
  A.press("a");
  check("a appends the one track",
        JSON.stringify(A.mutations[0]) === JSON.stringify({ op: "add", args: { uri: "f/2.mp3" } }),
        JSON.stringify(A.mutations));
  A.press("f");
  check("f hands the unstar to the widget",
        JSON.stringify(A.host.favToggles) === JSON.stringify([{ uri: "f/2.mp3", on: true }]),
        JSON.stringify(A.host.favToggles));

  // The heading is a door: the whole playlist, same order as the section.
  P.root.sel = 2;
  P.enter();
  check("the heading opens the playlist",
        P.root.frameMode === "startList" && P.root.frame.section === "favorites",
        P.root.frameMode + "/" + (P.root.frame && P.root.frame.section));
  check("... by asking the stars",
        P.queries[P.queries.length - 1].kind === "favorites",
        P.queries[P.queries.length - 1].kind);
  P.answer([{ file: "f/1.mp3", title: "Bananie", artist: "Jaga Jazzist", album: "One-Armed Bandit" },
            { file: "f/2.mp3", title: "Povo", artist: "Freddie Hubbard", album: "Pulp Fusion" }]);
  check("... still newest first behind the door",
        P.root.rows.map(function (r) { return r.title; }).join(",") === "Povo,Bananie",
        P.root.rows.map(function (r) { return r.title; }).join(","));
  check("... and the footer counts favorites, not albums",
        P.root.infoFor("startList", P.root.frame, P.root.rows) === "2 favorites",
        P.root.infoFor("startList", P.root.frame, P.root.rows));
  Math.random = realRandom;
}

// ---------------------------------------------------------------- case 24
// The start screen follows the settings tab (9): five switches and one row count.
// A section that is off is not drawn -- and, since it is switched off, it is not
// asked either (Random's `list album` and Genres' `list genre` are the two slow
// questions on a library this size). Every switch off is a setting, not an empty
// library: the screen says where the switch is instead of standing empty.
{
  group("case 24: the start screen follows the switches");
  const realRandom = Math.random;
  Math.random = function () { return 0 };

  const P = makePanel();
  P.host.startGenres = false;
  P.host.startRandom = false;
  P.root.setTab("start");
  check("a switched-off section is not asked",
        P.queries.map(function (q) { return q.kind; }).join(",") === "find,recent,find,favorites",
        P.queries.map(function (q) { return q.kind; }).join(","));
  P.answer([{ album: "New One", albumartist: "B", date: "2026", file: "b/1.mp3" }]);
  P.answer([{ album: "Last Played", albumartist: "D", file: "d/1.mp3" }]);
  P.answer([]);
  P.answer([{ file: "f/1.mp3", title: "Povo", artist: "F", album: "Pulp Fusion" }]);
  const titles = P.rowsTitles();
  check("... and draws no section for it",
        titles.join(" | ") === "New in the library · 1  › | New One | Recently played · 1  › | Last Played | Favorites · 1  › | Povo",
        titles.join(" | "));

  // Every switch off: nothing is asked, nothing is pending, and the screen says
  // where the switch is -- one line, not an empty panel.
  const A = makePanel();
  ["startNew", "startRecent", "startFavorites", "startRandom", "startGenres"]
    .forEach(function (key) { A.host[key] = false; });
  A.root.setTab("start");
  check("all off asks nothing at all", A.queries.length === 0,
        "queries=" + A.queries.length);
  check("... and says where the switch is",
        A.rowsTitles().join(" | ") === "every section is off — 9 opens the settings",
        A.rowsTitles().join(" | "));
  check("... and the line is not a row you can stand on",
        A.root.isSelectable(A.root.rows[0]) === false && !A.root.rows[0].door,
        "selectable=" + A.root.isSelectable(A.root.rows[0]));

  // The number: one row per section, and genres follow it down to one.
  const R = makePanel();
  R.host.startRows = 1;
  R.root.setTab("start");
  R.answer([{ album: "New One", albumartist: "B", date: "2026", file: "b/1.mp3" },
            { album: "Fresh Two", albumartist: "C", date: "2026", file: "c/1.mp3" }]);
  R.answer([{ album: "Last Played", albumartist: "D", file: "d/1.mp3" },
            { album: "Older Play", albumartist: "E", file: "e/1.mp3" }]);
  R.answer([]);
  R.answer([{ value: "Pick A" }, { value: "Pick B" }]);
  R.answer([{ value: "Ambient" }, { value: "Blues" }, { value: "Techno" }]);
  R.answer([{ file: "f/1.mp3", title: "Povo" }, { file: "f/2.mp3", title: "Bananie" }]);
  R.answer([105, 257, 12]);
  R.answer([{ album: "Pick A", albumartist: "F", date: "1999", file: "f/1.mp3" }]);
  const albums = R.root.rows.filter(function (r) { return r.type === "startAlbum"; });
  check("one row per section when the number is 1",
        albums.length === 3 && R.root.rows.filter(function (r) { return r.type === "startTrack"; }).length === 1,
        "albums=" + albums.length);
  check("... genres follow it down, not up",
        R.root.rows.filter(function (r) { return r.type === "startGenre"; }).length === 1,
        "genres=" + R.root.rows.filter(function (r) { return r.type === "startGenre"; }).length);
  check("... and genres never grow past two",
        (function () { R.host.startRows = 6; return R.root.startGenreRows === 2; })(),
        "startGenreRows=" + R.root.startGenreRows);
  R.host.startRows = 99;
  check("a number above the range is clamped", R.root.startRowCount === 6,
        "99 -> " + R.root.startRowCount);
  R.host.startRows = 0;
  check("... and below it", R.root.startRowCount === 1, "0 -> " + R.root.startRowCount);
  Math.random = realRandom;
}

// ---------------------------------------------------------------- case 25
// A search groups by its strongest hit, and a hit the bridge could not place is
// no hit at all. "abba" on this library: Black Sabbath (34, "S**abba**th") stood
// above ABBA (15, the name that was typed), because the bridge ranked the tag and
// not the place inside the value; six more artists came from MusicBrainz ids.
{
  group("case 25: a search groups by the strongest hit");
  const P = makePanel();
  const hits = [
    { file: "1.mp3", artist: "Black Sabbath", albumartist: "Black Sabbath",
      title: "Black Sabbath", album: "Black Sabbath", rank: 20, match: "title" },
    { file: "2.mp3", artist: "ABBA", title: "Dancing Queen", album: "Arrival",
      rank: 1, match: "artist" },
    { file: "3.mp3", artist: "Add N to (X)", title: "Barry 7", rank: 5, match: "" },
  ];
  const rows = P.root.groupHits(hits);
  const artists = rows.filter(function (r) { return r.type === "group" && r.kind === "artist"; })
    .map(function (r) { return r.value; });
  check("the name that was typed stands above the coincidence",
        artists[0] === "ABBA", artists.join(","));
  check("... and a row nobody can place makes no group",
        artists.indexOf("Add N to (X)") < 0, artists.join(","));
  check("the group count is still the hits behind it",
        rows.filter(function (r) { return r.type === "group"; })[0].count, 1);

  // A record stands in the album row, so it carries a cover: one of the album's
  // hits supplies the file, and the delegate asks the widget's art cache with it.
  // An artist row stands for several records and carries none.
  const albums = rows.filter(function (r) { return r.type === "group" && r.kind === "album"; });
  const sabbathAlbum = albums.filter(function (r) { return r.value === "Black Sabbath"; })[0];
  check("an album row carries the file its cover is looked up with",
        sabbathAlbum && sabbathAlbum.file === "1.mp3" && sabbathAlbum.album === "Black Sabbath",
        JSON.stringify(sabbathAlbum));
  check("... and the album artist the cache is keyed by",
        sabbathAlbum && sabbathAlbum.albumartist === "Black Sabbath",
        JSON.stringify(sabbathAlbum));
  const artistRow = rows.filter(function (r) { return r.type === "group" && r.kind === "artist"; })[0];
  check("an artist row carries no cover -- it is several records",
        !artistRow.file && !artistRow.album, JSON.stringify(artistRow));
}

// ---------------------------------------------------------------- case 26
// Why a row is in the results. A search matches every tag; the row prints title,
// artist, album. Naming the matched tag is what keeps a hit from looking like a
// mistake -- but only where the row cannot explain itself: a title hit is one
// section lower in the same list, and a hit inside a longer word is named by the
// word it sits in ("Black Sabbath" for "abba", which no tag column could show).
{
  group("case 26: a hit says why it is in the results");
  const P = makePanel();
  const sabbath = { file: "1.mp3", artist: "Black Sabbath", title: "The Wizard",
                    album: "Black Sabbath", match: "artist", pos: 2, rank: 21,
                    inword: "Sabbath" };
  const cabbage = { file: "2.mp3", artist: "Venetian Snares", title: "Cabbage",
                    album: "Hospitality", match: "title", pos: 2, rank: 20,
                    inword: "Cabbage" };
  const abba = { file: "3.mp3", artist: "ABBA", title: "Dancing Queen",
                 album: "Arrival", match: "artist", pos: 0, rank: 1, inword: "ABBA" };
  check("a hit inside a longer word says the word",
        P.root.matchNote(sabbath) === "inside “Sabbath”", P.root.matchNote(sabbath));
  check("... on a title the same way", P.root.matchNote(cabbage) === "inside “Cabbage”",
        P.root.matchNote(cabbage));
  check("an exact hit on a shown tag says nothing", P.root.matchNote(abba) === "",
        P.root.matchNote(abba));
  check("... and a track row shows it in its second line",
        P.root.rowSub(sabbath).indexOf("inside “Sabbath”") >= 0, P.root.rowSub(sabbath));

  // Group rows print one name, so a hit from another tag has to be named --
  // "Abbado" behind "Sergei Prokofiev" is the whole reason, and nothing else on
  // the row says it. A long value names the word instead of being cut off before
  // the part that matters.
  const prok = { artist: "Sergei Prokofiev", match: "albumartist", pos: 1, rank: 11,
                 inword: "Abbado",
                 albumartist: "Sergei Prokofiev, Evgeny Kissin, Berliner Philharmoniker & Claudio Abbado" };
  check("the group names the tag that put it there",
        P.root.groupNote(prok, "artist"),
        "Album artist contains “Abbado”");
  check("a short value is printed whole",
        P.root.groupNote({ match: "albumartist", pos: 0, inword: "ABBA",
                           albumartist: "ABBA" }, "artist"), "Album artist: ABBA");
  check("the group's own tag needs no line",
        P.root.groupNote({ match: "artist", pos: 0, artist: "ABBA" }, "artist") === "",
        P.root.groupNote({ match: "artist", pos: 0, artist: "ABBA" }, "artist"));
  check("a title hit explains itself a section lower",
        P.root.groupNote({ match: "title", pos: 0, title: "Southbound" }, "artist") === "",
        P.root.groupNote({ match: "title", pos: 0, title: "Southbound" }, "artist"));
  // A path hit: "a-ha" is found through the folder `Pop/a-ha/`, because the
  // artist tag spells it with a Unicode hyphen. The row names the folder.
  check("a path hit names the folder, not the path",
        P.root.matchNote({ file: "Pop/a-ha/10 - Take On Me.mp3", match: "file", pos: 1,
                           inword: "a-ha" }) === "Folder: a-ha",
        P.root.matchNote({ file: "Pop/a-ha/10 - Take On Me.mp3", match: "file", pos: 1,
                           inword: "a-ha" }));
  check("... and a group says it the same way",
        P.root.groupNote({ match: "file", pos: 1, inword: "a-ha",
                           file: "Pop/a-ha/x.mp3" }, "artist") === "Folder: a-ha",
        P.root.groupNote({ match: "file", pos: 1, inword: "a-ha",
                           file: "Pop/a-ha/x.mp3" }, "artist"));
  // ... once: the second row of the same folder repeats nothing (eighty rows from
  // one folder would otherwise say "Folder: a-ha" eighty times).
  const first = { file: "Pop/a-ha/01.mp3", title: "Take On Me", artist: "a‐ha",
                  album: "25", match: "file", pos: 1, inword: "a-ha" };
  const second = { file: "Pop/a-ha/02.mp3", title: "The Blue Sky", artist: "a‐ha",
                   album: "25", match: "file", pos: 1, inword: "a-ha" };
  check("the reason is said once, not on every row",
        P.root.rowSub(second, first).indexOf("Folder") < 0, P.root.rowSub(second, first));
  check("... but the first row of the run still says it",
        P.root.rowSub(first).indexOf("Folder: a-ha") >= 0, P.root.rowSub(first));
  check("... and a mid-word group hit names the word",
        P.root.groupNote({ match: "title", pos: 2, inword: "Sabbath" }, "artist"),
        "inside “Sabbath”");
}

// ---------------------------------------------------------------- case 27
// The settings rows are edited by the keyboard: -/+ on the row under the cursor
// goes through stepSetting(), which keeps a number inside its min/max, and hands
// an enum to stepEnum(), which wraps at the end of its list. Neither was driven
// by this suite, so neither the clamp nor the "at its limit" line was covered.
{
  group("case 27: a settings row clamps its number and wraps its list");
  const ROWS = [
    { type: "header", title: "In the player" },
    { type: "setting", kind: "int", key: "backdrop", title: "Backdrop",
      min: 0, max: 100, step: 10, value: 95 },
    { type: "setting", kind: "enum", key: "coverLook", title: "Cover look",
      value: "split",
      options: ["classic", "sharp", "hero", "anchor", "vinyl", "minimal", "split", "phosphor"] }
  ];
  const P = makePanel({ settingRows: ROWS });
  P.key(0, "9");
  check("the settings tab stands on its first editable row",
        P.root.frameMode === "settings" && P.root.sel === 1,
        P.root.frameMode + " sel=" + P.root.sel);

  // 95 + 10 is 105, and the row's max is 100: the value written is the max, not
  // the sum.
  P.press("+");
  check("a step past the max writes the max",
        P.settingWrites.length === 1 && P.settingWrites[0].key === "backdrop"
          && P.settingWrites[0].value === 100,
        JSON.stringify(P.settingWrites));

  // MODELLED: the widget stored the value and settingRows re-read it from the
  // host, the way the panel's binding re-evaluates -- the test's rows are static.
  ROWS[1].value = 100;
  P.settingWrites.length = 0;
  P.notes.length = 0;
  P.press("+");
  check("at the max, a further step writes nothing",
        P.settingWrites.length === 0, JSON.stringify(P.settingWrites));
  check("... and says the row is at its limit",
        P.notes.join(" | ") === "setting backdrop is at its limit",
        JSON.stringify(P.notes));

  // From the last option in the list -- which is where a new look gets added, so
  // the case is written against the list and not against one word.
  ROWS[2].value = ROWS[2].options[ROWS[2].options.length - 1];
  P.settingWrites.length = 0;
  P.root.sel = 2;
  P.press("+");
  check("an enum at its last option wraps to the first",
        P.settingWrites.length === 1 && P.settingWrites[0].key === "coverLook"
          && P.settingWrites[0].value === "classic",
        JSON.stringify(P.settingWrites));
}

// Enter on an album group in the results opens the album and leaves the field.
// The group row carries the file its cover is looked up with, and `rowIsSong`
// read that file as "this is a track": the field stayed open over the track
// list, the list had no cursor (the mark hides under an open field), and the
// next letter typed replaced the album with a new search.
{
  group("case 28: Enter on a search album group leaves the field");
  const HITS = [
    { type: "file", file: "abba/01.mp3", artist: "ABBA", album: "Arrival",
      title: "Dancing Queen", match: "artist", rank: 1 },
    { type: "file", file: "abba/02.mp3", artist: "ABBA", album: "Arrival",
      title: "Money, Money, Money", match: "artist", rank: 1 }
  ];
  const P = makePanel();
  P.key(0, "2");                                   // the search tab
  P.type("abba");
  P.fire("promptDebounce");
  P.answer(HITS);
  P.counts([2, 2]);                                // artist and album group
  const album = P.root.rows.filter(function (r) {
    return r.type === "group" && r.kind === "album";
  })[0];
  check("the album group carries a cover file", !!album && album.file === "abba/01.mp3",
        JSON.stringify(album));
  check("... but the file does not make it a song",
        P.root.rowIsSong(album) === false, JSON.stringify(P.root.rowIsSong(album)));

  P.root.sel = P.root.rows.indexOf(album);
  P.callsReset();
  P.enter();
  check("the field is closed", P.root.promptMode === "",
        JSON.stringify(P.root.promptMode));
  check("the frame shows the album's tracks",
        P.root.frameMode === "find" && P.root.frameAlbum === "Arrival",
        P.frames().join(" > "));
  P.press("x");
  check("a following key does not start a new search",
        P.root.promptText === "abba" && P.timers.promptDebounce.running === false
          && P.calls.filter(function (c) { return c.indexOf("applySearch(") === 0; }).length === 0,
        "text=" + JSON.stringify(P.root.promptText)
          + " timer=" + P.timers.promptDebounce.running + " calls=" + P.calls.join(", "));
}

// ---------------------------------------------------------------- case 28
// The songinfo answer belongs to the row that asked for it. Every other query
// carries a generation and drops an answer from a view the user has left; this
// one did not, so closing the overlay (or switching tab) while MPD was still
// answering made it reappear a moment later -- possibly with another track's
// tags, because the cursor had moved on.
{
  group("case 29: a stale songinfo answer cannot reopen the details");
  const P = makePanel();
  P.root.rows = [{ type: "file", file: "a/01.mp3", title: "One" }];
  P.root.sel = 0;
  P.root.showDetails();
  check("the details are asked for", P.queries.length === 1
        && P.queries[0].kind === "songinfo" && P.queries[0].channel === "detail",
        P.queries.map(function (q) { return q.kind; }).join(","));
  check("the overlay says it is loading", P.root.detailLoading === true,
        String(P.root.detailLoading));

  P.root.setTab("albums");                     // the user moves on
  P.answer([{ file: "a/01.mp3", title: "One", artist: "A" }]);
  check("the answer to the left view opens nothing", P.root.detailRow === null,
        JSON.stringify(P.root.detailRow));
  check("... and does not leave the overlay loading", P.root.detailLoading === false,
        String(P.root.detailLoading));

  // Control: an answer that still belongs to the open view does open it.
  const Q = makePanel();
  Q.root.rows = [{ type: "file", file: "b/02.mp3", title: "Two" }];
  Q.root.sel = 0;
  Q.root.showDetails();
  Q.answer([{ file: "b/02.mp3", title: "Two", artist: "B" }]);
  check("control: the row that is still on screen shows its tags",
        Q.root.detailRow !== null && Q.root.detailRow.title === "Two"
          && Q.root.detailLoading === false,
        JSON.stringify(Q.root.detailRow));
}

// ---------------------------------------------------------------- case 29
// `carrySel` belongs to the queue frame that is being re-read. It was cleared
// only when the next list arrived, so a tab switch during a queue reload left it
// set: the stale queue answer was dropped by the generation guard, and the
// albums answer then used the carry -- an index of 70 on a list of three -- and
// landed the cursor on the last album instead of the first.
{
  group("case 30: a queue reload's carry does not follow into another tab");
  function entry(n) {
    return { type: "file", file: "q/" + n + ".mp3", id: 100 + n, pos: n - 1,
             artist: "A", album: "X", title: "T" + n, time: "100" };
  }
  const QUEUE = [];
  for (let n = 1; n <= 80; n++) QUEUE.push(entry(n));
  const ALBUMS = [{ type: "value", value: "One" }, { type: "value", value: "Two" },
                  { type: "value", value: "Three" }];

  const P = makePanel();
  P.root.stack = [P.root.rootFrameFor("queue")];
  P.answer(QUEUE);
  P.root.sel = 70;
  P.root.loadFrame();                          // the queue is re-read under the cursor
  check("the reload keeps the cursor for the queue it belongs to",
        P.root.carrySel !== null && P.root.carrySel.index === 70,
        JSON.stringify(P.root.carrySel));

  P.key(0, "3");                               // the albums tab, mid-reload
  P.answer(QUEUE);                             // the old queue answer lands (stale)
  P.answer(ALBUMS);                            // and the albums answer
  check("the new frame selects its own first row", P.root.sel === 0,
        "sel=" + P.root.sel + " (" + P.root.rowTitle(P.root.rows[P.root.sel]) + ")");

  // The error branch ends a queue reload as well: nothing arrived to carry the
  // cursor into, so the wish must not lie in wait for the next frame.
  const E = makePanel();
  E.root.stack = [E.root.rootFrameFor("queue")];
  E.answer(QUEUE);
  E.root.sel = 5;
  E.root.loadFrame();
  E.answer([], "connection lost");
  check("a failed reload leaves no carry behind", E.root.carrySel === null,
        JSON.stringify(E.root.carrySel));
}

// ---------------------------------------------------------------- case 30
// The branch that says "no connection" clears the rows and stops -- without
// bumping the generation and without clearing `loading`. An answer that was
// still in flight then matched the guard in `answer()` and painted its rows into
// the view that had just said it had no connection.
{
  group("case 31: a late answer cannot paint a disconnected view");
  const ROWS = [{ type: "file", file: "q/1.mp3", title: "One" },
                { type: "file", file: "q/2.mp3", title: "Two" }];
  const P = makePanel();
  P.root.stack = [P.root.rootFrameFor("queue")];     // the queue load starts
  check("the load is on its way", P.root.loading === true && P.queries.length === 1,
        "loading=" + P.root.loading + " queries=" + P.queries.length);

  P.host.connected = false;
  P.root.loadFrame();                                 // the host is not up
  check("the view says there is no connection",
        P.root.infoText === "no connection to MPD", JSON.stringify(P.root.infoText));
  check("... and is not left loading", P.root.loading === false,
        String(P.root.loading));

  P.answer(ROWS);                                     // the old answer lands
  check("the stale answer paints nothing", P.root.rows.length === 0,
        "rows=" + P.root.rows.length);
  check("... and says so in the footer",
        P.root.infoText === "no connection to MPD", JSON.stringify(P.root.infoText));
}

// ---------------------------------------------------------------- case 31
// A track change restarts a reload timer unconditionally, so with the panel
// closed every track change cost a 2000-row queue query for a list nobody was
// looking at. The reload now waits until the queue frame is actually visible;
// the panel loads the queue once when it opens, which is the catch-up.
{
  group("case 32: a closed panel does not re-read the queue on every track change");
  const ROWS = [
    { type: "file", file: "q/1.mp3", id: 1, pos: 0, title: "One" },
    { type: "file", file: "q/2.mp3", id: 2, pos: 1, title: "Two" }
  ];
  const P = makePanel();
  P.root.stack = [P.root.rootFrameFor("queue")];
  P.answer(ROWS);
  const loaded = P.queries.length;
  check("the queue is on screen and loaded", P.root.frameMode === "queue"
        && P.root.rows.length === 2 && loaded === 1,
        "mode=" + P.root.frameMode + " rows=" + P.root.rows.length
          + " queries=" + loaded);

  P.root.queueLengthMoved();                 // a track change, panel closed
  P.fire("reloadTimer");                     // the 350 ms pass
  check("a track change behind a closed panel sends no queue query",
        P.queries.length === loaded, "queries=" + P.queries.length);
  check("... and arms no reload at all", P.timers.reloadTimer.running === false,
        String(P.timers.reloadTimer.running));

  P.root.hostWidget.opened = true;
  P.root.panelOpened();                      // the panel opens
  check("opening the panel loads the queue once",
        P.queries.length === loaded + 1
          && P.queries[P.queries.length - 1].kind === "queue",
        "queries=" + P.queries.length);
  P.answer(ROWS);
  const afterOpen = P.queries.length;

  P.root.queueLengthMoved();                 // now a track change is worth a read
  check("an open panel arms the reload", P.timers.reloadTimer.running === true,
        String(P.timers.reloadTimer.running));
  P.fire("reloadTimer");
  check("... and pays for exactly one queue read",
        P.queries.length === afterOpen + 1
          && P.queries[P.queries.length - 1].kind === "queue",
        "queries=" + P.queries.length);
}

// ---------------------------------------------------------------- case 32
// A delete in a saved playlist reloads the list, and every load landed the
// cursor on row one. The queue already carries its row across a reload; a
// playlist needs the same: the row that took the deleted one's place, or the
// new last row when the last one was deleted.
{
  group("case 33: deleting a track keeps the playlist cursor in place");
  function track(n) {
    return { type: "file", file: "p/" + n + ".mp3", title: "T" + n,
             artist: "A", album: "P" };
  }
  function playlist(count) {
    const out = [];
    for (let n = 0; n < count; n++) out.push(track(n));
    return out;
  }
  function openList() {
    const P = makePanel();
    P.root.stack = [{ mode: "plist", name: "Mix", title: "Mix" }];
    P.answer(playlist(6));
    return P;
  }

  const P = openList();
  P.root.sel = 2;
  P.root.removeRow();
  check("the delete names the row it stands on",
        P.mutations.length === 1 && P.mutations[0].op === "playlistdelete"
          && P.mutations[0].args.pos === 2 && P.mutations[0].args.name === "Mix",
        JSON.stringify(P.mutations));
  P.fire("reloadTimer");
  P.answer([track(0), track(1), track(3), track(4), track(5)]);   // T2 is gone
  check("the cursor stays on the index that slid into the gap",
        P.root.sel === 2 && P.root.rows[P.root.sel].title === "T3",
        "sel=" + P.root.sel + " row=" + P.root.rowTitle(P.root.rows[P.root.sel]));

  const Q = openList();
  Q.root.sel = 5;                              // the last row
  Q.root.removeRow();
  Q.fire("reloadTimer");
  Q.answer([track(0), track(1), track(2), track(3), track(4)]);
  check("deleting the last row lands on the new last row",
        Q.root.sel === 4 && Q.root.rows[Q.root.sel].title === "T4",
        "sel=" + Q.root.sel + " row=" + Q.root.rowTitle(Q.root.rows[Q.root.sel]));

  // Control: opening a different playlist is not a reload of the one on screen
  // and still starts at the top.
  const R = openList();
  R.root.sel = 4;
  R.root.stack = [{ mode: "plist", name: "Other", title: "Other" }];
  R.answer(playlist(6));
  check("control: another playlist opens on its first row", R.root.sel === 0,
        "sel=" + R.root.sel);
}

// ---------------------------------------------------------------- case 34
// The approved picture is at ~1.24x, so its pixels are ratios. These checks pin
// the ratios the QML actually carries: the expressions are read out of Panel.qml
// and Switch.qml and evaluated, never copied as numbers. A later edit that
// changes the rail, the footer tone, a section head or the switch size turns
// them red instead of quietly drifting away from the picture.
{
  group("case 34: the right rail, section heads and switch sizes");
  const style = { space: function (n) { return n; } };
  function rowAt(expr, width) {
    return evalExpr(expr, { Style: style, rowItem: { width: width },
                            root: makePanel().root });
  }

  // A missing binding is a failed check with a name, not a TypeError that kills
  // the run: this block is the only place that reads them, and an older
  // Panel.qml is exactly the state a reviewer wants to see go red.
  const OPTICAL = [
    ["Panel.qml lengthWidth", ROW_LENGTH_WIDTH],
    ["Panel.qml glyphGutter", ROW_GLYPH_GUTTER],
    ["Panel.qml sectionHeadOpacity", ROW_SECTION_HEAD_OPACITY],
    ["Panel.qml footerHint", FOOTER_HINT],
    ["Switch.qml trackWidth", SWITCH_TRACK_WIDTH],
    ["Switch.qml trackHeight", SWITCH_TRACK_HEIGHT]
  ];
  OPTICAL.forEach(function (pair) {
    check("the source carries `" + pair[0] + "`",
          pair[1] !== "", "not found -- the layout below cannot be checked");
  });

  if (OPTICAL.every(function (pair) { return pair[1] !== ""; })) {
  // Small rows hit the floor, wide rows the ceiling: both ends are clamps in the
  // expression, not values that only happen to round to one of them.
  check("length column: a narrow row gets the floor",
        rowAt(ROW_LENGTH_WIDTH, 100) === 40,
        String(rowAt(ROW_LENGTH_WIDTH, 100)));
  check("length column: a wide row gets the ceiling",
        rowAt(ROW_LENGTH_WIDTH, 2000) === 56,
        String(rowAt(ROW_LENGTH_WIDTH, 2000)));
  check("glyph gutter: a narrow row gets the floor",
        rowAt(ROW_GLYPH_GUTTER, 100) === 56,
        String(rowAt(ROW_GLYPH_GUTTER, 100)));
  check("glyph gutter: a wide row gets the ceiling",
        rowAt(ROW_GLYPH_GUTTER, 2000) === 76,
        String(rowAt(ROW_GLYPH_GUTTER, 2000)));

  const footer = evalExpr(FOOTER_HINT, {
    fg: { r: 1, g: 1, b: 1 },
    Qt: { rgba: function (r, g, b, a) { return { r: r, g: g, b: b, a: a }; } }
  });
  check("footer key hints sit at alpha 0.45", footer.a === 0.45, String(footer.a));

  check("section heads sit at alpha 0.62",
        evalExpr(ROW_SECTION_HEAD_OPACITY, { rowItem: { sectionHeader: true } }) === 0.62,
        String(evalExpr(ROW_SECTION_HEAD_OPACITY, { rowItem: { sectionHeader: true } })));

  const trackWidth = evalExpr(SWITCH_TRACK_WIDTH, { Style: style });
  const trackHeight = evalExpr(SWITCH_TRACK_HEIGHT, { Style: style });
  check("the switch track is Style.space(24) x Style.space(13)",
        trackWidth === 24 && trackHeight === 13,
        trackWidth + " x " + trackHeight);
  }
}

// ---------------------------------------------------------------- case 35
// A playlist can be called "3am mix". Digits are tab switches only while a field
// is empty and was not asked for with `/` -- the save and rename prompts ask for
// a *name*, so a leading digit has to land in the term there.
{
  group("case 35: a playlist named after a digit is typed, not swallowed");
  const P = makePanel();
  P.key(0, "1");                              // the queue tab
  P.press("s");                               // its save prompt
  check("the save prompt is up", P.root.promptMode === "save", P.root.promptMode);
  P.type("3am mix");
  check("the term carries the digit", P.root.promptText === "3am mix",
        JSON.stringify(P.root.promptText));
  check("... and no tab was switched underneath it", P.root.tab === "queue",
        P.root.tab);

  // The control: an empty search field that was *not* asked for with `/` still
  // treats the digit as a tab key -- that behaviour is deliberate and stays.
  const Q = makePanel();
  Q.key(0, "2");                              // the search tab, its field up
  const third = Q.root.tabForNumber("3");
  Q.press("3");
  check("an empty search field still lets a digit switch the tab",
        Q.root.tab === third && Q.root.promptMode === "",
        Q.root.tab + " (want " + third + ") / " + Q.root.promptMode);
}

// ---------------------------------------------------------------- case 36
// The radio field's own hint promises "↓/↑ goes to the list". The handler knew
// the search, category and filter prompts but not this one, so the key the hint
// advertises did nothing.
{
  group("case 36: the radio field hands ↓ over to the list, as its hint says");
  const P = makePanel();
  P.key(0, "8");                              // the radio tab
  P.root.openPrompt("radio", "", true, true);
  check("the hint line still promises ↓/↑ for this field",
        SRC.indexOf("↓/↑ goes to the list") >= 0, "the hint is gone from the source");
  P.key(P.Qt.Key_Down, "");
  check("↓ closes the field", P.root.promptMode === "", P.root.promptMode);
  check("... and leaves the cursor on a row of the list",
        P.root.sel === P.root.firstSelectable(0),
        "sel=" + P.root.sel + " first=" + P.root.firstSelectable(0));
}

// ---------------------------------------------------------------- case 37
// The phosphor look's light rule: the glow and the scanlines are the only part
// of that look that depends on the theme's brightness. They must be off on a
// bright surface and on every other look, and on for phosphor on a dark one --
// one function, so a screenshot of a light theme cannot disagree with this.
{
  group("case 37: phosphor's glow follows the surface, nothing else does");
  const P = makePanel();
  const DARK = { r: 0.07, g: 0.07, b: 0.07 };
  const LIGHT = { r: 0.97, g: 0.96, b: 0.94 };

  check("dark surface: light", P.root.isLightColor(DARK, "") === false, "");
  check("bright surface: light", P.root.isLightColor(LIGHT, "") === true, "");
  check("phosphor on a dark surface glows",
        P.root.glowWanted("phosphor", DARK, "") === true, "");
  check("phosphor on a bright surface does not glow",
        P.root.glowWanted("phosphor", LIGHT, "") === false, "");
  check("no other look glows, however dark the surface",
        ["classic", "sharp", "hero", "anchor", "vinyl", "minimal", "split"].every(function (look) {
          return P.root.glowWanted(look, DARK, "") === false;
        }), "");
  check("a missing background is not called bright",
        P.root.isLightColor(undefined, "") === false, "");

  // The look is wired in three places; a fourth that names looks must be added
  // with it. The component itself is looked up by id, so a band file without the
  // line in bandComponent() would leave the look showing classic.
  check("the panel knows the look's band component",
        SRC.indexOf('if (root.look === "phosphor") return bandPhosphor') > 0
          && SRC.indexOf("Component { id: bandPhosphor; BandPhosphor {} }") > 0,
        "bandComponent() or the Component id is missing");
  const manifest = fs.readFileSync(path.join(__dirname, "..", "manifest.json"), "utf8");
  check("the plugin's schema offers the look",
        /"phosphor"/.test(manifest), "coverLook has no phosphor option");
}

// ---------------------------------------------------------------- case 24
// The screen measures instead of assuming: the setting says how many rows a
// section may have, the list's height says how many sections fit. Five sections of
// three rows was 565 px in a 360 px list under the player band -- the last section
// cut in half at the fold.
{
  group("case 24: the start screen fits the list it has");
  const T = makePanel();
  T.root.startHeight = 360;                 // a panel with the player band up
  check("five sections in 360 px: four of two rows",
        JSON.stringify(T.root.startFitting(5)) === JSON.stringify({ per: 2, keep: 4 }),
        JSON.stringify(T.root.startFitting(5)));
  T.root.startHeight = 600;
  check("room for all five, three rows each",
        JSON.stringify(T.root.startFitting(5)) === JSON.stringify({ per: 3, keep: 5 }),
        JSON.stringify(T.root.startFitting(5)));
  T.root.startHeight = 200;
  check("a very short list keeps two sections, not five slivers",
        JSON.stringify(T.root.startFitting(5)) === JSON.stringify({ per: 2, keep: 2 }),
        JSON.stringify(T.root.startFitting(5)));
  T.root.startHeight = 360;
  T.host.startRows = 1;
  check("a setting of one row is compact, not dropped",
        JSON.stringify(T.root.startFitting(5)) === JSON.stringify({ per: 1, keep: 5 }),
        JSON.stringify(T.root.startFitting(5)));
  T.host.startRows = 3;
  T.root.startHeight = 0;
  check("before the first layout pass the band's height is assumed",
        JSON.stringify(T.root.startFitting(5)) === JSON.stringify({ per: 2, keep: 4 }),
        JSON.stringify(T.root.startFitting(5)));
}

// --------------------------------------------------------------- report
console.log("\nPanel.qml: " + PANEL + "  sha256:" + sha(SRC));
EXTRACTED.forEach(function (f) {
  if (f.text === "") return;
  console.log("  extracted " + f.from + "-" + f.to + "  sha256:" + sha(f.text)
    + "  " + f.text.split("(")[0].replace("function ", ""));
});
if (MISSING.length > 0)
  console.log("  not in this revision: " + MISSING.join(", "));
console.log("  onStackChanged handler: " + JSON.stringify(STACK_HANDLER));
console.log("  promptDebounce onTriggered: " + DEBOUNCE_HANDLER.text);
console.log("  row selected binding: " + JSON.stringify(ROW_SELECTED));
console.log("\n" + (checks - failures) + "/" + checks + " checks passed");
process.exit(failures === 0 ? 0 : 1);
