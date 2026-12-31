// The sidebar's own behaviour (Components.Sidebar, `#app-sidebar`): folding,
// the way between a page's sections and the main menu, and the drawer it is on
// a phone. How each state looks is CSS; this only sets the attributes.
//
//   html[data-sidebar="folded"]   the user folded it. Kept in localStorage
//                                 and set before first paint (root.html.heex).
//   #app-sidebar[data-menu]       a page with sections shows the main menu
//   #app-sidebar[data-open]       the drawer is open
//   #page-sections[data-list-folded]  the section's list shows its current
//                                 entry only. Kept in localStorage by title.
//   [data-sidebar-scroll][data-sliding]  the two are changing places, and
//   [data-leaving]                       the one that goes is still drawn
//
// A live navigation draws the sidebar anew, so where its menu was scrolled to
// is kept here and put back, and so is which of the two showed: a page picked
// in the main menu slides its own sections in over it.
//
// So it does on the way into a page from the one it is under (a row of a
// list), and out again on the way back (its "Back to …" row, its crumb, the
// browser's Back), whichever of the two each page shows. The new page's
// sidebar has none of the old one, so a copy is taken as the navigation starts.

const KEY = "alternera:sidebar";
// The titles of the lists folded to their current entry, a JSON array.
const LISTS = "alternera:sidebar-lists";
// From this width up the sidebar is no drawer (app.css).
const WIDE = "(width >= 48rem)";
const LEAVE = ["sidebar:close", "palette:open", "palette:open-with-prefix"];
// The slide between the main menu and a page's sections.
const SLIDE = { duration: 240, easing: "cubic-bezier(.2,.7,.2,1)" };
const STILL = "(prefers-reduced-motion: reduce)";
const scrolled = {};
let shown = null;
// What the page being left showed: a `copy()`, with the page's `path` and
// whether the navigation goes `back` to the page it is under.
let left = null;

export const folded = () => document.documentElement.dataset.sidebar === "folded";

export function setFolded(value) {
  if (value) document.documentElement.dataset.sidebar = "folded";
  else delete document.documentElement.dataset.sidebar;
  try {
    if (value) window.localStorage.setItem(KEY, "folded");
    else window.localStorage.removeItem(KEY);
  } catch (_e) {
    // Folded until the next reload only.
  }
}

function foldedLists() {
  try {
    const lists = JSON.parse(window.localStorage.getItem(LISTS) || "[]");
    return Array.isArray(lists) ? lists : [];
  } catch (_e) {
    return [];
  }
}

export default {
  mounted() {
    this.js().ignoreAttributes(this.el, ["data-menu", "data-open"]);
    this.fold = this.el.querySelector("[data-sidebar-fold]");
    this.body = this.el.querySelector("[data-sidebar-body]");
    this.list = this.el.querySelector("[data-sidebar-scroll]");
    // What lies beside the drawer, out of the keyboard's reach while it is
    // open. The attribute is this hook's: a patch must not take it off.
    this.beside = ["page-column", "assistant-sidebar"]
      .map((id) => document.getElementById(id))
      .filter(Boolean);
    this.beside.forEach((el) => this.js().ignoreAttributes(el, ["inert"]));
    if (this.fold) this.js().ignoreAttributes(this.fold, ["title", "aria-expanded"]);

    this.onClick = (event) => {
      if (!(event.target instanceof Element)) return;
      const view = event.target.closest("[data-sidebar-view]");
      if (view) return this.showMenu(view.dataset.sidebarView === "menu");
      if (event.target.closest("[data-sidebar-fold]")) return setFolded(!folded());
      if (event.target.closest("[data-sidebar-list-fold]")) return this.foldList();
      if (this.isHere(event)) {
        event.preventDefault();
        event.stopPropagation();
        return this.showMenu(false);
      }
      // A pick in the drawer closes it; a menu's trigger opens its menu there.
      if (event.target.closest("a[href], [phx-value-tab], [phx-value-kind]")) this.close();
    };
    this.el.addEventListener("click", this.onClick);

    // The Menu button and the backdrop are outside this element.
    this.onDocumentClick = (event) => {
      if (!(event.target instanceof Element)) return;
      if (event.target.closest("[data-sidebar-open]")) this.open();
      else if (event.target.closest("[data-sidebar-close]")) this.close(true);
    };
    document.addEventListener("click", this.onDocumentClick);

    this.onKeydown = (event) => {
      // A menu open in the drawer takes the key first (actions_dropdown.js,
      // tenant_switcher.js) and marks it as used.
      if (event.key === "Escape" && this.isOpen() && !event.defaultPrevented) this.close(true);
    };
    document.addEventListener("keydown", this.onKeydown);

    // The Workbench button (workbench.js stops its click), and the command
    // palette, which is in the page: it opens with the page in reach again.
    // Capture, to be before the palette notes where focus goes back to.
    this.onLeave = () => this.close(true);
    for (const type of LEAVE) window.addEventListener(type, this.onLeave, true);

    // Widened while open, it is a drawer no more.
    this.wide = window.matchMedia(WIDE);
    this.onWide = () => {
      if (this.wide.matches) this.close();
    };
    this.wide.addEventListener("change", this.onWide);

    this.path = window.location.pathname;
    this.onNavigate = ({ detail }) => {
      left = detail?.kind === "redirect" ? this.leaveFor(detail.to) : null;
    };
    window.addEventListener("phx:page-loading-start", this.onNavigate);
    // The browser's Back and Forward send no such event, and a popstate
    // listener would run after LiveView's own, which takes this page's hooks
    // down. The address is the new one by then, so the old is kept.
    this.onPop = ({ detail }) => {
      if (detail?.pop) left = detail.patch ? null : this.leaveFor(detail.href);
      this.path = window.location.pathname;
    };
    window.addEventListener("phx:navigate", this.onPop);

    this.onScroll = (event) => {
      if (event.target === this.scroller()) scrolled[this.view()] = event.target.scrollTop;
    };
    for (const el of [this.body, this.list]) {
      el.addEventListener("scroll", this.onScroll, { passive: true });
    }

    // Folded here, in another tab (root.html.heex) or by the server's patch.
    this.observer = new MutationObserver(() => this.sync());
    this.observer.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-sidebar"],
    });

    this.sync();
    const from = left;
    left = null;
    if (!from?.back && shown === "menu" && this.view() === "sections") {
      // Never painted: the menu as it was left, to slide from.
      this.el.dataset.menu = "";
      this.restoreScroll();
      this.show(false);
    } else {
      this.restoreScroll();
      shown = this.view();
      if (from && (from.back || this.leadsBack(from.path))) this.slideOver(from);
    }
  },

  updated() {
    this.sync();
  },

  destroyed() {
    this.endSlide();
    document.removeEventListener("click", this.onDocumentClick);
    document.removeEventListener("keydown", this.onKeydown);
    window.removeEventListener("phx:page-loading-start", this.onNavigate);
    window.removeEventListener("phx:navigate", this.onPop);
    for (const type of LEAVE) window.removeEventListener(type, this.onLeave, true);
    this.wide.removeEventListener("change", this.onWide);
    this.observer.disconnect();
    this.setInert(false);
    delete document.documentElement.dataset.sidebarDrawer;
  },

  view() {
    return this.el.dataset.view === "sections" && !("menu" in this.el.dataset) ? "sections" : "menu";
  },

  // A press on the main menu's current entry, on a page that has sections: it
  // brings those back and leaves the page as it is, unsaved edits and all. A
  // shortcut's or the palette's click (not trusted) follows the link, and so
  // does one for a new tab.
  isHere(event) {
    if (!event.isTrusted || event.metaKey || event.ctrlKey || event.shiftKey) return false;
    if (this.el.dataset.view !== "sections" || this.view() !== "menu") return false;
    return !!event.target.closest('.alternera-sidebar-link[aria-current="page"]');
  },

  // The part that scrolls: in a short window the foot goes with the list.
  scroller() {
    return getComputedStyle(this.body).overflowY === "auto" ? this.body : this.list;
  },

  showMenu(menu) {
    this.show(menu);
    // The row that was pressed is gone: the keyboard goes on from the one that
    // leads back.
    const next = menu
      ? this.el.querySelector(
          '.alternera-sidebar-link[aria-current="page"]:not(#page-sections *)',
        )
      : this.el.querySelector("#sidebar-main-menu");
    if (next) next.focus({ preventScroll: true });
  },

  show(menu) {
    this.endSlide();
    const was = this.view();
    const leaving = this.level(was);
    const from = leaving && leaving.getBoundingClientRect();
    if (menu) this.el.dataset.menu = "";
    else delete this.el.dataset.menu;
    this.restoreScroll();
    shown = this.view();
    if (from && this.view() !== was) this.slide(leaving, from);
  },

  level(view) {
    return this.el.querySelector(view === "menu" ? "#main-nav-links" : "#page-sections");
  },

  // The sections lie over the menu: they come in from the right and leave
  // the same way, while the menu moves a third as far and fades. Everything
  // else is in its final state before this starts. What an animation can hold
  // still (place and size) is in its keyframes and not in a style attribute,
  // which a patch in the middle of the slide would take off.
  slide(leaving, from) {
    if (document.hidden || window.matchMedia(STILL).matches) return;
    const arriving = this.level(this.view());
    if (!arriving) return;
    this.js().ignoreAttributes(this.list, ["data-sliding"]);
    for (const el of [leaving, arriving]) {
      this.js().ignoreAttributes(el, ["data-leaving", "inert"]);
    }
    this.list.dataset.sliding = "";
    leaving.dataset.leaving = "";
    leaving.inert = true;

    // Where it was on the screen, also when the two are scrolled differently.
    const origin = leaving.getBoundingClientRect();
    const sections = this.level("sections");
    const menu = this.level("menu");
    // The sections reach the end of the list, or a longer menu shows below
    // them; the one that leaves ends there, or the list would scroll for it.
    const end = this.list.getBoundingClientRect().bottom;
    const held = {
      top: `${from.top - origin.top}px`,
      width: `${from.width}px`,
      maxHeight: `${Math.max(0, end - from.top)}px`,
    };
    // The list's own padding comes below the one that arrives.
    const covered =
      sections === leaving
        ? end - from.top
        : end -
          parseFloat(getComputedStyle(this.list).paddingBottom) -
          sections.getBoundingClientRect().top;
    const cover = { minHeight: `${Math.max(0, covered)}px` };

    const over = [{ transform: "translateX(calc(100% + 0.625rem))" }, { transform: "none" }];
    const under = [
      { transform: "translateX(-33%)", opacity: 0 },
      { transform: "none", opacity: 1 },
    ];
    const run = (el, frames) => el.animate(frames, { ...SLIDE, fill: "both" });
    const move = (el, frames) => run(el, el === leaving ? [...frames].reverse() : frames);
    const hold = (el, still) => run(el, [still, still]);
    // Moved and held apart: a place or a size in the same animation takes the
    // movement off the compositor, and a new page is busy while this runs.
    this.sliding = [
      move(sections, over),
      move(menu, under),
      hold(sections, cover),
      hold(leaving, held),
    ];
    this.sliding[0].onfinish = () => this.endSlide();
  },

  // Whether `to` is the page this one is under.
  leadsBack(to) {
    const back = this.el.querySelector("#sidebar-back, #sidebar-menu-back");
    if (!back || !to) return false;
    return new URL(to, window.location.href).pathname === new URL(back.href).pathname;
  },

  leaveFor(to) {
    const copy = this.copy();
    return copy && { ...copy, path: this.path, back: this.leadsBack(to) };
  },

  // The level on show, as it is on the screen, without its ids.
  copy() {
    const level = this.level(this.view());
    if (!level || !this.wide.matches) return null;
    const node = level.cloneNode(true);
    for (const el of [node, ...node.querySelectorAll("[id]")]) el.removeAttribute("id");
    return { node, top: level.getBoundingClientRect().top };
  },

  // `slide` between this page's level and `from`, the one of the page left:
  // two copies, laid over the sidebar outside the page, where no patch takes
  // them away.
  slideOver(from) {
    if (document.hidden || !this.wide.matches || window.matchMedia(STILL).matches) return;
    const box = this.list.getBoundingClientRect();
    const arriving = this.copy();
    if (!arriving || !box.width) return;

    const clip = document.createElement("div");
    // A shell, as around the sidebar itself: what folds it (`folded`, app.css).
    clip.className = "alternera-sidebar-ghost alternera-shell";
    if (this.el.closest("[data-assistant]")) clip.dataset.assistant = "";
    clip.inert = true;
    clip.dataset.paletteExclude = "";
    const place = { top: box.top, left: box.left, width: box.width, height: box.height };
    for (const [side, px] of Object.entries(place)) clip.style[side] = `${px}px`;
    const [under, over] = (from.back ? [arriving, from] : [from, arriving]).map(({ node, top }) => {
      const sheet = document.createElement("div");
      node.style.display = "block";
      node.style.marginTop = `${top - box.top}px`;
      sheet.append(node);
      clip.append(sheet);
      return sheet;
    });
    document.body.append(clip);

    this.ghost = clip;
    const move = (el, frames) =>
      el.animate(from.back ? [...frames].reverse() : frames, { ...SLIDE, fill: "both" });
    this.sliding = [
      move(over, [{ transform: "translateX(100%)" }, { transform: "none" }]),
      move(under, [
        { transform: "none", opacity: 1 },
        { transform: "translateX(-33%)", opacity: 0 },
      ]),
    ];
    this.sliding[0].onfinish = () => this.endSlide();
  },

  endSlide() {
    if (!this.sliding) return;
    this.ghost?.remove();
    this.ghost = null;
    for (const animation of this.sliding) {
      animation.onfinish = null;
      animation.cancel();
    }
    this.sliding = null;
    delete this.list.dataset.sliding;
    for (const el of [this.level("menu"), this.level("sections")]) {
      if (!el) continue;
      delete el.dataset.leaving;
      el.inert = false;
    }
  },

  restoreScroll() {
    const scroller = this.scroller();
    scroller.scrollTop = scrolled[this.view()] || 0;
    const list = this.view() === "menu" ? "#main-nav-links" : "#page-sections";
    const current = this.el.querySelector(`${list} [aria-current="page"]`);
    if (!current) return;
    const box = scroller.getBoundingClientRect();
    const row = current.getBoundingClientRect();
    if (row.top < box.top || row.bottom > box.bottom) {
      scroller.scrollTop += row.top - box.top - box.height / 2;
    }
  },

  foldList() {
    const sections = this.el.querySelector("#page-sections");
    const title = this.el.querySelector("[data-sidebar-list-fold]").dataset.sidebarListFold;
    const fold = !("listFolded" in sections.dataset);
    this.markList(fold);
    try {
      const others = foldedLists().filter((list) => list !== title);
      window.localStorage.setItem(LISTS, JSON.stringify(fold ? [...others, title] : others));
    } catch (_e) {
      // Folded until the page is left only.
    }
  },

  markList(fold) {
    const button = this.el.querySelector("[data-sidebar-list-fold]");
    this.el.querySelector("#page-sections").toggleAttribute("data-list-folded", fold);
    button.title = fold ? "Show the whole list" : "Show only the current one";
    button.setAttribute("aria-expanded", String(!fold));
  },

  // What the fold button does next, and the current section's name in the
  // page's bar, where it shows while the sidebar is folded or a drawer. Not
  // when the page has that name itself (People).
  sync() {
    // A patch puts the server's attributes back: folded is known here only.
    const list = this.el.querySelector("[data-sidebar-list-fold]");
    if (list) this.markList(foldedLists().includes(list.dataset.sidebarListFold));
    if (this.fold) {
      this.fold.title = folded() ? "Unfold the sidebar" : "Fold the sidebar";
      this.fold.setAttribute("aria-expanded", String(!folded()));
    }
    const label = document.getElementById("page-bar-section");
    const current = this.el.querySelector('#page-sections [aria-current="page"]');
    const name = current ? current.dataset.label : "";
    const heading = document.querySelector("#page-bar h1");
    const text = heading && heading.textContent.trim() === name ? "" : name;
    if (label && label.textContent !== text) label.textContent = text;
  },

  isOpen() {
    return "open" in this.el.dataset;
  },

  open() {
    this.el.dataset.open = "";
    // Holds the page still behind the drawer (app.css).
    document.documentElement.dataset.sidebarDrawer = "open";
    this.toggle(true);
    this.setInert(true);
    const first = this.el.querySelector("a[href], button");
    if (first) first.focus({ preventScroll: true });
  },

  close(refocus = false) {
    if (!this.isOpen()) return;
    delete this.el.dataset.open;
    delete document.documentElement.dataset.sidebarDrawer;
    this.setInert(false);
    const button = this.toggle(false);
    if (refocus && button) button.focus();
  },

  setInert(inert) {
    this.beside.forEach((el) => (el.inert = inert));
  },

  toggle(open) {
    const button = document.getElementById("main-nav-toggle");
    if (button) button.setAttribute("aria-expanded", String(open));
    return button;
  },
};
