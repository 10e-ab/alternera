package alterneraproxy.pluginhost;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.apache.camel.Exchange;
import org.apache.camel.ExchangePropertyKey;
import org.apache.camel.MessageHistory;

/**
 * What a call's exchange says beside its answer, for either channel: the
 * trace of the route steps it passed through, and whether it failed.
 *
 * <p>The trace is Camel's message history (on for every route, {@link
 * CamelRuntime#start}): each step a {@code route}, its {@code step} id (a
 * step's own {@code id}, else Camel's, such as {@code to3}), its {@code
 * label} (cut to {@value #MAX_LABEL} characters) and the {@code ms} it
 * took, the steps of a {@code direct:} route it called among them. A call
 * that passes more than {@value #MAX_TRACE} steps keeps the last ones, and
 * {@code omitted} says how many went.
 *
 * <p>A route fails on purpose, as a Fail step does, by setting the exchange
 * property {@code AlterneraErrorType} (a slug, such as {@code not_found}),
 * and optionally {@code AlterneraErrorMessage} and {@code
 * AlterneraErrorStatus} (an HTTP status), then stopping or throwing: the
 * error is that type, {@code on_purpose}. Any other exception the route
 * ends with is an error of the exception's class, {@code at} the step that
 * threw (the history's last).
 *
 * <p>For a written route both take its definition's secret values out of
 * the labels and the message ({@link Scrubber}).
 */
final class RouteOutcome {
    static final int MAX_TRACE = 100;
    static final int MAX_LABEL = 120;

    static final String ERROR_TYPE = "AlterneraErrorType";
    static final String ERROR_MESSAGE = "AlterneraErrorMessage";
    static final String ERROR_STATUS = "AlterneraErrorStatus";

    /** The steps, oldest first, and how many older ones were left out. */
    record Trace(List<Map<String, Object>> steps, int omitted) {
        static final Trace NONE = new Trace(List.of(), 0);

        boolean isEmpty() {
            return steps.isEmpty();
        }

        /** As a reply carries it: the steps, with {@code omitted} only when some were. */
        void putInto(Map<String, Object> map) {
            if (steps.isEmpty()) return;
            map.put("trace", steps);
            if (omitted > 0) map.put("trace_omitted", omitted);
        }

        /** The last {@code keep} steps. */
        Trace last(int keep) {
            if (keep >= steps.size()) return this;
            return new Trace(steps.subList(steps.size() - keep, steps.size()), omitted + steps.size() - keep);
        }
    }

    /** A failed call: what the proxy's step error is made of. */
    record Failure(String type, String message, Integer status, boolean onPurpose, String exception, String at) {
        Map<String, Object> toMap() {
            Map<String, Object> map = new LinkedHashMap<>();
            map.put("type", type);
            map.put("message", message);
            if (status != null) map.put("status", status);
            if (onPurpose) map.put("on_purpose", true);
            if (exception != null) map.put("exception", exception);
            if (at != null) map.put("at", at);
            return map;
        }
    }

    private RouteOutcome() {}

    static Trace trace(Exchange exchange, Scrubber scrubber) {
        List<?> history = exchange.getProperty(ExchangePropertyKey.MESSAGE_HISTORY, List.class);
        if (history == null || history.isEmpty()) return Trace.NONE;
        List<Map<String, Object>> steps = new ArrayList<>();
        for (Object entry : history) {
            if (!(entry instanceof MessageHistory step)) continue;
            Map<String, Object> map = new LinkedHashMap<>();
            // A written route's names carry its definition's hash, which
            // says nothing to whoever reads the trace.
            map.put("route", WrittenRoutes.shown(step.getRouteId()));
            if (step.getNode() != null) {
                map.put("step", WrittenRoutes.shown(step.getNode().getId()));
                // Scrubbed before it is cut, so no part of a secret is left.
                map.put("label", cut(scrubber.scrub(WrittenRoutes.shown(step.getNode().getLabel()))));
            }
            map.put("ms", step.getElapsed());
            steps.add(map);
        }
        return new Trace(steps, 0).last(MAX_TRACE);
    }

    /** How the call failed, or null when it answered: its message scrubbed. */
    static Failure failure(Exchange exchange, Trace trace, Scrubber scrubber) {
        Throwable cause = exchange.getException() == null ? null : CamelRuntime.rootCause(exchange.getException());
        Object type = exchange.getProperty(ERROR_TYPE);

        if (type != null) {
            Object message = exchange.getProperty(ERROR_MESSAGE);
            String text = message != null ? message.toString()
                    : cause != null ? String.valueOf(cause.getMessage())
                    : "the route failed";
            return new Failure(type.toString(), scrubber.scrub(text), status(exchange.getProperty(ERROR_STATUS)), true,
                    null, null);
        }
        if (cause == null) return null;
        return new Failure(cause.getClass().getSimpleName(), scrubber.scrub(String.valueOf(cause.getMessage())), null,
                false,
                cause.getClass().getName(), at(exchange, trace));
    }

    // The step that threw, the history's last: "route r, step s (label)".
    private static String at(Exchange exchange, Trace trace) {
        if (!trace.isEmpty()) {
            Map<String, Object> last = trace.steps().get(trace.steps().size() - 1);
            String at = "route " + last.get("route");
            if (last.get("step") != null) at += ", step " + last.get("step") + " (" + last.get("label") + ")";
            return at;
        }
        String route = exchange.getProperty(ExchangePropertyKey.FAILURE_ROUTE_ID, String.class);
        return route == null ? null : "route " + WrittenRoutes.shown(route);
    }

    private static Integer status(Object value) {
        if (value == null) return null;
        try {
            int status = value instanceof Number n ? n.intValue() : Integer.parseInt(value.toString().trim());
            return status >= 100 && status <= 599 ? status : null;
        } catch (NumberFormatException e) {
            System.err.println("plugin host: " + ERROR_STATUS + " " + value + " is not a status");
            return null;
        }
    }

    private static String cut(String label) {
        if (label == null || label.length() <= MAX_LABEL) return label;
        return label.substring(0, MAX_LABEL - 1) + "…";
    }
}
