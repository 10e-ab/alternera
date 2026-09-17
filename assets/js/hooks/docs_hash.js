// Scrolls the user guide to the heading named by the URL hash.
//
// A contextual help link navigates to /docs/<page>#<heading>. Live
// navigation swaps the page content in place, so the browser never performs
// its own fragment scroll; this hook does it once the content has mounted.
//
// From lg up the article and the page list each scroll inside their own
// card (see docs_live.html.heex), so scrollIntoView moves the article, not
// the window. Headings carry scroll-margin (scroll-mt-20 below lg, for the
// sticky navbar; lg:scroll-mt-6 inside the card) in app.css.
export default {
  mounted() {
    this.revealCurrentPage();
    this.scrollToHash();
  },

  scrollToHash() {
    const hash = window.location.hash;
    if (!hash || hash.length < 2) return;
    let target;
    try {
      target = document.getElementById(decodeURIComponent(hash.slice(1)));
    } catch (_err) {
      return;
    }
    if (target) target.scrollIntoView({ block: "start" });
  },

  // A page opened from the bottom of the list would otherwise open with the
  // list scrolled back to the top and its own entry out of sight. Only when
  // the list is its own scroll area: below lg it is part of the page, and
  // moving the window to it would push the article away.
  revealCurrentPage() {
    const nav = document.getElementById("docs-nav");
    const current = nav && nav.querySelector('[aria-current="page"]');
    if (!current || nav.scrollHeight <= nav.clientHeight) return;

    const navTop = nav.getBoundingClientRect().top;
    const itemTop = current.getBoundingClientRect().top;
    const offset = itemTop - navTop + nav.scrollTop;
    if (offset + current.offsetHeight > nav.clientHeight) {
      nav.scrollTop = offset - nav.clientHeight / 2;
    }
  },
};
