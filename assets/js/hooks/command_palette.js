/**
 * Command palette — Cmd+K to open, fuzzy search across all interactive
 * elements on the current page grouped by page region.
 *
 * Registered as Alpine.data('commandPalette', commandPaletteData) in app.js.
 */

import { addTabShortcutHints } from "./keyboard_shortcuts";
import { rowLabel } from "../row_label";
import { dedupe, layer } from "./palette_entries";

// A dialog's accessible name: its aria-label, or the text of the element
// aria-labelledby names (a modal with a title). Null when it has neither.
function dialogName(dialog) {
  const label = dialog.getAttribute("aria-label");
  if (label && label.trim()) return label.trim();
  const by = dialog.getAttribute("aria-labelledby");
  const named = by && document.getElementById(by);
  const text = named && named.textContent.replace(/\s+/g, " ").trim();
  return text || null;
}

// The dialogs on screen, but the palette's own: `top` is the topmost modal
// (aria-modal, or marked data-palette-modal), the last one in the document,
// which is drawn over the ones before it (the Workbench comes after the
// page, a dialog it opens after its frame); `popovers` are the dialogs that
// are not modal, which float over everything while they are open.
function openDialogs(paletteEl) {
  const dialogs = [...document.querySelectorAll("[role='dialog'], [data-palette-modal]")].filter(
    (d) => !(paletteEl && paletteEl.contains(d)) && d.getClientRects().length > 0,
  );
  const modal = (d) => d.getAttribute("aria-modal") === "true" || d.hasAttribute("data-palette-modal");
  const modals = dialogs.filter(modal);
  return {
    top: modals[modals.length - 1] || null,
    popovers: dialogs.filter((d) => !modal(d)),
  };
}

// The first piece of text in an element: a cell's title without the
// description under it.
function firstText(el) {
  const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const text = node.textContent.replace(/\s+/g, " ").trim();
    if (text) return text;
  }
  return null;
}

// The name a table row, a fieldset or a labelled group gives what is
// inside it: an expandable row's label, the first text of a row's first
// cell with any (a key's name, a recipe's title), the fieldset's legend,
// the group's aria-labelledby (the inbound and the outbound protocols).
function implicitScope(node) {
  if (node.classList.contains("main-row-content")) return rowLabel(node);
  // A setting (SettingRow): its label, which names its More.
  if (node.classList.contains("alternera-setting")) {
    const label = node.querySelector("label");
    const text = label && label.textContent.replace(/\s+/g, " ").trim();
    if (text) return text;
  }
  const by = node.getAttribute("aria-labelledby");
  if (by && !by.includes(" ")) {
    const named = document.getElementById(by);
    const text = named && named.textContent.replace(/\s+/g, " ").trim();
    if (text) return text;
  }
  if (node.tagName === "TR" || node.getAttribute("role") === "row" || "paletteRow" in node.dataset) {
    const cell = [...node.children].find((c) => c.textContent.trim());
    const text = cell && firstText(cell);
    return text && text.length <= 80 ? text : null;
  }
  if (node.tagName === "FIELDSET") {
    const legend = node.querySelector(":scope > legend");
    return legend ? legend.textContent.trim().replace(/\s+/g, " ") : null;
  }
  return null;
}

// An aria-label that names a place ("Main", "Mode"), not one that
// describes it in sentences (the flow canvas's "Pipeline flow. Drag to
// pan…").
function nameLike(label) {
  const text = label && label.trim();
  return text && text.length <= 40 && !text.includes(". ") ? text : null;
}

// The names around an element, innermost first, inside its section: each
// ancestor's aria-label or data-palette-scope (a flow section, a row), or
// the name a table row or fieldset gives it, up to the section or dialog
// that holds it. An element listed in a section of its own (a table's Reset
// column widths, under Actions) is named by the section it sits in, too.
function qualifiers(el) {
  const moved = el.dataset.paletteSection;
  const names = [];
  let node = el.parentElement;
  while (node && node !== document.body) {
    const section = node.dataset.paletteSection;
    const scope = node.dataset.paletteScope || nameLike(node.getAttribute("aria-label")) || implicitScope(node);
    if (scope && scope.trim() && !names.includes(scope.trim())) names.push(scope.trim());
    if (section) {
      if (moved && section !== moved) names.push(section);
      break;
    }
    if (node.getAttribute("role") === "dialog") break;
    node = node.parentElement;
  }
  return names;
}

// Returns true if every character in `query` appears in `target` in order.
function fuzzyMatch(query, target) {
  let qi = 0;
  const q = query.toLowerCase();
  const t = target.toLowerCase();
  for (let i = 0; i < t.length && qi < q.length; i++) {
    if (t[i] === q[qi]) qi++;
  }
  return qi === q.length;
}

export function commandPaletteData() {
  return {
    open: false,
    query: "",
    activeIndex: 0,
    items: null,
    _sectionsCache: null,
    _sectionsCacheQuery: null,
    isMac: window.Alternera?.isMac,

    init() {
      this.$watch("query", (newVal, oldVal) => {
        this.activeIndex = 0;
        this._sectionsCache = null;
        if (newVal.startsWith(",") && !oldVal.startsWith(",")) {
          this._expandFilters();
          // Always rescan after a tick in case filters were already expanded —
          // the initial openPalette scan may have missed inputs not yet in the DOM.
          setTimeout(() => {
            this.items = this._scanPageElements();
            this._sectionsCache = null;
          }, 300);
        }
      });
      this._paletteOpenHandler = () => this.openPalette();
      window.addEventListener("palette:open", this._paletteOpenHandler);
      // palette:open-with-prefix opens the palette and pre-fills the query in one
      // atomic step, avoiding the setTimeout(50) race in keyboard_shortcuts.js.
      // Alpine's $nextTick guarantees the search input is mounted before we focus it.
      this._paletteOpenWithPrefixHandler = (e) => {
        const prefix = e.detail?.prefix ?? "";
        this.openPalette();
        this.$nextTick(() => {
          const input = this.$refs.search;
          if (input) {
            input.value = prefix;
            input.dispatchEvent(new InputEvent("input", { bubbles: true }));
            input.focus();
          }
        });
      };
      window.addEventListener("palette:open-with-prefix", this._paletteOpenWithPrefixHandler);
      this._domChangedHandler = () => {
        if (this.open) {
          // Palette is visible — re-scan immediately so results stay fresh.
          this.items = this._scanPageElements();
          this._sectionsCache = null;
        } else {
          // Palette is closed — invalidate so next open gets a fresh scan.
          this.items = null;
          this._sectionsCache = null;
        }
      };
      document.addEventListener("palette:dom-changed", this._domChangedHandler);
    },

    destroy() {
      window.removeEventListener("palette:open", this._paletteOpenHandler);
      window.removeEventListener("palette:open-with-prefix", this._paletteOpenWithPrefixHandler);
      document.removeEventListener("palette:dom-changed", this._domChangedHandler);
      if (this._focusCancelFn) this._focusCancelFn();
    },

    // ── Open / close ────────────────────────────────────────────────────────

    openPalette() {
      // Same stale-instance guard as handleKey, for palette:open events.
      if (!this.$root.isConnected) return;
      this.open = true;
      this.query = "";
      this.activeIndex = 0;
      // Invalidate sections cache from previous session — the $watch("query") watcher
      // fires only on *changes* to query, so assigning "" → "" on reopen won't clear it.
      this._sectionsCache = null;
      this._sectionsCacheQuery = null;
      // Snapshot of DOM at open time — not live-updated while the palette is open.
      // LiveView updates that arrive during an open session are picked up on the
      // next open via the palette:dom-changed handler below.
      this.items = this._scanPageElements();
      // Where focus goes back to on close (`close/0`).
      const active = document.activeElement;
      this._returnFocusTo = active && !this.$root.contains(active) ? active : null;
      this.$nextTick(() => this.$refs.search?.focus());
    },

    close() {
      this.open = false;
      this.query = "";
      this.items = null; // invalidate cache so next open re-scans fresh DOM
      // Focus leaves the hidden search box, back to where it was before the
      // palette opened: left there, the next Escape (meant for a modal or the
      // Workbench switcher) and the next keys typed would go to the palette.
      // A picked entry is clicked or focused after this (`selectItem/1`).
      const back = this._returnFocusTo;
      this._returnFocusTo = null;
      if (this.$root.contains(document.activeElement)) {
        if (back && back.isConnected && back !== document.body) back.focus();
        else document.activeElement.blur();
      }
    },

    // Tab: switch to Actions only (the ">" prefix), or back. Replaces any other
    // mode prefix, so Tab from "/search" lands on ">search" rather than ">/search".
    toggleActionsMode() {
      this.query = this.query.startsWith(">")
        ? this.query.slice(1)
        : ">" + this.query.replace(/^[/,.]/, "");
      this.$refs.search?.focus();
    },

    // ── Global key handler (attached to window, capture phase) ───────────────

    handleKey(e) {
      // A live navigation replaces the palette, but the old instance's window
      // listener survives. Left alone it opens unseen on Cmd+K and stays open
      // after the real one closes — then eats arrow keys and runs Enter.
      if (!this.$root.isConnected) return;

      // Cmd+K / Ctrl+K — toggle Focus/Jump to, even from input fields,
      // except in an editor that says Cmd+K is its own (data-keeps-mod-k:
      // the Markdown editor, where it adds a link).
      if ((e.metaKey || e.ctrlKey) && e.key === "k") {
        if (!this.open && e.target instanceof Element && e.target.closest("[data-keeps-mod-k]")) return;
        e.preventDefault();
        if (this.open) {
          this.close();
        } else {
          this.openPalette();
        }
        return;
      }

      if (!this.open) return;

      // The palette's own keys are taken here, in the capture phase on the
      // window, and stopped, so nothing under the palette sees them: an
      // Escape that closes the palette does not also reach a window-level
      // Escape under it (`phx-window-keydown`, which minimises the Workbench
      // or closes a modal), and Enter does not press a button there. Focus is
      // usually in the search box, but a dialog that focuses its first
      // control as it opens can take it back.
      const take = () => {
        e.preventDefault();
        e.stopPropagation();
      };

      if (e.key === "ArrowDown") {
        take();
        this.moveDown();
      } else if (e.key === "ArrowUp") {
        take();
        this.moveUp();
      } else if (e.key === "Enter") {
        take();
        this.executeActive();
      } else if (e.key === "Escape") {
        take();
        this.close();
      } else if (e.key === "Tab") {
        // Focus trap: keep Tab/Shift+Tab inside the palette panel while open —
        // the search input is the only focusable element. Tab itself toggles
        // Actions mode.
        take();
        this.toggleActionsMode();
      } else if (!this.$root.contains(document.activeElement)) {
        // Anything else is typing: into the search box, should focus have
        // left it (the key's character follows the focus).
        this.$refs.search?.focus();
      }
    },

    _expandFilters() {
      // Click is intentional: the marker is only rendered while the filter panel is
      // collapsed (`data-palette-expand-filters={@collapsed}` on a toggle that stays in
      // both states), so this querySelectorAll returns nothing when filters are
      // already expanded — clicking it then would collapse them. The phx-click
      // server round-trip is necessary since panel state lives on the server.
      document.querySelectorAll("[data-palette-expand-filters]").forEach((el) => el.click());
    },

    // ── Focus field discovery ────────────────────────────────────────────────

    // Walk up the DOM to find the nearest data-palette-section ancestor. A
    // dialog is a region of its own: what it holds without a section of its
    // own goes under the dialog's name (the Workbench's tab heading, a
    // modal's title), not under a section of the page it was drawn in.
    //
    // A data-palette-prefix around the section names the place it sits in,
    // which goes before it: one of the Workbench's panes ("Flow · a ›
    // Steps"), so two panes showing the same kind of tab keep their
    // entries apart.
    _getSectionForEl(el) {
      let node = el;
      while (node && node !== document.body) {
        // A dialog with no name of its own does not stop the walk: what it
        // holds keeps the section around it.
        let name = null;
        if (node.dataset.paletteSection) name = node.dataset.paletteSection;
        else if (node !== el && node.getAttribute("role") === "dialog") name = dialogName(node);
        if (name) {
          const place = node.parentElement && node.parentElement.closest("[data-palette-prefix]");
          return place && name ? `${place.dataset.palettePrefix} › ${name}` : name;
        }
        node = node.parentElement;
      }
      return null;
    },

    _scanPageElements() {
      // Re-annotate tab buttons so G 1/G 2/… hints are always fresh,
      // even after LiveView patches the DOM and wipes JS-added attributes.
      addTabShortcutHints();

      const EXCLUDED_INPUT_TYPES = new Set([
        "hidden", "submit", "button", "reset", "image", "file", "color", "range",
        "number", "time", "month", "week", "datetime-local",
      ]);
      const paletteEl = document.getElementById("command-palette");

      const isVisible = (el) => {
        // offsetParent is fast and reflow-free; fall back to getBoundingClientRect
        // only for position:fixed elements where offsetParent is always null.
        if (el.offsetParent !== null) return true;
        const rect = el.getBoundingClientRect();
        return rect.width > 0 && rect.height > 0;
      };

      const isExcluded = (el) => !!el.closest("[data-palette-exclude]");

      const allInputs = [...document.querySelectorAll("input, textarea, select")]
        .filter((el) => {
          if (paletteEl && paletteEl.contains(el)) return false;
          if (isExcluded(el)) return false;
          if (el.type && EXCLUDED_INPUT_TYPES.has(el.type)) return false;
          if (el.disabled) return false;
          return isVisible(el);
        });

      const fields = allInputs
        .filter((el) => el.type !== "checkbox" && el.type !== "radio")
        .map((el, i) => ({
          id: `focus_field_${i}`,
          el,
          label: this._getFieldLabel(el),
          section: this._getSectionForEl(el),
          kind: "field",
          inputType:
            el.tagName === "TEXTAREA"
              ? "textarea"
              : el.tagName === "SELECT"
                ? "select"
                : el.type || "text",
        }));

      const checkboxes = allInputs
        .filter((el) => el.type === "checkbox" || el.type === "radio")
        .map((el) => ({ el, label: this._getFieldLabel(el) }))
        .filter(({ label }) => label && label !== "Input field")
        .map(({ el, label }, i) => ({
          id: `focus_checkbox_${i}`,
          el,
          label,
          section: this._getSectionForEl(el),
          kind: "checkbox",
          inputType: el.type,
        }));

      // A row's actions menu is closed until clicked, so its commands would
      // never pass the visibility check below — yet they are exactly what
      // someone reaches for the palette to run.
      //
      // Every row renders the same list, so an unqualified "Replay" would give
      // no way to tell which row it belonged to — and picking one menu
      // arbitrarily would silently run the wrong row's action. Each dropdown
      // therefore carries data-palette-scope naming its row, and the label is
      // qualified with it whenever the page holds more than one menu.
      const actionsMenuCount = document.querySelectorAll("[data-actions-menu]").length;

      const scopeFor = (el) => {
        if (actionsMenuCount < 2) return null;
        const scoped = el.closest(".actions-dropdown[data-palette-scope]");
        return scoped ? scoped.dataset.paletteScope : null;
      };

      // A label that already names its row ("Actions for checkout") is
      // left as it is.
      const qualify = (label, el) => {
        const scope = scopeFor(el);
        if (!scope || label.toLowerCase().includes(scope.toLowerCase())) return label;
        return `${label} — ${scope}`;
      };

      const buttons = [...document.querySelectorAll("button:not([disabled])")]
        .filter((el) => {
          if (paletteEl && paletteEl.contains(el)) return false;
          if (isExcluded(el)) return false;
          if (el.closest("[data-actions-menu]")) return !!this._getButtonLabel(el);

          // data-palette-action marks explicitly palette-managed buttons that
          // bypass the visibility check (e.g. the hidden filter toggle button).
          // The sidebar shows either the main menu or the page's sections,
          // and is a closed drawer on a phone (`data-palette-collapsed`).
          if (
            !isVisible(el) &&
            !("paletteAction" in el.dataset) &&
            !el.closest("[data-palette-collapsed]")
          )
            return false;
          return !!this._getButtonLabel(el);
        })
        .map((el, i) => {
          const isPagination = !!el.closest("[data-palette-pagination]");
          // A disclosure (a tree node's toggle, say) carries aria-expanded, and
          // shows the same expand/collapse arrow as an expandable row rather
          // than whatever icon it holds.
          const expanded = el.getAttribute("aria-expanded");
          const disclosure = !isPagination && (expanded === "true" || expanded === "false");
          return {
            id: `focus_button_${i}`,
            el,
            label: qualify(this._getButtonLabel(el), el),
            section: this._getSectionForEl(el),
            iconClass: disclosure ? null : this._extractIconClass(el),
            shortcut: this._shortcutFor(el),
            order: el.dataset.paletteOrder ? parseInt(el.dataset.paletteOrder, 10) : 0,
            kind: isPagination
              ? "pagination"
              : disclosure
                ? expanded === "true" ? "collapse" : "expand"
                : "button",
            inputType: isPagination ? "pagination" : "button",
          };
        });

      const links = [...document.querySelectorAll("a[href]")]
        .filter((el) => {
          if (paletteEl && paletteEl.contains(el)) return false;
          if (isExcluded(el)) return false;
          const href = el.getAttribute("href");
          if (!href || href === "#") return false;
          // Same exception as the buttons above: a menu item rendered as a
          // link (pipelines' "Edit") sits in a menu that is hidden until
          // clicked, and would otherwise be the one item the palette dropped.
          // The sidebar's links stay listed while they do not show
          // (`data-palette-collapsed`, Components.Sidebar).
          if (
            !isVisible(el) &&
            !el.closest("[data-actions-menu]") &&
            !el.closest("[data-palette-collapsed]")
          )
            return false;
          return !!this._getLinkLabel(el);
        })
        .map((el, i) => ({
          id: `focus_link_${i}`,
          el,
          label: qualify(this._getLinkLabel(el), el),
          section: this._getSectionForEl(el),
          iconClass: this._extractIconClass(el),
          shortcut: this._shortcutFor(el),
          order: el.dataset.paletteOrder ? parseInt(el.dataset.paletteOrder, 10) : 0,
          kind: "link",
          inputType: "link",
        }));

      // Expandable table rows — scan .main-row-content divs for expand/collapse
      const expandableRows = [...document.querySelectorAll(".main-row-content")]
        .filter((el) => {
          if (paletteEl && paletteEl.contains(el)) return false;
          if (isExcluded(el)) return false;
          return isVisible(el);
        })
        .map((el, i) => {
          const rowWrapper = el.closest("[data-row-id]");
          const isExpanded = rowWrapper?.dataset.expanded === "true";

          const label = rowLabel(el) || `Row ${i + 1}`;

          return {
            id: `focus_expand_${i}`,
            el,
            label: `${isExpanded ? "Collapse" : "Expand"}: ${label}`,
            section: this._getSectionForEl(el),
            kind: isExpanded ? "collapse" : "expand",
            inputType: "row",
          };
        });

      // Simple table rows — scan [data-palette-row] divs (non-navigable rows in alternera_simple_table)
      const simpleRows = [...document.querySelectorAll("[data-palette-row]")]
        .filter((el) => {
          if (paletteEl && paletteEl.contains(el)) return false;
          if (isExcluded(el)) return false;
          return isVisible(el);
        })
        .map((el, i) => {
          let label = `Row ${i + 1}`;
          const firstCell = el.querySelector("[data-col-id]");
          if (firstCell) {
            const clone = firstCell.cloneNode(true);
            clone
              .querySelectorAll("input, .sr-only, [aria-hidden='true']")
              .forEach((n) => n.remove());
            const text = clone.textContent.replace(/\s+/g, " ").trim();
            if (text && text.length > 0 && text.length < 80) label = text;
          }

          return {
            id: `focus_row_${i}`,
            el,
            label,
            section: this._getSectionForEl(el),
            kind: "row",
            inputType: "row",
          };
        });

      // What is on top: a popover (a dialog that is not modal, such as the
      // Workbench switcher) over the topmost modal (a page's dialog, the
      // Workbench) over the page. Their items go first (a stable sort) and
      // lead their sections. While a modal is open the page under it is left
      // out, as it cannot be clicked: only what stays usable beside it
      // remains, the header's navigation and actions, the Docs entries and
      // the Workbench's Switch Workbench entries (`data-palette-global`).
      // The assistant sidebar is never listed (`data-palette-exclude`).
      const all = layer(
        [...links, ...buttons, ...fields, ...checkboxes, ...expandableRows, ...simpleRows],
        openDialogs(paletteEl),
        (el) => !!el.closest("[data-palette-global]"),
      );

      return dedupe(all, qualifiers);
    },

    // Returns focus items grouped by section for the current query.
    // Sections ordered by priority: Navigation, Actions, then remaining in DOM order.
    // When the query starts with "/" only Navigation items are returned, and with
    // ">" (toggled by Tab) only Actions.
    navFilterActive() {
      return this.query.startsWith("/");
    },

    actionsFilterActive() {
      return this.query.startsWith(">");
    },

    filtersFilterActive() {
      return this.query.startsWith(",");
    },

    rowsFilterActive() {
      return this.query.startsWith(".");
    },

    getSections() {
      const raw = this.query.trim();
      if (this._sectionsCacheQuery === raw && this._sectionsCache !== null) {
        return this._sectionsCache;
      }
      // items may be null on initial render (palette closed) or after a DOM change.
      // Returning [] avoids a TypeError and renders cleanly as "No matching items".
      if (!this.items) return [];

      const navOnly = raw.startsWith("/");
      const actionsOnly = raw.startsWith(">");
      const filtersOnly = raw.startsWith(",");
      const rowsOnly = raw.startsWith(".");
      const q = (navOnly || actionsOnly || filtersOnly || rowsOnly ? raw.slice(1) : raw)
        .toLowerCase()
        .trim();

      const source = navOnly
        ? this.items.filter((item) => item.section === "Navigation")
        : actionsOnly
          ? this.items.filter((item) => item.section === "Actions")
          : filtersOnly
            ? this.items.filter((item) => item.section === "Filters")
            : rowsOnly
              ? this.items.filter((item) =>
                  item.section !== "Actions" &&
                  (item.el && item.el.closest("[data-palette-table], [data-palette-pagination]"))
                )
              : this.items;

      const filtered = source.filter(
        (item) => !q || fuzzyMatch(q, item.label.toLowerCase())
      );

      const map = new Map();
      const order = [];
      for (const item of filtered) {
        const s = item.section ?? null;
        if (!map.has(s)) {
          map.set(s, []);
          order.push(s);
        }
        map.get(s).push(item);
      }

      // An open dialog's sections first (a popover's, then the modal's),
      // then Navigation, Actions and Filters, then the page's regions; each
      // group in page order: where each section's first element is. The items come grouped by kind (links, then buttons, then
      // fields), so the order they arrive in would put a region holding one
      // link before the regions above it.
      const PRIORITY = ["Navigation", "Actions", "Filters"];
      const firstEl = (s) =>
        map.get(s).reduce((first, item) =>
          first && !(item.el.compareDocumentPosition(first) & Node.DOCUMENT_POSITION_FOLLOWING)
            ? first
            : item.el, null);
      const byPage = (a, b) =>
        firstEl(a).compareDocumentPosition(firstEl(b)) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1;
      const rankOf = (s) => Math.max(...map.get(s).map((item) => item.rank));
      const onTop = order
        .filter((s) => rankOf(s) > 0)
        .sort((a, b) => rankOf(b) - rankOf(a) || byPage(a, b));
      const prioritized = PRIORITY.filter((s) => map.has(s) && !onTop.includes(s));
      const rest = order.filter((s) => !PRIORITY.includes(s) && !onTop.includes(s)).sort(byPage);

      // Sort items within each section: an open modal's first, pagination last,
      // then by data-palette-order, then as on the page (a flow's steps in
      // the flow's order, rather than its links before its buttons).
      for (const [, items] of map) {
        items.sort((a, b) => {
          if (a.modal !== b.modal) return a.modal ? -1 : 1;
          const aLast = a.kind === "pagination" ? 1 : 0;
          const bLast = b.kind === "pagination" ? 1 : 0;
          if (aLast !== bLast) return aLast - bLast;
          const byOrder = (a.order ?? 0) - (b.order ?? 0);
          if (byOrder !== 0 || a.el === b.el) return byOrder;
          return a.el.compareDocumentPosition(b.el) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1;
        });
      }

      const sectionShortcut = (name, items) => {
        if (name === "Navigation") return "/";
        if (name === "Actions") return "Tab";
        if (name === "Filters") return ",";
        if (items.some((i) => i.kind === "expand" || i.kind === "collapse" || i.kind === "row"))
          return ".";
        return null;
      };

      // Stamp a flat visible index on each item so isActive() avoids DOM queries.
      let globalIdx = 0;
      const result = [...onTop, ...prioritized, ...rest].map((name) => {
        const sectionItems = map.get(name).map((item) => ({ ...item, _idx: globalIdx++ }));
        return { name, shortcut: sectionShortcut(name, sectionItems), items: sectionItems };
      });
      this._sectionsCacheQuery = raw;
      this._sectionsCache = result;
      return result;
    },

    _getFieldLabel(el) {
      if (el.dataset.paletteLabel) return el.dataset.paletteLabel;
      if (el.id) {
        // el.id may contain CSS-special characters (e.g. ".", "[", "]") that make the
        // selector invalid. Wrap in try/catch to avoid a SyntaxError crash.
        try {
          const label = document.querySelector(`label[for="${el.id}"]`);
          if (label) return label.textContent.trim();
        } catch (_) { /* invalid selector — skip */ }
      }

      const ariaLabel = el.getAttribute("aria-label");
      if (ariaLabel) return ariaLabel;
      const labelledby = el.getAttribute("aria-labelledby");
      if (labelledby) {
        const lEl = document.getElementById(labelledby);
        if (lEl) return lEl.textContent.trim();
      }

      const parentLabel = el.closest("label");
      if (parentLabel) {
        const clone = parentLabel.cloneNode(true);
        clone.querySelectorAll("input, select, textarea").forEach((n) => n.remove());
        const itemText = clone.textContent.trim();
        if (itemText) {
          const groupLabel = this._findGroupLabel(parentLabel);
          return groupLabel ? `${groupLabel}: ${itemText}` : itemText;
        }
      }

      const nearbyLabel = this._findGroupLabel(el);
      if (nearbyLabel) return nearbyLabel;

      const row = el.closest("tr");
      if (row) {
        const firstCell = row.querySelector("td");
        if (firstCell) {
          const clone = firstCell.cloneNode(true);
          clone.querySelectorAll("input, .sr-only, [aria-hidden='true']").forEach((n) => n.remove());
          const cellText = clone.textContent.replace(/\s+/g, " ").trim();
          if (cellText && cellText.length < 60) return cellText;
        }
      }

      const fieldset = el.closest("fieldset");
      if (fieldset) {
        const legend = fieldset.querySelector("legend");
        if (legend) {
          const legendText = legend.textContent.trim();
          if (legendText) return legendText;
        }
      }

      if (el.placeholder) return el.placeholder;

      if (el.name) {
        return (
          el.name
            .replace(/\[.*?\]/g, "")
            .replace(/[_-]/g, " ")
            .replace(/\s+/g, " ")
            .trim() || "field"
        );
      }

      return "Input field";
    },

    _findGroupLabel(el) {
      let node = el.parentElement;
      for (let i = 0; i < 6 && node && node !== document.body; i++) {
        const labels = [...node.querySelectorAll(":scope > label")];
        for (const lbl of labels) {
          if (!lbl.contains(el) && !lbl.querySelector("input, select, textarea")) {
            const text = lbl.textContent.trim();
            if (text) return text;
          }
        }
        node = node.parentElement;
      }
      return null;
    },

    _getButtonLabel(el) {
      // A control whose accessible name is a setting rather than an action
      // (an on/off switch: "Pipeline on: X") says what a click does here.
      const paletteLabel = el.getAttribute("data-palette-label");
      if (paletteLabel) return paletteLabel;

      // A disclosure whose text flips with it in CSS (Show more / Show less,
      // both in the DOM) names what it opens; the label follows its state.
      const disclosure = el.getAttribute("data-palette-disclosure");
      if (disclosure) {
        const open = el.getAttribute("aria-expanded") === "true";
        return `${open ? "Collapse" : "Expand"}: ${disclosure}`;
      }

      const ariaLabel = el.getAttribute("aria-label");
      if (ariaLabel) return ariaLabel;

      const labelledby = el.getAttribute("aria-labelledby");
      if (labelledby) {
        const lEl = document.getElementById(labelledby);
        if (lEl) return lEl.textContent.trim();
      }

      const tooltip =
        el.getAttribute("phx-tooltip") || el.getAttribute("data-tooltip");
      if (tooltip) return tooltip;

      const clone = el.cloneNode(true);
      clone.querySelectorAll(".sr-only, [aria-hidden='true']").forEach((n) => n.remove());
      const text = clone.textContent.replace(/\s+/g, " ").trim();
      if (text && text.length > 0 && text.length < 80) return text;

      const title = el.getAttribute("title");
      if (title) return title;

      // An icon button whose only name is screen-reader text, e.g. a toolbar
      // button whose label stays sr-only until the toolbar is wide enough.
      const named = el.cloneNode(true);
      named.querySelectorAll("[aria-hidden='true']").forEach((n) => n.remove());
      const srText = named.textContent.replace(/\s+/g, " ").trim();
      if (srText && srText.length < 80) return srText;

      return null;
    },

    _getLinkLabel(el) {
      const ariaLabel = el.getAttribute("aria-label");
      if (ariaLabel) return ariaLabel;

      const clone = el.cloneNode(true);
      clone.querySelectorAll(".sr-only, [aria-hidden='true']").forEach((n) => n.remove());
      const text = clone.textContent.replace(/\s+/g, " ").trim();
      if (text && text.length > 0 && text.length < 80) return text;

      const title = el.getAttribute("title");
      if (title) return title;

      return null;
    },

    _extractIconClass(el) {
      const spans = el.querySelectorAll("span");
      for (const span of spans) {
        const heroClass = [...span.classList].find((c) => c.startsWith("hero-"));
        // Validate that the class is a safe hero-icon identifier before using it in
        // x-bind:class. CSS class names from classList are server-rendered and cannot
        // contain "<" or ">" by definition, but we narrow further to known-safe characters.
        if (heroClass && /^hero-[\w-]+$/.test(heroClass)) return heroClass;
      }
      return null;
    },

    // data-shortcut as rendered, with "Mod" resolved to this platform's key:
    // Cmd+Enter on a mac is Ctrl+Enter elsewhere, which the server cannot know.
    _shortcutFor(el) {
      const hint = el.dataset.shortcut;
      if (!hint) return null;
      return hint.replace(/\bMod\b/, this.isMac ? "⌘" : "Ctrl");
    },

    selectItem(item) {
      this.close();
      this.$nextTick(() => {
        if (item.kind === "row") {
          // Non-navigable simple table row: focus the first link or button inside it.
          if (!document.contains(item.el)) return;
          item.el.scrollIntoView({ block: "nearest" });
          const firstInteractive = item.el.querySelector("a[href], button:not([disabled])");
          if (firstInteractive) firstInteractive.focus();
        } else if (
          item.kind === "button" ||
          item.kind === "link" ||
          item.kind === "checkbox" ||
          item.kind === "expand" ||
          item.kind === "collapse" ||
          item.kind === "pagination"
        ) {
          // Guard against stale element references: LiveView can patch and replace
          // DOM nodes while the palette is open (especially on the Monitor page).
          // Clicking a detached node is a silent no-op, so we skip it.
          if (!document.contains(item.el)) return;
          item.el.click();
          const focusTarget = item.el.dataset.focusTarget;
          if (focusTarget) {
            // Cancel any in-flight focus attempt from a previous selectItem call.
            let cancelled = false;
            const prevCancel = this._focusCancelFn;
            if (prevCancel) prevCancel();
            this._focusCancelFn = () => { cancelled = true; };

            // Try immediately (covers same-tick DOM availability), then once more
            // after 500ms to handle LiveView navigation round-trips.
            const tryFocus = () => {
              if (cancelled || this.open) return;
              try {
                const target = document.querySelector(focusTarget);
                if (target) { target.focus(); return; }
              } catch (_) { return; } // invalid selector — ignore
              setTimeout(() => {
                if (cancelled || this.open) return;
                try {
                  const target = document.querySelector(focusTarget);
                  if (target) target.focus();
                  else console.warn("[CommandPalette] tryFocus: target not found:", focusTarget);
                } catch (_) {}
              }, 500);
            };
            tryFocus();
          }
        } else {
          item.el.focus();
          if (typeof item.el.select === "function") item.el.select();
        }
      });
    },

    // ── Keyboard navigation ──────────────────────────────────────────────────

    visibleCount() {
      return this.getSections().reduce((n, g) => n + g.items.length, 0);
    },

    // Used only for scroll-into-view after keyboard navigation — not for isActive.
    _visibleDomItems() {
      return [...document.querySelectorAll("#palette-commands-list [data-cmd]")];
    },

    isActive(item) {
      return item._idx === this.activeIndex;
    },

    moveDown() {
      const count = this.visibleCount();
      if (count === 0) return;
      this.activeIndex = (this.activeIndex + 1) % count;
      this.$nextTick(() => this._visibleDomItems()[this.activeIndex]?.scrollIntoView({ block: "nearest" }));
    },

    moveUp() {
      const count = this.visibleCount();
      if (count === 0) return;
      this.activeIndex = (this.activeIndex - 1 + count) % count;
      this.$nextTick(() => this._visibleDomItems()[this.activeIndex]?.scrollIntoView({ block: "nearest" }));
    },

    executeActive() {
      const sections = this.getSections();
      for (const { items } of sections) {
        for (const item of items) {
          if (item._idx === this.activeIndex) {
            this.selectItem(item);
            return;
          }
        }
      }
    },

    // ── Template bindings ────────────────────────────────────────────────────
    // Alpine runs on its CSP build, which evaluates a dotted path only: no
    // operators, no call arguments. A path that ends on a function calls it
    // with the component as `this` (x-for's `group` and `item` included) and,
    // from x-on, the event as its argument. Anything more lives here.

    onQueryInput(event) {
      this.query = event.target.value;
    },

    noMatches() {
      return this.visibleCount() === 0;
    },

    groupName() {
      return this.group.name || "";
    },

    groupShortcut() {
      return this.group.shortcut || "";
    },

    itemLabelLower() {
      return this.item.label.toLowerCase();
    },

    itemRowClass() {
      return this.isActive(this.item) ? "bg-blue-50 dark:bg-blue-900/30" : "";
    },

    selectThisItem() {
      this.selectItem(this.item);
    },

    itemHasIcon() {
      return !!this.item.iconClass;
    },

    itemIconClass() {
      return (this.item.iconClass || "") + " w-4 h-4 flex-shrink-0";
    },

    itemIsPlainField() {
      return !this.item.iconClass && this.item.kind === "field";
    },

    itemIsPlainButton() {
      return !this.item.iconClass && this.item.kind === "button";
    },

    itemIsPlainLink() {
      return !this.item.iconClass && this.item.kind === "link";
    },

    itemIsCheckbox() {
      return this.item.kind === "checkbox";
    },

    itemIsExpand() {
      return this.item.kind === "expand";
    },

    itemIsCollapse() {
      return this.item.kind === "collapse";
    },

    itemShortcut() {
      return this.item.shortcut || "";
    },

    itemHasNoShortcut() {
      return !this.item.shortcut;
    },

    itemInputType() {
      return this.item.inputType || "";
    },

    toggleHint() {
      return this.isMac ? "⌘ K" : "Ctrl K";
    },
  };
}

// The header's palette button, a component of its own (it sits outside the
// palette). Registered as Alpine.data('paletteButton', paletteButtonData).
export function paletteButtonData() {
  return {
    isMac: window.Alternera?.isMac,

    requestPalette() {
      this.$dispatch("palette:open");
    },

    shortcutLabel() {
      return this.isMac ? "⌘K" : "Ctrl K";
    },
  };
}

// LiveView hook — dispatches palette:dom-changed after each LiveView patch so the
// palette scanner picks up new DOM elements. The panel itself has phx-update="ignore",
// so Alpine's x-show style is never reset by LiveView patches.
export const CommandPaletteHook = {
  updated() {
    // Debounce palette:dom-changed to avoid O(n) rescans on every streamed update.
    // On high-frequency pages (Monitor) LiveView patches dozens of times per second;
    // without debouncing each patch triggers a full _scanPageElements() call when
    // the palette is open. 150ms is short enough to feel responsive but collapses
    // burst updates into a single rescan.
    clearTimeout(this._domChangedTimer);
    this._domChangedTimer = setTimeout(() => {
      document.dispatchEvent(new CustomEvent("palette:dom-changed"));
    }, 150);
  },

  // A live navigation removes the palette inside the page container, and
  // Alpine's MutationObserver only destroys a removed node it initialised
  // itself — the container is not one, so the component's cleanups never run
  // and every navigation would leak a palette still listening on window.
  destroyed() {
    clearTimeout(this._domChangedTimer);
    window.Alpine?.destroyTree(this.el);
  },
};
