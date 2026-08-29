// Names a server-mode collapsible section toggle (see details_section /
// details_subsection in reactive_details_view.ex).
//
// Those buttons sit inside LiveView streams, so the collapsed set cannot be
// rendered into them — it lives on a [data-collapsed-groups] ancestor outside
// the stream (same mechanism the CSS in app.css uses). This hook reads that
// ancestor whenever the button mounts or is patched and writes the matching
// "Collapse X" / "Expand X" onto aria-label (command palette) and title
// (tooltip). Subsequent toggles are flipped client-side by the phx-click JS
// command, which covers every button for the group at once.
export default {
  mounted() {
    this.sync();
  },

  updated() {
    this.sync();
  },

  sync() {
    const { collapseLabel, expandLabel, detailsGroupToggle } = this.el.dataset;
    if (!collapseLabel || !expandLabel) return;

    const label = this.collapsed(detailsGroupToggle) ? expandLabel : collapseLabel;
    this.el.setAttribute("aria-label", label);
    this.el.setAttribute("title", label);
  },

  collapsed(group) {
    if (!group) return false;
    const container = this.el.closest("[data-collapsed-groups]");
    if (!container) return false;
    return (container.getAttribute("data-collapsed-groups") || "")
      .split(/\s+/)
      .includes(group);
  },
};
