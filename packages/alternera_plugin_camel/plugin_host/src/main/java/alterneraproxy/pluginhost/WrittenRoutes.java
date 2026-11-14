package alterneraproxy.pluginhost;

import java.util.ArrayList;
import java.util.Collection;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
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
    private static final Pattern HASHED = Pattern.compile("\\b[0-9a-f]{32}\\.");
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
        int inFlight;
        long lastUsed;
        boolean gone;

        Definition(String hash, String tenant, List<String> names, List<String> routeIds, Map<String, Object> answer) {
            this.hash = hash;
            this.tenant = tenant;
            this.names = names;
            this.routeIds = routeIds;
            this.answer = answer;
        }
    }

    private final CamelContext context;
    private final WrittenGuard.Rules rules;
    private final Map<String, Definition> definitions = new HashMap<>();

    WrittenRoutes(CamelContext context, WrittenGuard.Rules rules) {
        this.context = context;
        this.rules = rules;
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

        WrittenGuard.text(text, values, rules);
        List<RouteDefinition> routes = load(hash, text);
        List<String> names = WrittenGuard.model(routes, rules);
        WrittenGuard.componentDefaults(context, routes, rules);

        Map<String, RouteDefinition> byId = new LinkedHashMap<>();
        List<String> routeIds = new ArrayList<>();
        for (RouteDefinition route : routes) {
            String name = RouteInputs.direct(route.getInput().getEndpointUri());
            String id = hash + "." + name;
            route.setId(id);
            route.setGroup(GROUP);
            route.getInput().setUri("direct:" + id);
            prefix(hash, route.getOutputs(), names);
            if (!values.isEmpty()) {
                DefaultRouteTemplateContext parameters = new DefaultRouteTemplateContext(context);
                values.forEach(parameters::setParameter);
                route.setTemplate(true);
                route.setTemplateParameters(new HashMap<>(values));
                route.setRouteTemplateContext(parameters);
            }
            byId.put(id, route);
            routeIds.add(id);
        }

        evict(rules.maxDefinitions() - 1);
        ModelCamelContext model = (ModelCamelContext) context;
        try {
            model.addRouteDefinitions(routes);
            CamelRuntime.requireUniqueIds(model);
        } catch (Exception e) {
            remove(routeIds);
            Throwable cause = CamelRuntime.rootCause(e);
            throw new WrittenGuard.Refused("the routes did not start: " + shown(cause.getClass().getSimpleName()
                    + ": " + cause.getMessage()));
        }

        Map<String, List<RouteInputs.Input>> read = RouteInputs.of(byId);
        Map<String, Object> inputs = new LinkedHashMap<>();
        for (String name : names) {
            List<RouteInputs.Input> list = read.getOrDefault(hash + "." + name, List.of());
            inputs.put(name, list.stream().map(RouteInputs.Input::toMap).toList());
        }
        Map<String, Object> answer = new LinkedHashMap<>();
        answer.put("routes", names);
        answer.put("inputs", inputs);

        Definition definition = new Definition(hash, tenant, List.copyOf(names), routeIds, answer);
        definition.lastUsed = System.nanoTime();
        definitions.put(hash, definition);
        System.err.printf("plugin host: defined %s for tenant %s, route(s) %s%n", hash, tenant, names);
        return answer;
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

    // Step ids under the hash, and a direct: call of the document's own
    // route to its hashed input.
    private static void prefix(String hash, List<ProcessorDefinition<?>> nodes, List<String> names) {
        if (nodes == null) return;
        for (ProcessorDefinition<?> node : nodes) {
            if (node.hasCustomIdAssigned()) node.setId(hash + "." + node.getId());
            if (node instanceof ToDefinition to) {
                String target = RouteInputs.direct(to.getUri());
                if (target != null && names.contains(target)) to.setUri("direct:" + hash + "." + target);
            }
            if (node instanceof org.apache.camel.model.ChoiceDefinition choice) {
                for (var when : choice.getWhenClauses()) {
                    if (when.hasCustomIdAssigned()) when.setId(hash + "." + when.getId());
                    prefix(hash, when.getOutputs(), names);
                }
                if (choice.getOtherwise() != null) prefix(hash, choice.getOtherwise().getOutputs(), names);
            } else {
                prefix(hash, node.getOutputs(), names);
            }
        }
    }

    /**
     * The endpoint a call of {@code op} on definition {@code hash} goes to,
     * counted as in flight until {@link #release}.
     */
    synchronized String acquire(String hash, String op)
            throws UnknownDefinition, CamelRuntime.UnknownOperation {
        Definition definition = definitions.get(hash);
        if (definition == null) throw new UnknownDefinition(hash);
        if (!definition.names.contains(op)) throw new CamelRuntime.UnknownOperation(op);
        definition.inFlight++;
        definition.lastUsed = System.nanoTime();
        return "direct:" + hash + "." + op;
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
        definitions.clear();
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
            System.err.printf("plugin host: evicted written definition %s of tenant %s%n", oldest.hash, oldest.tenant);
        }
    }

    private void remove(List<String> routeIds) {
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
