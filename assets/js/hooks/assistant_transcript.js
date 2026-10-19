// The assistant sidebar's streamed text (spec 057, contracts/sidebar-events.md).
//
// Mounted on the `phx-update="ignore"` element that holds the text of the
// turn in progress. The server pushes
//
//   assistant:stream {turn, html} — the answer so far, rendered from markdown
//     on the server as the finished message is: replaces the content, and
//     the transcript is scrolled to the bottom unless the user scrolled up
//     (the LiveOutput hook's rule);
//   assistant:reset  {turn}       — the turn's authoritative message row
//     arrived and renders above: the streamed text is cleared;
//   assistant:sent   {}           — the message was accepted: the input is
//     cleared.
//
// It also ticks the permission card's countdown once a second: every
// `time[data-countdown]` in the sidebar shows m:ss until its `datetime`.
// Those elements are `phx-update="ignore"`, so a re-render keeps the tick.

const pad = (n) => String(n).padStart(2, "0");

export default {
  mounted() {
    this.scroller = document.getElementById("assistant-transcript") || this.el;
    this.userScrolled = false;
    this.onScroll = () => {
      const s = this.scroller;
      this.userScrolled = s.scrollHeight - s.scrollTop - s.clientHeight > 30;
    };
    this.scroller.addEventListener("scroll", this.onScroll);

    // The rows, tool cards and permission cards render around this element,
    // which LiveView leaves alone (phx-update="ignore"), so `updated()` never
    // runs for them; watch the transcript instead.
    this.observer = new MutationObserver(() => this.scrollDown());
    this.observer.observe(this.scroller, { childList: true, subtree: true });

    this.handleEvent("assistant:stream", ({ html }) => {
      this.el.innerHTML = html;
      this.scrollDown();
    });
    this.handleEvent("assistant:reset", () => {
      this.el.textContent = "";
    });
    this.handleEvent("assistant:sent", () => {
      const input = document.getElementById("assistant-input");
      if (input) input.value = "";
      this.userScrolled = false;
      this.scrollDown();
    });

    this.tick();
    this.timer = setInterval(() => this.tick(), 1000);
    this.scrollDown();
  },

  destroyed() {
    clearInterval(this.timer);
    if (this.observer) this.observer.disconnect();
    if (this.scroller) this.scroller.removeEventListener("scroll", this.onScroll);
  },

  scrollDown() {
    if (!this.userScrolled) this.scroller.scrollTop = this.scroller.scrollHeight;
  },

  tick() {
    const root = document.getElementById("assistant-sidebar");
    if (!root) return;
    root.querySelectorAll("time[data-countdown]").forEach((el) => {
      const left = Math.max(0, Math.round((Date.parse(el.dateTime) - Date.now()) / 1000));
      el.textContent = `${Math.floor(left / 60)}:${pad(left % 60)}`;
    });
  },
};
