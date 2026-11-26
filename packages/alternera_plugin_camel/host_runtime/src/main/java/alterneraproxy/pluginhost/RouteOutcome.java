package alterneraproxy.pluginhost;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.apache.camel.Exchange;
import org.apache.camel.ExchangePropertyKey;
import org.apache.camel.MessageHistory;
import org.apache.camel.model.ProcessDefinition;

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
 * {@code omitted} says how many went. Labels are kept whole to that cut so
 * that a long one, such as a SQL query, can be read in full. Every
 * execution stores its trace, so while the labels come to more than
 * {@value #MAX_LABEL_TOTAL} characters the shortest label still longer than
 * {@value #SHORT_LABEL} is cut to that ({@link Trace#cutShortestLong}): the
 * longest, the one a person opens the trace to read, stays whole longest,
 * and no trace holds more label text than {@value #MAX_TRACE} labels of
 * {@value #SHORT_LABEL} did before labels were kept whole.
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
    static final int MAX_LABEL = 4_000;
    static final int MAX_LABEL_TOTAL = 8_000;
    static final int SHORT_LABEL = 120;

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

        /**
         * The same steps with the shortest label longer than {@value
         * #SHORT_LABEL} characters cut to that, or null when none is longer.
         */
        Trace cutShortestLong() {
            int at = -1;
            int shortest = Integer.MAX_VALUE;
            for (int i = 0; i < steps.size(); i++) {
                if (steps.get(i).get("label") instanceof String label
                        && label.length() > SHORT_LABEL && label.length() < shortest) {
                    at = i;
                    shortest = label.length();
                }
            }
            if (at < 0) return null;
            List<Map<String, Object>> cut = new ArrayList<>(steps);
            Map<String, Object> step = new LinkedHashMap<>(steps.get(at));
            step.put("label", cut((String) step.get("label"), SHORT_LABEL));
            cut.set(at, step);
            return new Trace(cut, omitted);
        }

        int labelChars() {
            int chars = 0;
            for (Map<String, Object> step : steps) {
                if (step.get("label") instanceof String label) chars += label.length();
            }
            return chars;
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
                String id = step.getNode().getId();
                String label = step.getNode().getLabel();
                // A toD's check is shown as its toD's: the author wrote no
                // step of that id, and its label would be "Processor@…".
                if (step.getNode() instanceof ProcessDefinition process
                        && process.getProcessor() instanceof DynamicUriCheck check) {
                    if (check.stepId() != null) id = check.stepId();
                    label = check.label();
                }
                map.put("step", WrittenRoutes.shown(id));
                // Scrubbed before it is cut, so no part of a secret is left.
                map.put("label", cut(scrubber.scrub(WrittenRoutes.shown(label)), MAX_LABEL));
            }
            map.put("ms", step.getElapsed());
            steps.add(map);
        }
        Trace trace = new Trace(steps, 0).last(MAX_TRACE);
        while (trace.labelChars() > MAX_LABEL_TOTAL) {
            Trace cut = trace.cutShortestLong();
            if (cut == null) break;
            trace = cut;
        }
        return trace;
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
            if (last.get("step") != null) {
                // The error's one line: the label as short as a shortened trace's.
                Object label = last.get("label") instanceof String text ? cut(text, SHORT_LABEL) : last.get("label");
                at += ", step " + last.get("step") + " (" + label + ")";
            }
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

    /**
     * {@code label} in at most {@code max} UTF-16 units, its end an
     * ellipsis; a cut never splits a surrogate pair, whose lone half the
     * proxy's JSON decoder would refuse along with the whole trace.
     */
    static String cut(String label, int max) {
        if (label == null || label.length() <= max) return label;
        int end = max - 1;
        if (Character.isHighSurrogate(label.charAt(end - 1))) end--;
        return label.substring(0, end) + "…";
    }
}
