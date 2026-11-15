// Tests for a Camel step's routes written here: completion and hover.
// Run with Node's own runner,
// `node --test assets/js/lua_editor/camel_completions.test.mjs`.
import { test } from "node:test";
import assert from "node:assert/strict";
import * as C from "./camel_completions.js";

// A vocabulary as the Camel host's WrittenVocabulary sends it, cut short.
const schema = {
  types: {
    document: {
      properties: {
        route: { type: "object", ref: "route", description: "A route." },
        beans: { type: "array", items: "bean", description: "The beans." },
      },
    },
    route: {
      properties: {
        id: { type: "string", description: "The route's id." },
        from: { type: "object", ref: "from", description: "Where it starts." },
      },
    },
    from: {
      properties: {
        uri: { type: "string", uri: "from", description: "direct:<name>." },
        steps: { type: "array", steps: true, description: "What it does." },
      },
    },
    bean: {
      properties: {
        name: { type: "string", description: "The name." },
        type: { type: "string", enum: ["com.zaxxer.hikari.HikariDataSource"], description: "The class." },
        properties: { type: "object", bean_properties: true, description: "Its properties." },
      },
    },
    ToDefinition: {
      string: true,
      description: "Sends the message to an endpoint",
      properties: {
        uri: { type: "string", uri: "to", description: "The endpoint." },
        parameters: { type: "object", options: true, description: "Its options." },
      },
    },
    ToDynamicDefinition: {
      string: true,
      description: "Sends to a dynamic endpoint",
      properties: { uri: { type: "string", uri: "to", description: "The endpoint." } },
    },
    SetHeaderDefinition: {
      expression: true,
      description: "Sets a message header",
      properties: { name: { type: "string", description: "The header's name." } },
    },
    ChoiceDefinition: {
      description: "Routes on predicates",
      properties: {
        when: { type: "array", items: "WhenDefinition", description: "The when clauses." },
        otherwise: { ref: "OtherwiseDefinition", description: "The otherwise." },
      },
    },
    WhenDefinition: {
      expression: true,
      properties: { steps: { type: "array", steps: true, description: "Its steps." } },
    },
    OtherwiseDefinition: { properties: { steps: { type: "array", steps: true, description: "Its steps." } } },
    SplitDefinition: {
      expression: true,
      description: "Splits",
      properties: { streaming: { type: "boolean", description: "On demand." } },
    },
    ConvertBodyDefinition: {
      string: true,
      description: "Converts the body",
      properties: { type: { type: "string", enum: ["String", "java.util.Map"], description: "The type." } },
    },
    "language.SimpleExpression": { string: true, description: "Evaluates a Camel simple expression", properties: {} },
    "language.ConstantExpression": { string: true, description: "A fixed value", properties: {} },
  },
  steps: {
    to: "ToDefinition",
    toD: "ToDynamicDefinition",
    setHeader: "SetHeaderDefinition",
    choice: "ChoiceDefinition",
    split: "SplitDefinition",
    convertBodyTo: "ConvertBodyDefinition",
  },
  expressions: { simple: "language.SimpleExpression", constant: "language.ConstantExpression" },
  components: {
    direct: { title: "Direct", description: "Calls another route", syntax: "direct:name", options: { timeout: { type: "duration" } } },
    sql: {
      title: "SQL",
      description: "Perform SQL queries",
      syntax: "sql:query",
      options: {
        dataSource: { type: "object", description: "The data source." },
        outputType: { type: "string", enum: ["SelectOne", "SelectList"], description: "What it answers." },
        noop: { type: "boolean", default: "false", description: "Keeps the body." },
      },
    },
    log: { title: "Log", description: "Logs", syntax: "log:loggerName", options: {} },
  },
  beans: ["erp"],
  calls: ["customer.lookup"],
  bean_types: { "com.zaxxer.hikari.HikariDataSource": { properties: { jdbcUrl: "text", maximumPoolSize: "integer" } } },
  simple: [
    { token: "body", info: "The body." },
    { token: "body[", info: "A field." },
    { token: "header.", names: true, info: "A header." },
    { token: "exchangeId", info: "The id." },
  ],
  variables: { plain: ["GREETING"], secret: ["API_KEY"] },
  inputs: [
    { name: "id", as: "field" },
    { name: "tier", as: "header" },
    { name: "who", as: "property" },
  ],
};

const DOC = [
  "- route:",
  "    from:",
  "      uri: direct:main",
  "      steps:",
  "        - to: direct:helper",
  "- route:",
  "    from:",
  "      uri: direct:helper",
  "      steps:",
  "        - setHeader:",
  "            name: x",
  "            simple: hi",
];

// Completions with the cursor at the end of `line` put at `index`
// (replacing the line there, or after the last).
function complete(lines, index, line) {
  const doc = [...lines];
  doc[index] = line;
  return C.camelCompletions(doc, index, line, schema);
}

const labels = (result) => (result ? result.options.map((o) => o.label) : []);

test("no vocabulary, no completion", () => {
  assert.equal(C.camelCompletions(["- "], 0, "- ", {}), null);
});

test("a new list item at the top offers a route and a beans entry", () => {
  const result = complete([], 0, "- ");
  assert.ok(labels(result).includes("route"));
  assert.ok(labels(result).includes("beans"));
  assert.equal(result.fresh, true);
});

test("a route's keys, and from's", () => {
  assert.deepEqual(labels(complete(["- route:"], 1, "    ")).sort(), ["from", "id"]);
  assert.deepEqual(labels(complete(["- route:", "    from:"], 2, "      ")).sort(), ["steps", "uri"]);
});

test("a step in a list of steps: the host's step keys, and whole steps", () => {
  const result = complete(DOC.slice(0, 4), 4, "        - ");
  const all = labels(result);
  for (const key of ["to", "toD", "setHeader", "choice", "split", "convertBodyTo"]) assert.ok(all.includes(key), key);
  // A snippet for the usual ones the host allows; setBody is not allowed here.
  assert.ok(result.options.some((o) => o.label === "to" && o.snippet));
  assert.ok(!all.includes("setBody"));
});

test("an expression step offers its own keys and the languages", () => {
  const lines = [...DOC.slice(0, 9), "        - setHeader:"];
  const all = labels(complete(lines, 10, "            "));
  assert.deepEqual(all.sort(), ["constant", "name", "simple"]);
});

test("keys already written are not offered again", () => {
  const all = labels(complete(DOC, 12, "            "));
  assert.ok(!all.includes("name"));
  assert.ok(!all.includes("simple"));
});

test("a choice's when items and otherwise steps", () => {
  const lines = [...DOC.slice(0, 4), "        - choice:", "            when:"];
  assert.ok(labels(complete(lines, 6, "              - ")).includes("simple"));
  const other = [...DOC.slice(0, 4), "        - choice:", "            otherwise:", "              steps:"];
  assert.ok(labels(complete(other, 7, "                - ")).includes("to"));
});

test("a boolean option of a step takes true or false", () => {
  const lines = [...DOC.slice(0, 4), "        - split:"];
  assert.deepEqual(labels(complete(lines, 5, "            streaming: ")), ["true", "false"]);
});

test("a step written as one value takes its type's choices", () => {
  assert.deepEqual(labels(complete(DOC.slice(0, 4), 4, "        - convertBodyTo: ")), ["String", "java.util.Map"]);
});

test("a to's scheme: the host's components and direct", () => {
  const result = complete(DOC.slice(0, 4), 4, "        - to: ");
  assert.deepEqual(labels(result).sort(), ["direct:", "log:", "sql:"]);
  assert.equal(result.from, "        - to: ".length);
});

test("a toD's scheme leaves direct out, a from's is direct only", () => {
  assert.deepEqual(labels(complete(DOC.slice(0, 4), 4, "        - toD: s")).sort(), ["log:", "sql:"]);
  assert.deepEqual(labels(complete(["- route:", "    from:"], 2, "      uri: ")), ["direct:"]);
});

test("a direct: target: the document's routes and the host's calls", () => {
  const result = complete(DOC, 4, "        - to: direct:");
  assert.deepEqual(labels(result).sort(), ["customer.lookup", "helper", "main"]);
  assert.equal(result.from, "        - to: direct:".length);
});

test("a direct: target also takes the routes the last check read", () => {
  const withRoutes = { ...schema, routes: ["flow.style"] };
  const doc = [...DOC];
  doc[4] = "        - to: direct:";
  const result = C.camelCompletions(doc, 4, doc[4], withRoutes);
  assert.deepEqual(labels(result).sort(), ["customer.lookup", "flow.style", "helper", "main"]);
});

test("an endpoint's options after ? and &, without those present", () => {
  const line = "        - to: sql:select * from c where id = :#id?";
  const result = complete(DOC.slice(0, 4), 4, line);
  assert.deepEqual(labels(result).sort(), ["dataSource", "noop", "outputType"]);
  assert.equal(result.options.find((o) => o.label === "noop").apply, "noop=");
  const next = complete(DOC.slice(0, 4), 4, `${line}noop=true&`);
  assert.deepEqual(labels(next).sort(), ["dataSource", "outputType"]);
});

test("an option's value: a bean after #, an enum, a boolean", () => {
  const base = "        - to: \"sql:select 1?";
  const beans = [...DOC, "- beans:", "    - name: crm", "      type: com.zaxxer.hikari.HikariDataSource"];
  assert.deepEqual(labels(complete(beans, 4, `${base}dataSource=#`)).sort(), ["#crm", "#erp"]);
  assert.deepEqual(labels(complete(DOC, 4, `${base}outputType=`)), ["SelectOne", "SelectList"]);
  assert.deepEqual(labels(complete(DOC, 4, `${base}noop=t`)), ["true", "false"]);
});

test("a to written as a mapping: its uri and its parameters", () => {
  const lines = [...DOC.slice(0, 4), "        - to:", "            uri: sql:select 1", "            parameters:"];
  assert.ok(labels(complete(lines, 5, "            uri: s")).includes("sql:"));
  assert.deepEqual(labels(complete(lines, 7, "              ")).sort(), ["dataSource", "noop", "outputType"]);
});

test("a bean's type and its properties", () => {
  const lines = ["- beans:", "    - name: crm", "      type: com.zaxxer.hikari.HikariDataSource", "      properties:"];
  assert.deepEqual(labels(complete(lines.slice(0, 2), 2, "      type: ")), ["com.zaxxer.hikari.HikariDataSource"]);
  assert.deepEqual(labels(complete(lines, 4, "        ")).sort(), ["jdbcUrl", "maximumPoolSize"]);
});

test("{{ offers the tenant's variables and secrets, by name", () => {
  const result = complete(DOC, 12, "            simple: Hi {{");
  assert.deepEqual(labels(result), ["GREETING", "secret.API_KEY"]);
  assert.equal(result.options[1].apply, "secret.API_KEY}}");
  assert.deepEqual(labels(complete(DOC, 12, "            simple: {{secret.A")), ["GREETING", "secret.API_KEY"]);
});

test("${ offers the simple tokens, then input names after header. and body[", () => {
  const tokens = complete(DOC, 12, "            simple: ${");
  assert.deepEqual(labels(tokens), ["body", "body[", "header.", "exchangeId"]);
  assert.equal(tokens.options.find((o) => o.label === "body").apply, "body}");
  assert.equal(tokens.options.find((o) => o.label === "header.").apply, "header.");
  assert.deepEqual(labels(complete(DOC, 12, "            simple: ${header.")), ["tier"]);
  assert.deepEqual(labels(complete(DOC, 12, "            simple: ${body[")), ["id"]);
  assert.deepEqual(labels(complete(DOC, 12, "            simple: ${exchangeProperty.")), ["who"]);
});

test("${ inside a URI wins over the URI's own completion", () => {
  assert.ok(labels(complete(DOC, 4, "        - toD: sql:select ${")).includes("body"));
});

test("hover: a key's description and a URI's component", () => {
  const hover = C.camelHover(DOC, 10, 13, schema);
  assert.equal(hover.info, "The header's name.");
  const uri = C.camelHover(DOC, 4, 18, schema);
  assert.equal(uri.label, "Direct");
});

test("the document's routes and beans", () => {
  assert.deepEqual(C.documentRoutes(DOC), ["main", "helper"]);
  assert.deepEqual(C.documentBeans(["- beans:", "    - name: a", "      type: t", "    - name: b", "- route:", "    id: c"]), ["a", "b"]);
});

// ---- SQL in a sql: or sql-stored: URI ---------------------------------

// Completions with the cursor at `mark` (a "|" in `line`, taken out).
function completeAt(lines, index, line, withSchema = schema) {
  const cursor = line.indexOf("|");
  const text = line.slice(0, cursor) + line.slice(cursor + 1);
  const doc = [...lines];
  doc[index] = text;
  return C.camelCompletions(doc, index, text.slice(0, cursor), withSchema);
}

const names = {
  product: "H2",
  default_schema: "PUBLIC",
  tables: [
    { schema: "PUBLIC", name: "CUSTOMER", kind: "table" },
    { schema: "PUBLIC", name: "ORDERS", kind: "table" },
    { schema: "SALES", name: "REGION", kind: "view" },
  ],
  procedures: [{ schema: "PUBLIC", name: "BUMP" }],
};

const withDb = (db) => ({ ...schema, databases: { erp: db } });

test("sql: asks for the database's names once it knows the data source", () => {
  const result = completeAt(DOC, 4, "        - to: sql:select * from |?dataSource=#erp");
  assert.deepEqual(result.needs, [{ bean: "erp" }]);
  assert.deepEqual(result.options, []);
  // No data source named, or one the host does not list: nothing to ask.
  assert.equal(completeAt(DOC, 4, "        - to: sql:select * from |"), null);
  assert.equal(completeAt(DOC, 4, "        - to: sql:select * from |?dataSource=#crm"), null);
});

test("sql: offers tables after from and join, bare in the default schema", () => {
  const s = withDb({ names });
  const after = completeAt(DOC, 4, "        - to: sql:select * from |?dataSource=#erp", s);
  assert.deepEqual(labels(after), ["CUSTOMER", "ORDERS", "SALES.REGION"]);
  assert.equal(after.fresh, true);
  const joined = completeAt(DOC, 4, "        - to: sql:select * from customer c join SALES.|?dataSource=#erp", s);
  assert.deepEqual(labels(joined), ["REGION"]);
});

test("sql: asks for a named table's columns, then offers them", () => {
  const line = "        - to: sql:select c.| from customer c where c.id = :#${body[id]}?dataSource=#erp";
  const asking = completeAt(DOC, 4, line, withDb({ names }));
  assert.deepEqual(asking.needs, [{ bean: "erp", table: { schema: "PUBLIC", name: "CUSTOMER" } }]);

  const columns = { "PUBLIC.CUSTOMER": [{ name: "ID", type: "INTEGER", nullable: false }, { name: "NAME", type: "VARCHAR", nullable: true }] };
  const got = completeAt(DOC, 4, line, withDb({ names, columns }));
  assert.deepEqual(labels(got), ["ID", "NAME"]);
  assert.deepEqual(got.needs, []);
  // A word in the select list: the columns of every table the query names.
  const word = completeAt(DOC, 4, "        - to: sql:select N| from customer?dataSource=#erp", withDb({ names, columns }));
  assert.deepEqual(labels(word), ["ID", "NAME"]);
});

test("sql: a database the host could not read is not asked again", () => {
  const s = withDb({ names: { error: "down" } });
  assert.equal(completeAt(DOC, 4, "        - to: sql:select * from |?dataSource=#erp", s), null);
});

test("sql-stored: offers procedures, then each parameter as Camel writes it", () => {
  const s = withDb({
    names,
    parameters: {
      "PUBLIC.BUMP": [
        { name: "id", mode: "in", type: "INTEGER", jdbc_type: "INTEGER" },
        { name: "result", mode: "out", type: "INTEGER", jdbc_type: "INTEGER" },
      ],
    },
  });
  assert.deepEqual(labels(completeAt(DOC, 4, "        - to: sql-stored:|?dataSource=#erp", s)), ["BUMP"]);
  const all = completeAt(DOC, 4, "        - to: sql-stored:BUMP(|?dataSource=#erp", s);
  assert.deepEqual(labels(all), ["all parameters", "id", "result"]);
  assert.equal(all.options[0].apply, "INTEGER ${body[id]}, OUT INTEGER result)");
  assert.deepEqual(labels(completeAt(DOC, 4, "        - to: sql-stored:BUMP(INTEGER ${body[id]}, |?dataSource=#erp", s)), ["result"]);
});

test("the tables a query names, with aliases", () => {
  assert.deepEqual(C.sqlTables("select * from a x join dbo.b on x.id = b.id where 1 = 1"), [
    { ref: "a", alias: "x" },
    { ref: "dbo.b", alias: null },
  ]);
});

test("sql: a failure that may pass is asked again, its columns too", () => {
  const retry = withDb({ names: { error: "busy", retry: true } });
  assert.deepEqual(completeAt(DOC, 4, "        - to: sql:select * from |?dataSource=#erp", retry).needs, [{ bean: "erp" }]);
  const columns = withDb({ names, columns: { "PUBLIC.CUSTOMER": { error: "slow", retry: true } } });
  const got = completeAt(DOC, 4, "        - to: sql:select c.| from customer c?dataSource=#erp", columns);
  assert.deepEqual(got.needs, [{ bean: "erp", table: { schema: "PUBLIC", name: "CUSTOMER" } }]);
});
