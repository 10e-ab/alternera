/**
 * Keyboard shortcuts — Gmail-style "G + key" leader-key navigation.
 *
 *   G L  → /monitor  (Live monitor)
 *   G S  → /search
 *   G R  → /routing-rules
 *   G T  → /tests
 *   G O  → /observatory
 *   G A  → Admin (/admin, or /tenants/:id for tenant admins)
 *   G ,  → /settings
 *   G /  → open command palette in Navigation mode
 *   G ?  → open command palette in Filter mode ("?")
 *   G 1–9 → switch to the Nth tab on the current page
 *
 * Initialised once from app.js via initKeyboardShortcuts().
 * Not a LiveView hook — runs globally for the lifetime of the page.
 */

const LEADER = "g";
const LEADER_TIMEOUT_MS = 1000;

const PAGE_SHORTCUTS = {
  l: "/monitor",
  s: "/search",
  r: "/routing-rules",
  t: "/tests",
  o: "/observatory",
  a: "/admin",
  ",": "/settings",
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

// Annotate [data-tab-item] buttons with "G N" shortcut hints.
export function addTabShortcutHints() {
  const tabs = [...document.querySelectorAll("[data-tab-item]")];
  tabs.forEach((tab, i) => {
    if (i < 9) {
      const expected = `G ${i + 1}`;
      if (tab.dataset.shortcut !== expected) {
        tab.dataset.shortcut = expected;
      }
    }
  });
}

export function initKeyboardShortcuts() {
  let leader = false;
  let leaderTimer = null;

  document.addEventListener("keydown", (e) => {
    // Never steal keys when modifier keys are held.
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    // Never steal keys while the user is typing in a field.
    if (isInputActive()) return;

    const key = e.key.toLowerCase();

    if (leader) {
      // Don't consume the leader on standalone modifier keypresses (Shift, Control, etc.)
      // so that sequences like G + Shift+/ (which produces "?") work correctly.
      if (["Shift", "Control", "Alt", "Meta", "CapsLock"].includes(e.key)) return;

      clearTimeout(leaderTimer);
      leader = false;

      // G + 1–9 → click the Nth visible tab button.
      if (/^[1-9]$/.test(key)) {
        e.preventDefault();
        const tabs = [...document.querySelectorAll("[data-tab-item]")];
        const tab = tabs[parseInt(key, 10) - 1];
        if (tab) tab.click();
        return;
      }

      // G + / → open palette in Navigation mode (pre-fill "/" to show navigation section).
      if (e.key === "/") {
        e.preventDefault();
        window.dispatchEvent(new CustomEvent("palette:open-with-prefix", { detail: { prefix: "/" } }));
        return;
      }

      // G + ? → open palette in Filter mode (pre-fill "?").
      if (e.key === "?") {
        e.preventDefault();
        window.dispatchEvent(new CustomEvent("palette:open-with-prefix", { detail: { prefix: "?" } }));
        return;
      }

      // G + . → open palette in Actions mode (pre-fill ".").
      if (e.key === ".") {
        e.preventDefault();
        window.dispatchEvent(new CustomEvent("palette:open-with-prefix", { detail: { prefix: "." } }));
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
