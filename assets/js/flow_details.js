// The column right of the canvas (a pick's details, a test, an execution, a
// version) by the room the flow has. `FlowCanvas` measures the flow itself, not
// the window: the open Assistant, the sidebar and a Workbench split all take
// from it.
//
//   * "wide": the details stand beside the canvas at their full width;
//   * "narrow": beside it, narrower;
//   * "over": there is no room for both. A strip at the right edge opens the
//     details over the canvas and folds them again.
const NARROW = 1024;
const OVER = 896;

export function detailsRoom(width) {
  if (width <= OVER) return "over";
  return width <= NARROW ? "narrow" : "wide";
}

// Whether the details are folded after a patch: something newly picked opens
// them, and what the tab shows by itself (the test's run, the execution)
// waits behind the strip. With the same pick they stay as the user left them.
export function foldedAfter(before, pick, folded) {
  return pick === before ? folded : !pick;
}

// Where a picked step has to end to be in sight: left of details that lie over
// the canvas, unless what they leave free is too small for the step.
export function visibleRight(view, step, details) {
  if (!details || details.left >= view.right) return view.right;
  return details.left - view.left >= step.width ? details.left : view.right;
}
