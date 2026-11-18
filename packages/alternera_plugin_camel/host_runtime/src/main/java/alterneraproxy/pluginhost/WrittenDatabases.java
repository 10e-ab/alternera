package alterneraproxy.pluginhost;

import java.sql.Connection;
import java.sql.DatabaseMetaData;
import java.sql.JDBCType;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import javax.sql.DataSource;
import org.apache.camel.CamelContext;

/**
 * The databases behind the disk data sources a written route may name
 * ({@code written_routes.beans}), for the editor: what a {@code describe}
 * frame asks, and the queries a check prepares.
 *
 * <p><b>Describe.</b> {@code {"bean"}} lists the database's tables, views
 * and procedures by name (system schemas left out, at most {@value #MAX_NAMES}
 * of each); {@code {"bean", "table": {"schema", "name"}}} a table's columns;
 * {@code {"bean", "procedure": {"schema", "name"}}} a procedure's
 * parameters. All read through the connection's {@link DatabaseMetaData},
 * with the data source's own login, within {@value #DESCRIBE_S} s, and kept
 * for {@value #CACHE_S} s.
 *
 * <p><b>Prepare.</b> A check that finds no error prepares each {@code sql:}
 * query whose {@code dataSource} is a listed disk bean, without running it,
 * and warns on the endpoint's line about what the database refuses; a
 * {@code sql-stored:} call is warned about when the database has no
 * procedure of its name. Camel's parameters ({@code :#name}, {@code
 * :#${…}}, {@code :#in:name}, {@code #}) become {@code ?}. All of a check's
 * statements share at most {@value #PREPARE_MS} ms and end
 * {@value #CHECK_BUDGET_MS} ms after the check began, inside the proxy's
 * 5 s; a statement not reached in time is one warning. A data source that
 * cannot be connected to in time is one warning and is not asked again for
 * {@value #DOWN_S} s, for a describe as for a check. A driver that only
 * emulates prepared statements checks nothing this way.
 *
 * <p><b>The routes' pool.</b> The data sources are the ones the routes run
 * on, so the editor takes at most one of a data source's connections at a
 * time on this member ({@link #gate}), held until the database answers,
 * not until the caller gives up; and each connection the editor takes gets
 * a network timeout, so a database that stops answering frees it.
 *
 * <p>A data source a document defines itself ({@code beans:}) is neither
 * described nor prepared against: that would resolve its values and open a
 * pool while the text is being typed.
 */
final class WrittenDatabases {
    static final int MAX_NAMES = 5000;
    static final int DESCRIBE_S = 10;
    static final int CACHE_S = 300;
    static final int PREPARE_MS = 3000;
    static final int CHECK_BUDGET_MS = 4000;
    static final int DOWN_S = 30;
    // A refused query, or a procedure not found, is asked again sooner:
    // the table or procedure may be created meanwhile.
    static final int REFUSED_S = 60;

    private static final Set<String> SYSTEM_SCHEMAS = Set.of("sys", "information_schema", "pg_catalog");

    /**
     * A describe the editor cannot have. {@code transient} ones (a timeout,
     * a busy or unreachable database) may be asked again later.
     */
    static final class Failed extends Exception {
        final String type;
        final boolean retry;

        Failed(String type, String message, boolean retry) {
            super(message);
            this.type = type;
            this.retry = retry;
        }
    }

    private record Cached(long since, long until, Object value) {
        boolean fresh() {
            return until > System.nanoTime();
        }

        boolean olderThan(int seconds) {
            return System.nanoTime() - since > TimeUnit.SECONDS.toNanos(seconds);
        }
    }

    private static Cached cached(int seconds, Object value) {
        long now = System.nanoTime();
        return new Cached(now, now + TimeUnit.SECONDS.toNanos(seconds), value);
    }

    private final CamelContext context;
    private final WrittenGuard.Rules rules;
    private final ExecutorService workers = Executors.newVirtualThreadPerTaskExecutor();
    private final Map<String, Cached> described = new ConcurrentHashMap<>();
    // bean + "\n" + sql → the database's refusal, or "" for none.
    private final Map<String, Cached> prepared = new ConcurrentHashMap<>();
    // bean → why the database could not be asked.
    private final Map<String, Cached> down = new ConcurrentHashMap<>();
    // bean → the one connection the editor may hold of it.
    private final Map<String, Semaphore> gates = new ConcurrentHashMap<>();
    private final AtomicBoolean networkTimeoutWarned = new AtomicBoolean();

    WrittenDatabases(CamelContext context, WrittenGuard.Rules rules) {
        this.context = context;
        this.rules = rules;
    }

    /** Forgets every answer: a reload may have changed the beans. */
    void clear() {
        described.clear();
        prepared.clear();
        down.clear();
    }

    private Semaphore gate(String bean) {
        return gates.computeIfAbsent(bean, b -> new Semaphore(1));
    }

    /** {@code kind}'s answer ("names", "table" or "procedure"), see the class doc. */
    Map<String, Object> describe(String bean, String kind, String schema, String name) throws Failed {
        DataSource source = dataSource(bean);
        String key = bean + "\n" + kind + "\n" + schema + "\n" + name;
        Cached cached = described.get(key);
        if (cached != null && cached.fresh()) {
            @SuppressWarnings("unchecked")
            Map<String, Object> answer = (Map<String, Object>) cached.value;
            return answer;
        }
        Cached isDown = down.get(bean);
        if (isDown != null && isDown.fresh()) throw new Failed("describe_unavailable", (String) isDown.value, true);

        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(DESCRIBE_S);
        Semaphore gate = gate(bean);
        if (!acquire(gate, deadline)) {
            throw new Failed("describe_busy", "the editor's connection to #" + bean + " is still busy", true);
        }
        AtomicBoolean connected = new AtomicBoolean();
        Future<Map<String, Object>> future;
        try {
            future = workers.submit(() -> {
                try (Connection connection = open(source, DESCRIBE_S * 1000)) {
                    connected.set(true);
                    return answer(connection, kind, schema, name);
                } finally {
                    gate.release();
                }
            });
        } catch (RuntimeException e) {
            gate.release();
            throw e;
        }
        Map<String, Object> answer;
        try {
            answer = future.get(Math.max(1, deadline - System.nanoTime()), TimeUnit.NANOSECONDS);
        } catch (TimeoutException e) {
            future.cancel(true);
            String message = "the database #" + bean + " did not answer in " + DESCRIBE_S + " s";
            if (!connected.get()) down.put(bean, cached(DOWN_S, message));
            throw new Failed("describe_timeout", message, true);
        } catch (InterruptedException e) {
            future.cancel(true);
            Thread.currentThread().interrupt();
            throw new Failed("describe_failed", "interrupted", true);
        } catch (ExecutionException e) {
            Throwable cause = CamelRuntime.rootCause(e);
            String message = LogScrub.scrub(cause.getClass().getSimpleName() + ": " + cause.getMessage());
            System.err.println("plugin host: could not describe the database " + bean + ": " + message);
            if (!connected.get()) {
                down.put(bean, cached(DOWN_S, "could not connect to #" + bean + ": " + message));
                throw new Failed("describe_unavailable", message, true);
            }
            throw new Failed("describe_failed", message, false);
        }
        described.put(key, cached(CACHE_S, answer));
        return answer;
    }

    private static Map<String, Object> answer(Connection connection, String kind, String schema, String name)
            throws SQLException {
        DatabaseMetaData meta = connection.getMetaData();
        String catalog = connection.getCatalog();
        return switch (kind) {
            case "table" -> Map.of("columns", columns(meta, catalog, schema, name));
            case "procedure" -> Map.of("parameters", parameters(meta, catalog, schema, name));
            default -> names(connection, meta, catalog);
        };
    }

    private static boolean acquire(Semaphore gate, long deadline) {
        try {
            return gate.tryAcquire(Math.max(0, deadline - System.nanoTime()), TimeUnit.NANOSECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    // A connection of the routes' pool, read only, whose socket reads give
    // up after `ms`, so a database that stops answering frees it.
    private Connection open(DataSource source, int ms) throws SQLException {
        Connection connection = source.getConnection();
        try {
            connection.setReadOnly(true);
            try {
                connection.setNetworkTimeout(workers, ms);
            } catch (SQLException | AbstractMethodError | UnsupportedOperationException e) {
                if (networkTimeoutWarned.compareAndSet(false, true)) {
                    System.err.println("plugin host: the driver sets no network timeout, so an editor's call "
                            + "to a database that stops answering holds its connection until it does: " + e);
                }
            }
            return connection;
        } catch (SQLException | RuntimeException e) {
            connection.close();
            throw e;
        }
    }

    private DataSource dataSource(String bean) throws Failed {
        if (bean == null || !rules.bean(bean)) {
            throw new Failed("unknown_bean", "#" + bean + " is not a bean a written route may use (allowed: "
                    + rules.shown() + ")", false);
        }
        Object value = context.getRegistry().lookupByName(bean);
        if (!(value instanceof DataSource source)) {
            throw new Failed("unknown_bean", "#" + bean + " is not a data source on this host", false);
        }
        return source;
    }

    private static boolean system(String schema) {
        return schema != null && SYSTEM_SCHEMAS.contains(schema.toLowerCase(Locale.ROOT));
    }

    // SQL Server names a procedure "name;1", its number in a group.
    private static String procedureName(String name) {
        return name == null ? null : name.replaceFirst(";\\d+$", "");
    }

    private static Map<String, Object> names(Connection connection, DatabaseMetaData meta, String catalog)
            throws SQLException {
        Map<String, Object> answer = new LinkedHashMap<>();
        answer.put("product", meta.getDatabaseProductName());
        String schema = null;
        try {
            schema = connection.getSchema();
        } catch (SQLException | AbstractMethodError e) {
            System.err.println("plugin host: the database names no default schema: " + e);
        }
        if (schema != null) answer.put("default_schema", schema);

        List<Map<String, Object>> tables = new ArrayList<>();
        boolean tablesCut = false;
        try (ResultSet rs = meta.getTables(catalog, null, "%", new String[] {"TABLE", "VIEW"})) {
            while (rs.next()) {
                String tableSchema = rs.getString("TABLE_SCHEM");
                if (system(tableSchema)) continue;
                if (tables.size() == MAX_NAMES) {
                    tablesCut = true;
                    break;
                }
                Map<String, Object> table = new LinkedHashMap<>();
                if (tableSchema != null) table.put("schema", tableSchema);
                table.put("name", rs.getString("TABLE_NAME"));
                table.put("kind", "VIEW".equalsIgnoreCase(rs.getString("TABLE_TYPE")) ? "view" : "table");
                tables.add(table);
            }
        }
        List<Map<String, Object>> procedures = new ArrayList<>();
        boolean proceduresCut = false;
        try (ResultSet rs = meta.getProcedures(catalog, null, "%")) {
            while (rs.next()) {
                String procedureSchema = rs.getString("PROCEDURE_SCHEM");
                if (system(procedureSchema)) continue;
                if (procedures.size() == MAX_NAMES) {
                    proceduresCut = true;
                    break;
                }
                Map<String, Object> procedure = new LinkedHashMap<>();
                if (procedureSchema != null) procedure.put("schema", procedureSchema);
                procedure.put("name", procedureName(rs.getString("PROCEDURE_NAME")));
                procedures.add(procedure);
            }
        }
        answer.put("tables", tables);
        answer.put("procedures", procedures);
        if (tablesCut || proceduresCut) answer.put("truncated", true);
        return answer;
    }

    private static List<Map<String, Object>> columns(DatabaseMetaData meta, String catalog, String schema,
            String name) throws SQLException {
        List<Map<String, Object>> columns = new ArrayList<>();
        try (ResultSet rs = meta.getColumns(catalog, schema, name, "%")) {
            while (rs.next()) {
                Map<String, Object> column = new LinkedHashMap<>();
                column.put("name", rs.getString("COLUMN_NAME"));
                column.put("type", rs.getString("TYPE_NAME"));
                column.put("nullable", rs.getInt("NULLABLE") != DatabaseMetaData.columnNoNulls);
                columns.add(column);
            }
        }
        return columns;
    }

    private static List<Map<String, Object>> parameters(DatabaseMetaData meta, String catalog, String schema,
            String name) throws SQLException {
        List<Map<String, Object>> parameters = new ArrayList<>();
        try (ResultSet rs = meta.getProcedureColumns(catalog, schema, name, "%")) {
            while (rs.next()) {
                String mode = switch (rs.getInt("COLUMN_TYPE")) {
                    case DatabaseMetaData.procedureColumnIn -> "in";
                    case DatabaseMetaData.procedureColumnInOut -> "inout";
                    case DatabaseMetaData.procedureColumnOut -> "out";
                    case DatabaseMetaData.procedureColumnReturn -> "return";
                    case DatabaseMetaData.procedureColumnResult -> "result";
                    default -> "unknown";
                };
                if (mode.equals("return") || mode.equals("result")) continue;
                Map<String, Object> parameter = new LinkedHashMap<>();
                String parameterName = rs.getString("COLUMN_NAME");
                parameter.put("name", parameterName == null ? "" : parameterName.replaceFirst("^@", ""));
                parameter.put("mode", mode);
                parameter.put("type", rs.getString("TYPE_NAME"));
                parameter.put("jdbc_type", jdbcType(rs.getInt("DATA_TYPE")));
                parameters.add(parameter);
            }
        }
        return parameters;
    }

    private static String jdbcType(int code) {
        try {
            return JDBCType.valueOf(code).getName();
        } catch (IllegalArgumentException e) {
            return "OTHER";
        }
    }

    // ---- prepare ---------------------------------------------------------

    private static final Pattern DATA_SOURCE = Pattern.compile("[?&]dataSource=\\s*#(?:bean:)?([A-Za-z][A-Za-z0-9_]*)(?=&|$)");
    // A toD's data source picked as the call runs (#prefix${header.name}).
    private static final Pattern PICKED_DATA_SOURCE = Pattern.compile(
            "[?&]dataSource=\\s*#(?:bean:)?" + WrittenGuard.DYNAMIC_BEAN.pattern() + "(?=&|$)");
    private static final Pattern BODY_SQL = Pattern.compile("[?&]useMessageBodyForSql=true(?=&|$)", Pattern.CASE_INSENSITIVE);
    private static final Pattern PARAMETER = Pattern.compile(":#in:[\\w.]+|:#\\$\\{[^}]*}|:#[\\w.]+|#");
    private static final Pattern STORED = Pattern.compile("\\s*([\\w.\\[\\]\"]+)\\s*\\(.*", Pattern.DOTALL);

    /** A query of one endpoint to prepare, or a procedure to look for. */
    private record Statement(String bean, String sql, String procedure, WrittenGuard.Endpoint endpoint) {
    }

    /**
     * The warnings of preparing the endpoints' queries (see the class doc),
     * each {@code {"severity": "warning", "message", "line"}}. {@code
     * values} fill the queries' {@code {{NAME}}}s; {@code checkStarted} is
     * when the check began ({@link System#nanoTime}).
     */
    List<Map<String, Object>> prepare(List<WrittenGuard.Endpoint> endpoints, Map<String, String> values,
            long checkStarted) {
        Map<String, List<Statement>> byBean = new LinkedHashMap<>();
        for (WrittenGuard.Endpoint endpoint : endpoints) {
            Statement statement = statement(endpoint, values);
            if (statement != null) byBean.computeIfAbsent(statement.bean(), k -> new ArrayList<>()).add(statement);
        }
        List<Map<String, Object>> warnings = new ArrayList<>();
        if (byBean.isEmpty()) return warnings;

        long deadline = Math.min(System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(PREPARE_MS),
                checkStarted + TimeUnit.MILLISECONDS.toNanos(CHECK_BUDGET_MS));
        for (var entry : byBean.entrySet()) {
            String bean = entry.getKey();
            List<Statement> statements = entry.getValue();
            Integer firstLine = statements.get(0).endpoint().line();
            Cached isDown = down.get(bean);
            if (isDown != null && isDown.fresh()) {
                warnings.add(warning((String) isDown.value, firstLine));
                continue;
            }
            List<Statement> asking = new ArrayList<>();
            for (Statement statement : statements) {
                Cached cached = statement.sql() == null ? null : prepared.get(bean + "\n" + statement.sql());
                if (cached != null && cached.fresh()) {
                    String refusal = (String) cached.value;
                    if (!refusal.isEmpty()) warnings.add(refused(statement, refusal));
                } else {
                    asking.add(statement);
                }
            }
            if (asking.isEmpty()) continue;
            warnings.addAll(prepareAll(bean, asking, deadline));
        }
        return warnings;
    }

    // The statements of one data source, on one connection, by `deadline`:
    // what each answered, and one warning for those not reached.
    private List<Map<String, Object>> prepareAll(String bean, List<Statement> asking, long deadline) {
        Integer firstLine = asking.get(0).endpoint().line();
        List<Map<String, Object>> warnings = new ArrayList<>();
        Semaphore gate = gate(bean);
        if (!acquire(gate, deadline)) {
            warnings.add(warning("the queries on #" + bean + " were not prepared: the editor's connection to it "
                    + "is still busy", firstLine));
            return warnings;
        }
        List<Map<String, Object>> found = Collections.synchronizedList(new ArrayList<>());
        AtomicInteger done = new AtomicInteger();
        AtomicBoolean connected = new AtomicBoolean();
        long left = deadline - System.nanoTime();
        Future<?> future;
        try {
            future = workers.submit(() -> {
                try {
                    prepareOn(bean, asking, (int) Math.max(1, TimeUnit.NANOSECONDS.toMillis(left)), found, done,
                            connected);
                } finally {
                    gate.release();
                }
                return null;
            });
        } catch (RuntimeException e) {
            gate.release();
            throw e;
        }
        try {
            future.get(Math.max(1, deadline - System.nanoTime()), TimeUnit.NANOSECONDS);
        } catch (TimeoutException e) {
            future.cancel(true);
            if (!connected.get()) {
                String message = "could not prepare the queries on #" + bean + ": the database did not answer in "
                        + TimeUnit.NANOSECONDS.toMillis(left) + " ms";
                down.put(bean, cached(DOWN_S, message));
                warnings.add(warning(message, firstLine));
                return warnings;
            }
            int reached = done.get();
            if (reached < asking.size()) {
                warnings.add(warning((asking.size() - reached) + " of the queries on #" + bean
                        + " were not prepared in time", asking.get(reached).endpoint().line()));
            }
        } catch (InterruptedException e) {
            future.cancel(true);
            Thread.currentThread().interrupt();
        } catch (ExecutionException e) {
            Throwable cause = CamelRuntime.rootCause(e);
            String message = "could not prepare the queries on #" + bean + ": "
                    + LogScrub.scrub(cause.getClass().getSimpleName() + ": " + cause.getMessage());
            System.err.println("plugin host: " + message);
            if (!connected.get()) down.put(bean, cached(DOWN_S, message));
            warnings.add(warning(message, firstLine));
        }
        synchronized (found) {
            warnings.addAll(0, found);
        }
        return warnings;
    }

    // What an endpoint asks of a listed disk data source, or null.
    private Statement statement(WrittenGuard.Endpoint endpoint, Map<String, String> values) {
        String uri = endpoint.uri();
        if (uri == null) return null;
        boolean stored = uri.startsWith("sql-stored:");
        if (!stored && !uri.startsWith("sql:")) return null;
        int question = uri.indexOf('?');
        String options = question < 0 ? "" : uri.substring(question);
        String bean = bean(options);
        if (bean == null) return null;
        if (BODY_SQL.matcher(options).find()) return null;
        String path = uri.substring(stored ? "sql-stored:".length() : "sql:".length(),
                question < 0 ? uri.length() : question);
        String filled = fill(path, values);
        if (filled == null || filled.isBlank()) return null;
        if (stored) {
            Matcher name = STORED.matcher(filled);
            return name.matches() ? new Statement(bean, null, name.group(1), endpoint) : null;
        }
        return new Statement(bean, PARAMETER.matcher(filled).replaceAll("?"), null, endpoint);
    }

    // The listed data source an endpoint's options name. One picked as the
    // call runs is checked on the first bean, by name, its pattern matches:
    // the beans one pattern stands for are taken to hold the same tables.
    private String bean(String options) {
        Matcher source = DATA_SOURCE.matcher(options);
        if (source.find()) return rules.bean(source.group(1)) ? source.group(1) : null;
        Matcher picked = PICKED_DATA_SOURCE.matcher(options);
        if (!picked.find()) return null;
        String prefix = picked.group(1);
        if (!rules.beans().contains(prefix + "*")) return null;
        return rules.listed(context).keySet().stream()
                .filter(name -> name.startsWith(prefix) && context.getRegistry().lookupByName(name) instanceof DataSource)
                .findFirst().orElse(null);
    }

    // {{NAME}}s filled from the values; null when one has none.
    private static String fill(String text, Map<String, String> values) {
        Matcher m = WrittenGuard.PLACEHOLDER.matcher(text);
        StringBuilder out = new StringBuilder();
        while (m.find()) {
            String value = values.get(m.group(1).trim());
            if (value == null) return null;
            m.appendReplacement(out, Matcher.quoteReplacement(value));
        }
        m.appendTail(out);
        return out.toString();
    }

    private void prepareOn(String bean, List<Statement> statements, int ms, List<Map<String, Object>> found,
            AtomicInteger done, AtomicBoolean connected) throws Exception {
        DataSource source = dataSource(bean);
        try (Connection connection = open(source, ms)) {
            connected.set(true);
            for (Statement statement : statements) {
                if (Thread.currentThread().isInterrupted()) break;
                if (statement.procedure() != null) {
                    String missing = missingProcedure(bean, statement.procedure(), connection);
                    if (missing != null) found.add(warning(missing, statement.endpoint().line()));
                    done.incrementAndGet();
                    continue;
                }
                String refusal = "";
                try (PreparedStatement prepared = connection.prepareStatement(statement.sql())) {
                    // Some drivers (SQL Server's) send nothing until asked
                    // what the statement returns or takes.
                    prepared.getMetaData();
                    if (statement.sql().indexOf('?') >= 0) prepared.getParameterMetaData();
                } catch (SQLException e) {
                    refusal = LogScrub.scrub(e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage());
                }
                int seconds = refusal.isEmpty() ? CACHE_S : REFUSED_S;
                this.prepared.put(bean + "\n" + statement.sql(), cached(seconds, refusal));
                if (!refusal.isEmpty()) found.add(refused(statement, refusal));
                done.incrementAndGet();
            }
        }
    }

    // A warning when the database's procedure list has none of this name,
    // or null. The list comes from the describe cache, read again on
    // `connection` when it is missing or, for a name it lacks, older than
    // REFUSED_S. A name in another database (three parts) or a system
    // schema is not in the list, and is not warned about; nor is a name
    // when the list was cut short.
    @SuppressWarnings("unchecked")
    private String missingProcedure(String bean, String written, Connection connection) throws SQLException {
        String wanted = written.replace("[", "").replace("]", "").replace("\"", "").toLowerCase(Locale.ROOT);
        String[] parts = wanted.split("\\.");
        if (parts.length > 2 || (parts.length == 2 && system(parts[0]))) return null;

        String key = bean + "\nnames\nnull\nnull";
        Cached cached = described.get(key);
        Map<String, Object> names = cached != null && cached.fresh() ? (Map<String, Object>) cached.value : null;
        if (names == null || (!hasProcedure(names, wanted) && cached.olderThan(REFUSED_S))) {
            names = names(connection, connection.getMetaData(), connection.getCatalog());
            described.put(key, cached(CACHE_S, names));
        }
        if (Boolean.TRUE.equals(names.get("truncated")) || hasProcedure(names, wanted)) return null;
        return "the database #" + bean + " has no procedure " + written;
    }

    @SuppressWarnings("unchecked")
    private static boolean hasProcedure(Map<String, Object> names, String wanted) {
        for (Map<String, Object> procedure : (List<Map<String, Object>>) names.get("procedures")) {
            String name = String.valueOf(procedure.get("name")).toLowerCase(Locale.ROOT);
            Object schema = procedure.get("schema");
            String qualified = schema == null ? name : schema.toString().toLowerCase(Locale.ROOT) + "." + name;
            if (wanted.equals(name) || wanted.equals(qualified)) return true;
        }
        return false;
    }

    private static Map<String, Object> refused(Statement statement, String refusal) {
        return warning("the database #" + statement.bean() + " refuses this query: " + refusal,
                statement.endpoint().line());
    }

    private static Map<String, Object> warning(String message, Integer line) {
        Map<String, Object> map = new LinkedHashMap<>();
        map.put("severity", "warning");
        map.put("message", message);
        if (line != null) map.put("line", line);
        return map;
    }
}
