package alterneraproxy.pluginhost;

import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Base64;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.locks.Condition;
import java.util.concurrent.locks.ReentrantLock;
import java.util.function.Function;
import org.apache.camel.AsyncCallback;
import org.apache.camel.CamelContext;
import org.apache.camel.Endpoint;
import org.apache.camel.Exchange;
import org.apache.camel.Route;
import org.apache.camel.ServiceStatus;
import org.apache.camel.model.ModelCamelContext;
import org.apache.camel.model.ProcessorDefinition;
import org.apache.camel.model.RouteDefinition;
import org.apache.camel.model.SendDefinition;
import org.apache.camel.spi.PropertiesFunction;
import org.apache.camel.spi.PropertyConfigurer;
import org.apache.camel.spi.PropertyConfigurerGetter;
import org.apache.camel.support.PluginHelper;
import org.apache.camel.util.URISupport;

/**
 * The host's message sources: a consumer route that ends at {@code
 * alternera:source:<name>} ({@link SourceComponent}) parks each exchange it
 * receives here, uncompleted and unsettled at its broker, and the proxy's
 * source trigger takes them in one of two ways, which the open chooses:
 *
 * <ul>
 * <li><em>pull</em>: the proxy receives them over the HTTP channel ({@code
 *     POST /sources/<name>/open|receive|settle|extend|close}, {@link
 *     HttpChannel});
 * <li><em>push</em>: the open names a {@code sink}, and the host sends each
 *     delivery to the proxy as it comes, in a {@link Channel#MESSAGES} frame
 *     of that sink, while fewer than the open's {@code prefetch} (its
 *     credit) are held; a settle or a lapsed hold frees a place for the next.
 *     A pushed delivery is held for the open's {@code hold_ms} until the
 *     proxy extends it. The calls (open, settle, extend, close) go over the
 *     frame channel ({@link Channel#SOURCE}), and a session that ends tells
 *     the sink ({@code "closed"}).
 * </ul>
 *
 * <p>A source runs only while a session is open: {@link #open} starts its
 * route and {@link #close} stops it, after giving back every delivery it
 * holds. Giving back is completing the exchange without settling it: the
 * route's stop closes the consumer's channel, and the broker delivers again
 * whatever was not settled. (Stopping first would wait Camel's shutdown
 * timeout for the parked exchanges.) A route that started on its own (no
 * {@code autoStartup: false}) is stopped when the host starts and after a
 * reload.
 *
 * <p>A delivery is <em>waiting</em> from its park until a receive takes it,
 * then <em>held</em> under a handle until the proxy settles it or its hold
 * lapses. A lapsed hold is given back to the broker (requeued), as an SQS
 * message reappears after its visibility timeout, and counts as a delivery
 * as it does there; {@link #extend} lengthens it. A {@code retry} verdict
 * keeps the delivery, unsettled, for its delay, then requeues it. A
 * delivery whose channel closed (the broker took it back) is dropped, and a
 * settle of it answers {@code gone}.
 *
 * <p>Nothing that was never received is requeued one by one: a requeue
 * counts towards a quorum queue's delivery limit. A session closes instead,
 * giving everything back through its channel, which counts nothing, when a
 * delivery has waited past the endpoint's {@code maxParkedMs} (kept under
 * the broker's own limit on an unsettled delivery; a consumer settled by
 * its exchange's outcome gives back just that delivery, {@link
 * SourceKind#closesToGiveBack}, and none of a pushing session, whose
 * waiting deliveries wait for the proxy's credit), or when the proxy has made no call on it
 * for {@value #SESSION_IDLE_MS} ms and no hold it gave out runs longer (a
 * trigger that stopped without closing it; a pushing session counts the
 * calls alone, since its pushes give holds out too). The proxy's next call
 * answers {@code unknown_session}, and it opens the source again.
 *
 * <p>An open names its owner, the trigger: a source is one trigger's at a
 * time, and another owner's open is refused {@code source_busy} while the
 * session is in use; the same owner's replaces it.
 *
 * <p>The route's prefetch bounds what parks: {@code
 * prefetchCount={{alternera:source:prefetch}}} in its consumer URI takes
 * the trigger's number at open, which re-adds the route so that the
 * placeholder resolves again ({@link #function}).
 */
final class Sources {
    static final String SCHEME = "alternera";
    static final String PREFIX = SCHEME + ":source:";
    static final String PREFETCH_PLACEHOLDER = "{{alternera:source:prefetch}}";
    // What the placeholder resolves to outside an open: a route that starts
    // on its own takes at most one delivery before the host stops it.
    private static final int IDLE_PREFETCH = 1;
    // How often lapsed holds, dead deliveries and idle sessions are swept:
    // 500 ms, or ALTERNERA_SOURCES_SWEEP_MS, which a test sets to keep the
    // sweep out of what it checks (a receive meeting dead deliveries).
    private static final long SWEEP_MS = sweepMs(System.getenv("ALTERNERA_SOURCES_SWEEP_MS"));
    // A session the proxy makes no call on for this long, past its last hold, is closed.
    static final long SESSION_IDLE_MS = 300_000;

    /** A source the host does not have. */
    static final class UnknownSource extends Exception {
        UnknownSource(String name) {
            super("no route ends at " + PREFIX + name);
        }
    }

    /** An open the host refuses: the route cannot feed a source as it is written. */
    static final class Refused extends Exception {
        final String type;

        Refused(String type, String message) {
            super(message);
            this.type = type;
        }
    }

    /** A receive for a session that is no longer the source's: the proxy opens it again. */
    static final class UnknownSession extends Exception {
        UnknownSession() {
            super("the session is not open: the source was closed, reopened or reloaded");
        }
    }

    /** Where a pushing source's frames go: the channel to the proxy. */
    interface Pusher {
        /** Writes one {@link Channel#MESSAGES} frame's payload. */
        void push(byte[] payload) throws java.io.IOException;

        /** The largest payload a frame carries. */
        int maxBytes();
    }

    /** A pushing open's terms: the proxy's sink and how long a pushed delivery is held. */
    record Push(String sink, long holdMs) {}

    private volatile Pusher pusher;
    private CamelContext context;
    private final ReentrantLock routes = new ReentrantLock();
    private final Map<String, Source> sources = new ConcurrentHashMap<>();
    // Each alternera:source endpoint's options, by its source's name.
    private final Map<String, SourceComponent.Options> options = new ConcurrentHashMap<>();
    // The prefetch an open is re-adding a route with, on the thread that re-adds it.
    private final ThreadLocal<Integer> resolving = new ThreadLocal<>();
    private final ScheduledExecutorService timer = Executors.newSingleThreadScheduledExecutor(r -> {
        Thread thread = new Thread(r, "alternera-sources");
        thread.setDaemon(true);
        return thread;
    });

    Sources() {
        timer.scheduleWithFixedDelay(this::sweep, SWEEP_MS, SWEEP_MS, TimeUnit.MILLISECONDS);
    }

    private static long sweepMs(String value) {
        if (value == null || value.isBlank()) return 500;
        try {
            long ms = Long.parseLong(value.trim());
            if (ms > 0) return ms;
        } catch (NumberFormatException e) {
            // reported below
        }
        System.err.println("plugin host: ALTERNERA_SOURCES_SWEEP_MS " + value + " is not a positive number; sweeping every 500 ms");
        return 500;
    }

    /**
     * The {@code alternera} properties function: {@code
     * {{alternera:source:prefetch}}} is the prefetch of the open re-adding
     * the route, else {@value #IDLE_PREFETCH}.
     */
    PropertiesFunction function() {
        return new PropertiesFunction() {
            @Override
            public String getName() {
                return SCHEME;
            }

            @Override
            public String apply(String remainder) {
                if (!"source:prefetch".equals(remainder)) {
                    throw new IllegalArgumentException("unknown placeholder {{alternera:" + remainder
                            + "}}: the host fills {{alternera:source:prefetch}}");
                }
                Integer prefetch = resolving.get();
                return Integer.toString(prefetch == null ? IDLE_PREFETCH : prefetch);
            }
        };
    }

    /** The channel a pushing source sends on; none until the host serves frames. */
    void pusher(Pusher pusher) {
        this.pusher = pusher;
    }

    /** The context the routes run in, once Camel started; finds the source routes and stops any running. */
    void attach(CamelContext context) {
        this.context = context;
        scan();
    }

    /**
     * Finds the routes that end at {@code alternera:source:<name>} and stops
     * any that started on its own. Run when Camel starts and after a reload
     * (whose routes replace the ones the sessions ran: {@link #closeAll}
     * first).
     */
    void scan() {
        Map<String, String> found = new LinkedHashMap<>();
        if (context instanceof ModelCamelContext model) {
            for (RouteDefinition definition : model.getRouteDefinitions()) {
                if (WrittenRoutes.GROUP.equals(definition.getGroup())) continue;
                for (String name : targets(definition.getOutputs())) {
                    String other = found.putIfAbsent(name, definition.getRouteId());
                    if (other != null) {
                        System.err.println("plugin host: routes " + other + " and " + definition.getRouteId()
                                + " both end at " + PREFIX + name + "; the source runs " + other);
                    }
                }
            }
        }
        sources.keySet().retainAll(found.keySet());
        found.forEach((name, routeId) -> sources.computeIfAbsent(name, Source::new).routeId = routeId);
        for (Source source : sources.values()) {
            Route route = context.getRoute(source.routeId);
            if (route != null && status(source.routeId) == ServiceStatus.Started) {
                System.err.println("plugin host: source " + source.name + "'s route " + source.routeId
                        + " started on its own; stopped until a trigger opens it (give it autoStartup: false)");
                stopRoute(source.routeId);
            }
        }
    }

    private static List<String> targets(List<ProcessorDefinition<?>> outputs) {
        List<String> names = new ArrayList<>();
        for (ProcessorDefinition<?> output : outputs) {
            if (output instanceof SendDefinition<?> send && send.getEndpointUri() != null
                    && send.getEndpointUri().startsWith(PREFIX)) {
                names.add(name(send.getEndpointUri().substring(PREFIX.length())));
            }
            names.addAll(targets(output.getOutputs()));
        }
        return names;
    }

    private static String name(String remaining) {
        int query = remaining.indexOf('?');
        return query < 0 ? remaining : remaining.substring(0, query);
    }

    /** The names of the host's sources, for its catalogue. */
    List<String> names() {
        return new ArrayList<>(sources.keySet());
    }

    /**
     * Opens {@code name} for a trigger that runs up to {@code prefetch}
     * messages at once (its in-flight runs and one poll): checks the route,
     * re-adds it with that prefetch when its URI takes the placeholder,
     * starts it and answers the session. An open session of the source is
     * closed first: one trigger consumes a source at a time. With {@code
     * push} the deliveries are sent to its sink, at most {@code prefetch}
     * held at once; without, the proxy receives them.
     */
    Map<String, Object> open(String name, int prefetch, String owner, Push push) throws UnknownSource, Refused {
        Source source = source(name);
        if (push != null && pusher == null) {
            throw new Refused("not_supported", "source " + name + ": this host has no frame channel to push on");
        }
        routes.lock();
        try {
            String holder = busy(source, owner, System.currentTimeMillis());
            if (holder != null) {
                throw new Refused("source_busy", "source " + name + " is consumed by another trigger ("
                        + holder + "): a source is one trigger's at a time");
            }
            close(source, null, "reopened");
            ModelCamelContext model = (ModelCamelContext) context;
            RouteDefinition definition = model.getRouteDefinition(source.routeId);
            if (definition == null) throw new UnknownSource(name);
            boolean placeholder = definition.getInput() != null
                    && definition.getInput().getEndpointUri() != null
                    && definition.getInput().getEndpointUri().contains(PREFETCH_PLACEHOLDER);
            if (placeholder) readd(model, definition, Math.max(prefetch, 1));

            Route route = context.getRoute(source.routeId);
            String uri = route.getEndpoint().getEndpointUri();
            String scheme = uri.substring(0, Math.max(uri.indexOf(':'), 0));
            SourceKind kind = SourceKind.of(scheme);
            Function<String, Object> option = options(route.getEndpoint(), scheme, parameters(uri));
            String refusal = kind.refusal(option);
            if (refusal != null) throw new Refused("invalid_route", "source " + name + ": " + refusal);
            int routePrefetch = kind.prefetch(option);
            int maxParked = options(source).maxParked();
            if (routePrefetch > maxParked) {
                throw new Refused("invalid_route", "source " + name + "'s route prefetches " + routePrefetch
                        + ", more than its maxParked " + maxParked);
            }

            String session = UUID.randomUUID().toString();
            source.lock.lock();
            try {
                source.session = session;
                source.kind = kind;
                source.owner = owner;
                source.lastCall = System.currentTimeMillis();
                source.push = push;
                source.credit = Math.max(prefetch, 1);
                source.parkLimit = routePrefetch < 0 ? maxParked : 0;
            } finally {
                source.lock.unlock();
            }
            try {
                context.getRouteController().startRoute(source.routeId);
            } catch (Exception e) {
                close(source, session, "failed to start");
                throw new Refused("start_failed", "source " + name + "'s route " + source.routeId
                        + " did not start: " + LogScrub.scrub(String.valueOf(CamelRuntime.rootCause(e).getMessage())));
            }
            System.err.printf("plugin host: source %s opened (%s), route %s, prefetch %s%n", name,
                    push == null ? "pull" : "push, credit " + source.credit, source.routeId,
                    routePrefetch > 0 ? routePrefetch : "the consumer's own");
            Map<String, Object> opened = new LinkedHashMap<>();
            opened.put("session", session);
            opened.put("route", source.routeId);
            opened.put("component", scheme);
            opened.put("prefetch", routePrefetch > 0 ? routePrefetch : null);
            opened.put("delivery", push == null ? "pull" : "push");
            // A delivery that parked before the open's answer is sent now.
            if (push != null) pumpLater(source);
            return opened;
        } finally {
            routes.unlock();
        }
    }

    // The owner of the session in use by another owner, or null when an
    // open by `owner` may take the source.
    private static String busy(Source source, String owner, long now) {
        source.lock.lock();
        try {
            if (source.session == null || source.expired(now)) return null;
            if (owner != null && owner.equals(source.owner)) return null;
            return source.owner == null ? "unnamed" : source.owner;
        } finally {
            source.lock.unlock();
        }
    }

    // Removes the route and adds its definition again with `prefetch` for
    // the placeholder: Camel resolves a consumer URI's placeholders once,
    // when it builds the route.
    private void readd(ModelCamelContext model, RouteDefinition definition, int prefetch) throws Refused {
        String id = definition.getRouteId();
        resolving.set(prefetch);
        try {
            stopRoute(id);
            context.removeRoute(id);
            model.addRouteDefinition(definition);
        } catch (Exception e) {
            throw new Refused("start_failed", "could not build route " + id + " again with prefetch " + prefetch
                    + ": " + LogScrub.scrub(String.valueOf(CamelRuntime.rootCause(e).getMessage())));
        } finally {
            resolving.remove();
        }
    }

    private static Map<String, Object> parameters(String uri) throws Refused {
        int query = uri.indexOf('?');
        if (query < 0) return Map.of();
        try {
            return URISupport.parseQuery(uri.substring(query + 1));
        } catch (Exception e) {
            throw new Refused("invalid_route", "the route's consumer URI does not parse: "
                    + LogScrub.scrub(String.valueOf(e.getMessage())));
        }
    }

    // The consumer's options as Camel set them on its endpoint, read
    // through the endpoint's configurer; the URI's parameters when it has
    // none or an option is unset.
    private Function<String, Object> options(Endpoint endpoint, String scheme, Map<String, Object> parameters) {
        PropertyConfigurer configurer = PluginHelper.getConfigurerResolver(context)
                .resolvePropertyConfigurer(scheme + "-endpoint", context);
        if (configurer instanceof PropertyConfigurerGetter getter) {
            return option -> {
                Object value = getter.getOptionValue(endpoint, option, true);
                return value != null ? value : parameters.get(option);
            };
        }
        return parameters::get;
    }

    /** Closes {@code name}'s session {@code session}: gives back every delivery, stops the route. */
    void close(String name, String session) throws UnknownSource {
        Source source = source(name);
        routes.lock();
        try {
            close(source, session, "closed");
        } finally {
            routes.unlock();
        }
    }

    /** Closes every source, before a reload removes their routes. */
    void closeAll(String why) {
        routes.lock();
        try {
            for (Source source : sources.values()) close(source, null, why);
        } finally {
            routes.unlock();
        }
    }

    // `session` null closes whichever is open; a stale one closes nothing.
    private void close(Source source, String session, String why) {
        List<Parked> back;
        Push push;
        source.lock.lock();
        try {
            if (source.session == null || (session != null && !session.equals(source.session))) return;
            source.session = null;
            push = source.push;
            source.push = null;
            back = source.drain();
            source.arrived.signalAll();
        } finally {
            source.lock.unlock();
        }
        // Completed unsettled: the route's stop closes the channel, and the
        // broker delivers them again.
        for (Parked parked : back) parked.giveBack();
        stopRoute(source.routeId);
        if (push != null) send(source, closed(push.sink(), why));
        System.err.printf("plugin host: source %s %s, %d deliveries given back%n", source.name, why, back.size());
    }

    /** Notes the options of an {@code alternera:source:<name>} endpoint, as Camel builds it. */
    void endpoint(String name, SourceComponent.Options options) {
        this.options.put(name, options);
    }

    private SourceComponent.Options options(Source source) {
        return options.getOrDefault(source.name, SourceComponent.Options.DEFAULT);
    }

    /** Parks a delivery of {@code name}'s route: {@link SourceComponent}'s producer. */
    void park(String name, Exchange exchange, AsyncCallback callback) {
        Source source = sources.get(name);
        if (source == null) {
            exchange.setException(new IllegalStateException("no source " + name + " in this host's catalogue"));
            callback.done(false);
            return;
        }
        byte[] body = body(exchange);
        boolean parked = false;
        boolean full = false;
        source.lock.lock();
        try {
            if (source.session != null && source.kind != null) {
                if (source.parkLimit > 0 && source.parked() >= source.parkLimit) {
                    full = true;
                } else {
                    source.waiting.add(new Parked(source.kind, exchange, callback, body, System.currentTimeMillis()));
                    source.arrived.signalAll();
                    parked = true;
                }
            }
        } finally {
            source.lock.unlock();
        }
        // The route runs with no session (it is being stopped): the stop
        // closes the channel, and the broker delivers it again. A consumer
        // no prefetch bounds gets it back failed once maxParked wait.
        if (full) {
            System.err.println("plugin host: source " + name + " gave a delivery back at once: "
                    + source.parkLimit + " (its maxParked) are parked");
            GenericSource.fail(exchange, "given_back", "the source holds its maxParked deliveries already");
            callback.done(false);
        } else if (!parked) {
            SourceKind.giveBackUnparked(exchange);
            callback.done(false);
        } else if (source.push != null) {
            pumpLater(source);
        }
    }

    private static byte[] body(Exchange exchange) {
        byte[] body = exchange.getMessage().getBody(byte[].class);
        return body == null ? new byte[0] : body;
    }

    /**
     * Up to {@code max} deliveries, waiting up to {@code waitMs} for the
     * first, each held for {@code holdMs}: {@code {"messages": […],
     * "parked": n, "parked_bytes": b}}, the counts after the receive.
     */
    Map<String, Object> receive(String name, String session, int max, long waitMs, long holdMs)
            throws UnknownSource, UnknownSession, InterruptedException {
        Source source = source(name);
        List<Map<String, Object>> messages = new ArrayList<>();
        List<Parked> dead = new ArrayList<>();
        Map<String, Object> answer = new LinkedHashMap<>();
        source.lock.lockInterruptibly();
        try {
            long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(Math.max(waitMs, 0));
            while (true) {
                if (!session.equals(source.session)) throw new UnknownSession();
                // A delivery whose channel closed is not one to stop waiting
                // for: the broker delivers it again on the consumer's new
                // channel, which this receive may still take.
                source.takeDead(dead);
                if (!source.waiting.isEmpty()) break;
                long left = deadline - System.nanoTime();
                if (left <= 0) break;
                source.arrived.awaitNanos(left);
            }
            long now = System.currentTimeMillis();
            source.lastCall = now;
            // A channel that closes from here on is the sweep's: the
            // delivery is held then, and dropped from `held`.
            while (messages.size() < max && !source.waiting.isEmpty()) {
                Parked parked = source.waiting.poll();
                parked.handle = session + ":" + (++source.sequence);
                parked.holdUntil = now + Math.max(holdMs, 1);
                source.held.put(parked.handle, parked);
                messages.add(parked.toMessage());
            }
            answer.put("messages", messages);
            answer.put("parked", source.waiting.size() + source.held.size());
            answer.put("parked_bytes", source.bytes());
        } finally {
            source.lock.unlock();
            for (Parked parked : dead) parked.giveBack();
        }
        return answer;
    }

    /** One entry of a settle or an extend: a handle and what to do with it. */
    record Verdict(String handle, String verdict, long ms) {}

    /**
     * Settles each handle: {@code ack}, {@code reject} (kept for {@code ms}
     * first when its consumer would read a failed one again: {@link
     * SourceKind#rejectWaits}) or {@code retry} (kept for {@code ms}, then
     * requeued). Answers each handle with null
     * (settled) or why not: {@code gone} when the source no longer holds it
     * (its hold lapsed, its session closed, the broker took it back), {@code
     * broker_failure} when the broker refused the settle.
     */
    List<Map<String, Object>> settle(String name, List<Verdict> verdicts) throws UnknownSource {
        Source source = source(name);
        List<Map<String, Object>> results = new ArrayList<>();
        for (Verdict verdict : verdicts) {
            Parked parked;
            source.lock.lock();
            try {
                source.lastCall = System.currentTimeMillis();
                parked = source.held.remove(verdict.handle());
                // Kept for its delay only while a settle can still reach the broker.
                if (parked != null && waits(parked, verdict) && parked.alive()) source.retrying.add(parked);
            } finally {
                source.lock.unlock();
            }
            results.add(result(verdict.handle(), settle(source, parked, verdict)));
        }
        if (source.push != null) pumpLater(source);
        return results;
    }

    private Map<String, String> settle(Source source, Parked parked, Verdict verdict) {
        if (parked == null || !parked.alive()) {
            if (parked != null) parked.giveBack();
            return gone();
        }
        try {
            switch (verdict.verdict()) {
                case "ack" -> {
                    parked.kind.ack(parked.exchange);
                    parked.complete();
                }
                case "reject" -> {
                    if (waits(parked, verdict)) {
                        later(source, parked, verdict.ms(), () -> rejectLater(source, parked));
                    } else {
                        parked.kind.reject(parked.exchange);
                        parked.complete();
                    }
                }
                case "retry" -> later(source, parked, verdict.ms(), () -> retry(source, parked));
                default -> throw new IllegalArgumentException("unknown verdict " + verdict.verdict());
            }
            return null;
        } catch (Exception e) {
            forget(source, parked);
            parked.giveBack();
            if (!parked.alive()) return gone();
            String message = LogScrub.scrub(String.valueOf(CamelRuntime.rootCause(e).getMessage()));
            System.err.println("plugin host: source " + source.name + " could not " + verdict.verdict() + " "
                    + verdict.handle() + ": " + message);
            return Map.of("type", "broker_failure", "message", message);
        }
    }

    // Whether a settle keeps the delivery for its delay: a retry always, a
    // reject when its consumer would bring a failed one back.
    private static boolean waits(Parked parked, Verdict verdict) {
        return switch (verdict.verdict()) {
            case "retry" -> true;
            case "reject" -> parked.kind.rejectWaits() && verdict.ms() > 0;
            default -> false;
        };
    }

    private void later(Source source, Parked parked, long ms, Runnable settle) {
        try {
            timer.schedule(settle, Math.max(ms, 0), TimeUnit.MILLISECONDS);
        } catch (RuntimeException e) {
            forget(source, parked);
            throw e;
        }
    }

    private static void forget(Source source, Parked parked) {
        source.lock.lock();
        try {
            source.retrying.remove(parked);
        } finally {
            source.lock.unlock();
        }
    }

    private void retry(Source source, Parked parked) {
        source.lock.lock();
        try {
            // A close gave it back meanwhile.
            if (!source.retrying.remove(parked)) return;
        } finally {
            source.lock.unlock();
        }
        requeue(source, parked, "retry");
    }

    private void rejectLater(Source source, Parked parked) {
        source.lock.lock();
        try {
            // A close gave it back meanwhile.
            if (!source.retrying.remove(parked)) return;
        } finally {
            source.lock.unlock();
        }
        try {
            if (parked.alive()) parked.kind.reject(parked.exchange);
        } catch (Exception e) {
            System.err.println("plugin host: source " + source.name + " could not reject a delivery after its delay: "
                    + CamelRuntime.rootCause(e));
        } finally {
            parked.complete();
        }
    }

    /**
     * A pushing session's sign of life, which keeps it from closing as idle
     * while nothing comes: refused {@link UnknownSession} once the session is
     * not the source's, so the proxy opens it again.
     */
    void touch(String name, String session) throws UnknownSource, UnknownSession {
        Source source = source(name);
        source.lock.lock();
        try {
            if (!session.equals(source.session)) throw new UnknownSession();
            source.lastCall = System.currentTimeMillis();
        } finally {
            source.lock.unlock();
        }
    }

    /** Lengthens each handle's hold to {@code ms} from now; the answers as {@link #settle}'s. */
    List<Map<String, Object>> extend(String name, List<Verdict> holds) throws UnknownSource {
        Source source = source(name);
        List<Map<String, Object>> results = new ArrayList<>();
        long now = System.currentTimeMillis();
        source.lock.lock();
        try {
            source.lastCall = now;
            for (Verdict hold : holds) {
                Parked parked = source.held.get(hold.handle());
                if (parked != null && parked.alive()) {
                    parked.holdUntil = now + Math.max(hold.ms(), 1);
                    results.add(result(hold.handle(), null));
                } else {
                    results.add(result(hold.handle(), gone()));
                }
            }
        } finally {
            source.lock.unlock();
        }
        return results;
    }

    private static Map<String, String> gone() {
        return Map.of("type", "gone", "message",
                "the source no longer holds it: its hold lapsed, its session closed or the broker took it back");
    }

    private static Map<String, Object> result(String handle, Map<String, String> error) {
        Map<String, Object> result = new LinkedHashMap<>();
        result.put("handle", handle);
        if (error == null) {
            result.put("ok", true);
        } else {
            result.put("error", error);
        }
        return result;
    }

    /** Each source's counts, for the host's status. */
    Map<String, Object> status() {
        Map<String, Object> status = new LinkedHashMap<>();
        for (Source source : sources.values()) {
            source.lock.lock();
            try {
                Map<String, Object> one = new LinkedHashMap<>();
                one.put("open", source.session != null);
                one.put("waiting", source.waiting.size());
                one.put("held", source.held.size());
                one.put("retrying", source.retrying.size());
                one.put("bytes", source.bytes());
                status.put(source.name, one);
            } finally {
                source.lock.unlock();
            }
        }
        return status;
    }

    // Lapsed holds go back to the broker; deliveries whose channel closed
    // are dropped; a session past its idle time, or holding a delivery that
    // waited past maxParkedMs, is closed (see the class doc).
    private void sweep() {
        try {
            long now = System.currentTimeMillis();
            for (Source source : sources.values()) {
                List<Parked> back = new ArrayList<>();
                List<Parked> dead = new ArrayList<>();
                List<Parked> aged = new ArrayList<>();
                long maxParkedMs = options(source).maxParkedMs();
                String close = null;
                String why = null;
                source.lock.lock();
                try {
                    source.takeDead(dead);
                    source.held.values().removeIf(parked -> {
                        if (!parked.alive()) return dead.add(parked);
                        return now > parked.holdUntil && back.add(parked);
                    });
                    // A pushing session's waiting deliveries of a consumer
                    // settled by its exchange's outcome wait for the
                    // proxy's credit, not for a receive that may never
                    // come: giving them back would fail them unrun, and
                    // maxParked already bounds them.
                    boolean backlog = source.push != null && source.kind != null && !source.kind.closesToGiveBack();
                    if (source.session != null && source.kind != null && !source.kind.closesToGiveBack() && !backlog) {
                        while (!source.waiting.isEmpty() && now - source.waiting.peek().parkedAt > maxParkedMs) {
                            aged.add(source.waiting.poll());
                        }
                    }
                    if (source.session != null) {
                        Parked oldest = backlog ? null : source.waiting.peek();
                        if (oldest != null && now - oldest.parkedAt > maxParkedMs) {
                            close = source.session;
                            why = "closed: a delivery waited past maxParkedMs " + maxParkedMs;
                        } else if (source.expired(now)) {
                            close = source.session;
                            why = "closed: no call from the proxy in " + (now - source.lastCall) + " ms";
                        }
                    }
                } finally {
                    source.lock.unlock();
                }
                for (Parked parked : dead) parked.giveBack();
                if (!aged.isEmpty()) {
                    System.err.println("plugin host: source " + source.name + " gave back " + aged.size()
                            + " delivery(ies) that waited past maxParkedMs " + maxParkedMs);
                }
                for (Parked parked : aged) parked.giveBack();
                for (Parked parked : back) requeue(source, parked, "lapsed");
                if (!back.isEmpty() || !dead.isEmpty()) pumpLater(source);
                if (close != null) {
                    routes.lock();
                    try {
                        close(source, close, why);
                    } finally {
                        routes.unlock();
                    }
                }
            }
        } catch (Throwable e) {
            System.err.println("plugin host: the sources' sweep failed: " + e);
        }
    }

    private static void requeue(Source source, Parked parked, String why) {
        try {
            if (parked.alive()) parked.kind.requeue(parked.exchange);
        } catch (Exception e) {
            System.err.println("plugin host: source " + source.name + " could not requeue a delivery (" + why
                    + "); the broker takes it back when its channel closes: " + CamelRuntime.rootCause(e));
        } finally {
            parked.complete();
        }
    }

    // Sends what a pushing session may take now, off the caller's thread:
    // pumps run one at a time on the timer, in the order asked.
    private void pumpLater(Source source) {
        try {
            timer.execute(() -> pump(source));
        } catch (RuntimeException e) {
            // The host is stopping: its close gives everything back.
            System.err.println("plugin host: source " + source.name + " could not schedule a push: " + e);
        }
    }

    // Holds and sends the waiting deliveries while fewer than the session's
    // credit are held, one frame each. A delivery too large for a frame is
    // rejected: it would be given back and come again, as large, for ever.
    private void pump(Source source) {
        try {
            List<Parked> out = new ArrayList<>();
            List<Map<String, Object>> messages = new ArrayList<>();
            List<Parked> dead = new ArrayList<>();
            String sink;
            String session;
            source.lock.lock();
            try {
                if (source.session == null || source.push == null) return;
                sink = source.push.sink();
                session = source.session;
                long now = System.currentTimeMillis();
                source.takeDead(dead);
                // A held delivery whose channel closed holds no place: the
                // broker delivers it again, and this push may take it.
                source.held.values().removeIf(parked -> !parked.alive() && dead.add(parked));
                while (source.held.size() < source.credit && !source.waiting.isEmpty()) {
                    Parked parked = source.waiting.poll();
                    parked.handle = session + ":" + (++source.sequence);
                    parked.holdUntil = now + Math.max(source.push.holdMs(), 1);
                    source.held.put(parked.handle, parked);
                    out.add(parked);
                    // What the exchange says, read while held: a close
                    // drains under this lock before it completes what it
                    // gives back. The body, copied at park, and the JSON
                    // are done outside it.
                    messages.add(parked.describe());
                }
            } finally {
                source.lock.unlock();
            }
            for (Parked parked : dead) parked.giveBack();
            Pusher pusher = this.pusher;
            for (int i = 0; i < out.size(); i++) {
                Parked parked = out.get(i);
                Map<String, Object> message = messages.get(i);
                parked.putBody(message);
                Map<String, Object> frame = new LinkedHashMap<>();
                frame.put("sink", sink);
                frame.put("source", source.name);
                frame.put("messages", List.of(message));
                byte[] payload = PluginHost.JSON.writeValueAsBytes(frame);
                if (payload.length > pusher.maxBytes()) {
                    tooLarge(source, parked, payload.length, pusher.maxBytes());
                } else if (stillHeld(source, parked)) {
                    pusher.push(payload);
                }
            }
        } catch (Throwable e) {
            // A channel that failed ends the host; the broker takes back what it held.
            System.err.println("plugin host: source " + source.name + " could not push: " + e);
        }
    }

    // Whether a close or a sweep gave it back since the pump held it.
    private static boolean stillHeld(Source source, Parked parked) {
        source.lock.lock();
        try {
            return source.held.get(parked.handle) == parked;
        } finally {
            source.lock.unlock();
        }
    }

    private void tooLarge(Source source, Parked parked, int bytes, int max) {
        source.lock.lock();
        try {
            // A close since gave it back: it is no longer this source's to reject.
            if (source.held.get(parked.handle) != parked) return;
            source.held.remove(parked.handle);
        } finally {
            source.lock.unlock();
        }
        System.err.printf("plugin host: source %s rejected a delivery of %d bytes as a frame, over the %d a frame carries%n",
                source.name, bytes, max);
        try {
            parked.kind.reject(parked.exchange);
        } catch (Exception e) {
            System.err.println("plugin host: source " + source.name + " could not reject it: " + CamelRuntime.rootCause(e));
            parked.giveBack();
            return;
        }
        parked.complete();
        pumpLater(source);
    }

    private static Map<String, Object> closed(String sink, String why) {
        Map<String, Object> frame = new LinkedHashMap<>();
        frame.put("sink", sink);
        frame.put("closed", why);
        return frame;
    }

    private void send(Source source, Map<String, Object> frame) {
        Pusher pusher = this.pusher;
        if (pusher == null) return;
        try {
            pusher.push(PluginHost.JSON.writeValueAsBytes(frame));
        } catch (Exception e) {
            System.err.println("plugin host: source " + source.name + " could not tell its sink: " + e);
        }
    }

    private Source source(String name) throws UnknownSource {
        Source source = sources.get(name);
        if (source == null) throw new UnknownSource(name);
        return source;
    }

    private ServiceStatus status(String routeId) {
        try {
            return context.getRouteController().getRouteStatus(routeId);
        } catch (Exception e) {
            return null;
        }
    }

    private void stopRoute(String routeId) {
        try {
            if (status(routeId) == ServiceStatus.Started) context.getRouteController().stopRoute(routeId);
        } catch (Exception e) {
            System.err.println("plugin host: could not stop route " + routeId + ": " + e);
        }
    }

    void stop() {
        timer.shutdownNow();
    }

    /** One source: its route and what it holds. */
    private static final class Source {
        final String name;
        final ReentrantLock lock = new ReentrantLock();
        final Condition arrived = lock.newCondition();
        volatile String routeId;
        String session;
        String owner;
        long lastCall;
        SourceKind kind;
        // A pushing session's terms and the most it holds at once; null when pulled.
        volatile Push push;
        int credit;
        // The most a consumer that no prefetch bounds may park at once
        // (maxParked); 0 when its prefetch does.
        int parkLimit;
        long sequence;
        final ArrayDeque<Parked> waiting = new ArrayDeque<>();
        final Map<String, Parked> held = new HashMap<>();
        final List<Parked> retrying = new ArrayList<>();

        Source(String name) {
            this.name = name;
        }

        // No call from the proxy for SESSION_IDLE_MS, and no hold it gave
        // out runs past that. A pushing session's holds come from its
        // pushes too, given again as the broker redelivers what lapsed, so
        // only the proxy's calls (its inbox's beat among them) keep it.
        boolean expired(long now) {
            long until = lastCall + SESSION_IDLE_MS;
            if (push == null) {
                for (Parked parked : held.values()) until = Math.max(until, parked.holdUntil + SWEEP_MS);
            }
            return now > until;
        }

        int parked() {
            return waiting.size() + held.size() + retrying.size();
        }

        List<Parked> drain() {
            List<Parked> all = new ArrayList<>(waiting);
            all.addAll(held.values());
            all.addAll(retrying);
            waiting.clear();
            held.clear();
            retrying.clear();
            return all;
        }

        // Takes the waiting deliveries whose channel closed out into
        // `dead`, for the caller to complete once it lets go of the lock:
        // the broker takes such a delivery back and delivers it again.
        // Called with the lock held.
        void takeDead(List<Parked> dead) {
            waiting.removeIf(parked -> !parked.alive() && dead.add(parked));
        }

        long bytes() {
            long bytes = 0;
            for (Parked parked : waiting) bytes += parked.body.length;
            for (Parked parked : held.values()) bytes += parked.body.length;
            for (Parked parked : retrying) bytes += parked.body.length;
            return bytes;
        }
    }

    /** A parked delivery: its exchange, uncompleted, and how to settle it. */
    private static final class Parked {
        final SourceKind kind;
        final Exchange exchange;
        final AsyncCallback callback;
        final byte[] body;
        final long parkedAt;
        String handle;
        long holdUntil;
        private boolean completed;

        Parked(SourceKind kind, Exchange exchange, AsyncCallback callback, byte[] body, long parkedAt) {
            this.kind = kind;
            this.exchange = exchange;
            this.callback = callback;
            this.body = body;
            this.parkedAt = parkedAt;
        }

        boolean alive() {
            return kind.alive(exchange);
        }

        // Completes the exchange unsettled.
        // One monitor for the check, the failure and the completion, so a
        // settle completing it meanwhile never finds a give-back's failure
        // on an exchange it completed as done.
        synchronized void giveBack() {
            if (completed) return;
            try {
                kind.giveBack(exchange);
            } catch (Throwable e) {
                System.err.println("plugin host: giving back a parked exchange failed: " + e);
            }
            complete();
        }

        // Completes the exchange once, settled or not.
        synchronized void complete() {
            if (completed) return;
            completed = true;
            try {
                callback.done(false);
            } catch (Throwable e) {
                System.err.println("plugin host: completing a parked exchange failed: " + e);
            }
        }

        private static String utf8(byte[] bytes) {
            try {
                return StandardCharsets.UTF_8.newDecoder()
                        .onMalformedInput(CodingErrorAction.REPORT)
                        .onUnmappableCharacter(CodingErrorAction.REPORT)
                        .decode(ByteBuffer.wrap(bytes))
                        .toString();
            } catch (CharacterCodingException e) {
                return null;
            }
        }

        Map<String, Object> toMessage() {
            Map<String, Object> message = describe();
            putBody(message);
            return message;
        }

        // Text as text, so a recorded receive reads; other bytes as base64.
        // Reads only the body copied at park, so it needs no lock.
        void putBody(Map<String, Object> message) {
            String text = utf8(body);
            if (text != null) {
                message.put("body", text);
            } else {
                message.put("body_base64", Base64.getEncoder().encodeToString(body));
            }
        }

        // The message without its body, read from the exchange.
        Map<String, Object> describe() {
            Map<String, Object> message = new LinkedHashMap<>();
            String id = kind.id(exchange);
            message.put("id", id == null ? exchange.getExchangeId() : id);
            message.put("handle", handle);
            Map<String, String> attributes = new LinkedHashMap<>(CamelRuntime.answerHeaders(exchange.getMessage()));
            attributes.putAll(kind.facts(exchange));
            message.put("attributes", attributes);
            message.put("receive_count", kind.receiveCount(exchange));
            message.put("sent_at", kind.sentAt(exchange));
            return message;
        }
    }
}
