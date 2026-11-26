package alterneraproxy.pluginhost;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import java.io.IOException;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.FutureTask;
import org.apache.camel.Exchange;
import org.msgpack.jackson.dataformat.MessagePackFactory;

/**
 * Entry point. Starts Camel with the routes it is given, answers the proxy's
 * hello with the catalogue of operations (every route that starts at
 * {@code direct:<name>}), then serves calls until fd 3 reaches end of file.
 *
 * <p>Arguments: {@code --routes <pattern>} (a Camel routes include pattern,
 * such as {@code file:/etc/alternera/routes/*.yaml}; repeatable), {@code
 * --properties <location>} (a Camel properties location), {@code --max-frame
 * <bytes>}, {@code --debug-ops} (adds the {@code debug.*} operations the
 * proxy's tests use to make the host misbehave), {@code --watch} (reload the
 * routes when their files change, {@link RouteWatch}), {@code
 * --written-routes <json>} (take routes the proxy writes, under these rules,
 * {@link WrittenRoutes} and {@link WrittenGuard.Rules}).
 *
 * <p>When the host's entry lists tenant variables, a {@code variables}
 * frame comes before the hello with their values, which become Camel
 * properties before the routes load ({@link DiskVariables}).
 *
 * <p>A {@code define} frame carries a written document, {@code {"definition",
 * "tenant", "text", "values"}}; the host answers with a reply of the same
 * id, {@code {"ok": true, "values": {"routes", "inputs"}}} or an error
 * {@code invalid_definition} (with {@code line} and {@code column} when the
 * text says where) or {@code not_accepted}. A call frame's {@code
 * definition} names the document whose route {@code op} is; a member that
 * does not hold it answers {@code unknown_definition}.
 *
 * <p>A {@code reload} frame reads the route files again ({@link
 * CamelRuntime#reload}); the host answers with a {@code catalogue} frame of
 * the same id, {@code {"ops":[…]}} or {@code {"error":{"type","message"}}}.
 * A watched change sends one of id 0.
 *
 * <p>{@code ALTERNERA_HOST_PROTOCOL} says how calls arrive: unset or {@code
 * frames}, JSON on the channel; {@code msgpack}, MessagePack on the channel
 * (the hello stays JSON); {@code http1}, {@code http2}, {@code https1} or
 * {@code https2}, on a loopback port as well, see {@link HttpChannel}; the
 * hello names the port.
 *
 * <p>The hello and a reload's catalogue name the host's message sources,
 * {@code "sources": [name, …]}: the routes that end at {@code
 * alternera:source:<name>} ({@link Sources}).
 */
public final class PluginHost {
    static final int PROTOCOL = 1;
    static final ObjectMapper JSON = new ObjectMapper();

    public static void main(String[] args) throws Exception {
        // Nothing may print to the real stdout's place in the protocol: it is
        // not the channel (fds 3 and 4 are), but keep it quiet and in one log.
        // The log loses the written definitions' secrets (LogScrub):
        // slf4j-simple writes to System.err at each line.
        PrintStream err = LogScrub.wrap(System.err);
        System.setErr(err);
        System.setOut(err);

        List<String> routes = new ArrayList<>();
        String properties = null;
        int maxFrame = 16 * 1024 * 1024;
        boolean debugOps = false;
        boolean watch = false;
        WrittenGuard.Rules written = null;
        for (int i = 0; i < args.length; i++) {
            switch (args[i]) {
                case "--routes" -> routes.add(args[++i]);
                case "--properties" -> properties = args[++i];
                case "--max-frame" -> maxFrame = Integer.parseInt(args[++i]);
                case "--debug-ops" -> debugOps = true;
                case "--watch" -> watch = true;
                case "--written-routes" -> written = WrittenGuard.Rules.parse(args[++i]);
                default -> throw new IllegalArgumentException("unknown argument " + args[i]);
            }
        }

        Channel channel = new Channel(maxFrame);
        // The proxy's first frame: the variables the routes read, when the
        // entry lists any, else the hello, answered once Camel runs.
        Channel.Frame first = channel.read();
        if (first == null) {
            System.err.println("plugin host: the proxy closed the channel before the hello, exiting");
            System.exit(0);
        }
        Map<String, String> variables = Map.of();
        if (first.type() == Channel.VARIABLES) {
            variables = DiskVariables.parse(first.payload());
            DiskVariables.refuseClashes(variables, properties);
            err.printf("plugin host: variables %s%n", DiskVariables.names(variables));
            first = null;
        }
        long started = System.nanoTime();
        CamelRuntime camel = CamelRuntime.start(routes, properties, written, variables);
        err.printf("plugin host: Camel started in %d ms, %d operation(s)%n",
                (System.nanoTime() - started) / 1_000_000, camel.operations().size());

        PluginHost host = new PluginHost(channel, camel, debugOps);
        String protocol = System.getenv("ALTERNERA_HOST_PROTOCOL");
        if (protocol != null && protocol.startsWith("http")) {
            host.protocol = protocol;
            host.http = HttpChannel.start(camel, host.debug, host.workers, System.getenv("ALTERNERA_HOST_TOKEN"), maxFrame, protocol);
            err.printf("plugin host: HTTP channel on 127.0.0.1:%d%n", host.http.port());
        }
        int pushMax = maxFrame - Channel.HEADER;
        camel.sources().pusher(new Sources.Pusher() {
            @Override
            public void push(byte[] payload) throws IOException {
                channel.write(Channel.MESSAGES, 0, payload);
            }

            @Override
            public int maxBytes() {
                return pushMax;
            }
        });
        if (watch) RouteWatch.start(routes, () -> host.reload(0));
        host.serve(first);
    }

    private final Channel channel;
    private final CamelRuntime camel;
    private final DebugOps debug;
    private final ExecutorService workers = Executors.newVirtualThreadPerTaskExecutor();
    private final Map<Long, Future<?>> running = new ConcurrentHashMap<>();
    private HttpChannel http;
    private String protocol;
    private final ObjectMapper payloads = "msgpack".equals(System.getenv("ALTERNERA_HOST_PROTOCOL"))
            ? new ObjectMapper(new MessagePackFactory())
            : JSON;

    private PluginHost(Channel channel, CamelRuntime camel, boolean debugOps) {
        this.channel = channel;
        this.camel = camel;
        this.debug = debugOps ? new DebugOps(channel) : null;
    }

    /** Answers {@code first}, a frame read before Camel started, when not null, then every frame after. */
    private void serve(Channel.Frame first) {
        try {
            Channel.Frame frame = first != null ? first : channel.read();
            for (; frame != null; frame = channel.read()) {
                switch (frame.type()) {
                    case Channel.HELLO -> channel.write(Channel.HELLO, frame.id(), hello());
                    case Channel.PING -> channel.write(Channel.PONG, frame.id(), new byte[0]);
                    case Channel.CALL -> call(frame.id(), frame.payload());
                    case Channel.CANCEL -> cancel(frame.id());
                    case Channel.DEFINE -> {
                        long id = frame.id();
                        byte[] payload = frame.payload();
                        workers.execute(() -> define(id, payload));
                    }
                    case Channel.CHECK -> {
                        long id = frame.id();
                        byte[] payload = frame.payload();
                        workers.execute(() -> check(id, payload));
                    }
                    case Channel.VOCABULARY -> {
                        long id = frame.id();
                        workers.execute(() -> vocabulary(id));
                    }
                    case Channel.DESCRIBE -> {
                        long id = frame.id();
                        byte[] payload = frame.payload();
                        workers.execute(() -> describe(id, payload));
                    }
                    case Channel.SOURCE -> {
                        long id = frame.id();
                        byte[] payload = frame.payload();
                        workers.execute(() -> source(id, payload));
                    }
                    case Channel.RELOAD -> {
                        long id = frame.id();
                        workers.execute(() -> reload(id));
                    }
                    default -> System.err.println("plugin host: ignoring frame of type " + frame.type());
                }
            }
            System.err.println("plugin host: the proxy closed the channel, exiting");
        } catch (IOException e) {
            System.err.println("plugin host: channel failed, exiting: " + e);
        }
        exit(0);
    }

    /**
     * Stops Camel and exits, but never lets a stuck shutdown keep the process
     * alive. System.exit, not halt: the JVM writes a class-data or AOT cache
     * archive (-XX:+AutoCreateSharedArchive, -XX:AOTCacheOutput) on a normal
     * exit only, and writing one takes seconds, hence the long watchdog.
     */
    private void exit(int status) {
        Thread watchdog = new Thread(() -> {
            try {
                Thread.sleep(30_000);
            } catch (InterruptedException ignored) {
            }
            Runtime.getRuntime().halt(status);
        });
        watchdog.setDaemon(true);
        watchdog.start();
        if (http != null) http.stop();
        workers.shutdownNow();
        camel.stop();
        System.exit(status);
    }

    private byte[] hello() throws IOException {
        ObjectNode reply = JSON.createObjectNode();
        reply.put("v", PROTOCOL);
        reply.put("host", "camel");
        reply.set("ops", JSON.valueToTree(ops()));
        reply.set("sources", JSON.valueToTree(camel.sources().names()));
        if (http != null) {
            Map<String, Object> endpoint = new LinkedHashMap<>();
            endpoint.put("port", http.port());
            endpoint.put("protocols", HttpChannel.protocols(protocol));
            reply.set("http", JSON.valueToTree(endpoint));
        }
        return JSON.writeValueAsBytes(reply);
    }

    private List<Map<String, Object>> ops() {
        List<Map<String, Object>> ops = new ArrayList<>(camel.operations());
        if (debug != null) ops.addAll(DebugOps.catalogue());
        return ops;
    }

    /**
     * Reads the routes again and tells the proxy the operations now served,
     * or why the routes stayed as they were. Off the reader, which keeps
     * answering pings meanwhile. Reloads run one at a time.
     */
    private synchronized void reload(long id) {
        Map<String, Object> catalogue = new LinkedHashMap<>();
        try {
            camel.reload();
            catalogue.put("ops", ops());
            catalogue.put("sources", camel.sources().names());
        } catch (CamelRuntime.ReloadFailed e) {
            System.err.println("plugin host: reload failed: " + e.getMessage());
            catalogue.put("error", Map.of("type", "reload_failed", "message", e.getMessage()));
        } catch (Throwable e) {
            System.err.println("plugin host: reload failed: " + e);
            catalogue.put("error", Map.of("type", "reload_failed", "message", String.valueOf(e.getMessage())));
        }
        try {
            channel.write(Channel.CATALOGUE, id, JSON.writeValueAsBytes(catalogue));
        } catch (IOException e) {
            System.err.println("plugin host: could not write the catalogue after a reload: " + e);
        }
    }

    private void call(long id, byte[] payload) {
        // Registered before it runs, so the reply below always finds it,
        // unless a cancel removed it first.
        FutureTask<Void> task = new FutureTask<>(() -> {
            byte[] reply;
            try {
                JsonNode request = payloads.readTree(payload);
                String op = request.path("op").asText();
                Object input = payloads.treeToValue(request.path("input"), Object.class);
                if (op.startsWith("debug.") && debug != null) {
                    reply = ok(debug.run(op, input), Map.of(), RouteOutcome.Trace.NONE);
                } else {
                    // The input is the body; a Camel step's header and
                    // property rows come beside it.
                    JsonNode definition = request.path("definition");
                    CamelRuntime.Called called = camel.call(op,
                            definition.isTextual() ? definition.asText() : null, input, null,
                            object(request, "headers"), object(request, "properties"));
                    Exchange exchange = called.exchange();
                    Scrubber scrubber = called.scrubber();
                    RouteOutcome.Trace trace = RouteOutcome.trace(exchange, scrubber);
                    RouteOutcome.Failure failure = RouteOutcome.failure(exchange, trace, scrubber);
                    reply = failure != null
                            ? error(failure, trace)
                            : ok(exchange.getMessage().getBody(),
                                    scrubber.scrubHeaders(CamelRuntime.answerHeaders(exchange.getMessage())), trace);
                }
            } catch (CamelRuntime.UnknownOperation e) {
                reply = error("unknown_op", e.getMessage());
            } catch (WrittenRoutes.UnknownDefinition e) {
                reply = error("unknown_definition", e.getMessage());
            } catch (CamelRuntime.NotAccepted e) {
                reply = error("not_accepted", e.getMessage());
            } catch (CamelRuntime.BadInput e) {
                reply = error("invalid_input", e.getMessage());
            } catch (InterruptedException e) {
                return; // cancelled: the proxy has stopped waiting
            } catch (Throwable e) {
                Throwable cause = CamelRuntime.rootCause(e);
                reply = error(cause.getClass().getSimpleName(), LogScrub.scrub(String.valueOf(cause.getMessage())));
            }
            if (running.remove(id) != null) {
                try {
                    channel.write(Channel.REPLY, id, reply);
                } catch (IOException e) {
                    System.err.println("plugin host: could not write reply " + id + ": " + e);
                }
            }
        }, null);
        running.put(id, task);
        workers.execute(task);
    }

    /**
     * Defines a written document ({@link CamelRuntime#define}) and replies
     * with what it holds, or why it was refused.
     */
    @SuppressWarnings("unchecked")
    private void define(long id, byte[] payload) {
        byte[] reply;
        // What a refusal quotes may hold the values: the definition's
        // secrets come out of it, here and in the log line.
        Scrubber scrubber = Scrubber.NONE;
        try {
            JsonNode request = payloads.readTree(payload);
            String hash = request.path("definition").asText("");
            String tenant = request.path("tenant").asText("");
            String text = request.path("text").asText("");
            Map<String, String> values = values(request);
            scrubber = Scrubber.of(values);
            Map<String, Object> defined = camel.define(hash, tenant, text, values);
            reply = ok(defined, Map.of(), RouteOutcome.Trace.NONE);
        } catch (WrittenGuard.Refused e) {
            Map<String, Object> refused = scrubber.scrubValues(e.toMap());
            System.err.println("plugin host: refused a written definition: " + refused.get("message"));
            reply = error(refused);
        } catch (CamelRuntime.NotAccepted e) {
            reply = error("not_accepted", e.getMessage());
        } catch (Throwable e) {
            Throwable cause = CamelRuntime.rootCause(e);
            String message = scrubber.scrub(cause.getClass().getSimpleName() + ": " + cause.getMessage());
            System.err.println("plugin host: a definition failed: " + message);
            reply = error("invalid_definition", message);
        }
        try {
            channel.write(Channel.REPLY, id, reply);
        } catch (IOException e) {
            System.err.println("plugin host: could not write the reply to define " + id + ": " + e);
        }
    }

    // A define or check frame's values: an object of text.
    private static Map<String, String> values(JsonNode request) throws WrittenGuard.Refused {
        Map<String, String> values = new LinkedHashMap<>();
        JsonNode given = request.path("values");
        if (given.isObject()) {
            for (var field : given.properties()) {
                if (!field.getValue().isTextual()) {
                    throw new WrittenGuard.Refused("the value of " + field.getKey() + " is not text");
                }
                values.put(field.getKey(), field.getValue().asText());
            }
        }
        return values;
    }

    /**
     * Checks a written document without defining it ({@link
     * CamelRuntime#check}) and replies with its diagnostics.
     */
    private void check(long id, byte[] payload) {
        byte[] reply;
        Scrubber scrubber = Scrubber.NONE;
        try {
            JsonNode request = payloads.readTree(payload);
            String text = request.path("text").asText("");
            JsonNode entry = request.path("entry");
            Map<String, String> values = values(request);
            scrubber = Scrubber.of(values);
            Map<String, Object> checked = camel.check(text, values, entry.isTextual() ? entry.asText() : null);
            reply = ok(checked, Map.of(), RouteOutcome.Trace.NONE);
        } catch (WrittenGuard.Refused e) {
            reply = error(scrubber.scrubValues(e.toMap()));
        } catch (CamelRuntime.NotAccepted e) {
            reply = error("not_accepted", e.getMessage());
        } catch (Throwable e) {
            Throwable cause = CamelRuntime.rootCause(e);
            String message = scrubber.scrub(cause.getClass().getSimpleName() + ": " + cause.getMessage());
            System.err.println("plugin host: a check failed: " + message);
            reply = error("check_failed", message);
        }
        try {
            channel.write(Channel.REPLY, id, reply);
        } catch (IOException e) {
            System.err.println("plugin host: could not write the reply to check " + id + ": " + e);
        }
    }

    /** Replies with what the editor completes in a written document ({@link CamelRuntime#vocabulary}). */
    private void vocabulary(long id) {
        byte[] reply;
        try {
            reply = ok(camel.vocabulary(), Map.of(), RouteOutcome.Trace.NONE);
        } catch (CamelRuntime.NotAccepted e) {
            reply = error("not_accepted", e.getMessage());
        } catch (Throwable e) {
            Throwable cause = CamelRuntime.rootCause(e);
            String message = cause.getClass().getSimpleName() + ": " + cause.getMessage();
            System.err.println("plugin host: the vocabulary failed: " + message);
            reply = error("vocabulary_failed", message);
        }
        try {
            channel.write(Channel.REPLY, id, reply);
        } catch (IOException e) {
            System.err.println("plugin host: could not write the reply to vocabulary " + id + ": " + e);
        }
    }

    /**
     * Replies with a listed disk data source's tables, columns or
     * procedures ({@link CamelRuntime#describe}), or why not: {@code
     * not_accepted}, {@code unknown_bean}, {@code describe_failed}, {@code
     * describe_timeout}, {@code describe_busy}, {@code describe_unavailable}
     * or {@code invalid_describe}; a {@link WrittenDatabases.Failed} says
     * whether to ask again later ({@code retry}).
     */
    private void describe(long id, byte[] payload) {
        byte[] reply;
        try {
            JsonNode request = payloads.readTree(payload);
            String bean = request.path("bean").asText(null);
            JsonNode table = request.path("table");
            JsonNode procedure = request.path("procedure");
            JsonNode object = table.isObject() ? table : procedure;
            String kind = table.isObject() ? "table" : procedure.isObject() ? "procedure" : "names";
            String schema = object.isObject() && object.path("schema").isTextual() ? object.path("schema").asText() : null;
            String name = object.isObject() && object.path("name").isTextual() ? object.path("name").asText() : null;
            if (!kind.equals("names") && name == null) {
                reply = error("invalid_describe", "a " + kind + " to describe has a name");
            } else {
                reply = ok(camel.describe(bean, kind, schema, name), Map.of(), RouteOutcome.Trace.NONE);
            }
        } catch (CamelRuntime.NotAccepted e) {
            reply = error("not_accepted", e.getMessage());
        } catch (WrittenDatabases.Failed e) {
            // `retry`: the editor may ask again later (a timeout, a busy or
            // unreachable database), unlike an unlisted bean.
            reply = error(Map.of("type", e.type, "message", e.getMessage(), "retry", e.retry));
        } catch (Throwable e) {
            Throwable cause = CamelRuntime.rootCause(e);
            String message = LogScrub.scrub(cause.getClass().getSimpleName() + ": " + cause.getMessage());
            System.err.println("plugin host: a describe failed: " + message);
            reply = error("describe_failed", message);
        }
        try {
            channel.write(Channel.REPLY, id, reply);
        } catch (IOException e) {
            System.err.println("plugin host: could not write the reply to describe " + id + ": " + e);
        }
    }

    /**
     * A source call on the frame channel ({@link Channel#SOURCE}): {@code
     * {"source", "verb", …}}, the verb's keys as over HTTP ({@link
     * HttpChannel}), {@code open} with {@code "sink"} and {@code "hold_ms"}
     * opening it to push ({@link Sources}). The reply's values are the
     * answer: the session for an open, the results for a settle or an
     * extend, nothing for a close.
     */
    @SuppressWarnings("unchecked")
    private void source(long id, byte[] payload) {
        byte[] reply;
        try {
            Map<String, Object> request = payloads.readValue(payload, Map.class);
            String name = HttpChannel.text(request, "source");
            String verb = HttpChannel.text(request, "verb");
            Sources sources = camel.sources();
            Map<String, Object> answer = switch (verb) {
                case "open" -> {
                    String owner = request.get("owner") instanceof String text && !text.isEmpty() ? text : null;
                    Sources.Push push = request.get("sink") instanceof String sink && !sink.isEmpty()
                            ? new Sources.Push(sink, Math.max(1, HttpChannel.number(request, "hold_ms", 60_000)))
                            : null;
                    yield camel.openSource(name, (int) HttpChannel.number(request, "prefetch", 1), owner, push);
                }
                case "settle" -> Map.of("results",
                        sources.settle(name, HttpChannel.verdicts(request, "verdicts", "delay_ms")));
                case "extend" -> {
                    sources.touch(name, HttpChannel.text(request, "session"));
                    yield Map.of("results", sources.extend(name, HttpChannel.verdicts(request, "holds", "hold_ms")));
                }
                case "close" -> {
                    camel.closeSource(name, HttpChannel.text(request, "session"));
                    yield Map.of();
                }
                default -> throw new CamelRuntime.BadInput(
                        "a source's verbs on the frame channel are open, settle, extend and close, not " + verb);
            };
            reply = payloads.writeValueAsBytes(Map.of("ok", true, "values", answer));
        } catch (Sources.UnknownSource e) {
            reply = error("unknown_source", e.getMessage());
        } catch (Sources.UnknownSession e) {
            reply = error("unknown_session", e.getMessage());
        } catch (Sources.Refused e) {
            reply = error(e.type, e.getMessage());
        } catch (CamelRuntime.BadInput e) {
            reply = error("invalid_input", e.getMessage());
        } catch (Throwable e) {
            Throwable cause = CamelRuntime.rootCause(e);
            String message = LogScrub.scrub(cause.getClass().getSimpleName() + ": " + cause.getMessage());
            System.err.println("plugin host: a source call failed: " + message);
            reply = error("source_failed", message);
        }
        try {
            channel.write(Channel.REPLY, id, reply);
        } catch (IOException e) {
            System.err.println("plugin host: could not write the reply to source call " + id + ": " + e);
        }
    }

    /** A call frame's {@code headers} or {@code properties}: an object, or none. */
    @SuppressWarnings("unchecked")
    private Map<String, Object> object(JsonNode request, String key) throws Exception {
        JsonNode node = request.path(key);
        if (node.isMissingNode() || node.isNull()) return Map.of();
        if (!node.isObject()) throw new CamelRuntime.BadInput(key + " is not an object");
        return payloads.treeToValue(node, Map.class);
    }

    private void cancel(long id) {
        Future<?> future = running.remove(id);
        if (future != null) future.cancel(true);
    }

    private byte[] ok(Object body, Map<String, String> headers, RouteOutcome.Trace trace) throws IOException {
        Map<String, Object> reply = new LinkedHashMap<>();
        reply.put("ok", true);
        // A HashMap, not Map.of: a route that found nothing answers null.
        Map<String, Object> values = new HashMap<>();
        values.put("body", body);
        // The answer's headers, which a Camel step offers as its keyed
        // headers output.
        if (!headers.isEmpty()) values.put("headers", headers);
        // The route's steps: no output, the step's summary.
        trace.putInto(values);
        reply.put("values", values);
        return payloads.writeValueAsBytes(reply);
    }

    private byte[] error(String type, String message) {
        return error(Map.of("type", type, "message", message));
    }

    /** A route's failure, with the steps that led to it. */
    private byte[] error(RouteOutcome.Failure failure, RouteOutcome.Trace trace) {
        Map<String, Object> error = failure.toMap();
        trace.putInto(error);
        return error(error);
    }

    private byte[] error(Map<String, Object> error) {
        Map<String, Object> reply = new LinkedHashMap<>();
        reply.put("ok", false);
        reply.put("error", error);
        try {
            return payloads.writeValueAsBytes(reply);
        } catch (IOException e) {
            return "{\"ok\":false,\"error\":{\"type\":\"encode_failed\",\"message\":\"\"}}"
                    .getBytes(StandardCharsets.UTF_8);
        }
    }
}
