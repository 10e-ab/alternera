// ModalStack: the strip of titles above a stacked modal's heading
// (`alternera_modal` with a `stack_key`), and the bookkeeping behind it.
//
// When a modal opens another modal, the new one goes on a per-tab stack. Each
// modal stays its own page and URL; only the top one is live. The strip lists
// the stack, bottom first, the one on screen highlighted: a click on another
// title goes to its URL, × takes one out (on the one on screen it is that
// modal's own Close), and "Close all" goes back to the page the first modal
// opened from.
//
// The logic is in `modal_stack_state.js`; this file reads and writes it in
// sessionStorage and draws it. What the hook watches, on the modal's root:
//
//   * a link followed from inside the modal (capture phase, before
//     LiveView's own click handler navigates): "push", the modal it opens
//     goes on top. Links to another modal carry `return_to` = this modal's
//     URL, so that one's Close lands back here. A modal with a home of its
//     own (`data-stack-home`: Executions, whose home is the Pipelines page)
//     sends those links' `return_to` there instead and moves its entry
//     there, so the next modal and this one switch on one page.
//   * the modal's own close (the element whose `phx-click` is the modal's
//     `on_cancel`: ×, the backdrop, a Close button; anything marked
//     `data-modal-stack-close`; Escape): "pop", this modal leaves the stack
//     when it leaves the page. If the page it lands on shows no stacked
//     modal (a viewer modal closes in place), the hook goes on to the one
//     beneath.
//
// A move to a modal served by the LiveView already on the page (one
// pipeline's editor to another's) is a live patch, not a navigation: the
// modal and this hook stay mounted, and the hook sees its key change in
// `updated` (the modal's own links to another editor are patch links for
// the same reason).
//
// Storage can be missing or throw (a private window); the stack is then kept
// for the life of the page only, and everything still works within it.

import * as Stack from "./modal_stack_state";
import { PIN_MEDIA, TOP_GUTTER, htmlPin, normalizeTop } from "./modal_pin_state";

const STORAGE_KEY = "alternera-modal-stack";
// Wait after a page settles before deciding it shows no stacked modal: a
// modal whose content loads after the page renders in a moment later.
const SETTLE_DELAY_MS = 400;

let memoryCopy = null;

function load() {
  try {
    const raw = window.sessionStorage.getItem(STORAGE_KEY);
    if (raw) return Stack.normalize(JSON.parse(raw));
    return Stack.emptyStack();
  } catch (_e) {
    return Stack.normalize(memoryCopy);
  }
}

function save(stack) {
  memoryCopy = stack;
  try {
    window.sessionStorage.setItem(STORAGE_KEY, JSON.stringify(stack));
  } catch (_e) {
    // Kept in memoryCopy for this page.
  }
}

const update = (fn) => {
  const next = fn(load());
  save(next);
  renderAll();
  return next;
};

const currentUrl = () => window.location.pathname + window.location.search;

// The URL without `param`: the page a viewer modal opened over.
function withoutParam(param) {
  const url = new URL(currentUrl(), window.location.origin);
  if (param) url.searchParams.delete(param);
  return url.pathname + url.search;
}

// A move within the stack (a switch, a push, a pop to the modal beneath)
// swaps one modal for another: their fade out and fade in would show the
// page between them. While one is under way the modals' transitions are off
// (`alternera-modal-stack-quiet` on <html>, app.css); the time goes to
// sessionStorage too, so a full page load can restore it before the next
// modal mounts (app.js), and that modal ends it once it is on screen.
export const QUIET_CLASS = "alternera-modal-stack-quiet";

// The frame a stack of two or more gives its modals (`applyFrame`), on
// <html> because LiveView never patches it: app.css sizes the panel
// (`[data-stack-panel]`) from it.
const FRAME_ATTR = "modalStackFrame";
// Where a stack of two or more pins its modals' top edge (`applyTop`), on
// <html> for the same reason: app.css moves the panel there from `sm` up.
const TOP_ATTR = "modalStackTop";
const TOP_PROPERTY = "--alternera-modal-stack-top";
export const QUIET_KEY = "alternera-modal-stack-quiet";
export const QUIET_MS = 4000;

function quiet() {
  document.documentElement.classList.add(QUIET_CLASS);
  try {
    window.sessionStorage.setItem(QUIET_KEY, String(Date.now()));
  } catch (_e) {
    // Without storage only a full page load loses it.
  }
}

// The modal arriving in a move: shown at once. Its `phx-mounted` show
// transition starts it at `opacity-0` and goes to `opacity-100` a frame
// later; with the transitions off that is still one painted frame with no
// backdrop and no panel, the page behind undimmed, which reads as a reload.
// An inline opacity wins over those classes; `unquiet` lifts it.
function holdShown(modal) {
  if (!document.documentElement.classList.contains(QUIET_CLASS) || !modal) return;
  ["backdrop", "panel"].forEach((part) => {
    const el = document.getElementById(`${modal.id}-${part}`);
    if (el) {
      el.style.opacity = "1";
      el.style.transform = "none";
      // Tailwind writes `scale-95` and `translate-y-4` as `scale` and
      // `translate`, which `transform` does not cover.
      el.style.scale = "1";
      el.style.translate = "none";
      el.dataset.stackHeld = "true";
    }
  });
}

function releaseShown() {
  document.querySelectorAll("[data-stack-held]").forEach((el) => {
    el.style.removeProperty("opacity");
    el.style.removeProperty("transform");
    el.style.removeProperty("scale");
    el.style.removeProperty("translate");
    delete el.dataset.stackHeld;
  });
}

function unquiet() {
  releaseShown();
  document.documentElement.classList.remove(QUIET_CLASS);
  try {
    window.sessionStorage.removeItem(QUIET_KEY);
  } catch (_e) {
    // Nothing to clear.
  }
}

// Whether a pop leads to another modal of the stack (the last one's close
// keeps its fade).
const moreThanOne = () => load().entries.length > 1;

// The hooks mounted now, so a change made by one redraws all (normally one).
const live = new Set();
const renderAll = () => {
  applyFrame(load());
  live.forEach((hook) => hook.render());
};

// In a stack that has held two or more every modal takes the biggest one's
// frame: its width and the full height, so the strip and the frame stay put
// when the user switches, and when they close all but one; never smaller
// than a modal of the stack on screen is on its own. Worked out once for the
// page, from the modals that are in the stack: a page can keep a modal it is
// not showing (the Tests page keeps its editor, keyed `test:new`),
// and that one must not clear the frame of the one on screen.
function applyFrame(stack) {
  const owners = Array.from(live).filter(
    (hook) => hook.el.isConnected && Stack.has(stack, hook.key),
  );
  // None on the page: between two modals of a move, or the stack is over
  // (`settle` then drops the frame). Either way, nothing to change now.
  if (owners.length === 0) return;

  applyTop(stack, owners[0]);

  const frame = Stack.frameSize(stack);
  const size =
    frame && owners.reduce((biggest, hook) => Stack.bigger(biggest, hook.el.dataset.stackSize || "md"), frame);

  if (size) document.documentElement.dataset[FRAME_ATTR] = size;
  else delete document.documentElement.dataset[FRAME_ATTR];
}

// The top of the panel of the modal `modal` (its root), where a lone modal
// sits centred; null below `sm`, where it is a bottom sheet.
function panelTop(modal) {
  if (!modal || !window.matchMedia(PIN_MEDIA).matches) return null;
  const panel = document.getElementById(`${modal.id}-panel`);
  return panel ? normalizeTop(panel.offsetTop) : null;
}

// A modal on its own is centred; a stack of two or more pins its modals'
// top edge where the first one's was when the second joined (`Stack.push`),
// so a bigger modal grows down from there; with an editor in the stack, the
// top of the window (`Stack.hasEditor`). Measured before the frame
// changes the panel's height: a stack with no top yet (`Stack.pinAt`) pins
// where `owner`'s modal is centred now.
function applyTop(stack, owner) {
  let pinned = stack;
  if (Stack.stacked(stack) && stack.top === null) {
    pinned = Stack.pinAt(stack, panelTop(owner.modal));
    if (pinned.top !== null) save(pinned);
  }

  if (!Stack.stacked(pinned)) setTop(null);
  else setTop(Stack.hasEditor(pinned) ? TOP_GUTTER : pinned.top);
}

function setTop(top) {
  const html = document.documentElement;
  const pin = htmlPin(top);
  if (pin) {
    html.style.setProperty(TOP_PROPERTY, pin.property);
    html.dataset[TOP_ATTR] = pin.attr;
  } else {
    html.style.removeProperty(TOP_PROPERTY);
    delete html.dataset[TOP_ATTR];
  }
}

// Goes to `url`: a live patch when the LiveView the modal is on serves it
// (its routes are the strip's `data-stack-patch`; two pipeline editors are
// both PipelinesLive.Index's), so the page behind stays mounted and only
// the modal's content changes; a live navigation otherwise.
function navigate(hook, to) {
  const url = Stack.sameOriginPath(to, window.location.origin);
  if (!url) return;
  try {
    if (Stack.servedBy(hook.el.dataset.stackPatch, url, window.location.origin)) {
      hook.js().patch(url);
    } else {
      hook.js().navigate(url);
    }
  } catch (_e) {
    window.location.assign(url);
  }
}

// The hooks of the modals on the page that may take its URL as theirs. A
// patch from one modal to another on the same LiveView (Executions to an
// editor on the Pipelines page) leaves the old modal in the DOM for its
// leave transition, still connected: only the stack's current modal, the
// one that just mounted, owns the URL then.
function onScreen() {
  const connected = Array.from(live).filter((hook) => hook.el.isConnected);
  const current = load().current;
  const owner = connected.filter((hook) => hook.key === current);
  return owner.length > 0 ? owner : connected;
}

// Called after LiveView finishes a page load or patch that started at
// `loadStartedAt`.
function settle(loadStartedAt) {
  const modals = onScreen();

  if (modals.length > 0) {
    modals.forEach((hook) =>
      update((s) => Stack.settledWithModal(s, hook.entry(), loadStartedAt)),
    );
    return;
  }

  const settled = Stack.settledWithoutModal(load(), Date.now(), currentUrl());
  const stack = settled.stack;
  const url = settled.navigate && Stack.sameOriginPath(settled.navigate, window.location.origin);
  save(stack);
  if (stack.entries.length === 0) {
    delete document.documentElement.dataset[FRAME_ATTR];
    setTop(null);
  }

  // Landed on a page with no modal to go on to: nothing to swap, so the
  // transitions come back at once.
  if (!url || url === currentUrl()) unquiet();

  if (url && url !== currentUrl()) {
    quiet();
    try {
      // On to a modal this page's LiveView serves (closing the first tab of
      // Executions on the Pipelines page leaves an editor to show): a live
      // patch, as everywhere in the stack; a navigation would mount the
      // page again.
      if (
        Stack.servedBy(pageRoutes, currentUrl(), window.location.origin) &&
        Stack.servedBy(pageRoutes, url, window.location.origin)
      ) {
        window.liveSocket.js().patch(url);
      } else {
        window.liveSocket.js().navigate(url);
      }
    } catch (_e) {
      window.location.assign(url);
    }
  }
}

// The routes of the LiveView on the page, as the last stacked modal to show
// declared them (`data-stack-patch`): `settle` runs when that modal has gone.
let pageRoutes = "";

let settleTimer = null;
let loadStartedAt = Date.now();
window.addEventListener("phx:page-loading-start", () => {
  clearTimeout(settleTimer);
  loadStartedAt = Date.now();
});
window.addEventListener("phx:page-loading-stop", () => {
  const startedAt = loadStartedAt;
  clearTimeout(settleTimer);
  settleTimer = setTimeout(() => settle(startedAt), SETTLE_DELAY_MS);
});

// LiveView renders a patch (and mounts the page a navigation leads to)
// before it writes the new URL to the address bar, so a modal that took a
// new key read the old URL. Once the URL is written, the entries on screen
// get theirs.
window.addEventListener("phx:navigate", () => {
  onScreen().forEach((hook) => {
    if (Stack.has(load(), hook.key)) {
      update((s) => Stack.settledWithModal(s, hook.entry()));
    }
  });
});

// Points `link`'s `return_to` at `url`.
function relinkReturnTo(link, url) {
  try {
    const href = new URL(link.getAttribute("href"), window.location.origin);
    href.searchParams.set("return_to", url);
    link.setAttribute("href", href.pathname + href.search + href.hash);
  } catch (_e) {
    // A malformed href goes where the server sent it.
  }
}

// A link the browser follows itself (new tab, download, another site) or one
// that does not leave the page is not a push.
function followedLink(event, link) {
  if (event.defaultPrevented) return false;
  if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
    return false;
  }
  if (link.target && link.target !== "_self") return false;
  if (link.hasAttribute("download") || link.hasAttribute("data-tenant-switch")) return false;

  const href = link.getAttribute("href");
  if (!href || href.startsWith("#") || href.startsWith("javascript:")) return false;

  try {
    return new URL(href, window.location.href).origin === window.location.origin;
  } catch (_e) {
    return false;
  }
}

const ModalStack = {
  mounted() {
    this.key = this.el.dataset.stackKey;
    this.modal = document.getElementById(this.el.dataset.stackModal) || this.el;

    this.base =
      this.el.dataset.stackBase || withoutParam(this.el.dataset.stackParam);
    pageRoutes = this.el.dataset.stackPatch || "";
    holdShown(this.modal);

    live.add(this);
    if (this.goPastDropped()) return;
    update((s) => Stack.mounted(s, this.entry(), this.base));

    // On screen now, after its (instant) enter transition: transitions back on.
    clearTimeout(this.unquietTimer);
    this.unquietTimer = setTimeout(unquiet, 400);

    this.onClick = (event) => this.handleClick(event);
    this.onKeydown = (event) => {
      if (event.key === "Escape" && this.isTop()) {
        if (this.popOnPage()) {
          event.preventDefault();
          event.stopPropagation();
          return;
        }
        if (moreThanOne()) quiet();
        update((s) => Stack.markPop(s, this.key));
      }
    };

    this.modal.addEventListener("click", this.onClick, true);
    window.addEventListener("keydown", this.onKeydown, true);
  },

  updated() {
    const key = this.el.dataset.stackKey;

    // The same modal now shows another thing (a patch to another id): as if
    // this one closed and the next opened, by a link when one was followed.
    // That is a live patch (`navigate`), so the modal never fades: once
    // the next one is on screen the transitions come back, as on a mount.
    if (key && key !== this.key) {
      const previous = this.key;
      this.key = key;
      if (this.goPastDropped()) return;
      update((s) =>
        Stack.mounted(Stack.destroyed(s, previous), this.entry(), this.base),
      );
      clearTimeout(this.unquietTimer);
      this.unquietTimer = setTimeout(unquiet, 400);
      return;
    }

    // The title can change (a pipeline renamed); the URL is read afresh,
    // unless another modal is the one on screen (this one is leaving).
    const current = load().current;
    if (current && current !== this.key) return;
    update((s) => Stack.settledWithModal(s, this.entry()));
  },

  destroyed() {
    clearTimeout(this.unquietTimer);
    this.modal.removeEventListener("click", this.onClick, true);
    window.removeEventListener("keydown", this.onKeydown, true);
    live.delete(this);
    // The frame stays: a move to another modal of the stack on this page
    // takes this one away before the next one mounts (an editor mounts when
    // its content arrives), and the frame dropping in between would shrink
    // the modal still fading out. `settle` drops it once the stack is over.
    update((s) => Stack.destroyed(s, this.key));

    // A viewer modal the server closes with a patch of its own (its URL
    // parameter taken out) starts no page load, so nothing else would
    // settle the page: a pop onto a page with no modal would stay there.
    // A page load that does follow clears this and settles itself.
    clearTimeout(settleTimer);
    const startedAt = loadStartedAt;
    settleTimer = setTimeout(() => settle(startedAt), SETTLE_DELAY_MS);
  },

  // A Close returned here, to a modal the user dropped from the stack with
  // × while another was on top: go on past it instead of showing it again.
  goPastDropped() {
    const url = Stack.droppedReturn(load(), this.entry());
    if (!url) return false;

    save(Stack.forgetPop(load()));
    renderAll();
    quiet();
    navigate(this, url);
    return true;
  },

  entry() {
    return {
      key: this.key,
      title: this.el.dataset.stackTitle || this.key,
      url: currentUrl(),
      size: this.el.dataset.stackSize || "md",
    };
  },

  isTop() {
    return load().current === this.key;
  },

  handleClick(event) {
    const target = event.target;
    if (!target || typeof target.closest !== "function") return;
    // The strip handles its own clicks.
    if (this.el.contains(target)) return;

    const cancel = this.el.dataset.stackCancel;
    const clicked = target.closest("[phx-click]");

    if (
      target.closest("[data-modal-stack-close]") ||
      (cancel && clicked && this.modal.contains(clicked) && clicked.getAttribute("phx-click") === cancel)
    ) {
      if (this.popOnPage()) {
        event.preventDefault();
        event.stopPropagation();
        return;
      }
      if (moreThanOne()) quiet();
      update((s) => Stack.markPop(s, this.key));
      return;
    }

    const link = target.closest("a[href]");
    if (link && followedLink(event, link)) {
      quiet();
      // Where this modal is now: the stack pins there if the next one makes
      // it two.
      const top = panelTop(this.modal);
      const home = this.el.dataset.stackHome;
      // `live_link_urls.js` set `return_to` to this page a moment ago (its
      // listener is on the document, so it runs first).
      if (home && link.hasAttribute("data-return-to-current")) {
        relinkReturnTo(link, home);
        update((s) =>
          Stack.relocate(Stack.markPush(s, this.key, Date.now(), top), this.key, home),
        );
      } else {
        update((s) => Stack.markPush(s, this.key, Date.now(), top));
      }

      // A `navigate` link mounts a new LiveView even for a page the one on
      // screen serves: the whole page goes and comes back, the modal with
      // it, which reads as a reload. To a page this LiveView serves (the
      // strip's `data-stack-patch`, as Executions to an editor on the
      // Pipelines page) the link goes as a live patch instead, as the strip
      // does: the old modal leaves and the next one arrives in one render.
      const href = link.getAttribute("href");
      if (
        link.dataset.phxLink === "redirect" &&
        Stack.servedBy(this.el.dataset.stackPatch, href, window.location.origin)
      ) {
        event.preventDefault();
        event.stopPropagation();
        this.js().patch(href);
      }
    }
  },

  // Closing a viewer modal (Executions: it has nothing to ask first) with a
  // modal beneath that this page's LiveView serves: straight to that one in
  // one live patch. Its own close would take it away in place first and the
  // stack would move on only once the page settled, with the page behind
  // showing in between.
  popOnPage() {
    if (!this.el.dataset.stackParam) return false;

    const stack = load();
    const index = Stack.indexOf(stack, this.key);
    const left = stack.entries.filter((e) => e.key !== this.key);
    if (index === -1 || left.length === 0) return false;

    const target = left[Math.max(0, index - 1)];
    if (!Stack.servedBy(this.el.dataset.stackPatch, target.url, window.location.origin)) {
      return false;
    }

    quiet();
    update((s) => Stack.markSwitch({ ...Stack.remove(s, this.key), popTarget: null }, target.key));
    navigate(this, target.url);
    return true;
  },

  // × on an entry. On the modal on screen it is that modal's own Close (its
  // dirty check and all); without one, the stack moves on by itself.
  closeEntry(key) {
    if (key === this.key && this.popOnPage()) return;

    if (key === this.key) {
      const closeButton = document.getElementById(`${this.modal.id}-close-x`);
      if (closeButton) {
        if (moreThanOne()) quiet();
        update((s) => Stack.markPop(s, this.key));
        closeButton.click();
        return;
      }

      const next = update((s) => Stack.remove(s, key));
      navigate(this, next.popTarget ? next.popTarget.url : next.base);
      return;
    }

    update((s) => ({ ...Stack.remove(s, key), popTarget: null }));
  },

  closeAll() {
    const { stack, navigate: url } = Stack.closeAll(load());
    save(stack);
    renderAll();
    navigate(this, url);
  },

  switchTo(entry) {
    quiet();
    update((s) => Stack.markSwitch(s, entry.key));
    navigate(this, entry.url);
  },

  render() {
    const stack = load();
    const entries = stack.entries;

    this.el.replaceChildren();

    if (!Stack.stacked(stack) || !Stack.has(stack, this.key)) {
      this.el.classList.add("hidden");
      return;
    }

    this.el.classList.remove("hidden");

    const nav = document.createElement("nav");
    nav.setAttribute("aria-label", "Open modals");
    nav.className = "flex min-w-0 flex-wrap items-center gap-1";

    const list = document.createElement("ol");
    list.className = "flex min-w-0 flex-1 flex-wrap items-center gap-1";

    entries.forEach((entry, index) => {
      const isCurrent = entry.key === this.key;
      const item = document.createElement("div");
      item.className = [
        "flex min-w-0 max-w-[16rem] items-center rounded border text-xs",
        isCurrent
          ? "border-blue-300 bg-blue-50 text-blue-800 dark:border-blue-700 dark:bg-blue-900/30 dark:text-blue-200"
          : "border-gray-200 bg-white text-gray-700 hover:bg-gray-50 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700",
      ].join(" ");
      item.dataset.stackEntry = entry.key;

      const open = document.createElement("button");
      open.type = "button";
      open.id = `${this.el.id}-entry-${index}`;
      open.className = "min-w-0 truncate px-2 py-1 text-left font-medium";
      open.textContent = entry.title;
      if (isCurrent) {
        open.setAttribute("aria-current", "page");
      } else {
        open.addEventListener("click", () => this.switchTo(entry));
      }

      const close = document.createElement("button");
      close.type = "button";
      close.id = `${this.el.id}-entry-${index}-close`;
      close.className =
        "shrink-0 rounded px-1 py-1 text-gray-500 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-100";
      close.setAttribute("aria-label", `Close ${entry.title}`);
      close.title = `Close ${entry.title}`;
      const icon = document.createElement("span");
      icon.className = "hero-x-mark size-3.5";
      icon.setAttribute("aria-hidden", "true");
      close.appendChild(icon);
      close.addEventListener("click", () => this.closeEntry(entry.key));

      item.append(open, close);

      const row = document.createElement("li");
      row.className = "flex min-w-0 items-center gap-1";
      if (index > 0) {
        const sep = document.createElement("span");
        sep.className = "hero-chevron-right size-3 shrink-0 text-gray-400 dark:text-gray-500";
        sep.setAttribute("aria-hidden", "true");
        row.appendChild(sep);
      }
      row.appendChild(item);
      list.appendChild(row);
    });

    const closeAll = document.createElement("button");
    closeAll.type = "button";
    closeAll.id = `${this.el.id}-close-all`;
    closeAll.className = "alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0";
    closeAll.textContent = "Close all";
    closeAll.addEventListener("click", () => this.closeAll());

    nav.append(list, closeAll);
    this.el.appendChild(nav);

    // The full title on hover only where the tab cuts it off: a tooltip that
    // repeats the label covers the modal's own title for nothing.
    this.el.querySelectorAll("[data-stack-entry] > button:first-child").forEach((button) => {
      if (button.scrollWidth > button.clientWidth) button.title = button.textContent;
    });
  },
};

export default ModalStack;
