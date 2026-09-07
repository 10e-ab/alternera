// Scrolls the user guide to the heading named by the URL hash.
//
// A contextual help link navigates to /docs/<page>#<heading>. Live
// navigation swaps the page content in place, so the browser never performs
// its own fragment scroll; this hook does it once the content has mounted.
// Headings carry scroll-margin (scroll-mt-20 in app.css) for the sticky bar.
export default {
  mounted() {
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
};
