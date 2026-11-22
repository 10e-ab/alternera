// The assistant sidebar's streamed text (spec 057, contracts/sidebar-events.md).
//
// Mounted on the `phx-update="ignore"` element that holds the text of the
// turn in progress. The server pushes
//
//   assistant:stream {turn, html} — the answer so far, rendered from markdown
//     on the server as the finished message is: replaces the content, and
//     the transcript is scrolled to the bottom unless the user scrolled up;
//   assistant:reset  {turn}       — the turn's authoritative message row
//     arrived and renders above: the streamed text is cleared;
//   assistant:sent   {}           — the message was accepted: the transcript
//     scrolls to the bottom (the AssistantInput hook clears the input).
//
// It also ticks the permission card's countdown once a second: every
// `time[data-countdown]` in the sidebar shows m:ss until its `datetime`.
// Those elements are `phx-update="ignore"`, so a re-render keeps the tick.

import { following } from "../assistant_follow.js";

const pad = (n) => String(n).padStart(2, "0");

export default {
  mounted() {
    this.scroller = document.getElementById("assistant-transcript") || this.el;
    // Whether new rows scroll the transcript down (`following` in
    // assistant_follow.js): off when the user scrolls up, on again at the
    // bottom; the event of the hook's own scroll changes nothing.
    this.follow = true;
    this.ownTop = null;
    this.onScroll = () => {
      const s = this.scroller;
      this.follow = following({
        follow: this.follow,
        scrollTop: s.scrollTop,
        scrollHeight: s.scrollHeight,
        clientHeight: s.clientHeight,
        ownTop: this.ownTop,
      });
    };
    this.scroller.addEventListener("scroll", this.onScroll);

    // The transcript shrinks when the footer below it grows (the queue, a
    // notice, the message box): keep the bottom in view.
    this.resizer = new ResizeObserver(() => this.scrollDown());
    this.resizer.observe(this.scroller);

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
      this.follow = true;
      this.scrollDown();
    });

    this.tick();
    this.timer = setInterval(() => this.tick(), 1000);
    this.scrollDown();
  },

  destroyed() {
    clearInterval(this.timer);
    if (this.scrollFrame) cancelAnimationFrame(this.scrollFrame);
    if (this.observer) this.observer.disconnect();
    if (this.resizer) this.resizer.disconnect();
    if (this.scroller) this.scroller.removeEventListener("scroll", this.onScroll);
  },

  // Once a frame at most: a patch fires the observer for every node it
  // touches, and each scroll reads the layout. Read when the frame runs, so
  // a scroll the user made in between still counts.
  scrollDown() {
    if (this.scrollFrame) return;
    this.scrollFrame = requestAnimationFrame(() => {
      this.scrollFrame = null;
      if (!this.follow) return;
      this.scroller.scrollTop = this.scroller.scrollHeight;
      this.ownTop = this.scroller.scrollTop;
    });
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
