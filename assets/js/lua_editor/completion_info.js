// Where a completion list draws the highlighted row's description: the
// `positionInfo` of every editor's `autocompletion` config.
//
// Beside the list when there is room for it, as CodeMirror's own placement
// does. Where there is not (a narrow editor, such as a step's routes in the
// side panel), CodeMirror puts it under the highlighted row, over the rows
// after it, so the list cannot be read while a row is highlighted. Here it
// goes under the whole list instead, or above it when the window has more
// room there.
import { Direction } from "@codemirror/view";

// CodeMirror's widest description, and the room it keeps on the far side.
const INFO_WIDTH = 400;
const INFO_MARGIN = 30;

export function completionInfoPosition(view, list, option, info, space, tooltip) {
  const rtl = view.textDirection == Direction.RTL;
  const spaceLeft = list.left - space.left;
  const spaceRight = space.right - list.right;
  const infoWidth = info.right - info.left;
  const infoHeight = info.bottom - info.top;
  let left = rtl;
  if (left && spaceLeft < Math.min(infoWidth, spaceRight)) left = false;
  else if (!left && spaceRight < Math.min(infoWidth, spaceLeft)) left = true;

  // The tooltip may be scaled (a CSS transform on an ancestor); offsets are
  // in its own pixels.
  const scaleY = (list.bottom - list.top) / tooltip.offsetHeight || 1;
  const scaleX = (list.right - list.left) / tooltip.offsetWidth || 1;

  if (infoWidth <= (left ? spaceLeft : spaceRight)) {
    const offset = Math.max(space.top, Math.min(option.top, space.bottom - infoHeight)) - list.top;
    const maxWidth = Math.min(INFO_WIDTH, left ? spaceLeft : spaceRight);
    return {
      style: `top: ${offset / scaleY}px; max-width: ${maxWidth / scaleX}px`,
      class: "cm-completionInfo-" + (left ? "left" : "right"),
    };
  }

  const maxWidth = Math.min(INFO_WIDTH, (rtl ? list.right : space.right - list.left) - INFO_MARGIN);
  const height = list.bottom - list.top;
  const spaceBelow = space.bottom - list.bottom;
  const spaceAbove = list.top - space.top;
  const below = spaceBelow >= infoHeight || spaceBelow >= spaceAbove;
  // `top: height` starts it at the list's bottom edge; `bottom: height`
  // ends it at the list's top edge.
  return {
    style: `${below ? "top" : "bottom"}: ${height / scaleY}px; max-width: ${maxWidth / scaleX}px`,
    class: "cm-completionInfo-" + (rtl ? "left-narrow" : "right-narrow"),
  };
}
