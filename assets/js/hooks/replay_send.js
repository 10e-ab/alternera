// The Replay form's Send button: Cmd+Enter on a Mac, Ctrl+Enter elsewhere
// presses it, with the focus anywhere in its Replay (`data-replay-scope`, both
// columns), or nowhere in particular: on opening the focus sits on the frame's
// tab, and after a send on the button's old place. A field outside the Replay
// keeps the key (the assistant's message box), and so does another Replay in a
// second pane; with the focus in neither, the first Replay on the page takes it.
//
// The shortcut presses the button rather than submitting the form, so a
// disabled one (a send in flight, no URL) does nothing and the send is the
// click's in every way. A key that ends an input-method composition only
// ends it, as in `AssistantInput`.
//
// The platform is the browser's (`window.AlterneraProxy.isMac`, the command
// palette's), so the button's tooltip is written here, again after each
// patch, which puts back the server's.

export const sendShortcut = (event, isMac) => {
  if (event.key !== "Enter" || event.shiftKey || event.altKey) return false;
  if (event.isComposing || event.keyCode === 229) return false;

  return Boolean(isMac ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey);
};

// Whether a shortcut pressed on `target` is this Replay's (`scope`).
export const ownsShortcut = (target, scope, firstScope) => {
  if (scope.contains(target)) return true;
  if (target?.closest?.("[data-replay-scope]")) return false;
  if (target?.closest?.("input, textarea, select, [contenteditable]")) return false;

  return scope === firstScope;
};

export const sendHint = (isMac) => (isMac ? "Send (⌘↵)" : "Send (Ctrl+↵)");

export default {
  mounted() {
    this.isMac = window.AlterneraProxy?.isMac === true;
    this.scope = this.el.closest("[data-replay-scope]");

    this.onKeydown = (event) => {
      if (!sendShortcut(event, this.isMac)) return;
      if (this.el.offsetParent === null) return;

      const first = document.querySelector("[data-replay-scope]");
      if (!ownsShortcut(event.target, this.scope, first)) return;

      event.preventDefault();
      if (!this.el.disabled) this.el.click();
    };

    document.addEventListener("keydown", this.onKeydown);
    this.el.title = sendHint(this.isMac);
  },

  updated() {
    this.el.title = sendHint(this.isMac);
  },

  destroyed() {
    document.removeEventListener("keydown", this.onKeydown);
  },
};
