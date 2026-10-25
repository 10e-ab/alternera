// ModalStack: the strip of titles above a stacked modal's heading
// (`reactive_modal` with a `stack_key`), and the bookkeeping behind it.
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
//     URL, so that one's Close lands back here.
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

const STORAGE_KEY = "rp-modal-stack";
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
// (`rp-modal-stack-quiet` on <html>, app.css); the time goes to
// sessionStorage too, so a full page load can restore it before the next
// modal mounts (app.js), and that modal ends it once it is on screen.
export const QUIET_CLASS = "rp-modal-stack-quiet";

// The frame a stack of two or more gives its modals (`applyFrame`), on
// <html> because LiveView never patches it: app.css sizes the panel
// (`[data-stack-panel]`) from it.
const FRAME_ATTR = "modalStackFrame";
export const QUIET_KEY = "rp-modal-stack-quiet";
export const QUIET_MS = 4000;

function quiet() {
  document.documentElement.classList.add(QUIET_CLASS);
  try {
    window.sessionStorage.setItem(QUIET_KEY, String(Date.now()));
  } catch (_e) {
    // Without storage only a full page load loses it.
  }
}

function unquiet() {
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
const renderAll = () => live.forEach((hook) => hook.render());

// Goes to `url`: a live patch when the LiveView the modal is on serves it
// (its routes are the strip's `data-stack-patch`; two pipeline editors are
// both PipelinesLive.Index's), so the page behind stays mounted and only
// the modal's content changes; a live navigation otherwise.
function navigate(hook, url) {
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

// Called after LiveView finishes a page load or patch that started at
// `loadStartedAt`.
function settle(loadStartedAt) {
  const modals = Array.from(live).filter((hook) => hook.el.isConnected);

  if (modals.length > 0) {
    modals.forEach((hook) =>
      update((s) => Stack.settledWithModal(s, hook.entry(), loadStartedAt)),
    );
    return;
  }

  const { stack, navigate: url } = Stack.settledWithoutModal(load());
  save(stack);

  // Landed on a page with no modal to go on to: nothing to swap, so the
  // transitions come back at once.
  if (!url || url === currentUrl()) unquiet();

  if (url && url !== currentUrl()) {
    quiet();
    try {
      window.liveSocket.js().navigate(url);
    } catch (_e) {
      window.location.assign(url);
    }
  }
}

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
  live.forEach((hook) => {
    if (hook.el.isConnected && Stack.has(load(), hook.key)) {
      update((s) => Stack.settledWithModal(s, hook.entry()));
    }
  });
});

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

    live.add(this);
    update((s) => Stack.mounted(s, this.entry(), this.base));

    // On screen now, after its (instant) enter transition: transitions back on.
    clearTimeout(this.unquietTimer);
    this.unquietTimer = setTimeout(unquiet, 400);

    this.onClick = (event) => this.handleClick(event);
    this.onKeydown = (event) => {
      if (event.key === "Escape" && this.isTop()) {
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
      update((s) =>
        Stack.mounted(Stack.destroyed(s, previous), this.entry(), this.base),
      );
      clearTimeout(this.unquietTimer);
      this.unquietTimer = setTimeout(unquiet, 400);
      return;
    }

    // The title can change (a pipeline renamed); the URL is read afresh.
    update((s) => Stack.settledWithModal(s, this.entry()));
  },

  destroyed() {
    clearTimeout(this.unquietTimer);
    this.modal.removeEventListener("click", this.onClick, true);
    window.removeEventListener("keydown", this.onKeydown, true);
    live.delete(this);
    if (live.size === 0) delete document.documentElement.dataset[FRAME_ATTR];
    update((s) => Stack.destroyed(s, this.key));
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
      if (moreThanOne()) quiet();
      update((s) => Stack.markPop(s, this.key));
      return;
    }

    const link = target.closest("a[href]");
    if (link && followedLink(event, link)) {
      quiet();
      update((s) => Stack.markPush(s, this.key));
    }
  },

  // × on an entry. On the modal on screen it is that modal's own Close (its
  // dirty check and all); without one, the stack moves on by itself.
  closeEntry(key) {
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

  // In a stack of two or more every modal takes the biggest one's frame:
  // its width and the full height, so the strip and the frame stay put
  // when the user switches. A modal on its own keeps its own size.
  applyFrame(stack) {
    const size = Stack.has(stack, this.key) ? Stack.frameSize(stack) : null;
    if (size) document.documentElement.dataset[FRAME_ATTR] = size;
    else delete document.documentElement.dataset[FRAME_ATTR];
  },

  render() {
    const stack = load();
    const entries = stack.entries;

    this.applyFrame(stack);
    this.el.replaceChildren();

    if (entries.length < 2 || !Stack.has(stack, this.key)) {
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
    closeAll.className = "rp-btn rp-btn-secondary rp-btn-xs shrink-0";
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
