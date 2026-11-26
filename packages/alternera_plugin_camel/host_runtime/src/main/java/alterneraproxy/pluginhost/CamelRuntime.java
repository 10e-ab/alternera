package alterneraproxy.pluginhost;

import java.util.ArrayList;
import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.locks.ReentrantReadWriteLock;
import org.apache.camel.CamelContext;
import org.apache.camel.Exchange;
import org.apache.camel.Message;
import org.apache.camel.ProducerTemplate;
import org.apache.camel.Route;
import org.apache.camel.RoutesBuilder;
import org.apache.camel.main.BaseMainSupport;
import org.apache.camel.main.DefaultRoutesCollector;
import org.apache.camel.main.Main;
import org.apache.camel.main.MainListenerSupport;
import org.apache.camel.model.ModelCamelContext;
import org.apache.camel.model.RouteConfigurationDefinition;
import org.apache.camel.model.RouteDefinition;
import org.apache.camel.model.RouteDefinitionHelper;
import org.apache.camel.spi.Resource;
import org.apache.camel.support.PluginHelper;

/**
 * Camel as the operation runtime: every route that starts at {@code
 * direct:<name>} is the operation {@code <name>}, and a call is one
 * exchange sent to that endpoint: its body, the headers and the exchange
 * properties the call names ({@link #call}), on either channel.
 */
final class CamelRuntime {
    static final class UnknownOperation extends Exception {
        UnknownOperation(String op) {
            super("no route starts at direct:" + op);
        }
    }

    /** A call the host refuses before it reaches a route: the proxy's {@code invalid_input}. */
    static final class BadInput extends Exception {
        BadInput(String message) {
            super(message);
        }
    }

    private final Main main;
    private final CamelContext context;
    private final ProducerTemplate producer;
    private final List<String> routes;
    // Calls read, a reload writes: a call waits for a reload rather than
    // finding its route gone, and a reload waits for the calls in flight.
    private final ReentrantReadWriteLock lock = new ReentrantReadWriteLock(true);
    private volatile Map<String, Map<String, Object>> operations = Map.of();
    // The routes the proxy sends, or null for a host that takes none.
    private final WrittenRoutes written;
    // The secrets of the tenant variables the host's files read.
    private final Scrubber diskScrubber;
    // The routes that end at alternera:source:<name>.
    private final Sources sources;

    private CamelRuntime(Main main, List<String> routes, WrittenGuard.Rules writtenRules, Scrubber diskScrubber,
            Sources sources) {
        this.main = main;
        this.sources = sources;
        this.diskScrubber = diskScrubber;
        this.context = main.getCamelContext();
        this.producer = context.createProducerTemplate();
        this.routes = List.copyOf(routes);
        this.written = writtenRules == null ? null : new WrittenRoutes(context, writtenRules);
        this.operations = catalogue();
        sources.attach(context);
    }

    /** The host's message sources ({@link Sources}). */
    Sources sources() {
        return sources;
    }

    /** Opens a source ({@link Sources#open}), with no reload running meanwhile. */
    Map<String, Object> openSource(String name, int prefetch, String owner, Sources.Push push)
            throws Sources.UnknownSource, Sources.Refused {
        lock.readLock().lock();
        try {
            return sources.open(name, prefetch, owner, push);
        } finally {
            lock.readLock().unlock();
        }
    }

    /** Closes a source's session ({@link Sources#close}), with no reload running meanwhile. */
    void closeSource(String name, String session) throws Sources.UnknownSource {
        lock.readLock().lock();
        try {
            sources.close(name, session);
        } finally {
            lock.readLock().unlock();
        }
    }

    /** Whether the host takes routes the proxy writes ({@link WrittenRoutes}). */
    boolean takesWrittenRoutes() {
        return written != null;
    }

    /** A host that takes no written routes was sent one. */
    static final class NotAccepted extends Exception {
        NotAccepted() {
            super("this host takes no written routes (its written_routes is not set)");
        }
    }

    /**
     * Defines a written document ({@link WrittenRoutes#define}), with no
     * reload running meanwhile.
     */
    Map<String, Object> define(String hash, String tenant, String text, Map<String, String> values)
            throws NotAccepted, WrittenGuard.Refused {
        if (written == null) throw new NotAccepted();
        lock.readLock().lock();
        try {
            return written.define(hash, tenant, text, values);
        } finally {
            lock.readLock().unlock();
        }
    }

    /** Checks a written document without defining it ({@link WrittenRoutes#check}). */
    Map<String, Object> check(String text, Map<String, String> values, String entry) throws NotAccepted {
        if (written == null) throw new NotAccepted();
        lock.readLock().lock();
        try {
            return written.check(text, values, entry);
        } finally {
            lock.readLock().unlock();
        }
    }

    /** A listed disk data source's database, for the editor ({@link WrittenRoutes#describe}). */
    Map<String, Object> describe(String bean, String kind, String schema, String name)
            throws NotAccepted, WrittenDatabases.Failed {
        if (written == null) throw new NotAccepted();
        return written.describe(bean, kind, schema, name);
    }

    /** What the editor completes in a written document ({@link WrittenRoutes#vocabulary}). */
    Map<String, Object> vocabulary() throws NotAccepted {
        if (written == null) throw new NotAccepted();
        return written.vocabulary();
    }

    // Every route that starts at direct:<name>, with the inputs its
    // expressions read (RouteInputs), from the context as it stands. The
    // written routes are not operations of the host: a call names their
    // definition.
    private Map<String, Map<String, Object>> catalogue() {
        Map<String, RouteDefinition> definitions = new LinkedHashMap<>();
        if (context instanceof ModelCamelContext model) {
            for (RouteDefinition definition : model.getRouteDefinitions()) {
                if (WrittenRoutes.GROUP.equals(definition.getGroup())) continue;
                definitions.put(definition.getRouteId(), definition);
            }
        }
        Map<String, List<RouteInputs.Input>> inputs = RouteInputs.of(definitions);

        Map<String, Map<String, Object>> ops = new LinkedHashMap<>();
        for (Route route : context.getRoutes()) {
            if (WrittenRoutes.GROUP.equals(route.getGroup())) continue;
            String name = RouteInputs.direct(route.getEndpoint().getEndpointUri());
            if (name == null) continue;
            Map<String, Object> op = new LinkedHashMap<>();
            op.put("name", name);
            op.put("description", route.getDescription() == null ? "" : route.getDescription());
            op.put("route", route.getRouteId());
            // Read from the route's expressions (RouteInputs), so only when
            // its model is there to read.
            List<RouteInputs.Input> read = inputs.get(route.getRouteId());
            if (read != null) {
                op.put("inputs", read.stream().map(RouteInputs.Input::toMap).toList());
                op.put("inputs_from", "expressions");
            }
            ops.put(name, op);
        }
        return ops;
    }

    /** Why a reload left the routes as they were: the proxy's {@code reload_failed}. */
    static final class ReloadFailed extends Exception {
        ReloadFailed(String message, Throwable cause) {
            super(message, cause);
        }
    }

    /**
     * Reads the route files again (the {@code --routes} patterns) and
     * replaces every route with what they hold now, then lists the
     * operations again. The files are parsed before any route goes, so a
     * file that does not parse leaves the routes as they were; a route that
     * then fails to start puts the old ones back. Waits for the calls in
     * flight (up to {@value #RELOAD_WAIT_S} s), and calls that arrive meanwhile
     * wait for it.
     */
    List<Map<String, Object>> reload() throws ReloadFailed {
        // Every route goes, the written ones too: the proxy defines them
        // again on their next call.
        if (routes.isEmpty()) throw new ReloadFailed("the host was started with no route files", null);
        long started = System.nanoTime();
        boolean locked;
        try {
            locked = lock.writeLock().tryLock(RELOAD_WAIT_S, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new ReloadFailed("interrupted while waiting for the calls in flight", e);
        }
        if (!locked) throw new ReloadFailed("calls still in flight after " + RELOAD_WAIT_S + " s", null);
        try {
            Collection<RoutesBuilder> builders;
            try {
                Collection<Resource> resources = new DefaultRoutesCollector()
                        .findRouteResourcesFromDirectory(context, null, String.join(",", routes));
                builders = PluginHelper.getRoutesLoader(context).findRoutesBuilders(resources);
            } catch (Exception e) {
                throw new ReloadFailed("the route files did not load, so the routes are as they were: "
                        + describe(e), e);
            }

            ModelCamelContext model = (ModelCamelContext) context;
            List<RouteDefinition> previous = new ArrayList<>(model.getRouteDefinitions());
            previous.removeIf(definition -> WrittenRoutes.GROUP.equals(definition.getGroup()));
            // A file's routeConfiguration (an onException its routes
            // share) is re-added with it, so it goes with the routes.
            List<RouteConfigurationDefinition> previousConfigurations =
                    new ArrayList<>(model.getRouteConfigurationDefinitions());
            // A source's parked deliveries go back first: stopping its
            // route with them parked waits Camel's shutdown timeout.
            sources.closeAll("reloaded");
            removeAll();
            removeConfigurations(model);
            if (written != null) written.clear();
            try {
                for (RoutesBuilder builder : builders) context.addRoutes(builder);
                requireUniqueIds(model);
            } catch (Exception e) {
                System.err.println("plugin host: the reloaded routes did not start, putting the old ones back: " + e);
                removeAll();
                removeConfigurations(model);
                try {
                    model.addRouteConfigurations(previousConfigurations);
                    model.addRouteDefinitions(previous);
                } catch (Exception again) {
                    System.err.println("plugin host: the old routes did not start again either: " + again);
                    operations = catalogue();
                    sources.scan();
                    throw new ReloadFailed("the reloaded routes did not start (" + describe(e)
                            + "), and the old ones did not start again (" + describe(again) + ")", again);
                }
                operations = catalogue();
                sources.scan();
                throw new ReloadFailed("the reloaded routes did not start, so the routes are as they were: "
                        + describe(e), e);
            }
            operations = catalogue();
            sources.scan();
            System.err.printf("plugin host: routes reloaded in %d ms, %d operation(s)%n",
                    (System.nanoTime() - started) / 1_000_000, operations.size());
            return operations();
        } finally {
            lock.writeLock().unlock();
        }
    }

    /**
     * Refuses a step id two routes share, as a boot does. A boot checks
     * every route against all the others; adding routes to a running context
     * checks each file's on their own, so without this a reload would serve
     * routes the next start of the host refuses.
     */
    static void requireUniqueIds(ModelCamelContext model) {
        List<RouteDefinition> all = model.getRouteDefinitions();
        for (RouteDefinition definition : all) {
            String duplicate = RouteDefinitionHelper.validateUniqueIds(definition, all, definition.getNodePrefixId());
            if (duplicate != null) {
                throw new IllegalStateException("Duplicate id detected: " + duplicate
                        + ". Please correct ids to be unique among all your routes.");
            }
        }
    }

    private void removeAll() {
        for (Route route : new ArrayList<>(context.getRoutes())) {
            String id = route.getRouteId();
            try {
                context.getRouteController().stopRoute(id, RELOAD_WAIT_S, TimeUnit.SECONDS);
                context.removeRoute(id);
            } catch (Exception e) {
                System.err.println("plugin host: could not remove route " + id + ": " + e);
            }
        }
    }

    private static void removeConfigurations(ModelCamelContext model) {
        for (RouteConfigurationDefinition configuration : new ArrayList<>(model.getRouteConfigurationDefinitions())) {
            try {
                model.removeRouteConfiguration(configuration);
            } catch (Exception e) {
                System.err.println("plugin host: could not remove route configuration "
                        + configuration.getId() + ": " + e);
            }
        }
    }

    private static String describe(Throwable e) {
        Throwable cause = rootCause(e);
        return cause.getClass().getSimpleName() + ": " + cause.getMessage();
    }

    /** The patterns the routes were read from: the files a watch follows. */
    List<String> routes() {
        return routes;
    }

    static final int RELOAD_WAIT_S = 30;

    /**
     * Starts Camel with the routes of {@code routes}, the properties of
     * {@code properties} and the tenant variables of {@code variables}
     * ({@link DiskVariables}), whose secrets the log and every call of a
     * route of the files lose ({@link Scrubber}).
     */
    static CamelRuntime start(List<String> routes, String properties, WrittenGuard.Rules writtenRules,
            Map<String, String> variables) throws Exception {
        Main main = new Main();
        if (!routes.isEmpty()) main.configure().withRoutesIncludePattern(String.join(",", routes));
        if (properties != null) main.setPropertyPlaceholderLocations(properties);
        Scrubber diskScrubber = Scrubber.of(variables);
        if (!variables.isEmpty()) {
            // Before Camel starts: a route may log a URI as it loads.
            LogScrub.put(DiskVariables.class, diskScrubber);
            main.setInitialProperties(DiskVariables.properties(variables));
        }
        // Every exchange keeps the steps it passed: each call's trace
        // (RouteOutcome), and where a failed one stopped.
        main.configure().withMessageHistory(true);
        // Each call blocks a virtual thread, not a platform one.
        System.setProperty("camel.threads.virtual.enabled", "true");

        CountDownLatch started = new CountDownLatch(1);
        Throwable[] failure = new Throwable[1];
        Sources sources = new Sources();
        main.addMainListener(new MainListenerSupport() {
            // Before the routes are built: their URIs name the component and
            // may take the {{alternera:source:prefetch}} placeholder.
            @Override
            public void beforeConfigure(BaseMainSupport m) {
                m.getCamelContext().addComponent(Sources.SCHEME, new SourceComponent(sources));
                m.getCamelContext().getPropertiesComponent().addPropertiesFunction(sources.function());
            }

            @Override
            public void afterStart(BaseMainSupport m) {
                started.countDown();
            }
        });
        Thread runner = new Thread(() -> {
            try {
                main.run();
            } catch (Throwable e) {
                failure[0] = e;
            } finally {
                started.countDown();
            }
        }, "camel-main");
        runner.setDaemon(true);
        runner.start();

        if (!started.await(120, TimeUnit.SECONDS)) throw new IllegalStateException("Camel did not start in 120 s");
        if (failure[0] != null) throw new IllegalStateException("Camel failed to start", failure[0]);
        return new CamelRuntime(main, routes, writtenRules, diskScrubber, sources);
    }

    List<Map<String, Object>> operations() {
        return new ArrayList<>(operations.values());
    }

    /**
     * One call: an exchange whose body is {@code body}, with {@code headers}
     * and {@code properties} on it and, when it is not null, {@code
     * contentType} as its Content-Type, answered with the whole exchange (the
     * HTTP channel reads the answer's Content-Type header as well as its
     * body). A failure is on the exchange, not thrown.
     *
     * <p>A header or property whose name is Camel's own ({@link
     * #controlName}) is refused: components read their control headers
     * before the route's settings ({@code CamelSqlQuery} replaces a camel-sql
     * route's query, {@code CamelHttpUri} an HTTP producer's address), and
     * Camel keeps its own state in {@code Camel…} properties, so a call that
     * set one would run what the installation configured on its own terms.
     */
    Exchange call(String op, Object body, String contentType, Map<String, Object> headers,
            Map<String, Object> properties) throws UnknownOperation, BadInput {
        try {
            return call(op, null, body, contentType, headers, properties).exchange();
        } catch (WrittenRoutes.UnknownDefinition | NotAccepted e) {
            throw new IllegalStateException(e); // no definition was named
        }
    }

    /**
     * A call's exchange, and what to take out of what it says about itself:
     * a written definition's secret values ({@link Scrubber}), or for a
     * route of the host's files the secrets of the variables it reads.
     */
    record Called(Scrubber scrubber, Exchange exchange) {}

    /**
     * A call of {@code op}: a route of the host's files, or with {@code
     * definition}, the route {@code op} of that written document ({@link
     * WrittenRoutes}), which fails {@link WrittenRoutes.UnknownDefinition}
     * when this member does not hold it.
     */
    Called call(String op, String definition, Object body, String contentType, Map<String, Object> headers,
            Map<String, Object> properties)
            throws UnknownOperation, BadInput, WrittenRoutes.UnknownDefinition, NotAccepted {
        refuseControl("header", headers);
        refuseControl("property", properties);
        lock.readLock().lock();
        try {
            String endpoint;
            Scrubber scrubber = diskScrubber;
            if (definition == null) {
                if (!operations.containsKey(op)) throw new UnknownOperation(op);
                endpoint = "direct:" + op;
            } else {
                if (written == null) throw new NotAccepted();
                WrittenRoutes.Acquired acquired = written.acquire(definition, op);
                endpoint = acquired.endpoint();
                scrubber = acquired.scrubber();
            }
            try {
                return new Called(scrubber, producer.request(endpoint, exchange -> {
                    exchange.getIn().setBody(body);
                    exchange.getIn().getHeaders().putAll(headers);
                    properties.forEach(exchange::setProperty);
                    if (contentType != null) exchange.getIn().setHeader(Exchange.CONTENT_TYPE, contentType);
                }));
            } finally {
                if (definition != null) written.release(definition);
            }
        } finally {
            lock.readLock().unlock();
        }
    }

    /**
     * The headers on an answered exchange, as the proxy's {@code headers}
     * output takes them: each name to its value as text (a list of values
     * joined with {@code ", "}), leaving out a name of Camel's or the host's own ({@link
     * #controlName}) and a value that is not text, a number, a boolean or a
     * list of them (a stream, a component's object). The headers a call set
     * are on the exchange too, unless the route removed them.
     */
    static Map<String, String> answerHeaders(Message message) {
        Map<String, String> headers = new LinkedHashMap<>();
        message.getHeaders().forEach((name, value) -> {
            if (controlName(name)) return;
            String text = text(value);
            if (text != null) headers.put(name, text);
        });
        return headers;
    }

    private static String text(Object value) {
        if (value instanceof CharSequence || value instanceof Number || value instanceof Boolean
                || value instanceof Character || value instanceof Enum<?>) {
            return value.toString();
        }
        if (value instanceof Collection<?> values) {
            List<String> texts = new ArrayList<>();
            for (Object item : values) {
                String text = text(item);
                if (text == null || item instanceof Collection<?>) return null;
                texts.add(text);
            }
            return String.join(", ", texts);
        }
        return null;
    }

    private static void refuseControl(String what, Map<String, Object> values) throws BadInput {
        for (String name : values.keySet()) {
            if (controlName(name)) {
                System.err.println("plugin host: refused " + what + " " + name + ", a name of Camel's or the host's own");
                throw new BadInput("the " + what + " " + name
                        + " is a name of Camel's or the host's own, which a step may not set");
            }
        }
    }

    /**
     * {@code Camel…} or {@code org.apache.camel.…}, Camel's own, or {@code
     * Alternera…}, the host's ({@link RouteOutcome}'s error properties), in
     * any case.
     */
    static boolean controlName(String name) {
        String lower = name.toLowerCase(Locale.ROOT);
        return lower.startsWith("camel") || lower.startsWith("org.apache.camel.") || lower.startsWith("alternera");
    }

    void stop() {
        // Given back before Camel stops their routes, as on a reload.
        sources.closeAll("stopped");
        sources.stop();
        try {
            main.stop();
        } catch (Throwable e) {
            System.err.println("plugin host: Camel did not stop cleanly: " + e);
        }
    }

    static Throwable rootCause(Throwable e) {
        Throwable cause = e;
        while (cause.getCause() != null && cause.getCause() != cause) cause = cause.getCause();
        return cause;
    }
}
