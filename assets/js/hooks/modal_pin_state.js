// Where a pinned modal's top-left corner stays, as plain functions: no DOM,
// no storage. Tested on their own with
// `node --test assets/js/hooks/modal_pin_state.test.mjs`.
//
// A modal on its own is centred. When a second one joins (a stack's second
// modal, `ModalStack`; the Workbench's second tab, `Workbench`) the frame is
// pinned at the top the first one had at that moment, and keeps it until the
// stack ends: a bigger modal shown in its place grows down from there
// instead of moving. The hook that owns the modal measures that top (the
// panel's `offsetTop`, which a transform in its enter transition does not
// move) and writes it to <html>; app.css does the rest.

// The `sm` breakpoint, where pinning starts: below it a modal is a bottom
// sheet, and its top says nothing about where a pinned frame should sit.
export const PIN_MEDIA = "(min-width: 640px)";

// A top in CSS pixels, rounded, or null for anything that is not one (a
// stored value from an older version, a panel not laid out).
export function normalizeTop(value) {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) return null;
  return Math.round(value);
}

// The top of a frame pinned at the top of the window. app.css clamps a
// pinned top up to the panel's gutter (`--alternera-modal-gutter`: 2rem, or
// a full-size modal's side gap), so 0 lands on whichever gutter it has.
export const TOP_GUTTER = 0;

// The top a pinned modal takes: none while it is not pinned; the top of the
// window while an editor is among its tabs (`atTop`: an editor needs the
// height, wherever a viewer before it sat); else the one it has, else the
// one measured before the render that pinned it (where the lone modal was
// centred), else the one measured now (a reload or a page that comes up
// pinned already: its first render is centred and stays there).
export function resolveTop(pinned, current, before, now, atTop = false) {
  if (!pinned) return null;
  if (atTop) return TOP_GUTTER;
  return normalizeTop(current) ?? normalizeTop(before) ?? normalizeTop(now);
}

// What goes on <html> for `top`: the attribute's value and the custom
// property's, or null to take both away.
export function htmlPin(top) {
  const t = normalizeTop(top);
  return t === null ? null : { attr: "true", property: `${t}px` };
}
