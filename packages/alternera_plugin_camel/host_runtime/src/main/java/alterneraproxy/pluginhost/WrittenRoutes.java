package alterneraproxy.pluginhost;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Comparator;
import java.util.Deque;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.apache.camel.CamelContext;
import org.apache.camel.RoutesBuilder;
import org.apache.camel.builder.RouteBuilder;
import org.apache.camel.model.DefaultRouteTemplateContext;
import org.apache.camel.model.ModelCamelContext;
import org.apache.camel.model.ProcessorDefinition;
import org.apache.camel.model.RouteDefinition;
import org.apache.camel.model.RoutesDefinition;
import org.apache.camel.model.ToDefinition;
import org.apache.camel.support.PluginHelper;
import org.apache.camel.support.ResourceHelper;

/**
 * Routes written in the proxy's UI and sent by the proxy, not read from
 * the host's files: a host started with {@code --written-routes <rules>}
 * takes them (the proxy's {@code written_routes} host key).
 *
 * <p>A document is identified by its hash, which the proxy computes from
 * the tenant, the text and the values it reads. A call names the hash
 * ({@code definition} in a call frame, {@code Alternera-Definition} over
 * HTTP); a hash this member does not hold fails {@code unknown_definition},
 * and the proxy sends a {@code define} frame and calls again. So a member
 * that restarted learns the routes it is asked for, and two revisions of a
 * pipeline run side by side under two hashes.
 *
 * <p>Defining checks the document ({@link WrittenGuard}), then adds its
 * routes under names of the hash: route ids {@code <hash>.<name>}, inputs
 * {@code direct:<hash>.<name>}, step ids {@code <hash>.<id>}, and a
 * {@code to: direct:<name>} of the document rewritten to its own route; a
 * {@code direct:} the host lists ({@code calls}) stays as written. The
 * routes are in the {@value #GROUP} group, which the catalogue leaves out.
 * The values go to Camel as the routes' template parameters, so a {@code
 * {{NAME}}} resolves to its definition's value while the route is built
 * and is never a property of the context.
 *
 * <p>Past {@code max_definitions}, defining evicts the least recently used
 * definitions that have no call in flight. A reload of the route files
 * removes every route, these with them ({@link #clear}), and the proxy
 * defines them again on their next call.
 */
final class WrittenRoutes {
    static final String GROUP = "alternera.written";
    /** A route, step or label of a written route, with its hash as {@link #shown} strips it. */
    private static final Pattern HASHED = Pattern.compile("(?:\\balternera\\.w\\.)?\\b[0-9a-f]{32}\\.");
    static final Pattern HASH = Pattern.compile("[0-9a-f]{32}");

    static final class UnknownDefinition extends Exception {
        UnknownDefinition(String hash) {
            super("this host holds no definition " + hash);
        }
    }

    private static final class Definition {
        final String hash;
        final String tenant;
        final List<String> names;
        final List<String> routeIds;
        final Map<String, Object> answer;
        final Scrubber scrubber;
        int inFlight;
        long lastUsed;
        boolean gone;

        Definition(String hash, String tenant, List<String> names, List<String> routeIds, Map<String, Object> answer,
                Scrubber scrubber) {
            this.hash = hash;
            this.tenant = tenant;
            this.names = names;
            this.routeIds = routeIds;
            this.answer = answer;
            this.scrubber = scrubber;
        }
    }

    /** A call's way in to a definition's route, and what to scrub from what it says. */
    record Acquired(String endpoint, Scrubber scrubber) {
    }

    private final CamelContext context;
    private final WrittenGuard.Rules rules;
    private final WrittenBeans beans;
    private final WrittenDatabases databases;
    private final Map<String, Definition> definitions = new HashMap<>();
    // Held while routes are added to or removed from the context. The
    // monitor of this object guards the definitions alone, so a check,
    // which holds no definition, never makes a call's acquire wait.
    private final Object contextLock = new Object();

    WrittenRoutes(CamelContext context, WrittenGuard.Rules rules) {
        this.context = context;
        this.rules = rules;
        this.beans = new WrittenBeans(context, rules);
        this.databases = new WrittenDatabases(context, rules);
        // Camel autowires a component's options from the registry's one
        // bean of their type when it creates the component. Created now,
        // before any written bean is bound, none can be autowired one.
        for (String component : rules.components()) {
            try {
                context.getComponent(component, true);
            } catch (RuntimeException e) {
                System.err.println("plugin host: written routes: no component " + component + ": " + e.getMessage());
            }
        }
    }

    private volatile Map<String, Object> vocabulary;

    /**
     * What the editor completes in a document ({@link WrittenVocabulary}),
     * built on first use: the rules and the components do not change while
     * the host runs.
     */
    Map<String, Object> vocabulary() {
        Map<String, Object> built = vocabulary;
        if (built == null) {
            built = WrittenVocabulary.build(context, rules);
            vocabulary = built;
        }
        return built;
    }

    /** A listed disk data source's tables, columns or procedures ({@link WrittenDatabases#describe}). */
    Map<String, Object> describe(String bean, String kind, String schema, String name)
            throws WrittenDatabases.Failed {
        return databases.describe(bean, kind, schema, name);
    }

    /** {@code text} with the written routes' hashes taken out, for a trace a person reads. */
    static String shown(String text) {
        return text == null ? null : HASHED.matcher(text).replaceAll("");
    }

    /**
     * Defines the document under {@code hash}, or finds it defined already:
     * {@code {"routes": [names], "inputs": {name: [inputs]}}}. The caller
     * holds the runtime's read lock, so a reload does not run meanwhile.
     */
    synchronized Map<String, Object> define(String hash, String tenant, String text, Map<String, String> values)
            throws WrittenGuard.Refused {
        if (!HASH.matcher(hash).matches()) throw new WrittenGuard.Refused("the hash is 32 lower-case hex digits");
        Definition existing = definitions.get(hash);
        if (existing != null) {
            existing.lastUsed = System.nanoTime();
            return existing.answer;
        }

        WrittenGuard.Parsed parsed = WrittenGuard.text(text, values, rules);
        List<RouteDefinition> routes = load(hash, parsed.routes());
        List<String> names = WrittenGuard.model(routes, rules.withBeans(parsed.beanNames()));
        WrittenGuard.componentDefaults(context, routes, rules);
        List<WrittenBeans.Resolved> resolved = beans.resolve(parsed.beans(), values);

        evict(rules.maxDefinitions() - 1);
        // Routes may log as they start: the log scrubs the values already,
        // and goes on doing so while the definition is held.
        Scrubber scrubber = Scrubber.of(values);
        LogScrub.put(hash, scrubber);
        Map<String, RouteDefinition> byId;
        try {
            byId = install(hash, routes, names, values, beans.acquire(hash, tenant, resolved));
        } catch (WrittenGuard.Refused | RuntimeException | Error e) {
            // An Error too (a bean's class failing to initialise): the
            // beans acquired so far and the scrub would stay held.
            forget(hash);
            throw e;
        }
        Map<String, Object> answer;
        try {
            answer = held(hash, tenant, names, byId, scrubber);
        } catch (RuntimeException | Error e) {
            // Installed but not held: nothing would ever evict the routes
            // or let go of the values.
            remove(List.copyOf(byId.keySet()));
            forget(hash);
            throw e;
        }
        System.err.printf("plugin host: defined %s for tenant %s, route(s) %s%n", hash, tenant, names);
        return answer;
    }

    // What a defined document answers, held under its hash.
    private Map<String, Object> held(String hash, String tenant, List<String> names,
            Map<String, RouteDefinition> byId, Scrubber scrubber) {
        List<String> routeIds = List.copyOf(byId.keySet());

        Map<String, List<RouteInputs.Input>> read = RouteInputs.of(byId);
        Map<String, Object> inputs = new LinkedHashMap<>();
        for (String name : names) {
            List<RouteInputs.Input> list = read.getOrDefault(hash + "." + name, List.of());
            inputs.put(name, list.stream().map(RouteInputs.Input::toMap).toList());
        }
        Map<String, Object> answer = new LinkedHashMap<>();
        answer.put("routes", names);
        answer.put("inputs", inputs);

        Definition definition =
                new Definition(hash, tenant, List.copyOf(names), routeIds, answer, scrubber);
        definition.lastUsed = System.nanoTime();
        definitions.put(hash, definition);
        return answer;
    }

    /**
     * Puts the loaded routes under {@code hash} (ids, group, inputs and the
     * document's own direct: calls, the template values) and adds them to
     * the context: the routes by id. Routes that do not start are removed
     * again and refused. Changes {@code routes} in place.
     */
    private Map<String, RouteDefinition> install(String hash, List<RouteDefinition> routes, List<String> names,
            Map<String, String> values, Map<String, String> beanNames) throws WrittenGuard.Refused {
        Map<String, RouteDefinition> byId = new LinkedHashMap<>();
        for (RouteDefinition route : routes) {
            String name = RouteInputs.direct(route.getInput().getEndpointUri());
            String id = hash + "." + name;
            route.setId(id);
            route.setGroup(GROUP);
            route.getInput().setUri("direct:" + id);
            prefix(hash, route.getOutputs(), names, beanNames, context, rules);
            if (!values.isEmpty()) {
                DefaultRouteTemplateContext parameters = new DefaultRouteTemplateContext(context);
                values.forEach(parameters::setParameter);
                route.setTemplate(true);
                route.setTemplateParameters(new HashMap<>(values));
                route.setRouteTemplateContext(parameters);
            }
            byId.put(id, route);
        }

        ModelCamelContext model = (ModelCamelContext) context;
        synchronized (contextLock) {
            try {
                model.addRouteDefinitions(routes);
                CamelRuntime.requireUniqueIds(model);
            } catch (Exception e) {
                remove(List.copyOf(byId.keySet()));
                Throwable cause = CamelRuntime.rootCause(e);
                throw new WrittenGuard.Refused("the routes did not start: " + shown(cause.getClass().getSimpleName()
                        + ": " + cause.getMessage()));
            }
        }
        return byId;
    }

    /**
     * Checks a document without defining it: every problem the guard finds,
     * each with its line, and what the proxy warns about. {@code {"routes",
     * "inputs", "diagnostics": [{"severity","message","line","column"}]}};
     * a severity is {@code error} (a define refuses it) or {@code warning}.
     * {@code entry} is the route the step names, or null.
     *
     * <p>A document the guard passes is then started under a hash of its
     * own and removed again, so what a define would refuse when its routes
     * do not start (an option an endpoint does not have, say) is an error
     * here too. It takes no lock of the definitions: a call's acquire never
     * waits for a check.
     */
    Map<String, Object> check(String text, Map<String, String> values, String entry) {
        long started = System.nanoTime();
        // A trial start quotes endpoint URIs, which hold the values, in
        // the log and in the diagnostics.
        Scrubber scrubber = Scrubber.of(values);
        Object checking = new Object();
        LogScrub.put(checking, scrubber);
        Map<String, Object> answer;
        try {
            answer = unscrubbedCheck(text, values, entry, started);
        } finally {
            LogScrub.remove(checking);
        }
        if (!scrubber.isEmpty()) {
            @SuppressWarnings("unchecked")
            List<Map<String, Object>> diagnostics = (List<Map<String, Object>>) answer.get("diagnostics");
            answer.put("diagnostics", diagnostics.stream().map(scrubber::scrubValues).toList());
        }
        return answer;
    }

    private Map<String, Object> unscrubbedCheck(String text, Map<String, String> values, String entry,
            long started) {
        List<Map<String, Object>> diagnostics = new ArrayList<>();
        Map<String, Object> answer = new LinkedHashMap<>();
        answer.put("routes", List.of());
        answer.put("inputs", Map.of());
        answer.put("diagnostics", diagnostics);

        // The size and structure checks stop the check: Camel must not read
        // a text with beans: or the like, which loading would create. A
        // refused {{placeholder}} does not: the text is still read, so its
        // routes and inputs show beside the error.
        // The placeholders come first, as a define checks them first, and
        // are listed even when the structure stops the check, so fixing what
        // the editor shows does not uncover a refusal it left out.
        try {
            WrittenGuard.size(text, rules);
        } catch (WrittenGuard.Refused e) {
            diagnostics.add(diagnostic("error", e.getMessage(), e.line, e.column));
            return answer;
        }
        boolean textRefused = false;
        try {
            WrittenGuard.placeholders(text, values);
        } catch (WrittenGuard.Refused e) {
            diagnostics.add(diagnostic("error", e.getMessage(), e.line, e.column));
            textRefused = true;
        }
        WrittenGuard.Parsed parsed;
        try {
            parsed = WrittenGuard.structure(text);
        } catch (WrittenGuard.Refused e) {
            diagnostics.add(diagnostic("error", e.getMessage(), e.line, e.column));
            return answer;
        }
        List<RouteDefinition> routes;
        try {
            routes = load("check", parsed.routes());
        } catch (WrittenGuard.Refused e) {
            diagnostics.add(diagnostic("error", e.getMessage(), e.line, e.column));
            return answer;
        }

        List<WrittenGuard.Refused> found = new ArrayList<>();
        List<String> names = WrittenGuard.modelFindings(routes, rules.withBeans(parsed.beanNames()), found);
        WrittenGuard.componentFindings(context, routes, rules, found);
        // Listed with a refused placeholder too, so fixing one does not
        // uncover the other; a bean is then not started with the routes.
        List<WrittenBeans.Resolved> resolved = beans.findings(parsed.beans(), values, found);
        found.sort(Comparator.comparing(r -> r.line == null ? Integer.MAX_VALUE : r.line));
        for (WrittenGuard.Refused r : found) diagnostics.add(diagnostic("error", r.getMessage(), r.line, r.column));

        Map<String, RouteDefinition> byName = new LinkedHashMap<>();
        for (RouteDefinition route : routes) {
            String name = route.getInput() == null ? null : RouteInputs.direct(route.getInput().getEndpointUri());
            if (name != null && names.contains(name) && !byName.containsKey(name)) byName.put(name, route);
        }
        if (entry != null && !entry.isBlank()) {
            if (!byName.containsKey(entry)) {
                diagnostics.add(diagnostic("warning", "the entry route " + entry
                        + " is no route of this document: none starts at direct:" + entry, null, null));
            } else {
                for (String name : unreached(routes, byName, entry)) {
                    diagnostics.add(diagnostic("warning", "route " + name
                            + " is not reached: neither the entry route " + entry + " nor a route it calls calls it",
                            WrittenGuard.lineOf(byName.get(name)), null));
                }
            }
        }

        try {
            // The host routes the document may call, so what they read counts
            // as read; the document's own routes come after them, so its
            // names win where both have one.
            Map<String, RouteDefinition> readable = new LinkedHashMap<>();
            for (RouteDefinition route : ((ModelCamelContext) context).getRouteDefinitions()) {
                String name = route.getInput() == null ? null : RouteInputs.direct(route.getInput().getEndpointUri());
                if (!GROUP.equals(route.getGroup()) && name != null && rules.calls().contains(name)) {
                    readable.put("host:" + name, route);
                }
            }
            readable.putAll(byName);
            Map<String, List<RouteInputs.Input>> read = RouteInputs.of(readable);
            Map<String, Object> inputs = new LinkedHashMap<>();
            for (String name : byName.keySet()) {
                inputs.put(name, read.getOrDefault(name, List.of()).stream().map(RouteInputs.Input::toMap).toList());
            }
            answer.put("inputs", inputs);
        } catch (RuntimeException e) {
            System.err.println("plugin host: could not read a checked document's inputs: " + e);
        }
        answer.put("routes", List.copyOf(byName.keySet()));

        // Last, as it puts the routes under the trial's hash.
        if (!textRefused && found.isEmpty()) {
            // Read before the trial rewrites the URIs in place.
            List<WrittenGuard.Endpoint> endpoints = WrittenGuard.endpoints(routes);
            String trial = java.util.UUID.randomUUID().toString().replace("-", "");
            // The beans are bound for the trial and let go after it. A pool
            // opens no connection before a call uses one, so a check
            // connects to nothing.
            try {
                remove(List.copyOf(install(trial, routes, names, values, beans.acquire(trial, null, resolved))
                        .keySet()));
            } catch (WrittenGuard.Refused e) {
                diagnostics.add(diagnostic("error", e.getMessage(), e.line, e.column));
            } finally {
                beans.release(trial);
            }
            // The queries on the listed disk data sources, prepared but not
            // run, when nothing else stopped the document.
            if (diagnostics.stream().noneMatch(d -> "error".equals(d.get("severity")))) {
                for (Map<String, Object> warning : databases.prepare(endpoints, values, started)) {
                    diagnostics.add(diagnostic("warning", (String) warning.get("message"),
                            (Integer) warning.get("line"), null));
                }
            }
        }
        return answer;
    }

    // The document's routes neither `entry` nor a route it calls reaches.
    private static List<String> unreached(List<RouteDefinition> routes, Map<String, RouteDefinition> byName,
            String entry) {
        Map<String, List<String>> calls = new LinkedHashMap<>();
        for (WrittenGuard.Endpoint e : WrittenGuard.endpoints(routes)) {
            String target = RouteInputs.direct(e.uri());
            if (e.route() != null && target != null && byName.containsKey(target)) {
                calls.computeIfAbsent(e.route(), k -> new ArrayList<>()).add(target);
            }
        }
        Set<String> reached = new LinkedHashSet<>();
        Deque<String> next = new ArrayDeque<>(List.of(entry));
        while (!next.isEmpty()) {
            String name = next.pop();
            if (reached.add(name)) next.addAll(calls.getOrDefault(name, List.of()));
        }
        return byName.keySet().stream().filter(name -> !reached.contains(name)).toList();
    }

    private static Map<String, Object> diagnostic(String severity, String message, Integer line, Integer column) {
        Map<String, Object> map = new LinkedHashMap<>();
        map.put("severity", severity);
        map.put("message", shown(message));
        if (line != null) map.put("line", line);
        if (column != null) map.put("column", column);
        return map;
    }

    private List<RouteDefinition> load(String hash, String text) throws WrittenGuard.Refused {
        try {
            Collection<RoutesBuilder> builders = PluginHelper.getRoutesLoader(context)
                    .findRoutesBuilders(List.of(ResourceHelper.fromString(hash + ".yaml", text)));
            List<RouteDefinition> routes = new ArrayList<>();
            for (RoutesBuilder builder : builders) {
                if (!(builder instanceof RouteBuilder routeBuilder)) {
                    throw new WrittenGuard.Refused("the routes did not load as YAML routes");
                }
                RoutesDefinition loaded = routeBuilder.configureRoutes(context);
                if (!routeBuilder.getBeans().isEmpty()
                        || !routeBuilder.getRouteTemplateCollection().getRouteTemplates().isEmpty()
                        || !routeBuilder.getTemplatedRouteCollection().getTemplatedRoutes().isEmpty()
                        || !routeBuilder.getRestCollection().getRests().isEmpty()
                        || !loaded.getOnExceptions().isEmpty() || !loaded.getOnCompletions().isEmpty()
                        || !loaded.getIntercepts().isEmpty() || !loaded.getInterceptFroms().isEmpty()
                        || !loaded.getInterceptSendTos().isEmpty()) {
                    throw new WrittenGuard.Refused("a written route document holds route: entries only");
                }
                routes.addAll(loaded.getRoutes());
            }
            if (routes.isEmpty()) throw new WrittenGuard.Refused("the document holds no route");
            return routes;
        } catch (WrittenGuard.Refused e) {
            throw e;
        } catch (Exception e) {
            Throwable cause = CamelRuntime.rootCause(e);
            if (cause instanceof org.snakeyaml.engine.v2.exceptions.MarkedYamlEngineException marked) {
                var mark = marked.getProblemMark().orElse(null);
                throw new WrittenGuard.Refused("the routes did not load: " + marked.getProblem(),
                        mark == null ? null : mark.getLine() + 1, mark == null ? null : mark.getColumn() + 1);
            }
            throw new WrittenGuard.Refused("the routes did not load: " + cause.getClass().getSimpleName() + ": "
                    + cause.getMessage());
        }
    }

    // A step's own id under the hash. Not setId: a choice's setId gives the
    // id to its last when or otherwise and keeps its own, which then
    // clashes with the same id in a host route.
    private static void rename(String hash, org.apache.camel.model.OptionalIdentifiedDefinition<?> node) {
        if (!node.hasCustomIdAssigned()) return;
        node.setGeneratedId(hash + "." + node.getId());
        node.setCustomId(true);
    }

    // Step ids under the hash, a direct: call of the document's own route
    // to its hashed input, and before each toD with ${…} in its URI the
    // check of what they give (DynamicUriCheck), inserted into `nodes`.
    private static void prefix(String hash, List<ProcessorDefinition<?>> nodes, List<String> names,
            Map<String, String> beanNames, CamelContext context, WrittenGuard.Rules rules) {
        if (nodes == null) return;
        for (int i = 0; i < nodes.size(); i++) {
            ProcessorDefinition<?> node = nodes.get(i);
            rename(hash, node);
            if (node instanceof ToDefinition to) {
                String target = RouteInputs.direct(to.getUri());
                if (target != null && names.contains(target)) to.setUri("direct:" + hash + "." + target);
                else to.setUri(beans(to.getUri(), beanNames));
            }
            if (node instanceof org.apache.camel.model.ToDynamicDefinition to) {
                to.setUri(beans(to.getUri(), beanNames));
                if (DynamicUriCheck.needed(to.getUri())) {
                    var check = new org.apache.camel.model.ProcessDefinition(
                            new DynamicUriCheck(context, to.getUri(), rules));
                    check.setParent(node.getParent());
                    nodes.add(i, check);
                    i++;
                }
            }
            if (node instanceof org.apache.camel.model.ChoiceDefinition choice) {
                for (var when : choice.getWhenClauses()) {
                    rename(hash, when);
                    prefix(hash, when.getOutputs(), names, beanNames, context, rules);
                }
                if (choice.getOtherwise() != null) {
                    rename(hash, choice.getOtherwise());
                    prefix(hash, choice.getOtherwise().getOutputs(), names, beanNames, context, rules);
                }
            } else {
                prefix(hash, node.getOutputs(), names, beanNames, context, rules);
            }
        }
    }

    // An option's #name, or #bean:name, of one of the document's beans, to
    // the name its bean is bound under.
    private static String beans(String uri, Map<String, String> beanNames) {
        if (uri == null || beanNames.isEmpty()) return uri;
        Matcher m = BEAN_REFERENCE.matcher(uri);
        return m.replaceAll(r -> {
            String bound = beanNames.get(r.group(2));
            return Matcher.quoteReplacement(bound == null ? r.group() : r.group(1) + bound);
        });
    }

    private static final Pattern BEAN_REFERENCE = Pattern.compile("(=\\s*#(?:bean:)?)([A-Za-z][A-Za-z0-9_]*)(?=&|$)");

    /**
     * The endpoint a call of {@code op} on definition {@code hash} goes to,
     * counted as in flight until {@link #release}.
     */
    synchronized Acquired acquire(String hash, String op)
            throws UnknownDefinition, CamelRuntime.UnknownOperation {
        Definition definition = definitions.get(hash);
        if (definition == null) throw new UnknownDefinition(hash);
        if (!definition.names.contains(op)) throw new CamelRuntime.UnknownOperation(op);
        definition.inFlight++;
        definition.lastUsed = System.nanoTime();
        return new Acquired("direct:" + hash + "." + op, definition.scrubber);
    }

    synchronized void release(String hash) {
        Definition definition = definitions.get(hash);
        if (definition != null) definition.inFlight--;
    }

    /** How many definitions this member holds. */
    synchronized int size() {
        return definitions.size();
    }

    /** Forgets every definition: a reload removed their routes. */
    synchronized void clear() {
        if (!definitions.isEmpty()) {
            System.err.printf("plugin host: a reload removed %d written definition(s)%n", definitions.size());
        }
        definitions.keySet().forEach(this::forget);
        definitions.clear();
        databases.clear();
    }

    // Removes the least recently used idle definitions until at most `keep`
    // remain (or none is idle).
    private void evict(int keep) {
        while (definitions.size() > keep) {
            Definition oldest = null;
            for (Definition d : definitions.values()) {
                if (d.inFlight == 0 && (oldest == null || d.lastUsed < oldest.lastUsed)) oldest = d;
            }
            if (oldest == null) return;
            definitions.remove(oldest.hash);
            remove(oldest.routeIds);
            forget(oldest.hash);
            System.err.printf("plugin host: evicted written definition %s of tenant %s%n", oldest.hash, oldest.tenant);
        }
    }

    // What a definition holds besides its routes, let go: its beans and
    // its secrets in the log scrub.
    private void forget(String hash) {
        beans.release(hash);
        LogScrub.remove(hash);
    }

    private void remove(List<String> routeIds) {
        synchronized (contextLock) {
            removeLocked(routeIds);
        }
    }

    private void removeLocked(List<String> routeIds) {
        for (String id : routeIds) {
            try {
                if (context.getRoute(id) != null) {
                    context.getRouteController().stopRoute(id, CamelRuntime.RELOAD_WAIT_S, java.util.concurrent.TimeUnit.SECONDS);
                    context.removeRoute(id);
                }
                ModelCamelContext model = (ModelCamelContext) context;
                RouteDefinition definition = model.getRouteDefinition(id);
                if (definition != null) model.removeRouteDefinition(definition);
            } catch (Exception e) {
                System.err.println("plugin host: could not remove written route " + id + ": " + e);
            }
        }
    }
}
