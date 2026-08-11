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

const currentLocation = () => window.location.pathname + window.location.search;

const rewriteHref = (link, mutate) => {
  // Relative to the document so a path-only href resolves; only the path and
  // query are written back, matching the server-rendered form.
  const url = new URL(link.getAttribute("href") || "", window.location.origin);
  mutate(url);
  link.setAttribute("href", url.pathname + url.search);
};

const handleActivation = (event) => {
  const target = event.target;
  if (!target || typeof target.closest !== "function") return;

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
}
