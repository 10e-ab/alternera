// Completion in an API definition's OpenAPI document (`language: "yaml"`,
// `Workbench.ApiDefinitionItem`'s Document sub-tab): the
// `x-alternera-dependencies` block, which maps another definition's
// namespace to a version range of its releases (`common: ^1.2`,
// `Pipelines.ApiDefinitions.Versions`). The choices are the tenant's
// released namespaces, handed to the editor as the textarea's
// `data-fields`: `[{namespace, name, versions: [{version, released}]}]`.
// Pure functions, tested with Node's own runner:
// `node --test assets/js/lua_editor/openapi_completions.test.mjs`.

export const DEPENDENCIES_KEY = "x-alternera-dependencies";

const KEY_CHARS = /^[A-Za-z0-9_.\/-]*$/;

// `lines` is an array of the document's lines, or `{length, get(i)}` over
// an editor's document, which reads a line only when asked (the source
// below: no copy of the whole text on every keystroke).
function at(lines, i) {
  return Array.isArray(lines) ? lines[i] : lines.get(i);
}

// A line's indentation, or null for a blank or comment line (it belongs to
// no block).
function indentOf(text) {
  if (/^\s*(#.*)?$/.test(text)) return null;
  return text.match(/^ */)[0].length;
}

// The root key whose block `lines[index]` sits in: the nearest line above
// it with no indentation, read as `key:`; null when there is none.
function rootKeyAbove(lines, index) {
  for (let i = index - 1; i >= 0; i--) {
    const line = at(lines, i);
    if (indentOf(line) === 0) {
      const match = line.match(/^(["']?)([^"':#]+)\1\s*:/);
      return match ? { key: match[2].trim(), line: i } : null;
    }
  }
  return null;
}

// The namespaces the dependencies block starting at `start` lists.
export function listedDependencies(lines, start) {
  const listed = [];
  for (let i = start + 1; i < lines.length; i++) {
    const line = at(lines, i);
    const indent = indentOf(line);
    if (indent === null) continue;
    if (indent === 0) break;
    const match = line.match(/^\s+(["']?)([^"':#\s]+)\1\s*:/);
    if (match) listed.push(match[2]);
  }
  return listed;
}

// What the cursor completes: `lines` the document's lines, `index` the
// cursor's line, `before` that line's text up to the cursor; `explicit`
// for Ctrl+Space. One of
//   {kind: "root", from, query}: a root key (the dependencies key);
//   {kind: "namespace", from, query, listed}: a key in the block;
//   {kind: "version", from, query, namespace}: a key's range;
// with `from` the column a pick replaces from; or null.
export function openapiToken(lines, index, before, explicit = false) {
  // A root key being typed: the dependencies key while the document lacks
  // it, offered once "x" is typed (or on Ctrl+Space).
  const root = before.match(/^([A-Za-z0-9_-]*)$/);
  if (root) {
    const query = root[1];
    const fits = DEPENDENCIES_KEY.startsWith(query) && (query !== "" || explicit);
    return fits && !hasDependencies(lines, index) ? { kind: "root", from: 0, query } : null;
  }

  const block = rootKeyAbove(lines, index);
  if (!block || block.key !== DEPENDENCIES_KEY) return null;

  const key = before.match(/^(\s+)([^\s:"']*)$/);
  if (key && KEY_CHARS.test(key[2])) {
    if (key[2] === "" && !explicit) return null;
    const listed = listedWithout(lines, index, listedDependencies(lines, block.line));
    return { kind: "namespace", from: key[1].length, query: key[2], listed };
  }

  const value = before.match(/^\s+(["']?)([^"':#\s]+)\1\s*:(\s*)(["']?)([^\s"'#]*)$/);
  if (value) {
    const from = before.length - value[5].length - value[4].length;
    return { kind: "version", from, query: value[5], namespace: value[2] };
  }

  return null;
}

// Whether a line other than `index` starts the dependencies block.
function hasDependencies(lines, index) {
  const key = new RegExp(`^${DEPENDENCIES_KEY}\\s*:`);
  for (let i = 0; i < lines.length; i++) {
    if (i !== index && key.test(at(lines, i))) return true;
  }
  return false;
}

// The listed namespaces, less the one on the cursor's own line (being
// rewritten).
function listedWithout(lines, index, listed) {
  const own = at(lines, index).match(/^\s+(["']?)([^"':#\s]+)\1\s*:/);
  if (!own) return listed;
  const ownAt = listed.indexOf(own[2]);
  return ownAt === -1 ? listed : listed.filter((_name, i) => i !== ownAt);
}

function parseVersion(text) {
  const match = /^(\d+)\.(\d+)\.(\d+)$/.exec(text || "");
  return match ? [Number(match[1]), Number(match[2]), Number(match[3])] : null;
}

function compareVersions(a, b) {
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] - b[i];
  return 0;
}

// A namespace's releases, highest version first; ones that do not read as
// MAJOR.MINOR.PATCH left out.
function sortedReleases(choice) {
  return (Array.isArray(choice && choice.versions) ? choice.versions : [])
    .map((release) => ({ ...release, parsed: parseVersion(release && release.version) }))
    .filter((release) => release.parsed)
    .sort((a, b) => compareVersions(b.parsed, a.parsed));
}

// The options for a namespace key: every released namespace not listed yet.
export function namespaceOptions(choices, listed = []) {
  return (choices || [])
    .filter((choice) => choice && typeof choice.namespace === "string" && !listed.includes(choice.namespace))
    .map((choice) => {
      const newest = sortedReleases(choice)[0];
      const name = choice.name ? `${choice.name}, ` : "";
      return {
        label: choice.namespace,
        detail: newest ? `${name}newest ${newest.version}` : choice.name || undefined,
        type: "property",
      };
    });
}

// The options for a namespace's range: a caret range from the newest
// release of each major (`^1.3`, or `^0.4.2` under 1.0.0, where a caret
// stays within the minor anyway), then each release on its own.
export function versionOptions(choices, namespace) {
  const choice = (choices || []).find((c) => c && c.namespace === namespace);
  if (!choice) return [];
  const releases = sortedReleases(choice);

  const carets = [];
  const majors = new Set();
  for (const release of releases) {
    const [major, minor] = release.parsed;
    if (majors.has(major)) continue;
    majors.add(major);
    const range = major === 0 ? `^${release.version}` : `^${major}.${minor}`;
    carets.push({
      label: range,
      detail: `${release.version} now, and later ${major === 0 ? `0.${minor}.x` : `${major}.x`} releases`,
      type: "constant",
      boost: carets.length === 0 ? 2 : 1,
    });
  }

  const exact = releases.map((release) => ({
    label: release.version,
    detail: release.released ? `this release only, ${release.released}` : "this release only",
    type: "constant",
  }));

  return [...carets, ...exact];
}

// A CodeMirror completion source over `getChoices()`. A root pick writes
// the key and an indented line under it, a namespace pick its `name: `,
// each opening the next list (`startCompletion`).
export function openapiCompletionSource(getChoices, startCompletion) {
  return (context) => {
    const doc = context.state.doc;
    const line = doc.lineAt(context.pos);
    const before = line.text.slice(0, context.pos - line.from);
    const lines = { length: doc.lines, get: (i) => doc.line(i + 1).text };
    const token = openapiToken(lines, line.number - 1, before, context.explicit);
    if (!token) return null;

    const choices = getChoices() || [];
    const reopen = (view) => setTimeout(() => startCompletion(view), 0);
    const rest = line.text.slice(context.pos - line.from);

    let options;
    if (token.kind === "root") {
      options = [
        {
          label: `${DEPENDENCIES_KEY}:`,
          detail: "the releases of other definitions this one uses",
          type: "keyword",
          apply: (view, _completion, from, to) => {
            const insert = `${DEPENDENCIES_KEY}:\n  `;
            const end = to + rest.match(/^[^\s]*/)[0].length;
            view.dispatch({ changes: { from, to: end, insert }, selection: { anchor: from + insert.length } });
            if (choices.length > 0) reopen(view);
          },
        },
      ];
    } else if (token.kind === "namespace") {
      options = namespaceOptions(choices, token.listed).map((option) => ({
        ...option,
        apply: (view, completion, from, to) => {
          const end = to + rest.match(/^[^\s:]*:?\s*/)[0].length;
          const insert = `${completion.label}: `;
          view.dispatch({ changes: { from, to: end, insert }, selection: { anchor: from + insert.length } });
          reopen(view);
        },
      }));
    } else {
      options = versionOptions(choices, token.namespace);
    }
    if (options.length === 0) return null;

    return { from: line.from + token.from, options, validFor: /^[^\s:]*$/ };
  };
}
