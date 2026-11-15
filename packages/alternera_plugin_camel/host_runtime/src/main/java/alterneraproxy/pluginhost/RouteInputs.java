package alterneraproxy.pluginhost;

import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.apache.camel.model.ChoiceDefinition;
import org.apache.camel.model.ExpressionNode;
import org.apache.camel.model.LogDefinition;
import org.apache.camel.model.ProcessorDefinition;
import org.apache.camel.model.RemoveHeaderDefinition;
import org.apache.camel.model.RouteDefinition;
import org.apache.camel.model.SendDefinition;
import org.apache.camel.model.SetHeaderDefinition;
import org.apache.camel.model.SetPropertyDefinition;
import org.apache.camel.model.ToDynamicDefinition;
import org.apache.camel.model.WhenDefinition;
import org.apache.camel.model.language.ExpressionDefinition;

/**
 * The inputs a route reads, as the catalogue lists them: each a {@code
 * name} and where the step puts it, {@code as} {@code field} (a field of the
 * body object), {@code header} or {@code property}. They are read from the
 * route's model, not declared, so the list is what its expressions show:
 *
 * <ul>
 *   <li>in the simple language, wherever it appears (an expression, an
 *       endpoint URI, a log message): {@code ${body[name]}}, {@code
 *       ${body.name}}, {@code ${header.name}}, {@code ${headers[name]}},
 *       {@code ${exchangeProperty.name}};
 *   <li>the {@code header} and {@code exchangeProperty} languages, whose
 *       expression is the name, and a {@code jsonpath} that starts at a
 *       field ({@code $.name});
 *   <li>a camel-sql named parameter in an endpoint URI, {@code :#name},
 *       which camel-sql reads from the body object;
 *   <li>those of the routes it calls with {@code to: direct:<route>}.
 * </ul>
 *
 * <p>A header or property the route sets before it reads it is not an input.
 * A name the step could not send (not a letter or _ first, then letters,
 * digits and _, at most 64, or one of Camel's or the host's own, {@link
 * CamelRuntime#controlName}) is left
 * out. What a bean, a processor or a query file reads is not seen.
 */
final class RouteInputs {
    private static final Pattern TOKEN = Pattern.compile("\\$\\{([^{}]*)\\}");
    private static final String NAME = "([A-Za-z_][A-Za-z0-9_]*)(?![\\w(-])";
    private static final Pattern HEADER =
            Pattern.compile("(?<![\\w.])(?:in\\.)?headers?(?:\\.|:|\\[\\s*['\"]?)" + NAME);
    private static final Pattern PROPERTY =
            Pattern.compile("(?<![\\w.])exchangeProperty(?:\\.|:|\\[\\s*['\"]?)" + NAME);
    private static final Pattern BODY =
            Pattern.compile("(?<![\\w.])(?:in\\.)?body(?:\\??\\.|\\[\\s*['\"]?)" + NAME);
    private static final Pattern SQL_PARAMETER = Pattern.compile(":#" + NAME);
    private static final Pattern JSONPATH_FIELD =
            Pattern.compile("^\\s*\\$(?:\\.|\\[\\s*['\"])" + NAME);
    private static final Pattern INPUT_NAME = Pattern.compile("[A-Za-z_][A-Za-z0-9_]{0,63}");

    /** One input the route reads. */
    record Input(String name, String as) {
        Map<String, Object> toMap() {
            Map<String, Object> map = new LinkedHashMap<>();
            map.put("name", name);
            map.put("as", as);
            return map;
        }
    }

    private RouteInputs() {}

    /**
     * The inputs of each route in {@code routes}, by route id: its own and
     * those of the {@code direct:} routes it calls, in the order they are
     * first read.
     */
    static Map<String, List<Input>> of(Map<String, RouteDefinition> routes) {
        Map<String, Reads> reads = new LinkedHashMap<>();
        routes.forEach((id, route) -> reads.put(id, read(route)));

        Map<String, String> byEndpoint = new LinkedHashMap<>();
        routes.forEach((id, route) -> {
            String direct = direct(route.getInput() == null ? null : route.getInput().getEndpointUri());
            if (direct != null) byEndpoint.put(direct, id);
        });

        Map<String, List<Input>> inputs = new LinkedHashMap<>();
        for (String id : routes.keySet()) {
            Set<Input> all = new LinkedHashSet<>();
            collect(id, reads, byEndpoint, all, new HashSet<>());
            inputs.put(id, List.copyOf(all));
        }
        return inputs;
    }

    /** The name after {@code direct:} or {@code direct://}, or null. */
    static String direct(String uri) {
        if (uri == null) return null;
        String rest = uri.startsWith("direct://") ? uri.substring("direct://".length())
                : uri.startsWith("direct:") ? uri.substring("direct:".length()) : null;
        if (rest == null) return null;
        int query = rest.indexOf('?');
        return query < 0 ? rest : rest.substring(0, query);
    }

    private static void collect(String id, Map<String, Reads> reads, Map<String, String> byEndpoint,
            Set<Input> into, Set<String> seen) {
        if (!seen.add(id)) return;
        Reads route = reads.get(id);
        if (route == null) return;
        into.addAll(route.inputs);
        for (String called : route.calls) {
            String calledId = byEndpoint.get(called);
            if (calledId != null) collect(calledId, reads, byEndpoint, into, seen);
        }
    }

    /** What one route reads itself, and the direct routes it calls. */
    private static final class Reads {
        final Set<Input> inputs = new LinkedHashSet<>();
        final Set<String> calls = new LinkedHashSet<>();
        final Set<String> setHeaders = new HashSet<>();
        final Set<String> setProperties = new HashSet<>();

        void add(String name, String as) {
            if (!INPUT_NAME.matcher(name).matches()) return;
            if (CamelRuntime.controlName(name)) return;
            if (as.equals("header") && setHeaders.contains(name)) return;
            if (as.equals("property") && setProperties.contains(name)) return;
            inputs.add(new Input(name, as));
        }
    }

    private static Reads read(RouteDefinition route) {
        Reads reads = new Reads();
        walk(route.getOutputs(), reads);
        return reads;
    }

    private static void walk(List<ProcessorDefinition<?>> nodes, Reads reads) {
        if (nodes == null) return;
        for (ProcessorDefinition<?> node : nodes) visit(node, reads);
    }

    private static void visit(ProcessorDefinition<?> node, Reads reads) {
        if (node instanceof ExpressionNode expression) {
            expression(expression.getExpression(), reads);
        }
        if (node instanceof SetHeaderDefinition set) reads.setHeaders.add(set.getName());
        if (node instanceof SetPropertyDefinition set) reads.setProperties.add(set.getName());
        if (node instanceof RemoveHeaderDefinition removed) reads.setHeaders.remove(removed.getName());
        if (node instanceof SendDefinition<?> send) uri(send.getUri(), reads, true);
        if (node instanceof ToDynamicDefinition dynamic) uri(dynamic.getUri(), reads, false);
        if (node instanceof LogDefinition log) simple(log.getMessage(), reads);

        if (node instanceof ChoiceDefinition choice) {
            for (WhenDefinition when : choice.getWhenClauses()) {
                expression(when.getExpression(), reads);
                walk(when.getOutputs(), reads);
            }
            if (choice.getOtherwise() != null) walk(choice.getOtherwise().getOutputs(), reads);
        } else {
            walk(node.getOutputs(), reads);
        }
    }

    private static void expression(ExpressionDefinition expression, Reads reads) {
        if (expression == null) return;
        String language = expression.getLanguage();
        String text = expression.getExpression();
        if (text == null) return;
        switch (language == null ? "" : language) {
            case "header" -> reads.add(text.trim(), "header");
            case "exchangeProperty" -> reads.add(text.trim(), "property");
            case "jsonpath" -> {
                Matcher m = JSONPATH_FIELD.matcher(text);
                if (m.find()) reads.add(m.group(1), "field");
            }
            default -> simple(text, reads);
        }
    }

    private static void uri(String uri, Reads reads, boolean staticUri) {
        if (uri == null) return;
        simple(uri, reads);
        Matcher sql = SQL_PARAMETER.matcher(uri);
        while (sql.find()) reads.add(sql.group(1), "field");
        if (staticUri) {
            String called = direct(uri);
            if (called != null) reads.calls.add(called);
        }
    }

    /** Every simple-language token in {@code text}. */
    private static void simple(String text, Reads reads) {
        if (text == null) return;
        Matcher token = TOKEN.matcher(text);
        while (token.find()) {
            String inside = token.group(1);
            find(HEADER, inside, "header", reads);
            find(PROPERTY, inside, "property", reads);
            find(BODY, inside, "field", reads);
        }
    }

    private static void find(Pattern pattern, String text, String as, Reads reads) {
        Matcher m = pattern.matcher(text);
        while (m.find()) reads.add(m.group(1), as);
    }
}
