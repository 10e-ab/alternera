// Workbench: the browser side of ReactiveProxyWeb.WorkbenchLive, the tabs
// above every signed-in page (a spike, docs/WORKBENCH_DESIGN.md). On the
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
//   * A reload. The server pushes its tabs' keys on every change
//     ("workbench:persist"); they are kept in sessionStorage under the
//     user's id and handed back on mount ("init"). "workbench:clear" drops
//     them (the account was disabled or signed out everywhere), and the
//     sign-in page drops them too: a session that ended takes its tabs.
//   * The frame's corner. A lone tab's frame is centred; from the second
//     tab on the server renders it pinned (`data-pinned` here, `pin` on the
//     modal) until the Workbench is empty. The hook keeps the top the frame
//     had, centred, just before the render that pinned it (`beforeUpdate`)
//     on <html> (`--rp-modal-pin-top`), where app.css moves the panel from
//     `sm` up and no render of this view can drop it, and in sessionStorage
//     so a reload puts the frame back there. Pinned with no top known (a
//     reload without one), the frame stays where its first render centred
//     it.
//
// Storage can be missing or throw (a private window); the Workbench then
// lasts until the next reload, and everything else still works.

import * as S from "./workbench_state";
import { PIN_MEDIA, htmlPin, normalizeTop, resolveTop } from "./modal_pin_state";

// The mounted hook (one per page at most), and what waited for it.
let active = null;
const queued = [];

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
    if (!active || !active.ready || !S.plainClick(e)) return;
    const item = S.itemToOpen(e.target);
    if (!item) return;
    e.preventDefault();
    e.stopImmediatePropagation();
    active.pushEvent("open", { item });
  },
  true,
);

window.addEventListener("phx:workbench:open", (e) => {
  const item = e.detail && e.detail.item;
  if (item) pushOpen(item);
});

window.addEventListener("phx:navigate", () => {
  if (active && active.ready) active.pushEvent("page", { url: window.location.href });
});

function readStored(userId) {
  try {
    return S.fromStored(window.sessionStorage.getItem(S.STORAGE_KEY), userId);
  } catch (_e) {
    return null;
  }
}

function writeStored(userId, payload) {
  try {
    window.sessionStorage.setItem(S.STORAGE_KEY, JSON.stringify(S.toStored(userId, payload)));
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

const PIN_PROPERTY = "--rp-modal-pin-top";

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

// The key of the tab on screen and of every open tab, from the tab bar.
function selectedKey() {
  const tab = document.querySelector("#workbench-tabs [data-selected='true']");
  return tab ? tab.dataset.workbenchTab : null;
}

function openKeys() {
  return [...document.querySelectorAll("#workbench-tabs [data-workbench-tab]")].map(
    (tab) => tab.dataset.workbenchTab,
  );
}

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

    this.handleEvent("workbench:persist", (payload) => writeStored(this.userId, payload));
    this.handleEvent("workbench:clear", () => {
      clearStored();
      writePin(null, null);
    });
    this.handleEvent("workbench:navigate", ({ href }) => {
      if (href) this.js().navigate(href);
    });

    // A live link inside the Workbench moves the page behind, where the
    // dialog it opens is drawn: minimise so that dialog shows.
    this.onLinkClick = (e) => {
      if (S.plainClick(e) && S.followsLiveLink(e.target)) this.pushEvent("minimise", {});
    };
    this.el.addEventListener("click", this.onLinkClick);

    // Each tab's scroll areas, for when it is drawn again (`restoreScrolls`).
    this.scrolls = {};
    this.restoringUntil = 0;
    this.onScrollBound = (e) => this.onScroll(e);
    this.el.addEventListener("scroll", this.onScrollBound, true);
    this.onUserMove = () => {
      this.userMoved = true;
    };
    for (const type of USER_MOVES) this.el.addEventListener(type, this.onUserMove, true);

    this.pushEvent("init", { url: window.location.href, stored: readStored(this.userId) });
    // Events on one channel arrive in order, so what waited goes after init.
    this.ready = true;
    queued.splice(0).forEach((item) => this.pushEvent("open", { item }));
  },

  // A reconnect mounts the Workbench process again, empty: hand it the
  // stored tabs once more.
  reconnected() {
    this.pushEvent("init", { url: window.location.href, stored: readStored(this.userId) });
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
  },

  // A scroll inside the frame, of its body or an area in it: kept for the
  // tab on screen, unless it is the restore's own (`restoringUntil`).
  onScroll(e) {
    if (Date.now() < this.restoringUntil && !this.userMoved) return;
    const panel = document.getElementById("workbench-modal-panel");
    const key = selectedKey();
    const el = e.target;
    if (!panel || !key || !(el instanceof Element) || !panel.contains(el)) return;
    const path = S.scrollPath(panel, el);
    if (path === null) return;
    this.scrolls = S.rememberScroll(this.scrolls, key, path, el.scrollTop, el.scrollLeft);
  },

  // A tab drawn anew (another one selected, or the panel back after a
  // minimise) opens where it was left: its areas are scrolled back, once
  // the patch has landed and again a moment later, for content that grows
  // after it (an editor's preview, a code editor). Closed tabs are
  // forgotten.
  restoreScrolls() {
    const panel = document.getElementById("workbench-modal-panel");
    const key = selectedKey();
    const drawnAnew = panel && (key !== this.drawnKey || panel !== this.drawnPanel);
    this.drawnKey = key;
    this.drawnPanel = panel;
    this.scrolls = S.forgetClosed(this.scrolls, openKeys());
    if (!drawnAnew || !key) return;

    const areas = this.scrolls[key] || {};
    if (Object.keys(areas).length === 0) return;

    // The user's own wheel, touch, key or pointer stops the passes still to
    // come, so a scroll right after the switch is not snapped back, and is
    // recorded as any other.
    this.userMoved = false;

    const apply = () => {
      const current = document.getElementById("workbench-modal-panel");
      if (this.userMoved || current !== panel || selectedKey() !== key) return;
      for (const [path, { top, left }] of Object.entries(areas)) {
        const el = S.followPath(panel, path);
        if (el) {
          el.scrollTop = top;
          el.scrollLeft = left;
        }
      }
    };

    this.restoringUntil = Date.now() + 600;
    apply();
    requestAnimationFrame(apply);
    setTimeout(apply, 250);
    setTimeout(apply, 550);
  },

  destroyed() {
    this.el.removeEventListener("scroll", this.onScrollBound, true);
    for (const type of USER_MOVES) this.el.removeEventListener(type, this.onUserMove, true);
    this.el.removeEventListener("click", this.onLinkClick);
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

export default Workbench;
