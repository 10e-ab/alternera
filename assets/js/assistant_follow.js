// Whether the assistant transcript (AssistantTranscript) keeps following
// new rows to the bottom, decided on each of its scroll events.
//
// The hook scrolls to the bottom itself and remembers the `scrollTop` it
// landed on (`ownTop`). A scroll event that finds the transcript within
// `NEAR` px of the bottom turns the following on. One that finds it above
// the hook's own position is the user's, however they scrolled (wheel,
// keys, scrollbar, find in page), and turns it off. One that finds it at
// the hook's own position changes nothing: that is the event of the hook's
// own scroll, which can arrive after the box got shorter (the footer grew
// as a turn started) and so measure a gap although nobody scrolled. Before
// the hook's first scroll (`ownTop` null) a scroll event is the page
// settling as it mounts, not the user, and changes nothing either.
// Deciding by the gap alone turned the following off then, and the answer
// stayed below the fold.

export const NEAR = 30;

export const following = ({ follow, scrollTop, scrollHeight, clientHeight, ownTop }) => {
  if (scrollHeight - scrollTop - clientHeight <= NEAR) return true;
  if (ownTop !== null && scrollTop < ownTop - 1) return false;
  return follow;
};
