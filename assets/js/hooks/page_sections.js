// A page of stacked sections (the tenant page's groups, TenantShow.Groups).
//
// - A section further down is a placeholder (`data-load`) until it comes
//   near the window; then the server is asked for it (`load_section`).
// - The sidebar marks the section in view. The entries are the server's, so
//   the mark is set with this.js(), which LiveView keeps across its patches.
// - The server names a section or a field to bring into view. Sections above
//   it may still load and push it away, so it is held in place until the user
//   scrolls, types or clicks, or the page has kept its size for a moment.
//
// `data-sections` is `[[section id, DOM id it starts at], …]`; `data-active`
// the section the address names; `data-nav` the sidebar list's id.
const HOLD_MS = 2500;
const LONGEST_HOLD_MS = 15000;
const NEAR = "600px 0px";
const HANDS = ["wheel", "touchmove", "pointerdown", "keydown"];

// A wrapper that is `display: contents` has no box: what is in it has.
function boxed(el) {
  if (!el || el.getClientRects().length > 0) return el;
  return Array.from(el.querySelectorAll("*")).find((child) => child.getClientRects().length > 0) || null;
}

export default {
  mounted() {
    this.loader = new IntersectionObserver(
      (entries) =>
        entries.forEach((entry) => {
          if (!entry.isIntersecting) return;
          this.load(entry.target);
        }),
      { rootMargin: NEAR },
    );
    this.size = new ResizeObserver(() => this.holdOn());
    this.size.observe(this.el);

    this.onScroll = () => {
      this.frame ||= requestAnimationFrame(() => {
        this.frame = null;
        if (!this.held) this.markInView();
      });
    };
    this.letGo = () => (this.held = null);
    window.addEventListener("scroll", this.onScroll, { passive: true });
    HANDS.forEach((name) => window.addEventListener(name, this.letGo, { passive: true }));

    this.handleEvent("sections:show", ({ section }) => this.showSection(section));
    this.handleEvent("settings:reveal", (setting) => this.reveal(setting));

    this.active = this.el.dataset.active;
    this.mark(this.active);
    this.watch();
  },

  updated() {
    if (this.active !== this.el.dataset.active) {
      this.active = this.el.dataset.active;
      this.mark(this.active);
    }
    this.watch();
    this.keep();
  },

  // Asked for while the connection was down, a section was not sent.
  reconnected() {
    this.watch();
  },

  destroyed() {
    this.loader.disconnect();
    this.size.disconnect();
    clearTimeout(this.holdTimer);
    cancelAnimationFrame(this.frame);
    window.removeEventListener("scroll", this.onScroll);
    HANDS.forEach((name) => window.removeEventListener(name, this.letGo));
  },

  watch() {
    this.el.querySelectorAll("[data-load]").forEach((el) => this.loader.observe(el));
  },

  load(el) {
    this.loader.unobserve(el);
    // Refused while disconnected: `reconnected` observes it again.
    this.pushEvent("load_section", { tab: el.dataset.load })?.catch?.(() => {});
  },

  sections() {
    return JSON.parse(this.el.dataset.sections || "[]");
  },

  // The height the page's bar and the find box cover at the top.
  covered() {
    const box = document.getElementById("settings-find");
    return box ? box.offsetHeight + (parseFloat(getComputedStyle(box).top) || 0) : 0;
  },

  // The last section that starts at or before `el` in the page.
  sectionOf(el) {
    let found = this.active;
    this.sections().forEach(([section, anchor]) => {
      const start = document.getElementById(anchor);
      if (!start) return;
      const place = start.compareDocumentPosition(el);
      if (start === el || place & Node.DOCUMENT_POSITION_FOLLOWING) found = section;
    });
    return found;
  },

  mark(section) {
    document.querySelectorAll(`#${CSS.escape(this.el.dataset.nav)} [data-nested-entry]`).forEach((entry) => {
      const current = entry.dataset.nestedEntry === section;
      if (current === (entry.getAttribute("aria-current") === "page")) return;
      if (current) this.js().setAttribute(entry, "aria-current", "page");
      else this.js().removeAttribute(entry, "aria-current");
    });
  },

  // The last section that starts above the line under the find box; at the
  // page's end the last one, which may be too short to reach it.
  markInView() {
    if (this.el.offsetParent === null) return;
    const line = this.covered() + 48;
    const page = document.documentElement;
    const atEnd = window.scrollY > 0 && window.innerHeight + window.scrollY >= page.scrollHeight - 2;
    let current = null;
    this.sections().forEach(([section, anchor]) => {
      const el = boxed(document.getElementById(anchor));
      if (!el || el.getClientRects().length === 0) return;
      if (current === null || atEnd || el.getBoundingClientRect().top <= line) current = section;
    });
    if (current) this.mark(current);
  },

  showSection(section) {
    const sections = this.sections();
    const index = sections.findIndex(([id]) => id === section);
    if (index < 0) return;
    this.mark(section);
    if (index === 0) {
      this.held = null;
      window.scrollTo({ top: 0 });
      return;
    }
    this.hold(() => boxed(document.getElementById(sections[index][1])), "start");
  },

  // A result picked in Find a setting: its field, or else its card, into view
  // with a flash, and the focus there. Its section may still be loading, so
  // look for a while.
  reveal({ field, card }) {
    const deadline = performance.now() + 3000;
    const look = () => {
      const row = field && document.querySelector(`[data-setting~="${CSS.escape(field)}"]`);
      const target = boxed(row || (card && document.getElementById(card)));
      if (!target || (field && !row && performance.now() < deadline - 2000)) {
        if (performance.now() < deadline) requestAnimationFrame(look);
        return;
      }
      const control =
        row && row.querySelector("input:not([type=hidden]):not(:disabled), select, textarea");
      if (!control) target.setAttribute("tabindex", "-1");
      (control || target).focus({ preventScroll: true });
      // A card taller than the window starts at its title.
      const tall = target.offsetHeight > window.innerHeight * 0.6;
      this.hold(() => (target.isConnected ? target : null), tall ? "start" : "center");
      this.mark(this.sectionOf(target));
      target.classList.remove("editing-flash");
      void target.offsetWidth;
      target.classList.add("editing-flash");
      setTimeout(() => target.classList.remove("editing-flash"), 2600);
    };
    requestAnimationFrame(look);
  },

  hold(find, block) {
    this.held = { find, block, until: performance.now() + LONGEST_HOLD_MS };
    this.holdOn();
  },

  // Something was asked for or arrived: more may follow.
  holdOn() {
    if (!this.held) return;
    clearTimeout(this.holdTimer);
    const left = this.held.until - performance.now();
    this.holdTimer = setTimeout(this.letGo, Math.max(0, Math.min(HOLD_MS, left)));
    this.keep();
  },

  keep() {
    if (!this.held) return;
    const el = this.held.find();
    if (!el) return;
    el.style.scrollMarginTop = `${this.covered() + 16}px`;
    el.scrollIntoView({ block: this.held.block });
  },
};
