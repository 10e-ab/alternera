/**
 * Keyboard shortcuts — Gmail-style "G + key" leader-key navigation.
 *
 *   G L  → /monitor  (Live monitor)
 *   G S  → /search
 *   G P  → /pipelines
 *   G M  → /migrations
 *   G R  → /resources (when the navbar shows Resources)
 *   G Y  → /systems
 *   G W  → /specs (specs, requests and tasks)
 *   G E  → /alerts
 *   G T  → /tests
 *   G O  → /observatory
 *   G A  → Admin (/admin, or /tenants/:id for tenant admins)
 *   G ,  → /settings
 *   G D  → /docs
 *   G ?  → toggle the assistant sidebar (when its navbar button is shown)
 *   G 1–9 → switch to the Nth tab on the current page
 *
 * Cmd+Enter (Ctrl+Enter on Windows and Linux) clicks the [data-run-shortcut]
 * button on screen: a list's Refresh, Search's Search.
 *
 * Initialised once from app.js via initKeyboardShortcuts().
 * Not a LiveView hook — runs globally for the lifetime of the page.
 */

const LEADER = "g";
const LEADER_TIMEOUT_MS = 1000;

const PAGE_SHORTCUTS = {
  l: "/monitor",
  s: "/search",
  p: "/pipelines",
  m: "/migrations",
  r: "/resources",
  y: "/systems",
  w: "/specs",
  e: "/alerts",
  t: "/tests",
  o: "/observatory",
  a: "/admin",
  ",": "/settings",
  d: "/docs",
};

function isInputActive() {
  const el = document.activeElement;
  if (!el) return false;
  const tag = el.tagName;
  return (
    tag === "INPUT" ||
    tag === "TEXTAREA" ||
    tag === "SELECT" ||
    el.isContentEditable
  );
}

// The tabs G 1–9 switch: those of the topmost open dialog (a Workbench tab's
// own, a modal's), or the page's when none is open. The page's tabs under a
// dialog cannot be seen, so a key there would switch them unseen. The
// command palette's own dialog does not count: it opens over whatever is
// there and reads the hints.
function tabScope() {
  const dialogs = [...document.querySelectorAll('[role="dialog"][aria-modal="true"]')].filter(
    (dialog) => dialog.getClientRects().length > 0 && !dialog.closest("#command-palette"),
  );
  return dialogs[dialogs.length - 1] || document;
}

function shortcutTabs() {
  return [...tabScope().querySelectorAll("[data-tab-item]")];
}

// Annotate the [data-tab-item] buttons G 1–9 reach with "G N" shortcut hints,
// and take the hint off any other (the page's, under a dialog).
export function addTabShortcutHints() {
  const tabs = shortcutTabs();
  document.querySelectorAll("[data-tab-item][data-shortcut]").forEach((tab) => {
    const i = tabs.indexOf(tab);
    if (i < 0 || i >= 9) delete tab.dataset.shortcut;
  });
  tabs.forEach((tab, i) => {
    if (i < 9) {
      const expected = `G ${i + 1}`;
      if (tab.dataset.shortcut !== expected) {
        tab.dataset.shortcut = expected;
      }
    }
  });
}

// The button Cmd+Enter clicks: the first one visible in the topmost open
// dialog, or on the page when none is open. A dialog without one, like the
// command palette or Save Search, leaves the keys alone.
function runShortcutButton() {
  const dialogs = [...document.querySelectorAll('[role="dialog"][aria-modal="true"]')]
    .filter((dialog) => dialog.getClientRects().length > 0);
  const scope = dialogs[dialogs.length - 1] || document;
  return [...scope.querySelectorAll("[data-run-shortcut]")]
    .find((button) => button.getClientRects().length > 0);
}

function onRunShortcut(e) {
  if (e.key !== "Enter" || !(e.metaKey || e.ctrlKey)) return;
  if (e.shiftKey || e.altKey || e.repeat || e.isComposing || e.defaultPrevented) return;
  // A filter is an input or a select. A textarea or a code editor is writing
  // something else, like a message to the assistant.
  const el = document.activeElement;
  if (el && (el.tagName === "TEXTAREA" || el.isContentEditable)) return;

  const button = runShortcutButton();
  if (!button) return;
  e.preventDefault();
  button.click();
}

export function initKeyboardShortcuts() {
  window.addEventListener("keydown", onRunShortcut);

  let leader = false;
  let leaderTimer = null;

  document.addEventListener("keydown", (e) => {
    // Never steal keys when modifier keys are held.
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    // Escape leaves the field, so G shortcuts work again without the mouse.
    // Not stopped: a window-level Escape (closing a modal) still sees it. A
    // field that used Escape itself (variable autocomplete) keeps focus.
    if (e.key === "Escape" && !e.defaultPrevented && isInputActive()) {
      document.activeElement.blur();
      return;
    }
    // Never steal keys while the user is typing in a field.
    if (isInputActive()) return;

    const key = e.key.toLowerCase();

    if (leader) {
      // Don't consume the leader on standalone modifier keypresses (Shift, Control, etc.)
      // so a modifier pressed on its own does not cancel the sequence.
      if (["Shift", "Control", "Alt", "Meta", "CapsLock"].includes(e.key)) return;

      clearTimeout(leaderTimer);
      leader = false;

      // G + 1–9 → click the Nth visible tab button.
      if (/^[1-9]$/.test(key)) {
        e.preventDefault();
        const tab = shortcutTabs()[parseInt(key, 10) - 1];
        if (tab) tab.click();
        return;
      }

      // G + ? → the assistant toggle, when the layout renders it.
      if (e.key === "?") {
        const toggle = document.querySelector('header button[data-shortcut="G ?"]');
        if (toggle) {
          e.preventDefault();
          toggle.click();
        }
        return;
      }

      // G + page key → navigate by clicking the matching nav link in the header.
      // Prefer the link that advertises this shortcut (data-shortcut="G A"): the
      // layout picks the destination per user (e.g. Admin is /admin for super
      // admins but /tenants/:id for tenant admins in Free mode), so the hardcoded
      // path is only a fallback when no such link is rendered.
      if (PAGE_SHORTCUTS[key]) {
        e.preventDefault();
        const path = PAGE_SHORTCUTS[key];
        const hint = `G ${key.toUpperCase()}`;
        const link =
          document.querySelector(`header a[data-shortcut="${hint}"]`) ||
          document.querySelector(
            `header a[href="${path}"], header a[href^="${path}?"]`
          );
        if (link) {
          link.click();
        } else {
          window.location.assign(path);
        }
        return;
      }

      return;
    }

    // G alone starts the leader sequence.
    if (key === LEADER) {
      e.preventDefault();
      leader = true;
      leaderTimer = setTimeout(() => { leader = false; }, LEADER_TIMEOUT_MS);
    }
  });

  // Annotate tab buttons once on load, then re-annotate after each LiveView
  // navigation (phx:page-loading-stop). Tab buttons are stable navbar elements
  // that only change on page navigation, not on every stream update, so a
  // MutationObserver watching document.body would fire unnecessarily on every
  // DOM patch on the high-frequency Monitor page.
  addTabShortcutHints();
  window.addEventListener("phx:page-loading-stop", addTabShortcutHints);
}
