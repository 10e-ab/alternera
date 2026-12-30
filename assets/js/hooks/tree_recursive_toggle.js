// Alt/Option-click on a tree node collapses (or expands) its whole subtree.
//
// `phx-click` does not carry modifier keys — the server sees an ordinary click
// either way — so the modifier has to be read here and turned into something
// the handler can pattern-match on. This hook sits on the tree CONTAINER, not
// on each node: it listens once, in the capture phase, and re-pushes the node's
// own event with `recursive: "1"` added.
//
// It reads the event name and the values straight off the attributes the node
// already has, so adding this to a tree is one `phx-hook` on its container plus
// a `data-tree-node` marker per node. The marker is what scopes the gesture:
// trees are full of other clickable things — bulk-action buttons, run buttons,
// count badges that also toggle their group — and those are left alone.
//
// Alt/Option rather than Shift: Shift is the range-select idiom, Alt/Option is
// the recurse idiom that Finder and the file explorers already teach. Modifier
// clicks are unreachable from a keyboard, so every tree that uses this must
// also offer a "Collapse all" button — that button is the accessible path, not
// a convenience.
const PHX_VALUE_PREFIX = "phx-value-";

// The key is labelled Option (⌥) on Apple keyboards and Alt everywhere else, so
// the hint has to name the one the reader is actually looking at. Same
// `isMac` the command palette uses for Command-vs-Control (see app.js).
//
// The hint lives here rather than in the templates because the server cannot
// know the platform, and because a tooltip advertising a modifier is only ever
// true when this hook is running: no JS, no recursive collapse, no hint.
//
// Read at mount, NOT at module load. `window.Alternera.isMac` is assigned
// in app.js's own body, and ES module bodies all run before the body of the
// module that imported them — a top-level `const` here would read `undefined`
// and say "Alt" on every platform, Macs included.
let hints = null;

// A group acts on its own subtree, a leaf on its parent's — the same set of
// rows, addressed from a nearer node — so each gets the hint that is actually
// true for it.
function modifierHints() {
  if (hints === null) {
    const modifier = window.Alternera?.isMac ? "Option" : "Alt";

    hints = {
      group: `${modifier}-click to collapse everything below, or open one more level`,
      leaf: `${modifier}-click to collapse this row and its siblings`,
    };
  }

  return hints;
}

const NODE_SELECTOR = "[data-tree-node]";

// `phx-value-test-id` arrives at the server as `"test-id"` — the same
// transformation LiveView itself applies, so a recursive push is
// indistinguishable from the plain one apart from the extra key.
function phxValues(el) {
  const payload = {};
  for (const { name, value } of el.attributes) {
    if (name.startsWith(PHX_VALUE_PREFIX)) {
      payload[name.slice(PHX_VALUE_PREFIX.length)] = value;
    }
  }
  return payload;
}

// The hook element is the container and carries no `phx-target`, so it cannot
// stand in for the node's own target: a component-scoped event pushed with the
// container as target resolves to the parent LiveView and never reaches the
// component. Pass the node's CID when it has one.
function pushTarget(hook, toggle) {
  const target = toggle.getAttribute("phx-target");
  if (target === null) return hook.el;
  return /^\d+$/.test(target) ? parseInt(target, 10) : target;
}

export default {
  mounted() {
    // Capture phase: LiveView's own click handling is delegated from the
    // document and runs on the way back up, so stopping propagation here
    // replaces the plain toggle rather than firing alongside it.
    this.onClick = (event) => {
      if (!event.altKey) return;

      const toggle =
        event.target instanceof Element && event.target.closest(NODE_SELECTOR);

      if (!toggle || !this.el.contains(toggle)) return;

      // A control inside the node with an event of its own (a leaf's
      // on/off switch, its edit or delete button) keeps its click: the
      // gesture belongs to the node's own toggle and its chevron.
      const control = event.target.closest("[phx-click]");
      if (control && control !== toggle) return;

      event.preventDefault();
      event.stopPropagation();

      this.pushEventTo(pushTarget(this, toggle), toggle.getAttribute("phx-click"), {
        ...phxValues(toggle),
        recursive: "1",
      });
    };

    // The hint is set on the node the pointer (or focus) reaches, not on every
    // node after a patch. Tree levels are LiveComponents, so an update that
    // touches only one of them is patched without this container, `updated()`
    // never runs, and the level comes back from the server's markup without
    // its titles. Setting it on the way in holds whatever was patched, and a
    // title only ever shows on hover anyway.
    this.onEnter = (event) => {
      const node =
        event.target instanceof Element && event.target.closest(NODE_SELECTOR);

      if (!node || !this.el.contains(node)) return;

      // A group's button lies over its name, which may be cut short: the
      // name comes first in its title (`data-tree-name`), then the hint.
      const hint = modifierHints()[node.dataset.treeNode];
      const title = [node.dataset.treeName, hint].filter(Boolean).join("\n");
      if (title && node.title !== title) node.title = title;
    };

    this.el.addEventListener("click", this.onClick, true);
    this.el.addEventListener("pointerover", this.onEnter);
    this.el.addEventListener("focusin", this.onEnter);
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick, true);
    this.el.removeEventListener("pointerover", this.onEnter);
    this.el.removeEventListener("focusin", this.onEnter);
  },
};
