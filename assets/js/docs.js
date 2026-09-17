// Separate esbuild entry for the user guide's heavy client-side renderers.
//
// mermaid alone is several megabytes, so it is not bundled into app.js;
// the MermaidDiagram hook injects this script the first time a docs page
// mounts. It publishes on window so the hook can find it.
import mermaid from "mermaid";

window.mermaid = mermaid;
