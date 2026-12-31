// Workbench: the browser side of AlterneraWeb.WorkbenchLive, the tabs
// above every signed-in page (docs/design/WORKBENCH_DESIGN.md). On the
// Workbench's root element, which is on the page only while the feature is
// on and a user is signed in.
//
// What it does:
//
//   * Opening from a link. A click on `a[data-workbench-open]` or
//     `button[data-workbench-open]` (value like `trace:<exchange id>`) is
//     caught on the document in the capture phase, before LiveView's own
//     click handling, and pushed to the Workbench as "open". Without a
//     mounted Workbench the listener lets the click through, and the
//     element does what it did before (`phx-click`, `href`).
//   * Opening from the server before the Workbench is up: a page that
//     calls `Workbench.open_or_queue/2` while the Workbench has not mounted
//     yet pushes "workbench:open"; it waits here until the hook mounts.
//   * The page's URL. After every live navigation or patch the hook tells
//     the Workbench where the page is ("page"), which is how it learns the
//     page's tenant (`?tenant_id=`), a URL it never sees itself.
//   * Moving the page behind. The Workbench is a LiveView of its own and
//     must not navigate itself (it would stop), so "workbench:navigate"
//     navigates here. A live link followed from inside the Workbench opens
//     a dialog of the page behind: the Workbench minimises ("minimise").
//   * Back and Forward between tabs and the page. Selecting a tab, or
//     opening one ("workbench:history" {from, to}), marks the current
//     history entry with what was on screen (the tab left, or no tab for
//     the page) and pushes an entry for the new tab, at the same URL and
//     with LiveView's own state copied, so LiveView sees no new location
//     and leaves the page alone. Back or Forward sends the entry's tab
//     ("history"): the Workbench selects it again, or minimises when the
//     entry has none (the page's, a navigation's too), so the page shows.
//     It opens and closes no tab. A tab closed since is stepped over: the
//     reply says so and the browser goes on the same way, which each
//     entry's step tells. Every change after ("workbench:persist") marks
//     the current entry again with what is on screen (`S.markShown`): a
//     Workbench minimised before a navigation away is minimised on Back.
//   * A reload. The server pushes its tabs' keys on every change
//     ("workbench:persist"); they are kept in sessionStorage under the
//     user's id and handed back on mount ("init"). "workbench:clear" drops
//     them (the account was disabled or signed out everywhere), and the
//     sign-in page drops them too: a session that ended takes its tabs.
//     A load that came for a URL of its own (a link, an address typed)
//     hands them back minimised, so that page shows (`S.forLoad`).
//   * Panes. Split, the server draws each pane's tab strip
//     (`[data-workbench-strip]`) and its selected tab, up to four panes in
//     nested splits. A tab is dragged (HTML drag and drop) within its strip
//     to reorder it, or onto another pane (its strip or its body) to move
//     it there: the drop is pushed as "move_tab" {key, pane, index}. A
//     pointer press in a pane that does not have the focus gives it the
//     focus ("focus_pane"), so a new tab, Close and Escape act there. Each
//     split's divider is its WorkbenchSplit hook's (below).
//   * The frame's corner. A lone tab's frame is centred; from the second
//     tab on the server renders it pinned (`data-pinned` here, `pin` on the
//     modal) until the Workbench is empty. The hook keeps the top the frame
//     had, centred, just before the render that pinned it (`beforeUpdate`)
//     on <html> (`--alternera-modal-pin-top`), where app.css moves the panel from
//     `sm` up and no render of this view can drop it, and in sessionStorage
//     so a reload puts the frame back there. Pinned with no top known (a
//     reload without one), the frame stays where its first render centred
//     it.
//
//   * No Workbench. While the user has chosen none (`data-none` on
//     `#workbench-state`), a link's click is the link's: LiveView goes to
//     the item's page. A button without an address still asks the server,
//     which answers with a "workbench:navigate". <html> is marked
//     (`data-workbench-none`) for what only a Workbench has use for. The
//     choice is this browser tab's (sessionStorage); the user's last one is
//     in localStorage too, where a new browser tab finds it.
//
// Storage can be missing or throw (a private window); the Workbench then
// lasts until the next reload, and everything else still works.

import { heldBack } from "./leave_guard";
import * as S from "./workbench_state";
import { PIN_MEDIA, htmlPin, normalizeTop, resolveTop } from "./modal_pin_state";

// The mounted hook (one per page at most), and what waited for it.
let active = null;
const queued = [];

// Whether the Workbench takes this click: a link it opens as a tab stays on
// the page, so nothing asks before leaving it (`UnsavedGuard`).
export function takesClick(e) {
  return Boolean(opens() && S.plainClick(e) && S.itemToOpen(e.target) && !leavesToPage(e.target));
}

function opens() {
  return Boolean(active && active.ready);
}

// No Workbench is chosen and the item's link has its page's address.
function leavesToPage(target) {
  const link = document.documentElement.dataset.workbenchNone && target.closest("[data-workbench-open]");
  return Boolean(link && link.matches("a[href]"));
}

function pushOpen(item) {
  if (active && active.ready) {
    active.pushEvent("open", { item });
  } else {
    queued.push(item);
  }
}

document.addEventListener(
  "click",
  (e) => {
    if (!takesClick(e)) return;
    const item = S.itemToOpen(e.target);
    // The click goes no further, so a menu the link is in hears of the pick
    // from this instead (ActionsDropdown).
    e.target.dispatchEvent(new CustomEvent("workbench:taken", { bubbles: true }));
    e.preventDefault();
    e.stopImmediatePropagation();
    // An item page's Open in Workbench, with none chosen: which one?
    const own = e.target.closest("[data-workbench-choose]");
    const stays = own && own.hasAttribute("data-workbench-stay");
    if (own && !stays && !mayLeaveText()) return;
    const params = own ? { item, behind: stays ? null : behind() } : { item };
    if (own && document.documentElement.dataset.workbenchNone) toggleSwitcher(own, params);
    else active.pushEvent("open", params);
  },
  true,
);

// The page a link or the server left for this one; none after Back or Forward.
// Nor after `workbench:behind`, which leaves the page of an item now a tab.
let cameFrom = null;
let leaving = null;
let movingBehind = false;

window.addEventListener("phx:page-loading-start", ({ detail }) => {
  if (detail && detail.kind === "redirect") leaving = window.location.href;
});

window.addEventListener("phx:navigate", ({ detail }) => {
  if (!detail || detail.patch) return;
  cameFrom = detail.pop || movingBehind ? null : leaving;
  movingBehind = false;
});

// The page goes elsewhere once its item is a tab, which opens from the draft.
// Text of the page's that does not read is in no draft (`YamlTextEditor`), so
// it asks as leaving by a link does, before anything opens.
function mayLeaveText() {
  const text = [...document.querySelectorAll("[data-unsaved-text]")].find(
    (el) => !active.el.contains(el),
  );
  return !text || window.confirm(text.dataset.message);
}

function behind() {
  const list = document.querySelector("#sidebar-back, #sidebar-menu-back");
  return S.pageBehind(
    window.location.href,
    cameFrom,
    list && list.getAttribute("href"),
    active.el.dataset.ownTenant,
  );
}

// The panel opens under the button, kept inside the window (its width is
// 20rem, w-80, with a 1rem gutter). `item` is what the Workbench picked in it
// opens, `behind` where the page then goes.
function toggleSwitcher(button, params = {}) {
  const rect = button.getBoundingClientRect();
  const width = Math.min(320, window.innerWidth - 32);
  const left = Math.max(16, Math.min(rect.left, window.innerWidth - width - 16));
  // Above it, when the button is in the window's lower half (the sidebar's
  // foot), where there is no room under it.
  const edge =
    rect.top > window.innerHeight / 2
      ? { bottom: Math.round(window.innerHeight - rect.top + 6) }
      : { top: Math.round(rect.bottom + 6) };
  active.pushEvent("toggle_switcher", { left: Math.round(left), ...edge, ...params });
}

// The Workbench switcher's buttons (`data-workbench-switcher`: the sidebar's
// Workbench button and the name button in the Workbench's top bar) open
// and close it. Caught here, before LiveView, so the click is not also a
// click away from the switcher (its `phx-click-away`), which would close
// it again at once.
document.addEventListener(
  "click",
  (e) => {
    if (!active || !active.ready || !S.plainClick(e)) return;
    const button = e.target instanceof Element && e.target.closest("[data-workbench-switcher]");
    if (!button) return;
    e.preventDefault();
    e.stopImmediatePropagation();
    toggleSwitcher(button);
    // Stopped above, so the phone's drawer does not see its row pressed.
    if (button.closest("#app-sidebar")) window.dispatchEvent(new Event("sidebar:close"));
  },
  true,
);

// The header's Workbench button shows what `#workbench-state` says: the
// active Workbench's name and its tab count, in the button's
// `phx-update="ignore"` label. The header belongs to the page's LiveView,
// so this runs again after each page change, which draws the header anew.
function syncHeader(hookEl) {
  const state = hookEl && hookEl.querySelector("#workbench-state");
  const button = document.getElementById("workbench-switcher-toggle");
  if (!state) return;
  const count = Number(state.dataset.count || 0);
  const name = state.dataset.name || "Workbench";
  if (state.dataset.none === "true") document.documentElement.dataset.workbenchNone = "true";
  else delete document.documentElement.dataset.workbenchNone;
  if (!button) return;
  const nameEl = button.querySelector("[data-workbench-name]");
  const countEl = button.querySelector("[data-workbench-count]");
  if (nameEl) nameEl.textContent = count > 0 ? `${name} ·` : name;
  if (countEl) countEl.textContent = count > 0 ? String(count) : "";
}

window.addEventListener("phx:page-loading-stop", () => {
  if (active) syncHeader(active.el);
});

window.addEventListener("phx:workbench:open", (e) => {
  const item = e.detail && e.detail.item;
  if (item) pushOpen(item);
});

// The step of the history entry on screen, when the Workbench made it.
let historyStep = S.historyStep(window.history.state);

window.addEventListener("popstate", (e) => {
  const reached = S.historyStep(e.state);
  const direction = S.historyDirection(historyStep, reached);
  historyStep = reached;
  const key = S.historyKey(e.state);
  if (!active || !active.ready) return;
  active.pushEvent("history", { key }, (reply) => {
    if (reply && reply.closed && direction === "back") window.history.back();
    else if (reply && reply.closed && direction === "forward") window.history.forward();
  });
});

window.addEventListener("phx:navigate", () => {
  if (active && active.ready) active.pushEvent("page", { url: window.location.href });
});

// A tab wrote a parameter into the address itself (a flow's layout,
// FlowCanvas): the Workbench reads the page's address again, so the next
// tab opens with it.
window.addEventListener("workbench:address", () => {
  if (active && active.ready) active.pushEvent("page", { url: window.location.href });
});

// Keeps the current history entry's tab in step with the screen, so Back
// into it later shows what was there when the user left: a Workbench
// minimised on a page, then a navigation away, comes back minimised.
function markEntry(payload) {
  const shown = S.shownKey(payload);
  if (S.historyKey(window.history.state) === shown) return;
  try {
    window.history.replaceState(S.markShown(window.history.state, shown), "", window.location.href);
  } catch (_e) {
    // No history entry to mark; Back then does what the entry says.
  }
}

function readStored(userId) {
  try {
    return S.fromStored(window.sessionStorage.getItem(S.STORAGE_KEY), userId);
  } catch (_e) {
    return null;
  }
}

function readNone(userId) {
  try {
    return S.noneChosen(
      window.sessionStorage.getItem(S.STORAGE_KEY),
      window.localStorage.getItem(S.CHOICE_STORAGE_KEY),
      userId,
    );
  } catch (_e) {
    return false;
  }
}

function writeChoice(userId, payload) {
  try {
    window.localStorage.setItem(
      S.CHOICE_STORAGE_KEY,
      JSON.stringify(S.lastChoice(userId, payload)),
    );
  } catch (_e) {
    // This browser tab's only.
  }
}

// How this document was loaded, once: a Workbench mounted again later in the
// same document (a live navigation across sessions) restores as it was.
let loadHandled = false;

function storedOnLoad(userId) {
  const stored = readStored(userId);
  if (loadHandled) return stored;
  loadHandled = true;
  const [entry] = performance.getEntriesByType("navigation");
  return S.forLoad(stored, entry && entry.type);
}

function writeStored(userId, payload) {
  try {
    window.sessionStorage.setItem(
      S.STORAGE_KEY,
      JSON.stringify(S.toStored(userId, payload)),
    );
  } catch (_e) {
    // Kept until the next reload only.
  }
}

function clearStored() {
  try {
    window.sessionStorage.removeItem(S.STORAGE_KEY);
  } catch (_e) {
    // Nothing to clear.
  }
}

function readPin(userId) {
  try {
    return S.pinFromStored(window.sessionStorage.getItem(S.PIN_STORAGE_KEY), userId);
  } catch (_e) {
    return null;
  }
}

function writePin(userId, top) {
  try {
    if (top === null) window.sessionStorage.removeItem(S.PIN_STORAGE_KEY);
    else window.sessionStorage.setItem(S.PIN_STORAGE_KEY, JSON.stringify(S.pinToStored(userId, top)));
  } catch (_e) {
    // Kept until the next reload only.
  }
}

const PIN_PROPERTY = "--alternera-modal-pin-top";

function setHtmlPin(top) {
  const html = document.documentElement;
  const pin = htmlPin(top);
  if (pin) {
    html.style.setProperty(PIN_PROPERTY, pin.property);
    html.dataset.modalPinTop = pin.attr;
  } else {
    html.style.removeProperty(PIN_PROPERTY);
    delete html.dataset.modalPinTop;
  }
}

// What the user does to scroll an area: any of these during a restore
// stops it (`restoreScrolls`).
const USER_MOVES = ["wheel", "touchstart", "keydown", "pointerdown"];

// The key of every open tab, from the tab strips (one per pane).
function openKeys(root) {
  return [...root.querySelectorAll("[data-workbench-tab]")].map((tab) => tab.dataset.workbenchTab);
}

// The tabs drawn, each with the area that scrolls it: the root element of
// each pane's item component (`data-workbench-item`), a child of the
// frame's body, or of its pane's body when split.
function drawnItems(root) {
  return [...root.querySelectorAll("[data-workbench-item]")].filter(
    (item) => item.parentElement && isContainer(item.parentElement),
  );
}

function isContainer(el) {
  return el.id === "workbench-modal-body" || el.hasAttribute("data-workbench-scroll");
}

// The MIME type a dragged tab carries its key under.
const TAB_TYPE = "application/x-workbench-tab";

// The top of the Workbench's panel when it is on the page, from `sm` up
// (below it the frame is a bottom sheet and is never pinned).
function panelTop() {
  const panel = document.getElementById("workbench-modal-panel");
  if (!panel || !window.matchMedia(PIN_MEDIA).matches) return null;
  return normalizeTop(panel.offsetTop);
}

// Every sign-out, and every expired session, ends on the sign-in page,
// which has no Workbench: the tabs of the session that ended go with it,
// so signing in again in this tab starts with none.
if (window.location.pathname === "/sign-in") {
  clearStored();
  writePin(null, null);
}

const Workbench = {
  mounted() {
    this.userId = this.el.dataset.userId;
    active = this;
    // Kept for the tabs `init` brings back. A fresh Workbench is never
    // pinned, so nothing is applied before the server has answered.
    this.pinTop = readPin(this.userId);

    // Only what the user chose: No Workbench also ends when tabs come back
    // with their tenant.
    this.handleEvent("workbench:choice", (payload) => writeChoice(this.userId, payload));
    this.handleEvent("workbench:persist", (payload) => {
      this.none = Boolean(payload.none);
      this.shown = payload;
      writeStored(this.userId, payload);
      markEntry(payload);
    });
    this.handleEvent("workbench:clear", () => {
      clearStored();
      writePin(null, null);
    });
    this.handleEvent("workbench:history", ({ from, to }) => {
      try {
        const step = Date.now();
        const [current, next] = S.historyEntries(window.history.state, from, to, step);
        window.history.replaceState(current, "", window.location.href);
        window.history.pushState(next, "", window.location.href);
        historyStep = step + 1;
      } catch (_e) {
        // No history entry; the tab switch itself stands.
      }
    });
    this.handleEvent("workbench:navigate", ({ href }) => {
      if (href && !heldBack(href)) this.js().navigate(href);
    });
    // The page whose item is a tab now goes back to its list, in its own
    // history entry, which then has the tab on screen.
    this.handleEvent("workbench:behind", ({ href }) => {
      if (heldBack(href)) return;
      window.addEventListener("phx:navigate", () => this.shown && markEntry(this.shown), {
        once: true,
      });
      movingBehind = true;
      this.js().navigate(href, { replace: true });
    });
    // The tab a link just opened or brought forward pulses once. A JS
    // transition, so a patch while it runs keeps the class.
    this.handleEvent("workbench:opened", ({ key }) => {
      const tab = this.el.querySelector(`[data-workbench-tab="${CSS.escape(key)}"]`);
      if (tab) this.js().transition(tab, "workbench-tab-opened", { time: 900 });
    });

    // A live link inside the Workbench moves the page behind, where the
    // dialog it opens is drawn: minimise so that dialog shows.
    this.onLinkClick = (e) => {
      if (S.plainClick(e) && S.followsLiveLink(e.target)) this.pushEvent("minimise", {});
    };
    this.el.addEventListener("click", this.onLinkClick);
    // A live link outside the frame, followed while it covers the page:
    // the header's, which the command palette and the G shortcuts click
    // (the header itself is under the frame), or a Docs entry of the
    // palette. Following a link shows that page, so the Workbench
    // minimises, as it does for a link inside it.
    this.onOutsideLinkClick = (e) => {
      if (this.el.contains(e.target)) return;
      if (this.el.querySelector("#workbench-state")?.dataset.state !== "open") return;
      if (S.plainClick(e) && S.followsLiveLink(e.target)) this.pushEvent("minimise", {});
    };
    document.addEventListener("click", this.onOutsideLinkClick);

    // A press in a pane without the focus gives it the focus.
    this.onPanePress = (e) => {
      const pane = e.target instanceof Element && e.target.closest("[data-workbench-pane]");
      if (pane && pane.dataset.focused !== "true" && this.el.contains(pane)) {
        this.pushEvent("focus_pane", { pane: Number(pane.dataset.workbenchPane) });
      }
    };
    this.el.addEventListener("pointerdown", this.onPanePress, true);

    // Dragging a tab within its strip or onto another pane.
    this.dragHandlers = {
      dragstart: (e) => this.onDragStart(e),
      dragover: (e) => this.onDragOver(e),
      dragleave: (e) => this.onDragLeave(e),
      drop: (e) => this.onDrop(e),
      dragend: () => this.endDrag(),
    };
    for (const [type, handler] of Object.entries(this.dragHandlers)) {
      this.el.addEventListener(type, handler);
    }

    // Each tab's scroll areas, for when it is drawn again (`restoreScrolls`).
    this.scrolls = {};
    this.restoringUntil = 0;
    this.onScrollBound = (e) => this.onScroll(e);
    this.el.addEventListener("scroll", this.onScrollBound, true);
    this.onUserMove = () => {
      this.userMoved = true;
    };
    for (const type of USER_MOVES) this.el.addEventListener(type, this.onUserMove, true);

    // The header's Workbench button shows from now on (app.css).
    document.documentElement.dataset.workbenchReady = "true";
    syncHeader(this.el);

    this.none = readNone(this.userId);
    this.pushEvent("init", {
      url: window.location.href,
      none: this.none,
      stored: storedOnLoad(this.userId),
    });
    // Events on one channel arrive in order, so what waited goes after init.
    this.ready = true;
    queued.splice(0).forEach((item) => this.pushEvent("open", { item }));
  },

  // A reconnect mounts the Workbench process again, empty: hand it the
  // stored tabs once more.
  reconnected() {
    this.pushEvent("init", {
      url: window.location.href,
      none: this.none,
      stored: readStored(this.userId),
    });
    this.ready = true;
  },

  disconnected() {
    this.ready = false;
  },

  // Where the frame is before a render that may pin it: centred, while it
  // is not pinned yet.
  beforeUpdate() {
    this.topBefore = this.el.dataset.pinned === "true" ? null : panelTop();
  },

  updated() {
    this.applyPin(this.topBefore);
    this.topBefore = null;
    this.restoreScrolls();
    syncHeader(this.el);
  },

  // A scroll inside the frame, of the area that scrolls a tab (the frame's
  // body, or a pane's) or an area inside the tab: kept for that tab, unless
  // it is the restore's own (`restoringUntil`).
  onScroll(e) {
    if (Date.now() < this.restoringUntil && !this.userMoved) return;
    const el = e.target;
    if (!(el instanceof Element) || !this.el.contains(el)) return;

    let item;
    let path;
    if (isContainer(el)) {
      item = [...el.children].find((child) => child.hasAttribute("data-workbench-item"));
      path = S.CONTAINER_PATH;
    } else {
      item = el.closest("[data-workbench-item]");
      path = item ? S.scrollPath(item, el) : null;
    }
    if (!item || path === null) return;
    const key = item.dataset.workbenchItem;
    this.scrolls = S.rememberScroll(this.scrolls, key, path, el.scrollTop, el.scrollLeft);
  },

  // A tab drawn anew in any pane (another one selected, moved to another
  // pane, or the panel back after a minimise) opens where it was
  // left: its areas are scrolled back, once the patch has landed and again
  // a moment later, for content that grows after it (an editor's preview,
  // a code editor). Closed tabs are forgotten.
  restoreScrolls() {
    // A tab is drawn anew when its element or the area scrolling it is not
    // the one of the last render: a patch can keep the element and move it
    // to another pane's body, or into the frame's on a merge.
    const before = this.drawnEls || new Map();
    const now = new Map(
      drawnItems(this.el).map((item) => [
        item.dataset.workbenchItem,
        { item, container: item.parentElement },
      ]),
    );
    this.drawnEls = now;
    // Minimised, no tab is drawn but all are open: they are told apart from
    // closed ones when the panel is back.
    if (this.el.querySelector("#workbench-state")?.dataset.state !== "minimised") {
      this.scrolls = S.forgetClosed(this.scrolls, openKeys(this.el));
    }

    const anew = [...now]
      .filter(([key, { item, container }]) => {
        const last = before.get(key);
        const moved = !last || last.item !== item || last.container !== container;
        return moved && Object.keys(this.scrolls[key] || {}).length > 0;
      })
      .map(([key, { item }]) => [key, item]);
    if (anew.length === 0) return;

    // The user's own wheel, touch, key or pointer stops the passes still to
    // come, so a scroll right after the switch is not snapped back, and is
    // recorded as any other.
    this.userMoved = false;

    const apply = () => {
      if (this.userMoved) return;
      for (const [key, item] of anew) {
        const drawn = this.drawnEls.get(key);
        if (!item.isConnected || !drawn || drawn.item !== item) continue;
        const container = item.parentElement;
        for (const [path, { top, left }] of Object.entries(this.scrolls[key] || {})) {
          const el = path === S.CONTAINER_PATH ? container : S.followPath(item, path);
          if (el) {
            el.scrollTop = top;
            el.scrollLeft = left;
          }
        }
      }
    };

    this.restoringUntil = Date.now() + 600;
    apply();
    requestAnimationFrame(apply);
    setTimeout(apply, 250);
    setTimeout(apply, 550);
  },

  // ---- Dragging a tab ------------------------------------------------------

  onDragStart(e) {
    const tab = e.target instanceof Element && e.target.closest("[data-workbench-tab]");
    if (!tab || !e.dataTransfer) return;
    this.dragged = tab;
    e.dataTransfer.effectAllowed = "move";
    e.dataTransfer.setData(TAB_TYPE, tab.dataset.workbenchTab);
    e.dataTransfer.setData("text/plain", tab.dataset.workbenchTab);
    tab.dataset.dragging = "true";
  },

  // Where a drop over `target` would go: the pane, and the strip whose tabs
  // give the index (a pane's body drops at the end of its strip).
  dropTarget(target) {
    if (!this.dragged || !(target instanceof Element)) return null;
    const strip = target.closest("[data-workbench-strip]");
    const pane = target.closest("[data-workbench-pane]");
    if (strip) return { strip, pane: Number(strip.dataset.workbenchStrip), atEnd: false };
    if (pane) {
      const paneStrip = pane.querySelector("[data-workbench-strip]");
      return paneStrip && { strip: paneStrip, pane: Number(pane.dataset.workbenchPane), atEnd: true };
    }
    return null;
  },

  onDragOver(e) {
    const target = this.dropTarget(e.target);
    if (!target) return;
    e.preventDefault();
    if (e.dataTransfer) e.dataTransfer.dropEffect = "move";
    if (this.dropStrip !== target.strip) {
      this.clearDropMark();
      this.dropStrip = target.strip;
      target.strip.dataset.dropTarget = "true";
    }
  },

  onDragLeave(e) {
    if (this.dropStrip && e.target === this.dropStrip && !this.dropStrip.contains(e.relatedTarget)) {
      this.clearDropMark();
    }
  },

  onDrop(e) {
    const target = this.dropTarget(e.target);
    const dragged = this.dragged;
    if (!target || !dragged) return;
    e.preventDefault();

    const others = [...target.strip.querySelectorAll("[data-workbench-tab]")].filter(
      (tab) => tab !== dragged,
    );
    const index = target.atEnd
      ? others.length
      : S.dropIndex(
          others.map((tab) => tab.getBoundingClientRect()),
          { x: e.clientX, y: e.clientY },
        );

    this.endDrag();
    this.pushEvent("move_tab", { key: dragged.dataset.workbenchTab, pane: target.pane, index });
  },

  endDrag() {
    if (this.dragged) delete this.dragged.dataset.dragging;
    this.dragged = null;
    this.clearDropMark();
  },

  clearDropMark() {
    if (this.dropStrip) delete this.dropStrip.dataset.dropTarget;
    this.dropStrip = null;
  },

  destroyed() {
    delete document.documentElement.dataset.workbenchReady;
    delete document.documentElement.dataset.workbenchNone;
    this.el.removeEventListener("pointerdown", this.onPanePress, true);
    for (const [type, handler] of Object.entries(this.dragHandlers)) {
      this.el.removeEventListener(type, handler);
    }
    this.el.removeEventListener("scroll", this.onScrollBound, true);
    for (const type of USER_MOVES) this.el.removeEventListener(type, this.onUserMove, true);
    this.el.removeEventListener("click", this.onLinkClick);
    document.removeEventListener("click", this.onOutsideLinkClick);
    if (active === this) active = null;
    setHtmlPin(null);
  },

  // The pinned top, from the one kept, else where the frame was before this
  // render, else where it is now; none once the server unpins (the
  // Workbench emptied). Minimised, a pinned Workbench keeps the one it has
  // and measures none.
  applyPin(before) {
    const pinned = this.el.dataset.pinned === "true";
    // A reconnect renders the remounted, empty Workbench before `init`
    // brings its tabs back: that is no unpinning.
    if (!pinned && !this.ready) return;
    const atTop = this.el.dataset.pinAtTop === "true";
    const top = resolveTop(pinned, this.pinTop, before, pinned ? panelTop() : null, atTop);
    if (top !== this.pinTop) writePin(this.userId, top);
    this.pinTop = top;
    setHtmlPin(top);
  },
};

// WorkbenchSplit: one split of the Workbench's panes and the divider
// between its two children (`[data-workbench-split]`, one hook per split;
// splits nest, up to four panes). The split's ratio, its first child's
// share, is the server's (`Tabs.resize/3`): rendered as `--alternera-wb-ratio` on
// the element, which the first child's wrapper reads, and as `data-ratio`.
// Dragging the divider (the element's own `[data-workbench-divider]`, not
// a nested split's) moves it here at once and, when let go, pushes
// "resize_split" {path, ratio}, the path being the split's children from
// the root (`data-workbench-split`); the tree keeps it, and so does the
// reload copy. Arrow keys move it by a step, Home/End and a double-click
// put it back at half and half, each pushed at once. A patch before the
// server has the new ratio puts its old one back on the element, so the
// one kept here is set again after each (`updated`) until it answers.
const RATIO_STEP = 0.05;

export const WorkbenchSplit = {
  mounted() {
    this.dragRatio = null;
    this.apply();

    this.onPointerDown = (e) => {
      const divider = this.divider();
      if (!divider || e.target !== divider || e.button !== 0) return;
      e.preventDefault();
      divider.setPointerCapture(e.pointerId);
      this.dragging = true;
    };
    this.onPointerMove = (e) => {
      if (!this.dragging) return;
      const rect = this.el.getBoundingClientRect();
      this.dragRatio = S.ratioAt(rect, { x: e.clientX, y: e.clientY }, this.el.dataset.split);
      this.apply();
    };
    this.onPointerUp = (e) => {
      if (!this.dragging) return;
      this.dragging = false;
      const divider = this.divider();
      if (divider && divider.hasPointerCapture(e.pointerId)) divider.releasePointerCapture(e.pointerId);
      if (this.dragRatio !== null) this.push(this.dragRatio);
    };
    this.onDoubleClick = (e) => {
      if (e.target === this.divider()) this.set(S.DEFAULT_RATIO);
    };
    this.onKeyDown = (e) => {
      if (e.target !== this.divider()) return;
      const back = this.el.dataset.split === "down" ? "ArrowUp" : "ArrowLeft";
      const forth = this.el.dataset.split === "down" ? "ArrowDown" : "ArrowRight";
      if (e.key === back) this.set(this.current() - RATIO_STEP);
      else if (e.key === forth) this.set(this.current() + RATIO_STEP);
      else if (e.key === "Home" || e.key === "End") this.set(S.DEFAULT_RATIO);
      else return;
      e.preventDefault();
    };

    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("pointermove", this.onPointerMove);
    this.el.addEventListener("pointerup", this.onPointerUp);
    this.el.addEventListener("pointercancel", this.onPointerUp);
    this.el.addEventListener("dblclick", this.onDoubleClick);
    this.el.addEventListener("keydown", this.onKeyDown);
  },

  updated() {
    this.apply();
  },

  destroyed() {
    this.el.removeEventListener("pointerdown", this.onPointerDown);
    this.el.removeEventListener("pointermove", this.onPointerMove);
    this.el.removeEventListener("pointerup", this.onPointerUp);
    this.el.removeEventListener("pointercancel", this.onPointerUp);
    this.el.removeEventListener("dblclick", this.onDoubleClick);
    this.el.removeEventListener("keydown", this.onKeyDown);
  },

  divider() {
    return this.el.querySelector(":scope > [data-workbench-divider]");
  },

  serverRatio() {
    return S.normalizeRatio(Number(this.el.dataset.ratio)) ?? S.DEFAULT_RATIO;
  },

  current() {
    return this.dragRatio ?? this.serverRatio();
  },

  // A ratio set at once (a key, a double-click): shown and pushed.
  set(value) {
    this.dragRatio = S.normalizeRatio(value);
    this.apply();
    this.push(this.dragRatio);
  },

  // Once the server has answered, its render carries the ratio pushed, and
  // the one kept here gives way to it (unless a new drag has begun).
  push(value) {
    const path = this.el.dataset.workbenchSplit || "";
    this.pushEvent("resize_split", { path, ratio: value }, () => {
      if (this.dragging) return;
      this.dragRatio = null;
      this.apply();
    });
  },

  apply() {
    const value = this.current();
    this.el.style.setProperty("--alternera-wb-ratio", String(value));
    const divider = this.divider();
    if (divider) divider.setAttribute("aria-valuenow", String(Math.round(value * 100)));
  },
};

export default Workbench;
