// Names the server-mode collapsible section toggles (see details_section /
// details_subsection in alternera_details_view.ex) "Collapse X" / "Expand X" on
// aria-label (command palette) and title (tooltip).
//
// The collapsed set cannot be rendered into the buttons: they sit inside
// LiveView streams, and a stream row does not re-render when an assign changes.
// It lives on a [data-collapsed-groups] ancestor outside the stream instead —
// the same mechanism the colocated CSS in http_exchange_details/1 uses.
//
// That split needs two hooks, because the two elements re-render at different
// times and neither covers both cases:
//
//   CollapseLabel          on each button. Names it when the button itself
//                          appears — expanding a row mounts new buttons while
//                          the ancestor is untouched.
//   CollapseLabelContainer on the ancestor. Renames every button underneath
//                          when the collapsed set changes — the buttons are in
//                          a stream and get no callback of their own.
//
// A MutationObserver on the ancestor does NOT work here: toggling patches the
// URL, which rebuilds the view, and the ancestor is replaced rather than having
// its attribute rewritten. The observer would be left watching a detached node.

function collapsedGroups(container) {
  return (container.getAttribute("data-collapsed-groups") || "")
    .split(/\s+/)
    .filter(Boolean);
}

function syncLabel(el, container) {
  const { collapseLabel, expandLabel, detailsGroupToggle } = el.dataset;
  if (!collapseLabel || !expandLabel) return;

  const collapsed =
    !!detailsGroupToggle &&
    !!container &&
    collapsedGroups(container).includes(detailsGroupToggle);

  const label = collapsed ? expandLabel : collapseLabel;
  el.setAttribute("aria-label", label);
  el.setAttribute("title", label);

  // aria-expanded cannot be server-rendered for these: the button is inside a
  // stream row, which does not re-render when the collapsed set changes, so a
  // rendered value would be wrong from the first toggle onwards. Deriving it
  // here, from the same ancestor the label comes from, is the only place it
  // can be kept true. Only for grouped toggles — an ungrouped one's state
  // lives in an assign this hook cannot see.
  if (detailsGroupToggle) {
    el.setAttribute("aria-expanded", collapsed ? "false" : "true");
  }
}

export default {
  mounted() {
    this.sync();
  },

  updated() {
    this.sync();
  },

  sync() {
    syncLabel(this.el, this.el.closest("[data-collapsed-groups]"));
  },
};

export const CollapseLabelContainer = {
  mounted() {
    this.syncAll();
  },

  // The container wraps the whole exchange table, so this runs on every patch
  // of it — which on the monitor is every stream insert, twice per exchange.
  // The collapsed set almost never changes between those, and re-labelling
  // every toggle of every expanded row is the one thing here that costs real
  // work, so it is skipped unless the set actually moved.
  updated() {
    if (this.el.getAttribute("data-collapsed-groups") === this.lastGroups) return;
    this.syncAll();
  },

  syncAll() {
    this.lastGroups = this.el.getAttribute("data-collapsed-groups");
    this.el
      .querySelectorAll("[data-details-group-toggle]")
      .forEach((el) => syncLabel(el, this.el));
  },
};
