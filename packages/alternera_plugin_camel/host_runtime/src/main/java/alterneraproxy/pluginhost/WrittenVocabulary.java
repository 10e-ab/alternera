package alterneraproxy.pluginhost;

import com.fasterxml.jackson.databind.JsonNode;
import java.io.InputStream;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import org.apache.camel.CamelContext;
import org.apache.camel.support.PluginHelper;

/**
 * What the editor completes in a written route document, built from this
 * host's own Camel so it matches its version, and cut to what {@link
 * WrittenGuard} lets a document hold:
 *
 * <ul>
 *   <li>{@code types}: each mapping the document may hold, by name, with
 *       its keys ({@code properties}: {@code title}, {@code description},
 *       {@code type}, {@code enum}, {@code default}, and {@code ref} for a
 *       mapping, {@code items} for a list of mappings, {@code steps} for a
 *       list of steps, {@code uri} for an endpoint URI, {@code options} for
 *       a map of endpoint options, {@code bean_properties} for a bean's
 *       properties), whether it may be written as one value ({@code
 *       string}) and whether it takes an expression ({@code expression}).
 *       {@code document} is a list item at the top, {@code route}, {@code
 *       from} and {@code bean} the guard's own shapes; the rest come from
 *       the YAML DSL's JSON schema ({@code schema/camelYamlDsl.json}).
 *   <li>{@code steps}: the step keys a list of steps takes, each the name
 *       of its type; {@code expressions} the same for the languages.
 *   <li>{@code components}: the schemes a URI may name, each with its
 *       {@code title}, {@code description}, {@code syntax}, {@code path}
 *       parameters and producer {@code options}, from the component's JSON
 *       schema ({@code RuntimeCamelCatalog#componentJSonSchema}).
 *   <li>{@code beans} and {@code calls}: the disk beans a {@code #name}
 *       may name and the disk routes a {@code direct:} may call.
 *   <li>{@code bean_types}: the types a document's {@code beans:} may
 *       create, each with the properties a step may set ({@link
 *       WrittenBeans#settableProperties}).
 *   <li>{@code simple}: the {@code ${…}} tokens {@link WrittenGuard#SIMPLE}
 *       allows; one with {@code names} is followed by a name.
 * </ul>
 */
final class WrittenVocabulary {
    private static final String SCHEMA = "schema/camelYamlDsl.json";
    private static final String MODEL = "org.apache.camel.model.";
    private static final String DEFINITIONS = "#/items/definitions/";
    private static final String PROCESSOR = MODEL + "ProcessorDefinition";
    private static final String EXPRESSION = MODEL + "language.ExpressionDefinition";

    // Steps that are only ever inside a doTry: not offered in a list of steps.
    private static final Set<String> NESTED_STEPS = Set.of("doCatch", "doFinally");

    // Keys the guard refuses, by type: never offered.
    private static final Map<String, Set<String>> REFUSED_KEYS = Map.of(
            "SplitDefinition", Set.of("aggregationStrategy", "aggregationStrategyMethodName",
                    "aggregationStrategyMethodAllowNull", "executorService", "onPrepare", "parallelAggregate"),
            "LogDefinition", Set.of("logger"));

    private static final List<Map<String, Object>> SIMPLE = List.of(
            token("body", false, "The message body."),
            token("body[", false, "A field or index of the body: ${body[name]}, ${body[0]}."),
            token("bodyOneLine", false, "The body on one line."),
            token("header.", true, "A header by name: ${header.name}."),
            token("exchangeProperty.", true, "An exchange property by name: ${exchangeProperty.name}."),
            token("variable.", true, "A variable by name: ${variable.name}."),
            token("exchangeId", false, "The exchange's id."),
            token("id", false, "The message's id."),
            token("messageTimestamp", false, "When the message was created, if its component sets it."),
            token("routeId", false, "The id of the route the exchange is on."),
            token("stepId", false, "The id of the step the exchange is in."),
            token("uuid", false, "A new random UUID."),
            token("null", false, "Nothing."),
            token("exception", false, "The exception being handled."),
            token("exception.message", false, "The message of the exception being handled."),
            token("exception.stacktrace", false, "The stack trace of the exception being handled."),
            token("date:now:yyyy-MM-dd", false, "The date or time now, in a pattern of your choice."),
            token("date-with-timezone:now:Europe/Stockholm:yyyy-MM-dd'T'HH:mm:ssXXX", false,
                    "The time now in a time zone, in a pattern of your choice."),
            token("random(10)", false, "A random number from 0 below the bound; random(min,max) for a range."));

    private WrittenVocabulary() {}

    private static Map<String, Object> token(String token, boolean names, String info) {
        Map<String, Object> map = new LinkedHashMap<>();
        map.put("token", token);
        if (names) map.put("names", true);
        map.put("info", info);
        return map;
    }

    /** The vocabulary of {@code rules} on {@code context}. */
    static Map<String, Object> build(CamelContext context, WrittenGuard.Rules rules) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("camel", context.getVersion());

        JsonNode definitions = definitions();
        Map<String, Object> types = new TreeMap<>();
        Map<String, String> steps = new TreeMap<>();
        Map<String, String> expressions = new TreeMap<>();
        Deque<String> pending = new ArrayDeque<>();

        JsonNode processor = definitions.path(PROCESSOR).path("properties");
        for (var field : processor.properties()) {
            String full = ref(field.getValue());
            if (full == null || NESTED_STEPS.contains(field.getKey()) || !allowedStep(full)) continue;
            steps.put(field.getKey(), name(full));
            pending.add(full);
        }

        Map<String, String> languages = languages(definitions.path(EXPRESSION));
        for (String language : rules.languages()) {
            String full = languages.get(language);
            if (full == null) continue;
            expressions.put(language, name(full));
            pending.add(full);
        }

        Set<String> languageKeys = new java.util.HashSet<>(languages.keySet());
        definitions.path(EXPRESSION).path("properties").fieldNames().forEachRemaining(languageKeys::add);
        languageKeys.add("expression");

        while (!pending.isEmpty()) {
            String full = pending.poll();
            if (types.containsKey(name(full))) continue;
            types.put(name(full), type(definitions, full, languageKeys, pending));
        }

        Set<String> beanTypes = new java.util.TreeSet<>(rules.beanTypes());
        types.put("document", document(rules));
        types.put("route", route(definitions));
        types.put("from", from());
        // Only the types this host can create (WrittenBeans.type).
        Map<String, Object> creatable = beanTypes(context, beanTypes);
        types.put("bean", bean(new java.util.TreeSet<>(creatable.keySet())));

        out.put("types", types);
        out.put("steps", steps);
        out.put("expressions", expressions);
        out.put("components", components(context, rules));
        // The host's beans by name, a pattern's too: what a step may write after #.
        out.put("beans", new java.util.TreeSet<>(rules.listed(context).keySet()));
        out.put("calls", new java.util.TreeSet<>(rules.calls()));
        out.put("bean_types", creatable);
        out.put("simple", SIMPLE);
        return out;
    }

    private static JsonNode definitions() {
        try (InputStream in = WrittenVocabulary.class.getClassLoader().getResourceAsStream(SCHEMA)) {
            if (in == null) {
                System.err.println("plugin host: written routes: no " + SCHEMA + " on the class path; the editor "
                        + "completes no keys");
                return PluginHost.JSON.createObjectNode();
            }
            return PluginHost.JSON.readTree(in).path("items").path("definitions");
        } catch (Exception e) {
            System.err.println("plugin host: written routes: could not read " + SCHEMA + ": " + e);
            return PluginHost.JSON.createObjectNode();
        }
    }

    // The languages an expression takes, each its definition's full name:
    // the schema keeps them in the branches of ExpressionDefinition's
    // anyOf/oneOf, one required key each, not in its properties.
    private static Map<String, String> languages(JsonNode expression) {
        Map<String, String> out = new TreeMap<>();
        Deque<JsonNode> nodes = new ArrayDeque<>();
        nodes.add(expression);
        while (!nodes.isEmpty()) {
            JsonNode node = nodes.poll();
            for (var field : node.path("properties").properties()) {
                String full = ref(field.getValue());
                if (full != null) out.put(field.getKey(), full);
            }
            node.path("anyOf").forEach(nodes::add);
            node.path("oneOf").forEach(nodes::add);
        }
        return out;
    }

    private static boolean allowedStep(String full) {
        try {
            return WrittenGuard.STEPS.contains(Class.forName(full));
        } catch (ClassNotFoundException e) {
            return false;
        }
    }

    // The definition a node refers to, by its full name, or null.
    private static String ref(JsonNode node) {
        String ref = node.path("$ref").asText(null);
        return ref != null && ref.startsWith(DEFINITIONS) ? ref.substring(DEFINITIONS.length()) : null;
    }

    // A definition's name in the vocabulary: its class name after the model's package.
    private static String name(String full) {
        return full.startsWith(MODEL) ? full.substring(MODEL.length()) : full;
    }

    private static Map<String, Object> type(JsonNode definitions, String full, Set<String> languageKeys,
            Deque<String> pending) {
        JsonNode definition = definitions.path(full);
        Map<String, Object> type = new LinkedHashMap<>();
        text(type, "title", definition.path("title"));
        text(type, "description", definition.path("description"));

        JsonNode properties = definition.path("properties");
        for (JsonNode branch : definition.path("oneOf")) {
            if ("string".equals(branch.path("type").asText())) type.put("string", true);
            if (branch.path("properties").isObject()) properties = branch.path("properties");
        }

        Set<String> refused = REFUSED_KEYS.getOrDefault(name(full), Set.of());
        Map<String, Object> keys = new LinkedHashMap<>();
        boolean expression = false;
        for (var field : properties.properties()) {
            String key = field.getKey();
            if (languageKeys.contains(key)) {
                expression = true;
                continue;
            }
            if (refused.contains(key)) continue;
            keys.put(key, property(field.getValue(), key, full, pending));
        }
        if (expression) type.put("expression", true);
        type.put("properties", keys);
        return type;
    }

    private static Map<String, Object> property(JsonNode node, String key, String owner, Deque<String> pending) {
        Map<String, Object> property = new LinkedHashMap<>();
        text(property, "title", node.path("title"));
        text(property, "description", node.path("description"));
        text(property, "type", node.path("type"));
        if (node.path("enum").isArray()) {
            List<String> values = new ArrayList<>();
            node.path("enum").forEach(value -> values.add(value.asText()));
            property.put("enum", values);
        }
        if (node.has("default")) property.put("default", node.path("default").asText());

        String target = ref(node);
        if (target != null) {
            property.put("ref", name(target));
            pending.add(target);
        }
        String items = ref(node.path("items"));
        if (items != null && items.equals(PROCESSOR)) {
            property.put("steps", true);
        } else if (items != null) {
            property.put("items", name(items));
            pending.add(items);
        }

        String type = name(owner);
        if (key.equals("uri") && (type.equals("ToDefinition") || type.equals("ToDynamicDefinition"))) {
            property.put("uri", "to");
        }
        if (key.equals("parameters") && (type.equals("ToDefinition") || type.equals("ToDynamicDefinition"))) {
            property.put("options", true);
        }
        if (key.equals("type") && type.equals("ConvertBodyDefinition")) {
            property.put("enum", new java.util.TreeSet<>(WrittenGuard.CONVERT_TYPES));
        }
        return property;
    }

    private static void text(Map<String, Object> map, String key, JsonNode node) {
        if (node.isTextual() && !node.asText().isEmpty()) map.put(key, node.asText());
    }

    private static Map<String, Object> keyed(String type, String description) {
        Map<String, Object> map = new LinkedHashMap<>();
        map.put("type", type);
        if (description != null) map.put("description", description);
        return map;
    }

    private static Map<String, Object> document(WrittenGuard.Rules rules) {
        Map<String, Object> keys = new LinkedHashMap<>();
        Map<String, Object> route = keyed("object", "A route: an id, a description and where it starts.");
        route.put("ref", "route");
        keys.put("route", route);
        if (!rules.beanTypes().isEmpty()) {
            Map<String, Object> beans = keyed("array", "The beans this document creates, at most one beans: entry.");
            beans.put("items", "bean");
            keys.put("beans", beans);
        }
        return Map.of("properties", keys);
    }

    private static Map<String, Object> route(JsonNode definitions) {
        JsonNode given = definitions.path(MODEL + "RouteDefinition").path("properties");
        Map<String, Object> keys = new LinkedHashMap<>();
        keys.put("id", keyed("string", given.path("id").path("description").asText("The route's id.")));
        keys.put("description", keyed("string",
                given.path("description").path("description").asText("What the route does.")));
        Map<String, Object> from = keyed("object", "Where the route starts: direct:<name>, and its steps.");
        from.put("ref", "from");
        keys.put("from", from);
        Map<String, Object> route = new LinkedHashMap<>();
        route.put("description", "A route a step calls by the direct: name its from starts at.");
        route.put("properties", keys);
        return route;
    }

    private static Map<String, Object> from() {
        Map<String, Object> keys = new LinkedHashMap<>();
        Map<String, Object> uri = keyed("string", "direct:<name>: the name a step or another route calls it by.");
        uri.put("uri", "from");
        keys.put("uri", uri);
        Map<String, Object> steps = keyed("array", "What the route does, in order.");
        steps.put("steps", true);
        keys.put("steps", steps);
        return Map.of("properties", keys);
    }

    private static Map<String, Object> bean(Set<String> beanTypes) {
        Map<String, Object> keys = new LinkedHashMap<>();
        keys.put("name", keyed("string", "The bean's name: an endpoint names it as #name."));
        Map<String, Object> type = keyed("string", "The bean's class, one this host lets a step create.");
        type.put("enum", beanTypes);
        keys.put("type", type);
        Map<String, Object> properties = keyed("object", "The bean's properties, each one value; "
                + "{{NAME}} and {{secret.NAME}} are the tenant's variables and secrets.");
        properties.put("bean_properties", true);
        keys.put("properties", properties);
        return Map.of("properties", keys);
    }

    private static Map<String, Object> beanTypes(CamelContext context, Set<String> names) {
        Map<String, Object> out = new TreeMap<>();
        for (String name : names) {
            try {
                Class<?> type = WrittenBeans.type(context, name);
                Map<String, Object> entry = new LinkedHashMap<>();
                entry.put("properties", WrittenBeans.settableProperties(type));
                out.put(name, entry);
            } catch (WrittenBeans.Uncreatable e) {
                // Logged when the host starts (WrittenBeans).
            }
        }
        return out;
    }

    private static Map<String, Object> components(CamelContext context, WrittenGuard.Rules rules) {
        Set<String> schemes = new java.util.TreeSet<>(rules.components());
        schemes.add("direct");
        Map<String, Object> out = new TreeMap<>();
        var catalog = PluginHelper.getRuntimeCamelCatalog(context);
        for (String scheme : schemes) {
            try {
                String json = catalog.componentJSonSchema(scheme);
                if (json == null) {
                    System.err.println("plugin host: written routes: no JSON schema for the component " + scheme);
                    continue;
                }
                out.put(scheme, component(PluginHost.JSON.readTree(json)));
            } catch (Exception e) {
                System.err.println("plugin host: written routes: could not read the component " + scheme + ": " + e);
            }
        }
        return out;
    }

    private static Map<String, Object> component(JsonNode schema) {
        JsonNode about = schema.path("component");
        Map<String, Object> component = new LinkedHashMap<>();
        text(component, "title", about.path("title"));
        text(component, "description", about.path("description"));
        text(component, "syntax", about.path("syntax"));

        List<Map<String, Object>> path = new ArrayList<>();
        Map<String, Object> options = new TreeMap<>();
        for (var field : schema.path("properties").properties()) {
            JsonNode option = field.getValue();
            if (option.path("deprecated").asBoolean(false)) continue;
            String kind = option.path("kind").asText();
            Map<String, Object> entry = new LinkedHashMap<>();
            text(entry, "description", option.path("description"));
            text(entry, "type", option.path("type"));
            text(entry, "javaType", option.path("javaType"));
            text(entry, "group", option.path("group"));
            if (option.path("enum").isArray()) {
                List<String> values = new ArrayList<>();
                option.path("enum").forEach(value -> values.add(value.asText()));
                entry.put("enum", values);
            }
            if (option.has("defaultValue")) entry.put("default", option.path("defaultValue").asText());
            if (option.path("required").asBoolean(false)) entry.put("required", true);
            if (option.path("secret").asBoolean(false)) entry.put("secret", true);
            if (kind.equals("path")) {
                entry.put("name", field.getKey());
                path.add(entry);
            } else if (kind.equals("parameter") && producer(option.path("label").asText(""))) {
                options.put(field.getKey(), entry);
            }
        }
        component.put("path", path);
        component.put("options", options);
        return component;
    }

    // A written URI is a to or toD: an option only a consumer reads is left out.
    private static boolean producer(String label) {
        List<String> labels = List.of(label.split(","));
        return !labels.contains("consumer") || labels.contains("producer");
    }
}
