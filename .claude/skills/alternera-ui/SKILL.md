---
name: alternera-ui
description: "How to build, change and review Alternera's web UI (LiveView pages, HEEx components, Tailwind classes in assets/css/app.css): find the existing screen to copy, pick the alternera_* component for each need, ask before visible design choices, keep outcome colours colour-blind safe, then verify in the browser pane in light and dark and report measured facts. Use for any UI change, a UI or design review of a page, or a question about how a screen should look."
---

# Alternera UI

The component rules (which class or component draws a card, button, table,
pill, tab bar, switch, callout…) are in `CLAUDE.md` under "Phoenix v1.8
guidelines". They are the source of truth: read them, do not restate them
from memory. This skill is the **process** around them.

## 1. Before building: copy, don't invent

- When the request says "like X" (like Tests, like Pipelines), open X's
  LiveView and components and reuse its markup and behaviour. Do not design
  a variation.
- For anything without a named model, find the nearest existing screen
  that solves the same thing (a list with filters, a detail panel, an
  editor with a save bar) and follow it. `grep -rn` the component name
  across `lib/alternera_proxy_web/` to see how other pages use it.
- A mechanism with a global surface (banner, toast, notification, a new
  layout region) needs a check of where it renders and a question to the
  user before it is built.
- **Visible design choices are the user's**: palette, shape, focus colour,
  sizes, a new layout. Research the options, recommend one, and ask with
  AskUserQuestion (one option marked Recommended) before building. Routine
  use of an existing component needs no question.

## 2. While building: map each need to the component

| Need | Use | Where |
|---|---|---|
| Card with a titled header | `<.alternera_section>` | `components/alternera_core_components.ex` |
| Plain card | `alternera-card` + padding/layout only | `assets/css/app.css` |
| Button | `<.alternera_button>` / `alternera-btn` + one variant | `components/alternera_button.ex` |
| Badge / pill | `<.alternera_badge color=…>` | `alternera_core_components.ex` → `AlterneraProxy.UIKit` |
| Status block | `<.callout kind=…>` (never a tinted background) | `components/callout.ex` |
| Key/value list | `<.alternera_detail_list layout=…>` | `alternera_core_components.ex` |
| Table | `alternera-table` / `<.alternera_simple_table>` | `app.css` / `alternera_core_components.ex` |
| Tabs | `<.alternera_tabs>` | `alternera_core_components.ex` |
| One-of-N picker | `alternera-segmented` + `alternera-segment` | `app.css` |
| Switch | `<.enabled_switch>` / `<.switch_button>` | `components/enabled_switch.ex` |
| Actions dropdown | `<.actions_menu>` | `components/actions_menu.ex` |
| Copy / code block | `<.copy_button>` / `<.code_block>` | `components/copy_button.ex` |
| Disclosure | `<.disclosure_chevron>` / `<.collapse_toggle>` | `components/disclosure.ex` |
| Filter Pause/Refresh/Clear | `<.pause_button>` etc. | `components/filter_actions.ex` |
| Empty list | `<.alternera_empty_state>` | `components/alternera_empty_state.ex` |
| Unsaved edits | `<.save_bar>` | `components/save_bar.ex` |
| Form input | `<.input>` (`control_size="sm"`/`"xs"`) | `components/input_field.ex` |

Paths are under `lib/alternera_proxy_web/`. Add only layout utilities
(padding, margin, width, flex/grid) beside a component class; if the look
itself needs to change, change the component or the class in `app.css`,
not the call site. Inside LiveView streams, follow the stream carve-outs in
`CLAUDE.md` (literal icon spans, hand-written callout look).

Every new page, tab or settings group also needs a `UserDocs.Help` topic, a
`<.help_link topic={:…} />` in its heading and a `UserDocs.Coverage` entry
(see "User guide" in `CLAUDE.md`).

## 3. Colour and accessibility rules

- **Outcomes must survive red-green colour blindness.** Never pass = green /
  fail = red. Use sky for a pass, orange for a failure, fuchsia for an
  error (`AlterneraProxyWeb.ObservatoryLive.StatusColours`), and always say
  the outcome in words in the pill or next to it.
- Colour is never the only signal: pair it with a word, an icon or a shape.
- Text contrast: at least 4.5:1 for body text, 3:1 for large text and for
  control borders and focus rings, in **both** themes.
- Every control is reachable and usable by keyboard, shows a visible focus
  ring, and has an accessible name (`aria-label` on icon-only buttons).
- Modals close on ×, Close or Escape only, never on a backdrop click.

## 4. Verify in the browser (always, not as an offer)

A UI change is not done until it has been seen. Compiling and passing
tests does not catch wrapped labels, squeezed headers or wrong colours.

1. **Server.** Reuse a running dev server that has this worktree's code. A
   `preview_start` of a `.claude/launch.json` entry asks the user to
   approve every start, so start one only when needed and say in one line
   that it will ask.
2. **Every area the change touches**: each page, tab, dialog, expanded row,
   empty state and error state it can reach.
3. **Both themes.** The theme is `data-theme` on `<html>`, stored in
   `localStorage["phx:theme"]`. Switch with
   `localStorage.setItem("phx:theme","dark"); document.documentElement.setAttribute("data-theme","dark")`
   (and `"light"`), then screenshot each.
4. **Widths**: the normal pane size, plus a narrow one (`resize_window`
   ~1024 px) for pages with toolbars or tables; reset to `desktop` after.
5. **Measure, don't eyeball.** Use `javascript_tool` for computed colours
   and contrast ratios, overflow (`scrollWidth > clientWidth`), wrapped
   button labels and element sizes. Check `read_console_messages` and
   `logs/error.log` for errors.
6. **Report facts**: what was checked, measured numbers, screenshots of the
   busiest view in each theme, and explicitly what could not be checked.

## 5. Reviewing a page (design critique)

When asked to review a screen, look at it rendered (step 4) first, then
work through this list and report findings most important first, each with
where it is, what is wrong, why it matters, and the fix in this codebase's
components:

1. **Task and hierarchy**: is the page's main action and main information
   obvious? One primary button per area.
2. **Consistency**: does it use the components above, or a hand-written
   copy of one? Does it match the sibling screen that does the same job?
3. **Density and alignment**: spacing on the shared scale, aligned columns,
   no orphaned controls, tables that fit or scroll on purpose.
4. **States**: empty, loading, error, very long values, many rows, a
   paused live stream.
5. **Copy**: plain, specific labels; no vendor names in the guide, UI,
   help or examples; "gate"/"licensing" in prose, "Pro" only on the badge;
   English names and sample data.
6. **Accessibility and colour**: section 3.
7. **Dark theme**: no muddy tinted blocks, readable muted text, visible
   borders.

Fix only what the user picks. Keep a review session going until it reaches
about a 1000-line diff instead of stopping after each finding.
