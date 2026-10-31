// TimeAddress: keeps a panel's time range in the app's shared address
// parameters (`time_range`, `time_at`, `date_from`, `date_to`), for a
// LiveComponent with no address of its own (the test editor's Executions
// tab, in the Workbench too). As it mounts it hands the server what the
// address names, with `data-event`; the server pushes `data-write` with what
// to write, an empty value dropping the parameter. It tells the Workbench
// (`workbench:address`), as LayoutAddress does, and reads the address again
// when `data-for` changes, for the same reason: Workbench editors share the
// element's id, so a switch of tab keeps the element and the hook.
const PARAMS = ["time_range", "time_at", "date_from", "date_to"];

export default {
  mounted() {
    this.drawnFor = this.el.dataset.for;
    const params = this.named();
    if (Object.keys(params).length > 0) this.pushEventTo(this.el, this.el.dataset.event, params);

    this.handleEvent(this.el.dataset.write, (params) => this.write(params));
  },

  updated() {
    if (this.el.dataset.for === this.drawnFor) return;
    this.drawnFor = this.el.dataset.for;
    this.pushEventTo(this.el, this.el.dataset.event, this.named());
  },

  named() {
    const url = new URL(window.location.href);
    const named = PARAMS.filter((param) => url.searchParams.has(param));
    return Object.fromEntries(named.map((param) => [param, url.searchParams.get(param)]));
  },

  write(params) {
    const url = new URL(window.location.href);
    for (const param of PARAMS) {
      if (params[param]) url.searchParams.set(param, params[param]);
      else url.searchParams.delete(param);
    }
    if (url.href === window.location.href) return;
    window.history.replaceState(window.history.state, "", url);
    window.dispatchEvent(new CustomEvent("workbench:address"));
  },
};
