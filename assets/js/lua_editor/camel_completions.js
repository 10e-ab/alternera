// What a Camel step's routes written here offer while they are edited
// (PluginHosts.StepEditor, `"camel_yaml"` on yaml_text.js): the Camel
// dialect of the Text layouts' shared core (yaml_text.js), as plain data,
// tested on its own (camel_completions.test.mjs).
//
// `schema` is what the server sends: the host's vocabulary (the Camel
// host's WrittenVocabulary, from its own Camel, cut to what a written
// route may hold) with the tenant's `variables` (names only) and the
// step's input rows (`inputs`, `{name, as}`) beside it:
//
//   types        each mapping by name: `{description, string, expression,
//                properties: {key: {description, type, enum, ref, items,
//                steps, uri, options, bean_properties}}}`; `document` is a
//                list item at the top
//   steps        the keys a list of steps takes, each its type's name
//   expressions  the languages, each its type's name
//   components   the schemes a URI may name: `{title, description,
//                syntax, path, options: {name: {description, type, enum,
//                default}}}`
//   beans, calls the disk beans `#name` may name, the disk routes a
//                `direct:` may call
//   bean_types   the types `beans:` may create, `{properties: {name:
//                type}}`
//   simple       the `${…}` tokens, `{token, names, info}`
//   routes       the routes the last check read in the document
//
// Inside a value the dialect completes before the shared core does: a
// `{{` reference, a `${…}` token, and an endpoint URI (its scheme, a
// `direct:` target, an option after `?` or `&`, a `#bean` or an option's
// value after `=`).

import { childKeys, entry, itemKeys, linePath, pathNames, textCompletions, textHover } from "./yaml_text.js";

// A written route holds no Lua.
const NO_LUA = /(?!)/;

const typeOf = (schema, name) => ((schema.types || {})[name] ? schema.types[name] : null);

// The keys of the mapping a path step opened: a list item's (its dash's
// line) or a key's (the mapping under it).
const keysAt = (lines, step) => (step.item ? itemKeys(lines, step.line) : childKeys(lines, step.line));

// The value as written, quotes taken off.
const bare = (value) => (value || "").replace(/^["']|["']$/g, "");

// The scheme a URI starts with, or null.
const schemeOf = (uri) => {
  const m = /^([a-z][a-z0-9+.-]*):/.exec(bare(uri));
  return m ? m[1] : null;
};

// What holds a key at `path`, walked from the document's list down:
//   {kind: "type", type, keys}      a mapping of a type the host listed
//   {kind: "steps", keys}           a list item of steps (its key is the step)
//   {kind: "options", scheme, keys} an endpoint's `parameters:`
//   {kind: "bean_properties", beanType, keys}
//   {kind: null}                    nothing known
export function mappingAt(lines, path, schema) {
  const names = pathNames(path);
  if (!schema.types || names.length === 0) return { kind: null };

  // The state after each step: a list (`list` of a type, or of steps) or
  // a mapping (`type`, `steps` item, `options`, `bean_properties`).
  let state = { list: "document" };
  let at = null;

  for (let i = 0; i < names.length; i += 1) {
    const name = names[i];
    const step = path[i];

    if (state.list || state.stepList) {
      if (name !== "[]") return { kind: null };
      state = state.stepList ? { stepItem: true } : { type: state.list };
      at = step;
      continue;
    }

    if (state.stepItem) {
      const typeName = (schema.steps || {})[name];
      if (!typeName) return { kind: null };
      state = { type: typeName };
      at = step;
      continue;
    }

    if (state.type) {
      const type = typeOf(schema, state.type);
      if (!type) return { kind: null };
      const property = (type.properties || {})[name];
      const language = type.expression && (schema.expressions || {})[name];

      if (!property && language) {
        state = { type: language };
      } else if (!property) {
        return { kind: null };
      } else if (property.steps) {
        state = { stepList: true };
      } else if (property.items) {
        state = { list: property.items };
      } else if (property.ref) {
        state = { type: property.ref };
      } else if (property.options) {
        state = { options: schemeOf(keysAt(lines, at).uri) };
      } else if (property.bean_properties) {
        state = { beanProperties: bare(keysAt(lines, at).type) };
      } else {
        return { kind: null };
      }
      at = step;
      continue;
    }

    return { kind: null };
  }

  const keys = keysAt(lines, at);
  if (state.stepItem) return { kind: "steps", keys };
  if (state.type) return { kind: "type", type: state.type, keys };
  if ("options" in state) return { kind: "options", scheme: state.options, keys };
  if ("beanProperties" in state) return { kind: "bean_properties", beanType: state.beanProperties, keys };
  return { kind: null };
}

const field = (key, p) => ({
  key,
  description: p.description || p.title,
  type: p.enum ? "enum" : p.type,
  values: p.enum,
});

export function fieldsOf(mapping, schema) {
  switch (mapping.kind) {
    case "steps":
      // A step written as one value whose type is a choice (convertBodyTo:
      // String) takes those values after its key.
      return Object.entries(schema.steps || {}).map(([key, typeName]) => {
        const type = typeOf(schema, typeName) || {};
        const one = type.string && ((type.properties || {}).type || {}).enum;
        return { key, description: type.description || type.title, type: one ? "enum" : "step", values: one || undefined };
      });

    case "type": {
      const type = typeOf(schema, mapping.type) || {};
      const own = Object.entries(type.properties || {}).map(([key, p]) => field(key, p));
      const languages = type.expression
        ? Object.entries(schema.expressions || {}).map(([key, typeName]) => {
            const language = typeOf(schema, typeName) || {};
            return { key, description: language.description || language.title, type: "expression" };
          })
        : [];
      return [...languages, ...own];
    }

    case "options": {
      const component = (schema.components || {})[mapping.scheme];
      if (!component) return [];
      return Object.entries(component.options || {}).map(([key, p]) => field(key, p));
    }

    case "bean_properties": {
      const type = (schema.bean_types || {})[mapping.beanType];
      if (!type) return [];
      return Object.entries(type.properties || {}).map(([key, kind]) => ({
        key,
        type: kind,
        description: `A ${kind} property of the bean.`,
      }));
    }

    default:
      return [];
  }
}

const ROUTE = "route:\n    from:\n      uri: direct:${main}\n      steps:\n        - ${}";
const BEANS = "beans:\n    - name: ${name}\n      type: ${type}\n      properties:\n        ${}";

// Whole entries for a new list item: a route or a beans entry at the top,
// the usual steps in a list of steps, a when in a choice.
export function entryTemplates(mapping, schema) {
  if (mapping.kind === "type" && mapping.type === "document") {
    const out = [entry("route", "from, steps", ROUTE, "A route a step calls by its direct: name.")];
    if (((typeOf(schema, "document") || {}).properties || {}).beans) {
      out.push(entry("beans", "name, type, properties", BEANS, "The beans this document creates."));
    }
    return out;
  }

  if (mapping.kind === "type" && mapping.type === "WhenDefinition") {
    return [entry("when", "simple, steps", "simple: ${}\n  steps:\n    - ${}", "A branch taken when its predicate holds.")];
  }

  if (mapping.kind === "type" && mapping.type === "bean") {
    return [entry("bean", "name, type, properties", "name: ${name}\n  type: ${type}\n  properties:\n    ${}", "A bean.")];
  }

  if (mapping.kind !== "steps") return [];
  const has = (key) => key in (schema.steps || {});
  const info = (key) => {
    const type = typeOf(schema, (schema.steps || {})[key]) || {};
    return type.description;
  };
  const templates = [
    ["to", "uri", "to: ${uri}"],
    ["setBody", "simple", "setBody:\n    simple: ${}"],
    ["setHeader", "name, simple", "setHeader:\n    name: ${name}\n    simple: ${}"],
    ["log", "message", "log: ${message}"],
    [
      "choice",
      "when, otherwise",
      "choice:\n    when:\n      - simple: ${}\n        steps:\n          - ${}\n    otherwise:\n      steps:\n        - ${}",
    ],
    ["split", "simple, steps", "split:\n    simple: ${}\n    steps:\n      - ${}"],
    ["doTry", "steps, doCatch", "doTry:\n    steps:\n      - ${}\n    doCatch:\n      - exception:\n          - java.lang.Exception\n        steps:\n          - ${}"],
  ];
  return templates
    .filter(([key]) => has(key))
    .map(([key, detail, snippet]) => entry(key, detail, snippet, info(key)));
}

// The routes the document starts: each `direct:<name>` after a `uri:`
// whose next key up is `from`, as a route's from holds it.
export function documentRoutes(lines) {
  const out = [];
  lines.forEach((text, index) => {
    const m = /^\s*uri:\s*["']?direct:([A-Za-z0-9_.-]+)/.exec(text);
    if (!m) return;
    for (let i = index - 1; i >= 0; i -= 1) {
      const t = lines[i].trim();
      if (t === "" || t.startsWith("#")) continue;
      if (/^(?:-\s+)?from:\s*$/.test(t)) out.push(m[1]);
      break;
    }
  });
  return [...new Set(out)];
}

// The beans the document defines, by name.
export function documentBeans(lines) {
  const out = [];
  let inBeans = null;
  for (const text of lines) {
    const indent = text.length - text.trimStart().length;
    if (/^\s*-\s+beans:\s*$/.test(text)) {
      inBeans = indent;
      continue;
    }
    if (inBeans === null || text.trim() === "") continue;
    if (indent <= inBeans) {
      inBeans = null;
      continue;
    }
    const m = /^\s*(?:-\s+)?name:\s*["']?([A-Za-z][A-Za-z0-9_]*)/.exec(text);
    if (m) out.push(m[1]);
  }
  return out;
}

// What role a value on this line plays as a URI: "from", "to", "toD" or
// null. `to:`/`toD:` as a step, or `uri:` in a from or a to.
function uriRole(lines, index, m, schema) {
  const key = m.key;
  const path = linePath(lines, index, m.indent, m.dash);
  const mapping = mappingAt(lines, path, schema);

  if ((key === "to" || key === "toD") && mapping.kind === "steps") return key;
  if (key !== "uri" || mapping.kind !== "type") return null;
  if (mapping.type === "from") return "from";
  if (mapping.type === "ToDefinition") return "to";
  if (mapping.type === "ToDynamicDefinition") return "toD";
  return null;
}

// A line up to the cursor read as `key: value-so-far`.
function valueLine(textBefore) {
  const m = /^(\s*)(-\s+)?([\w-]+)\s*:\s+(["']?)(.*)$/.exec(textBefore);
  if (!m) return null;
  return { indent: m[1].length, dash: !!m[2], key: m[3], quote: m[4], value: m[5], valueFrom: textBefore.length - m[5].length };
}

const option = (label, info, extra = {}) => ({ label, info, type: "enum", ...extra });

// `{{NAME}}` and `{{secret.NAME}}`: the tenant's names.
function placeholderCompletions(textBefore, schema) {
  const m = /\{\{((?:secret\.)?[A-Za-z0-9_]*)$/.exec(textBefore);
  if (!m) return null;
  const vars = schema.variables || { plain: [], secret: [] };
  const options = [
    ...(vars.plain || []).map((name) => option(name, "A variable of the tenant.", { apply: `${name}}}`, type: "variable" })),
    ...(vars.secret || []).map((name) =>
      option(`secret.${name}`, "A secret of the tenant: its value is never shown.", { apply: `secret.${name}}}`, type: "variable" }),
    ),
  ];
  return options.length ? { from: textBefore.length - m[1].length, options, fresh: true } : null;
}

// Inside `${…}`: the tokens the host allows, and the input names after a
// header., exchangeProperty. or body[.
function simpleCompletions(textBefore, schema) {
  const m = /\$\{([^{}]*)$/.exec(textBefore);
  if (!m) return null;
  const inside = m[1];
  const inputs = schema.inputs || [];

  const named = /^(?:in\.)?(header|headers|exchangeProperty)\.([A-Za-z0-9_]*)$/.exec(inside);
  if (named) {
    const as = named[1] === "exchangeProperty" ? "property" : "header";
    const options = inputs
      .filter((i) => i.as === as)
      .map((i) => option(i.name, `The step's input ${i.name}, sent as a ${as}.`, { apply: `${i.name}}` }));
    return options.length ? { from: textBefore.length - named[2].length, options, fresh: true } : null;
  }

  const field = /^(?:in\.)?body\[([A-Za-z0-9_]*)$/.exec(inside);
  if (field) {
    const options = inputs
      .filter((i) => i.as === "field")
      .map((i) => option(i.name, `The step's input ${i.name}, a field of the body.`, { apply: `${i.name}]}` }));
    return options.length ? { from: textBefore.length - field[1].length, options, fresh: true } : null;
  }

  if (!/^[\w.:-]*$/.test(inside)) return null;
  const options = (schema.simple || []).map((t) =>
    option(t.token, t.info, { apply: t.names || t.token.endsWith("[") ? t.token : `${t.token}}`, type: "function" }),
  );
  return options.length ? { from: textBefore.length - inside.length, options, fresh: true } : null;
}

// An endpoint URI: its scheme, a direct: target, an option, a value.
function uriCompletions(lines, index, textBefore, schema) {
  const line = valueLine(textBefore);
  if (!line || !["uri", "to", "toD"].includes(line.key)) return null;
  const role = uriRole(lines, index, line, schema);
  if (!role) return null;

  const uri = line.value;
  const components = schema.components || {};
  const at = (typed) => textBefore.length - typed.length;

  // The scheme.
  if (/^[a-z0-9+.-]*$/.test(uri)) {
    const schemes = Object.keys(components).filter((s) =>
      role === "from" ? s === "direct" : role === "toD" ? s !== "direct" : true,
    );
    const options = schemes.map((s) =>
      option(`${s}:`, components[s].description, { detail: components[s].syntax, type: "namespace" }),
    );
    return options.length ? { from: at(uri), options, fresh: true } : null;
  }

  const scheme = schemeOf(uri);
  const component = components[scheme];
  if (!component) return null;

  // A route to call: the document's, and the host routes listed.
  const direct = /^direct:([A-Za-z0-9_.-]*)$/.exec(uri);
  if (direct) {
    if (role === "from") return null;
    // The last check's routes (`routes`), and what the text shows now: the
    // check lags an edit, the text misses a route written in flow style.
    const names = [...new Set([...(schema.routes || []), ...documentRoutes(lines)])];
    const own = names.map((n) => option(n, "A route of this document."));
    const host = (schema.calls || []).map((n) => option(n, "A route of the host's that written routes may call."));
    const options = [...own, ...host];
    return options.length ? { from: at(direct[1]), options, fresh: true } : null;
  }

  const query = uri.indexOf("?");
  if (query < 0) return null;
  const params = uri.slice(query + 1);
  const last = params.split("&").pop();
  const present = new Set(params.split("&").map((p) => p.split("=")[0]));

  // An option's name.
  if (!last.includes("=")) {
    const options = Object.entries(component.options || {})
      .filter(([name]) => !present.has(name) || name === last)
      .map(([name, p]) =>
        option(name, p.description, { detail: p.default !== undefined ? `${p.type} = ${p.default}` : p.type, apply: `${name}=`, type: "property" }),
      );
    return options.length ? { from: at(last), options, fresh: true } : null;
  }

  // An option's value: a bean after #, or what the option takes.
  const [name, value] = [last.slice(0, last.indexOf("=")), last.slice(last.indexOf("=") + 1)];
  const p = (component.options || {})[name];
  if (value.startsWith("#")) {
    const beans = [
      ...(schema.beans || []).map((b) => option(`#${b}`, "A bean of the host's that written routes may use.")),
      ...documentBeans(lines).map((b) => option(`#${b}`, "A bean this document creates.")),
    ];
    return beans.length ? { from: at(value), options: beans, fresh: true } : null;
  }
  if (!p) return null;
  const values = p.enum || (p.type === "boolean" ? ["true", "false"] : null);
  if (!values) return null;
  return { from: at(value), options: values.map((v) => option(v)), fresh: true };
}

// ---- SQL in a sql: or sql-stored: URI -------------------------------
//
// The database behind a host data source the URI names (`dataSource=#x`
// further along the line, one of the host's `beans`) is the schema's
// `databases[x]`: `names` (tables, views, procedures), `columns` and
// `parameters` by "<schema>.<name>", each `{error, retry}` when the host
// could not read it (asked again when `retry`). What is missing goes out as `needs` (`{bean}`, `{bean,
// table | procedure: {schema, name}}`) and arrives later; a data source
// the document defines is not described.

const SQL_TABLE_KEYWORDS = new Set(["from", "join", "into", "update", "table"]);
const NOT_ALIASES = new Set([
  "where", "on", "join", "inner", "left", "right", "full", "outer", "cross", "set", "values", "order",
  "group", "having", "union", "with", "as", "and", "or", "limit", "offset", "using", "select",
]);

const unquote = (name) => name.replace(/[\[\]"`]/g, "");

// The key of a table's columns or a procedure's parameters.
const objectKey = (o) => (o.schema ? `${o.schema}.${o.name}` : o.name);

const objectRef = (o) => (o.schema ? { schema: o.schema, name: o.name } : { name: o.name });

// The name to write for a table or procedure: bare in the default schema.
const written = (o, db) => (o.schema && o.schema !== db.default_schema ? `${o.schema}.${o.name}` : o.name);

// The named table or procedure among `list`, as the query writes it.
function findObject(list, ref, db) {
  const parts = unquote(ref).toLowerCase().split(".");
  const name = parts.pop();
  const schema = parts.pop();
  const matching = list.filter((o) => o.name.toLowerCase() === name);
  if (schema) return matching.find((o) => (o.schema || "").toLowerCase() === schema) || null;
  const own = matching.find((o) => o.schema === db.default_schema);
  return own || (matching.length === 1 ? matching[0] : null);
}

// The tables a query names, with their aliases: [{ref, alias}].
export function sqlTables(query) {
  const found = [];
  const re = /\b(?:from|join|update|into)\s+([\w.\[\]"`]+)(?:\s+(?:as\s+)?(\w+))?/gi;
  let m;
  while ((m = re.exec(query))) {
    const alias = m[2] && !NOT_ALIASES.has(m[2].toLowerCase()) ? m[2] : null;
    found.push({ ref: m[1], alias });
  }
  return found;
}

// The data source a sql: URI names on this line: `dataSource=#x`.
function dataSourceOf(line) {
  const m = /[?&]dataSource=\s*#(?:bean:)?([A-Za-z][A-Za-z0-9_]*)/.exec(line);
  return m ? m[1] : null;
}

// A table's or procedure's columns or parameters, or a need for them.
function detailOf(db, group, o, bean, kind, needs) {
  const got = (db[group] || {})[objectKey(o)];
  if (got === undefined || (got && got.error && got.retry)) needs.push({ bean, [kind]: objectRef(o) });
  return Array.isArray(got) ? got : [];
}

const columnOption = (c, table) =>
  option(c.name, `A column of ${table}${c.nullable ? "" : ", never null"}.`, { detail: c.type, type: "property" });

function sqlCompletions(lines, index, textBefore, schema) {
  const line = valueLine(textBefore);
  if (!line || !["uri", "to", "toD"].includes(line.key)) return null;
  const role = uriRole(lines, index, line, schema);
  if (role !== "to" && role !== "toD") return null;
  const stored = line.value.startsWith("sql-stored:");
  if (!stored && !line.value.startsWith("sql:")) return null;
  const query = line.value.slice(stored ? "sql-stored:".length : "sql:".length);
  if (query.includes("?")) return null;

  const whole = lines[index] || "";
  const bean = dataSourceOf(whole.slice(textBefore.length)) || dataSourceOf(whole);
  if (!bean || !(schema.beans || []).includes(bean)) return null;

  const db = ((schema.databases || {})[bean] || {});
  const names = db.names;
  // Not read yet, or failed in a way that may pass (`retry`): ask (the
  // hook asks again only after a while).
  if (names === undefined || (names && names.error && names.retry)) {
    return { from: textBefore.length, options: [], needs: [{ bean }] };
  }
  if (!names || names.error) return null;

  const word = /[\w.\[\]"`]*$/.exec(textBefore)[0];
  const at = (typed) => textBefore.length - typed.length;
  const needs = [];

  if (stored) {
    const open = query.indexOf("(");
    if (open < 0) {
      const options = (names.procedures || []).map((p) =>
        option(written(p, names), `A procedure of #${bean}.`, { type: "function", apply: `${written(p, names)}(` }),
      );
      return options.length ? { from: at(word), options, fresh: true } : null;
    }
    const procedure = findObject(names.procedures || [], query.slice(0, open).trim(), names);
    if (!procedure) return null;
    const parameters = detailOf(db, "parameters", procedure, bean, "procedure", needs);
    const position = query.slice(open + 1).split(",").length - 1;
    const template = (p) =>
      p.mode === "out"
        ? `OUT ${p.jdbc_type} ${p.name}`
        : p.mode === "inout"
          ? `INOUT ${p.jdbc_type} \${body[${p.name}]} ${p.name}`
          : `${p.jdbc_type} \${body[${p.name}]}`;
    const options = parameters.slice(position).map((p, i) =>
      option(p.name, `Parameter ${position + i + 1} of ${procedure.name}, ${p.mode}.`, {
        detail: p.type,
        apply: template(p),
        type: "variable",
      }),
    );
    if (position === 0 && parameters.length > 1) {
      options.unshift(
        option("all parameters", `Every parameter of ${procedure.name}, in order.`, {
          apply: parameters.map(template).join(", ") + ")",
          type: "keyword",
        }),
      );
    }
    const from = at(/[\w]*$/.exec(textBefore)[0]);
    return { from, options, fresh: true, needs };
  }

  const tables = names.tables || [];
  const before = query.slice(0, query.length - word.length);
  const previous = (/(\w+)\s*$/.exec(before) || [])[1];
  const afterComma = /,\s*$/.test(before);
  const lastKeyword = ((before.match(/\b(from|join|into|update|table|where|select|set|on|by|having)\b/gi) || []).pop() || "")
    .toLowerCase();

  // A table: after from, join, into, update, or a comma in a from list.
  if ((previous && SQL_TABLE_KEYWORDS.has(previous.toLowerCase())) || (afterComma && lastKeyword === "from")) {
    const dot = word.lastIndexOf(".");
    if (dot > 0) {
      const schemaName = unquote(word.slice(0, dot)).toLowerCase();
      const options = tables
        .filter((t) => (t.schema || "").toLowerCase() === schemaName)
        .map((t) => option(t.name, `A ${t.kind} of #${bean}.`, { type: "class" }));
      return options.length ? { from: at(word.slice(dot + 1)), options, fresh: true } : null;
    }
    const options = tables.map((t) => option(written(t, names), `A ${t.kind} of #${bean}.`, { type: "class" }));
    return options.length ? { from: at(word), options, fresh: true } : null;
  }

  // A column: of `alias.` (or `table.`), else of every table the query
  // names, its text after the cursor included.
  const rest = whole.slice(textBefore.length);
  const fullQuery = query + rest.slice(0, rest.indexOf("?") < 0 ? rest.length : rest.indexOf("?"));
  const named = sqlTables(fullQuery)
    .map((t) => ({ ...t, table: findObject(tables, t.ref, names) }))
    .filter((t) => t.table);

  const dot = word.lastIndexOf(".");
  if (dot > 0) {
    const qualifier = unquote(word.slice(0, dot)).toLowerCase();
    const target = named.find(
      (t) => (t.alias || "").toLowerCase() === qualifier || t.table.name.toLowerCase() === qualifier,
    );
    if (!target) return null;
    const columns = detailOf(db, "columns", target.table, bean, "table", needs);
    const options = columns.map((c) => columnOption(c, target.table.name));
    return { from: at(word.slice(dot + 1)), options, fresh: true, needs };
  }

  if (word === "" || named.length === 0) return needs.length ? { from: at(word), options: [], needs } : null;
  const seen = new Set();
  const options = [];
  for (const t of named) {
    for (const c of detailOf(db, "columns", t.table, bean, "table", needs)) {
      if (seen.has(c.name)) continue;
      seen.add(c.name);
      options.push(columnOption(c, t.table.name));
    }
  }
  return { from: at(word), options, needs };
}

export const CAMEL = { luaKey: NO_LUA, mappingAt, fieldsOf, entryTemplates, valueDoc };

// Completions at the end of `textBefore` (line `index`'s text up to the
// cursor): `{from, options, fresh, needs}` or null.
export function camelCompletions(lines, index, textBefore, schema) {
  if (!schema || !schema.types) return null;
  return (
    placeholderCompletions(textBefore, schema) ||
    simpleCompletions(textBefore, schema) ||
    sqlCompletions(lines, index, textBefore, schema) ||
    uriCompletions(lines, index, textBefore, schema) ||
    textCompletions(lines, index, textBefore, schema, CAMEL)
  );
}

// The doc of a URI value: its component's.
function valueDoc(key, value, mapping, schema) {
  if (!["uri", "to", "toD"].includes(key)) return null;
  const scheme = schemeOf(value);
  const component = scheme && (schema.components || {})[scheme];
  if (!component) return null;
  return { label: component.title || scheme, detail: component.syntax, info: component.description };
}

// The doc of the key or URI under column `col` of line `index`, or null.
export function camelHover(lines, index, col, schema) {
  if (!schema || !schema.types) return null;
  return textHover(lines, index, col, schema, CAMEL);
}
