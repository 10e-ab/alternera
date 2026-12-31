// Keeps URLs that are built *from the page the user is on* correct at the
// moment they are clicked.
//
// Two kinds of markup freeze in this app and never re-render:
//
//   * stream rows — a row's HTML is generated when it is inserted into the
//     stream and is not regenerated when unrelated assigns change, so anything
//     interpolated into it (a `return_to` pointing at the current view) is a
//     snapshot of the URL as it was at insert time;
//   * `phx-update="ignore"` regions such as the tenant switcher, whose markup
//     is fixed at mount.
//
// Expanding a row now rewrites the URL (see RowExpansion), so those snapshots
// go stale within seconds, and a stale one is not merely cosmetic: it can carry
// a tenant_id or filters the user has since changed, sending "back" somewhere
// they never were.
//
// The browser always knows the real current URL, so rather than trying to keep
// the markup fresh we correct the href just before navigation. This keeps the
// elements real links: cmd/middle-click still opens a new tab, "copy link
// address" still yields something valid, and screen readers still see a link.
//
// It also carries the editors' layouts and the flow's tab to the links that
// lead on (CARRIED, below).
//
// Marking a link:
//
//   data-return-to-current      set `return_to` to the current path + query
//   data-tenant-switch="<id>"   go to the current path + query, with tenant_id
//                               replaced by <id>
//
// Runs in the capture phase so it lands before LiveView's own window-level
// click listener, which reads `target.href` when it decides where to navigate.
// For cmd/middle-clicks LiveView bails out early and the browser uses the href
// directly — also the corrected one by then.

// A pipeline flow's layout and tab (`pipeline_layout`, `pipeline_tab`,
// PipelinesLive.Flow) are carried to the links that lead on from here, so
// the next pipeline and the way back open the ones last picked: a link to a
// pipeline's flow, and the navbar's links. A test editor's layout and tab
// (`test_layout`, `test_tab`, TestsLive.Editor) go the same way to a link
// that opens a test. The flow page keeps its own in its current_uri; in
// the Workbench, and for a test, they are in the browser's address alone
// (the FlowCanvas and LayoutAddress hooks write them there), which the page
// did not render its links from. A link that names one keeps its own. A
// link opening a flow on an exchange or a revision takes no tab: it opens to
// show that, on Configuration. A list's page stays behind, as it belongs to
// one pipeline.
const FLOW_PATH = /^\/pipelines\/[^/]+\/flow$/;
const TEST_PATH = /^\/tests\/(new|[^/]+\/edit)$/;
const CARRIED = {
  pipeline_layout: FLOW_PATH,
  pipeline_tab: FLOW_PATH,
  test_layout: TEST_PATH,
  test_tab: TEST_PATH,
};

const carries = (link, url, path) => path.test(url.pathname) || link.closest("header") !== null;

const carryParams = (link) => {
  const current = new URLSearchParams(window.location.search);
  rewriteHref(link, (url) => {
    // A link to an item (Components.ItemLink) that names no tenant is about
    // the page's, as the tab it opens is.
    if (link.hasAttribute("data-workbench-open") && current.has("tenant_id") && !url.searchParams.has("tenant_id")) {
      url.searchParams.set("tenant_id", current.get("tenant_id"));
    }
    const opensOn = url.searchParams.has("exchange") || url.searchParams.has("revision");
    for (const [name, path] of Object.entries(CARRIED)) {
      if (!carries(link, url, path)) continue;
      if (name === "pipeline_tab" && opensOn) continue;
      // The navbar was rendered with the page: under the Workbench the
      // address has moved on since, so it wins, a parameter gone included.
      if (link.closest("header") !== null) url.searchParams.delete(name);
      if (current.has(name) && !url.searchParams.has(name)) url.searchParams.set(name, current.get(name));
    }
  });
};

const currentLocation = () => window.location.pathname + window.location.search;

const rewriteHref = (link, mutate) => {
  // Relative to the document so a path-only href resolves; the path, query
  // and fragment are written back, matching the server-rendered form (a
  // fragment such as the API browser's `#/<tag>` or a help link's `#section`
  // must survive the rewrite).
  const url = new URL(link.getAttribute("href") || "", window.location.origin);
  mutate(url);
  link.setAttribute("href", url.pathname + url.search + url.hash);
};

const handleActivation = (event) => {
  const target = event.target;
  if (!target || typeof target.closest !== "function") return;

  const carried = target.closest("a[href^='/']");
  if (carried && !carried.hasAttribute("data-tenant-switch")) {
    try {
      carryParams(carried);
    } catch (_e) {
      // A malformed href: leave it as the server rendered it.
    }
  }

  const link = target.closest(
    "a[data-return-to-current], a[data-tenant-switch]",
  );
  if (!link) return;

  try {
    if (link.hasAttribute("data-tenant-switch")) {
      const tenantId = link.getAttribute("data-tenant-switch");
      rewriteHref(link, (url) => {
        const current = new URL(currentLocation(), window.location.origin);
        url.pathname = current.pathname;
        url.search = current.search;
        url.searchParams.set("tenant_id", tenantId);
      });
    } else {
      rewriteHref(link, (url) =>
        url.searchParams.set("return_to", currentLocation()),
      );
    }
  } catch (_e) {
    // A malformed href is not worth blocking navigation over — leave it as the
    // server rendered it.
  }
};

export function initLiveLinkUrls() {
  document.addEventListener("click", handleActivation, true);
  // Middle-click opens a new tab without firing `click`.
  document.addEventListener("auxclick", handleActivation, true);
  // The browser's menu copies the address or opens it in a new tab.
  document.addEventListener("contextmenu", handleActivation, true);
}
