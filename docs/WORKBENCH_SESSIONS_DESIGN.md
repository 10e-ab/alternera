# Named Workbenches (sessions)

Status (2026-11-25): the small version is built (see "Built" at the end);
the rest of this note is the research it came from.

## The ask

Several Workbenches with names ("erp", "google"), and keep them like
tmux sessions: leave one, come back later, find its tabs and panes as
they were.

## What exists today

- One Workbench per browser tab: `WorkbenchLive`, a sticky LiveView in
  the root layout, holding `Tabs` (tabs, a tree of up to four panes,
  the focused pane, minimised, pinned).
- Its lifetime is the browser tab. The `Workbench` hook mirrors
  `Tabs.to_storage/1` (keys only: each tab's `storage_key`, tenant and
  pane, the layout, each pane's selection, the focus) to
  sessionStorage under `alternera-workbench`; a reload hands it back
  and `Tabs.restored/2` rebuilds it, dropping tabs that no longer open.
- A tenant switch clears it. Sign-out clears it.
- Content is never stored with it. Every tab reloads from its key, and
  an editor's unsaved work is already a server-side draft row
  (`Editing.Session`), kept when its tab is switched away, closed with
  "keep the draft", or its browser tab goes.

That last point is what makes saved sessions cheap: the snapshot the
browser already keeps is the whole of what a saved session needs.

## How tmux (and tools built like it) model this

| tmux | What it means | Alternera |
|---|---|---|
| server | holds every session while it runs | the proxy (DB) |
| session, named | a workspace; detach and attach | **a named Workbench** |
| window | a full-screen layout inside a session | (none; not needed) |
| pane | a split | a pane (up to four) |
| client | a terminal attached to a session | a browser tab |
| detach / attach / switch-client | leave a session running, pick another | switch Workbench |
| tmux-resurrect / continuum | save layout + what each pane ran to disk, restore after a reboot; continuum saves on a timer | the snapshot in the DB, saved on every change |

Lessons worth copying:

- **A session is a name plus a layout plus what each pane shows, not
  the process memory.** Resurrect restores the command a pane ran, not
  its scrollback. Ours: the tab keys, not the loaded content. Already
  how reload works.
- **Switching is instant and never asks.** Detaching leaves everything
  as it is. Ours: switching away keeps drafts, as switching tabs does
  now, so no "unsaved changes" question.
- **A list to pick from**, with names and a count (`choose-tree`,
  `tmux ls`), and a way to rename and kill.
- **Several clients can attach to one session.** That one is costly
  for us (see Open questions).
- tmux's window level is not worth adding: four panes plus tabs already
  give a session more structure than most tmux windows have.

## Proposal

### Model

A **Workbench** gets a name. A browser tab shows one Workbench at a
time. Every Workbench is kept on the server per **user and tenant**:

```
workbenches
  id, user_id, tenant_id, name (unique per user+tenant),
  snapshot (map: what Tabs.to_storage/1 gives today),
  last_opened_at, inserted_at, updated_at
```

An Ash resource next to the user's other preferences; the migration from
`mix ash.codegen`. Content never goes in it, so it holds no masked
values and no bodies; a `storage_key` carries ids and, for a pipeline
tab, an exchange id.

### Saving

- **Auto-save, debounced**, on the same change that writes
  sessionStorage today (`workbench:persist`), server-side from
  `WorkbenchLive` rather than from the browser. Like tmux, there is no
  Save button: a named Workbench is always as you left it.
- The default Workbench is **"Scratch"**, unnamed and not saved, which
  is today's behaviour. **Name…** (or **Save as…**) turns it into a
  named one. So nothing changes for someone who never names one.

### Switching

- A switcher in the Workbench top bar: the current name with a chevron
  (`<.actions_menu>`), listing this tenant's Workbenches by last used
  with their tab count, then **New Workbench**, **Rename**, **Delete**.
  The minimised pill reads "erp · 4".
- Switching saves the current one (if named), lets each tab
  `deactivate/1` (drafts stay), and restores the other with
  `Tabs.restored/2`. Tabs that no longer open (a deleted pipeline, an
  exchange past retention) are dropped with a one-line note: "2 tabs no
  longer open".
- A browser tab remembers which Workbench it shows in sessionStorage, so
  a reload comes back to it; a new browser tab starts minimised on the
  last used one, or Scratch. Two browser tabs can show two different
  Workbenches side by side, which already falls out of the
  per-browser-tab process.
- The command palette gets "Switch Workbench: …" entries; a
  keyboard shortcut can come later.

### Tenant

Today a tenant switch clears the Workbench. With names it can switch
to that tenant's last used Workbench instead (Scratch when it has
none), and switching back restores the first tenant's one. That also
closes the known gap "a link carries no tenant": every tab in a saved
Workbench is of its tenant.

### Which tabs are worth keeping

Editors, flows, API definitions, schemas, sites, resource UIs reopen
from ids that last. Trace and exchange tabs depend on retention and go
when their exchange does. That is fine (they are dropped with the
note), but it means sessions shine for "the ERP integration I am
building" more than for "the incident I was looking at yesterday".

## Effort

Moderate, mostly new surface on top of existing parts:

1. Resource + migration, read/write by the signed-in user only (policy).
2. `WorkbenchLive`: current name, debounced save, switch (save,
   deactivate, restore), tenant switch to the tenant's last one.
3. Switcher UI, rename/delete, the pill's name, the drop note.
4. Hook: remember the current Workbench id per browser tab.
5. Palette entries; MCP tools for the assistant (list, open) later.
6. User guide page section, internals chapter, `WORKBENCH_DESIGN.md`.
7. Tests: Tabs round trip already exists; switch, rename, delete,
   tenant switch, tabs that no longer open, two browser tabs.

No change to any item module: they already provide `storage_key/1`
and reload from it.

## Open questions

1. **Same Workbench in two browser tabs.** tmux mirrors both clients
   live. Options: (a) last writer wins, each tab works on its own copy
   and the later save replaces the earlier; (b) opening it in a second
   tab takes it over, the first falls back to Scratch with a note;
   (c) live mirror over PubSub, both tabs follow every open, close and
   split. Proposal: (b) for a first version; (c) is the tmux feel but
   every item's ephemeral state (a scroll, a preview exchange) would
   have to agree too.
2. **Auto-save or explicit Save.** Proposal: auto-save for named ones,
   Scratch never saved.
3. **Per tenant, or across tenants?** Proposal: per tenant, as tabs are
   tenant-bound and a tenant switch today clears it.
4. **Shared with the team?** A tenant-wide "erp" Workbench others can
   open. Not in the first version; the resource could grow an owner
   scope later.
5. **Limits.** How many named Workbenches per user (say 20), and the
   still-open question of how many tabs a Workbench holds.

## Built (2026-11-25)

The small version, with these answers to the open questions:

1. **Two browser tabs**: choosing it in the later one takes it over; the
   first saves its last change, keeps its tabs as Scratch and says so
   (`Saved.take_over/1`, `{:workbench_release, id}` as a call). A reload
   or a duplicated tab never takes one over. No live mirror.
2. **Saving**: automatic, 500 ms after the last change, for named ones;
   Scratch is never saved, but its tabs are kept aside (in the process and
   the browser's copy) while a named one shows.
3. **Per tenant.** A tenant switch saves and lets go of the one shown and
   shows the new tenant's latest free one, minimised.
4. **Not shared.** Owner-only policies.
5. **No limits** on names or tabs yet.

Also decided while building:

- A new browser tab (no stored copy) shows the latest named Workbench no
  other browser tab shows, minimised; with none it is Scratch, as before.
- The switcher opens from a Workbench button in the header (shown only
  where a Workbench is mounted) and from the name button at the left of the
  frame's tab row. Delete leaves the tabs open, in Scratch.
- Switching never asks about unsaved editors: their drafts stay.

Where it lives: `AlterneraProxy.Accounts.SavedWorkbench`,
`AlterneraProxyWeb.Workbench.Saved`, `AlterneraProxyWeb.Workbench.Switcher`,
`WorkbenchLive`; internals "Named Workbenches"; the user guide's
getting-started page.
