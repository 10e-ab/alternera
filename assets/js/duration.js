// How the browser prints a measured time: the same scale as the server's
// `AlterneraProxyWeb.Components.Duration`, so a chart axis and the table
// under it read alike. The unit steps up with the figure:
//   840 µs · 4.2 ms · 866 ms · 1.24 s · 12.4 s · 2 min 5 s · 1 h 4 min
// Keep the two in step.

export function formatMicroseconds(us, blank = "—") {
  if (us == null || us === "") return blank;
  us = Number(us);
  if (isNaN(us)) return blank;
  if (us < 0) return "-" + formatMicroseconds(-us);
  if (us < 999.5) return `${Math.round(us)} µs`;
  if (us < 9950) return `${(us / 1e3).toFixed(1)} ms`;
  if (us < 999500) return `${Math.round(us / 1e3)} ms`;
  if (us < 9995000) return `${(us / 1e6).toFixed(2)} s`;
  if (us < 59950000) return `${(us / 1e6).toFixed(1)} s`;

  // Up to the last figure that still rounds to 59 min 59 s.
  if (us < 3.5995e9) {
    const seconds = Math.round(us / 1e6);
    return `${Math.floor(seconds / 60)} min ${seconds % 60} s`;
  }

  const minutes = Math.round(us / 6e7);
  return `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}

export function formatMilliseconds(ms, blank = "—") {
  if (ms == null || ms === "" || isNaN(Number(ms))) return blank;
  return formatMicroseconds(Number(ms) * 1000, blank);
}
