// FileDragHint: marks an upload drop zone with `data-file-drag` while a file
// is dragged anywhere over the page, so the zone shows where to drop it
// before the pointer reaches it. Over the zone itself LiveView adds its own
// `phx-drop-target-active` class (live_socket's dropzone listeners); the
// styles of the two are the zone's (`alternera-drop-zone` in app.css).
//
// dragenter and dragleave fire for every element crossed, so a depth count
// tells the drag leaving the window from one moving between elements. Only
// a drag that carries files counts: dragging selected text shows nothing.
// The attribute is set through this.js(), which LiveView keeps across
// patches.
//
// A browser fires drop only where dragover was cancelled, so the page
// cancels dragover for file drags itself: a file dropped beside the zone
// then ends the drag here (and is ignored, not opened in place of the
// page) instead of leaving the zone marked.

function carriesFiles(event) {
  const types = event.dataTransfer && event.dataTransfer.types;
  return !!types && Array.from(types).includes("Files");
}

export default {
  mounted() {
    this.depth = 0;

    this.onEnter = (event) => {
      if (!carriesFiles(event)) return;
      this.depth += 1;
      if (this.depth === 1) this.js().setAttribute(this.el, "data-file-drag", "true");
    };

    this.onLeave = (event) => {
      if (!carriesFiles(event)) return;
      this.depth = Math.max(0, this.depth - 1);
      if (this.depth === 0) this.clear();
    };

    this.onOver = (event) => {
      if (carriesFiles(event)) event.preventDefault();
    };

    // A drop anywhere, or a drag cancelled with Escape, ends it. A drop
    // beside the zone is cancelled so the browser does not open the file;
    // over the zone LiveView's own listener has already taken it.
    this.onDrop = (event) => {
      if (carriesFiles(event) && !this.el.contains(event.target)) event.preventDefault();
      this.clear();
    };

    this.onEnd = () => this.clear();

    this.clear = () => {
      this.depth = 0;
      this.js().removeAttribute(this.el, "data-file-drag");
    };

    window.addEventListener("dragenter", this.onEnter);
    window.addEventListener("dragleave", this.onLeave);
    window.addEventListener("dragover", this.onOver);
    window.addEventListener("drop", this.onDrop);
    window.addEventListener("dragend", this.onEnd);
  },

  destroyed() {
    window.removeEventListener("dragenter", this.onEnter);
    window.removeEventListener("dragleave", this.onLeave);
    window.removeEventListener("dragover", this.onOver);
    window.removeEventListener("drop", this.onDrop);
    window.removeEventListener("dragend", this.onEnd);
  },
};
