// Where the pipeline canvas's floating toolbar sits: in one of the canvas's
// corners, by its handle. The FlowCanvas hook moves it; the arithmetic and
// the browser's memory are here (flow_toolbar.test.mjs).

// The order a click on the handle goes through: clockwise from the first.
export const CORNERS = ["tr", "br", "bl", "tl"];

const STORAGE_KEY = "pipeline-flow-toolbar-corner";

export function nextCorner(corner) {
  return CORNERS[(CORNERS.indexOf(corner) + 1) % CORNERS.length];
}

// The corner of `area` nearest to `box`, both { left, top, width, height },
// by their centres: the half of the area the toolbar was let go in.
export function nearestCorner(box, area) {
  const below = box.top + box.height / 2 > area.top + area.height / 2;
  const right = box.left + box.width / 2 >= area.left + area.width / 2;
  return `${below ? "b" : "t"}${right ? "r" : "l"}`;
}

// How far the handle may drag the toolbar from (0, 0), so that it stays
// inside the canvas.
export function clampDrag(dx, dy, box, area) {
  const within = (by, start, size, from, room) =>
    Math.max(from - start, Math.min(by, from + room - (start + size)));
  return {
    x: within(dx, box.left, box.width, area.left, area.width),
    y: within(dy, box.top, box.height, area.top, area.height),
  };
}

export function readCorner(storage) {
  try {
    const corner = storage.getItem(STORAGE_KEY);
    return CORNERS.includes(corner) ? corner : CORNERS[0];
  } catch (err) {
    console.warn("FlowCanvas: could not read the toolbar's corner", err);
    return CORNERS[0];
  }
}

export function writeCorner(storage, corner) {
  try {
    storage.setItem(STORAGE_KEY, corner);
  } catch (err) {
    console.warn("FlowCanvas: could not store the toolbar's corner", err);
  }
}
