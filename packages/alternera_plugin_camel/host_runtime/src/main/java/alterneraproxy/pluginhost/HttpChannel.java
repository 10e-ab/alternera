package alterneraproxy.pluginhost;

import com.fasterxml.jackson.core.json.JsonWriteFeature;
import com.fasterxml.jackson.databind.ObjectWriter;
import io.vertx.core.Context;
import io.vertx.core.Vertx;
import io.vertx.core.VertxOptions;
import io.vertx.core.buffer.Buffer;
import io.vertx.core.http.HttpMethod;
import io.vertx.core.http.Http2Settings;
import io.vertx.core.http.HttpServer;
import io.vertx.core.http.HttpServerOptions;
import io.vertx.core.http.HttpServerRequest;
import io.vertx.core.http.HttpServerResponse;
import io.vertx.core.http.HttpVersion;
import io.vertx.core.net.PemKeyCertOptions;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import org.apache.camel.Exchange;

/**
 * The call channel over HTTP: {@code POST /ops/<name>} on a loopback port
 * the host picks, HTTP/1.1 and h2c (prior knowledge) on the same port. The
 * frame channel on fds 3 and 4 stays the lifecycle: the hello announces this
 * port, and end of file there still ends the process.
 *
 * <p>A request carries {@code Alternera-Host-Token: <token>}, the token the
 * proxy handed this process in {@code ALTERNERA_HOST_TOKEN}; anything else on the
 * machine that finds the port gets a 401. A JSON body (or none) is the
 * operation's input, parsed as it is on the frame channel; any other body
 * reaches the route as bytes, with its {@code Content-Type} header. A call
 * whose body is not its inputs (a step with a source) carries them in
 * {@code Alternera-Inputs}, a JSON object whose names become headers of
 * the exchange, and the body is the route's body (parsed when it is JSON).
 * A Camel step's header and property rows come in {@code
 * Alternera-Headers} and {@code Alternera-Properties}, JSON objects,
 * with or without a source; a name of Camel's own is refused in either
 * ({@link CamelRuntime#call}). A call of a written route names its
 * document's hash in {@code Alternera-Definition} ({@link WrittenRoutes}); a
 * hash this member does not hold is a 404 {@code unknown_definition}. The
 * answer's status says the outcome: 200 (or 204 for no body) with the
 * route's body and content type, else a JSON {@code {"error":{"type",
 * "message"}}}.
 *
 * <p>A source trigger's calls to its source are {@code POST
 * /sources/<name>/open|receive|settle|extend|close}, JSON both ways
 * ({@link #source}, {@link Sources}).
 */
final class HttpChannel {
    /** What each {@code ALTERNERA_HOST_PROTOCOL} that serves HTTP accepts. */
    static List<String> protocols(String protocol) {
        return switch (protocol) {
            case "http1", "https1" -> List.of("h1");
            case "http2" -> List.of("h1", "h2c");
            case "https2" -> List.of("h2");
            default -> throw new IllegalArgumentException("not an HTTP protocol: " + protocol);
        };
    }

    private static final int MAX_HEAD_BYTES = 64 * 1024;
    /** The most bytes of answer headers sent, as JSON: under the proxy's default field line. */
    static final int MAX_ANSWER_HEADERS = 8_000;
    private static final ObjectWriter ASCII_JSON =
            PluginHost.JSON.writer().with(JsonWriteFeature.ESCAPE_NON_ASCII);

    private final Vertx vertx;
    private final HttpServer server;
    private final CamelRuntime camel;
    private final DebugOps debug;
    private final ExecutorService workers;
    private final byte[] token;
    private final int maxBody;

    private HttpChannel(Vertx vertx, HttpServer server, CamelRuntime camel, DebugOps debug,
            ExecutorService workers, String token, int maxBody) {
        this.vertx = vertx;
        this.server = server;
        this.camel = camel;
        this.debug = debug;
        this.workers = workers;
        this.token = token.getBytes(StandardCharsets.UTF_8);
        this.maxBody = maxBody;
    }

    static HttpChannel start(CamelRuntime camel, DebugOps debug, ExecutorService workers, String token,
            int maxBody, String protocol) throws Exception {
        if (token == null || token.isEmpty()) throw new IllegalStateException("ALTERNERA_HOST_TOKEN is not set");
        // One event loop: it only parses and writes; the calls run on
        // virtual threads.
        Vertx vertx = Vertx.vertx(new VertxOptions().setEventLoopPoolSize(1));
        HttpServerOptions options = new HttpServerOptions()
                .setHost("127.0.0.1")
                .setPort(0)
                // Alternera-Inputs may fill the field the proxy allows.
                .setMaxHeaderSize(MAX_HEAD_BYTES)
                .setInitialSettings(new Http2Settings().setMaxHeaderListSize(MAX_HEAD_BYTES))
                .setHttp2ClearTextEnabled(protocol.equals("http2"));
        if (protocol.startsWith("https")) {
            // The proxy minted this certificate for this start, and pins it.
            options.setSsl(true)
                    .setKeyCertOptions(new PemKeyCertOptions()
                            .setCertValue(Buffer.buffer(System.getenv("ALTERNERA_HOST_CERT")))
                            .setKeyValue(Buffer.buffer(System.getenv("ALTERNERA_HOST_KEY"))))
                    .setUseAlpn(true)
                    .setAlpnVersions(List.of(protocol.equals("https2") ? HttpVersion.HTTP_2 : HttpVersion.HTTP_1_1));
        }
        HttpServer server = vertx.createHttpServer(options);
        HttpChannel channel = new HttpChannel(vertx, server, camel, debug, workers, token, maxBody);
        server.requestHandler(channel::handle);
        server.listen().toCompletionStage().toCompletableFuture().get(30, TimeUnit.SECONDS);
        return channel;
    }

    int port() {
        return server.actualPort();
    }

    void stop() {
        try {
            vertx.close().toCompletionStage().toCompletableFuture().get(5, TimeUnit.SECONDS);
        } catch (Throwable e) {
            System.err.println("plugin host: the HTTP channel did not stop cleanly: " + e);
        }
    }

    private void handle(HttpServerRequest request) {
        HttpServerResponse response = request.response();
        String path = request.path();

        if (!authorized(request.getHeader("Alternera-Host-Token"))) {
            error(response, 401, "unauthorized", "missing or wrong token");
            return;
        }
        boolean source = path.startsWith("/sources/");
        if (!path.startsWith("/ops/") && !source) {
            error(response, 404, "not_found", "calls are POST /ops/<operation> or POST /sources/<name>/<verb>");
            return;
        }
        if (request.method() != HttpMethod.POST) {
            error(response, 405, "method_not_allowed", "calls are POST /ops/<operation> or POST /sources/<name>/<verb>");
            return;
        }

        String op = path.substring("/ops/".length());
        String contentType = request.getHeader("Content-Type");
        String inputs = request.getHeader("Alternera-Inputs");
        String headers = request.getHeader("Alternera-Headers");
        String properties = request.getHeader("Alternera-Properties");
        String definition = request.getHeader("Alternera-Definition");
        long deadlineMs = parseLong(request.getHeader("Alternera-Deadline-Ms"), 30_000);
        Context context = Vertx.currentContext();
        Buffer body = Buffer.buffer();
        AtomicBoolean refused = new AtomicBoolean(false);

        request.handler(chunk -> {
            if (refused.get()) return;
            if (body.length() + chunk.length() > maxBody) {
                refused.set(true);
                error(response, 413, "too_large", "the body is over " + maxBody + " bytes");
            } else {
                body.appendBuffer(chunk);
            }
        });
        request.endHandler(ignored -> {
            if (refused.get()) return;
            if (source) {
                run(context, response, () -> source(path.substring("/sources/".length()), body.getBytes(), deadlineMs), deadlineMs);
            } else {
                Call call = new Call(op, definition, contentType, inputs, headers, properties, body.getBytes());
                run(context, response, () -> call(call), deadlineMs);
            }
        });
    }

    /**
     * What a request asks for: the operation, its body and content type, and
     * the inputs, headers and properties headers.
     */
    private record Call(String op, String definition, String contentType, String inputs, String headers, String properties,
            byte[] body) {}

    /** A call's work: its answer, or an exception {@link #run} maps to one. */
    private interface Work {
        Answer answer() throws Exception;
    }

    private void run(Context context, HttpServerResponse response, Work work, long deadlineMs) {
        FutureTask<Void> task = new FutureTask<>(() -> {
            Answer answer;
            try {
                answer = work.answer();
            } catch (Sources.UnknownSource e) {
                answer = Answer.error(404, "unknown_source", e.getMessage());
            } catch (Sources.UnknownSession e) {
                answer = Answer.error(409, "unknown_session", e.getMessage());
            } catch (Sources.Refused e) {
                answer = Answer.error(409, e.type, e.getMessage());
            } catch (CamelRuntime.UnknownOperation e) {
                answer = Answer.error(404, "unknown_op", e.getMessage());
            } catch (WrittenRoutes.UnknownDefinition e) {
                // The proxy defines it over the frame channel and calls again.
                answer = Answer.error(404, "unknown_definition", e.getMessage());
            } catch (CamelRuntime.NotAccepted e) {
                answer = Answer.error(409, "not_accepted", e.getMessage());
            } catch (CamelRuntime.BadInput e) {
                answer = Answer.error(400, "invalid_input", e.getMessage());
            } catch (InterruptedException e) {
                return; // cancelled: the proxy has stopped waiting
            } catch (Throwable e) {
                Throwable cause = CamelRuntime.rootCause(e);
                // The definition is not known here: every one held is scrubbed.
                answer = Answer.error(500, cause.getClass().getSimpleName(),
                        LogScrub.scrub(String.valueOf(cause.getMessage())));
            }
            Answer done = answer;
            context.runOnContext(ignored -> write(response, done));
        }, null);

        // The proxy gave up (a closed HTTP/1.1 connection, an h2 RST_STREAM):
        // stop the call. Past its deadline: stop it and say so.
        response.closeHandler(ignored -> task.cancel(true));
        long timer = vertx.setTimer(Math.max(deadlineMs, 1), ignored -> {
            if (task.cancel(true)) write(response, Answer.error(504, "timeout", "no answer in " + deadlineMs + " ms"));
        });
        response.endHandler(ignored -> vertx.cancelTimer(timer));
        workers.execute(task);
    }

    private Answer call(Call call) throws Exception {
        String op = call.op();
        String contentType = call.contentType();
        byte[] body = call.body();
        boolean json = contentType == null || contentType.toLowerCase().contains("json");
        Map<String, Object> headers = new LinkedHashMap<>(object("Alternera-Inputs", call.inputs()));
        headers.putAll(object("Alternera-Headers", call.headers()));
        Map<String, Object> properties = object("Alternera-Properties", call.properties());
        Object input;
        if (!json) {
            input = body;
        } else if (body.length == 0) {
            input = call.inputs() == null ? Map.of() : null;
        } else {
            try {
                input = PluginHost.JSON.readValue(body, Object.class);
            } catch (Exception e) {
                throw new CamelRuntime.BadInput("the body is not JSON: " + e.getMessage());
            }
        }

        if (op.equals("debug.body") && debug != null) {
            // The body back as it came, with its content type.
            return new Answer(200, contentType, body, Map.of());
        }
        if (op.startsWith("debug.") && debug != null) {
            return Answer.of(debug.run(op, call.inputs() == null ? input : headers), null);
        }

        // A parsed JSON input carries no content type: a route answering
        // text would otherwise be labelled with its input's application/json.
        CamelRuntime.Called called =
                camel.call(op, call.definition(), input, json ? null : contentType, headers, properties);
        Exchange exchange = called.exchange();
        Scrubber scrubber = called.scrubber();
        RouteOutcome.Trace trace = RouteOutcome.trace(exchange, scrubber);
        RouteOutcome.Failure failure = RouteOutcome.failure(exchange, trace, scrubber);
        if (failure != null) {
            Map<String, Object> error = failure.toMap();
            trace.putInto(error);
            return Answer.error(500, error);
        }
        return Answer.of(exchange.getMessage().getBody(), exchange.getMessage().getHeader(Exchange.CONTENT_TYPE, String.class))
                .with(scrubber.scrubHeaders(CamelRuntime.answerHeaders(exchange.getMessage())))
                .traced(trace);
    }

    // What a receive's wait leaves of the call's deadline, for the answer.
    private static final long RECEIVE_MARGIN_MS = 1_000;

    /**
     * A source call, {@code <name>/<verb>} with a JSON body:
     *
     * <ul>
     * <li>{@code open} {@code {"prefetch", "owner"}} → {@code {"session",
     *     "route", "component", "prefetch"}}, or 409 {@code source_busy}
     *     while another owner's session is in use;
     * <li>{@code receive} {@code {"session", "max", "wait_ms", "hold_ms"}}
     *     → {@code {"messages": [{"id", "handle", "body" (UTF-8 text) or
     *     "body_base64",
     *     "attributes", "receive_count", "sent_at"}], "parked",
     *     "parked_bytes"}}, waiting no longer than the call's deadline
     *     allows;
     * <li>{@code settle} {@code {"verdicts": [{"handle", "verdict":
     *     "ack"|"reject"|"retry", "delay_ms"}]}} and {@code extend} {@code
     *     {"holds": [{"handle", "hold_ms"}]}} → {@code {"results":
     *     [{"handle", "ok": true} | {"handle", "error": {"type",
     *     "message"}}]}}, in the order asked;
     * <li>{@code close} {@code {"session"}} → 204.
     * </ul>
     */
    private Answer source(String rest, byte[] body, long deadlineMs) throws Exception {
        int slash = rest.lastIndexOf('/');
        if (slash <= 0) throw new CamelRuntime.BadInput("a source call is POST /sources/<name>/<verb>");
        String name = java.net.URLDecoder.decode(rest.substring(0, slash), StandardCharsets.UTF_8);
        String verb = rest.substring(slash + 1);
        Map<String, Object> request = sourceRequest(body);
        Sources sources = camel.sources();
        return switch (verb) {
            case "open" -> Answer.of(camel.openSource(name, (int) number(request, "prefetch", 1),
                    request.get("owner") instanceof String owner && !owner.isEmpty() ? owner : null), null);
            case "receive" -> {
                long wait = Math.max(0, Math.min(number(request, "wait_ms", 0), deadlineMs - RECEIVE_MARGIN_MS));
                yield Answer.of(sources.receive(name, text(request, "session"),
                        (int) Math.max(1, number(request, "max", 1)), wait, number(request, "hold_ms", 30_000)), null);
            }
            case "settle" -> Answer.of(Map.of("results", sources.settle(name, verdicts(request, "verdicts", "delay_ms"))), null);
            case "extend" -> Answer.of(Map.of("results", sources.extend(name, verdicts(request, "holds", "hold_ms"))), null);
            case "close" -> {
                camel.closeSource(name, text(request, "session"));
                yield new Answer(204, null, null, Map.of());
            }
            default -> throw new CamelRuntime.BadInput("a source's verbs are open, receive, settle, extend and close, not " + verb);
        };
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> sourceRequest(byte[] body) throws CamelRuntime.BadInput {
        if (body.length == 0) return Map.of();
        try {
            Object value = PluginHost.JSON.readValue(body, Object.class);
            if (value instanceof Map<?, ?> map) return (Map<String, Object>) map;
        } catch (Exception e) {
            throw new CamelRuntime.BadInput("the body is not JSON: " + e.getMessage());
        }
        throw new CamelRuntime.BadInput("the body is not a JSON object");
    }

    private static long number(Map<String, Object> request, String key, long fallback) throws CamelRuntime.BadInput {
        Object value = request.get(key);
        if (value == null) return fallback;
        if (value instanceof Number number) return number.longValue();
        throw new CamelRuntime.BadInput(key + " is not a number");
    }

    private static String text(Map<String, Object> request, String key) throws CamelRuntime.BadInput {
        Object value = request.get(key);
        if (value instanceof String text && !text.isEmpty()) return text;
        throw new CamelRuntime.BadInput(key + " is required");
    }

    // A settle's verdicts or an extend's holds: `ms` is the delay or the hold.
    private static List<Sources.Verdict> verdicts(Map<String, Object> request, String key, String ms)
            throws CamelRuntime.BadInput {
        if (!(request.get(key) instanceof List<?> entries)) throw new CamelRuntime.BadInput(key + " is a list");
        List<Sources.Verdict> verdicts = new java.util.ArrayList<>();
        for (Object entry : entries) {
            if (!(entry instanceof Map<?, ?> map) || !(map.get("handle") instanceof String handle)) {
                throw new CamelRuntime.BadInput("each of " + key + " has a handle");
            }
            Object verdict = map.get("verdict");
            String kind = key.equals("holds") ? "extend" : verdict instanceof String text ? text : "";
            if (!key.equals("holds") && !List.of("ack", "reject", "retry").contains(kind)) {
                throw new CamelRuntime.BadInput("a verdict is ack, reject or retry, not " + verdict);
            }
            Object value = map.get(ms);
            long millis = value instanceof Number number ? number.longValue() : 0;
            verdicts.add(new Sources.Verdict(handle, kind, millis));
        }
        return verdicts;
    }

    /** One of the call's JSON-object headers, or none. */
    @SuppressWarnings("unchecked")
    private static Map<String, Object> object(String name, String header) throws CamelRuntime.BadInput {
        if (header == null) return Map.of();
        Object value;
        try {
            value = PluginHost.JSON.readValue(header, Object.class);
        } catch (Exception e) {
            throw new CamelRuntime.BadInput(name + " is not JSON: " + e.getMessage());
        }
        if (value instanceof Map<?, ?> map) return (Map<String, Object>) map;
        throw new CamelRuntime.BadInput(name + " is not a JSON object");
    }

    private boolean authorized(String header) {
        return header != null && MessageDigest.isEqual(token, header.getBytes(StandardCharsets.UTF_8));
    }

    private static void write(HttpServerResponse response, Answer answer) {
        if (response.ended() || response.closed()) return;
        response.setStatusCode(answer.status);
        if (answer.contentType != null) response.putHeader("Content-Type", answer.contentType);
        answerHeaders(response, answer.headers);
        trace(response, answer.trace);
        if (answer.body == null) {
            response.end();
        } else {
            response.end(Buffer.buffer(answer.body));
        }
    }

    /**
     * The route's answer headers as one JSON object in {@code
     * Alternera-Answer-Headers}, every character past ASCII escaped so the
     * field stays valid. A field line the proxy reads is bounded (8192 bytes
     * by default), so an object past {@link #MAX_ANSWER_HEADERS} bytes is
     * left out, logged, and its size named in {@code
     * Alternera-Answer-Headers-Omitted}: the call still answers.
     */
    private static void answerHeaders(HttpServerResponse response, Map<String, String> headers) {
        if (headers.isEmpty()) return;
        String json;
        try {
            json = ASCII_JSON.writeValueAsString(headers);
        } catch (Exception e) {
            System.err.println("plugin host: the answer's headers are not JSON: " + e);
            return;
        }
        if (json.length() <= MAX_ANSWER_HEADERS) {
            response.putHeader("Alternera-Answer-Headers", json);
        } else {
            System.err.println("plugin host: left out the answer's headers, " + json.length()
                    + " bytes as JSON, past " + MAX_ANSWER_HEADERS);
            response.putHeader("Alternera-Answer-Headers-Omitted", Integer.toString(json.length()));
        }
    }

    /**
     * An answered call's trace ({@link RouteOutcome}) as one JSON object in
     * {@code Alternera-Trace}, {@code {"trace": [...], "trace_omitted": n}},
     * ASCII as the answer's headers are. Past {@link #MAX_ANSWER_HEADERS}
     * bytes long labels are cut one at a time, the shortest first ({@link
     * RouteOutcome.Trace#cutShortestLong}), as the trace's own budget cuts
     * them, then the oldest steps go, counted in {@code trace_omitted}; a
     * failed call carries its trace in the error body instead.
     */
    private static void trace(HttpServerResponse response, RouteOutcome.Trace trace) {
        RouteOutcome.Trace kept = trace;
        while (!kept.isEmpty()) {
            Map<String, Object> object = new LinkedHashMap<>();
            kept.putInto(object);
            String json;
            try {
                json = ASCII_JSON.writeValueAsString(object);
            } catch (Exception e) {
                System.err.println("plugin host: the trace is not JSON: " + e);
                return;
            }
            if (json.length() <= MAX_ANSWER_HEADERS) {
                response.putHeader("Alternera-Trace", json);
                return;
            }
            RouteOutcome.Trace cut = kept.cutShortestLong();
            kept = cut != null ? cut : kept.last(kept.steps().size() / 2);
        }
    }

    private static void error(HttpServerResponse response, int status, String type, String message) {
        write(response, Answer.error(status, type, message));
    }

    private static long parseLong(String text, long fallback) {
        try {
            return text == null ? fallback : Long.parseLong(text.trim());
        } catch (NumberFormatException e) {
            return fallback;
        }
    }

    /** A status, a content type, the body's bytes and the route's answer headers. */
    private record Answer(int status, String contentType, byte[] body, Map<String, String> headers,
            RouteOutcome.Trace trace) {
        Answer(int status, String contentType, byte[] body, Map<String, String> headers) {
            this(status, contentType, body, headers, RouteOutcome.Trace.NONE);
        }

        static Answer of(Object body, String contentType) throws Exception {
            if (body == null) return new Answer(204, null, null, Map.of());
            if (body instanceof byte[] bytes) return new Answer(200, or(contentType, "application/octet-stream"), bytes, Map.of());
            if (body instanceof InputStream stream) {
                try (stream) {
                    return new Answer(200, or(contentType, "application/octet-stream"), stream.readAllBytes(), Map.of());
                }
            }
            if (body instanceof String text) {
                return new Answer(200, or(contentType, "text/plain; charset=utf-8"), text.getBytes(StandardCharsets.UTF_8), Map.of());
            }
            return new Answer(200, or(contentType, "application/json"), PluginHost.JSON.writeValueAsBytes(body), Map.of());
        }

        Answer with(Map<String, String> answerHeaders) {
            return new Answer(status, contentType, body, answerHeaders, trace);
        }

        Answer traced(RouteOutcome.Trace routeTrace) {
            return new Answer(status, contentType, body, headers, routeTrace);
        }

        static Answer error(int status, String type, String message) {
            Map<String, Object> error = new LinkedHashMap<>();
            error.put("type", type);
            error.put("message", message);
            return error(status, error);
        }

        /** A JSON {@code {"error": …}} answer, the error's trace in it. */
        static Answer error(int status, Map<String, Object> error) {
            try {
                return new Answer(status, "application/json", PluginHost.JSON.writeValueAsBytes(Map.of("error", error)), Map.of());
            } catch (Exception e) {
                return new Answer(status, null, null, Map.of());
            }
        }

        private static String or(String value, String fallback) {
            return value == null || value.isEmpty() ? fallback : value;
        }
    }
}
