package alterneraproxy.pluginhost;

import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.apache.camel.CamelContext;
import org.apache.camel.Exchange;
import org.apache.camel.Expression;
import org.apache.camel.Processor;
import org.apache.camel.model.ToDynamicDefinition;

/**
 * Runs just before a written route's {@code toD} and checks what its
 * {@code ${…}} parts give for this exchange, before the toD puts them in its
 * URI. {@link WrittenGuard} checks the text; what a header holds is known
 * only now:
 *
 * <ul>
 *   <li>A bean picked by a part, {@code #prefix${header.name}}: the value is
 *       letters, digits and {@code _}, and {@code prefix} and the value name a
 *       bean of the host's that the rules list (a pattern {@code prefix*}).
 *   <li>Any other part: the value holds no {@code ?}, {@code &} or {@code #},
 *       so it cannot add an option to the URI or name a bean of its own,
 *       and no double braces, so it cannot name a property or a secret for
 *       Camel to fill in as a placeholder.
 * </ul>
 *
 * A value refused fails the call with an {@link IllegalArgumentException}
 * that names the part, never the value.
 */
final class DynamicUriCheck implements Processor {
    private static final Pattern PICKED = Pattern.compile(
            "=\\s*#(?:bean:)?" + WrittenGuard.DYNAMIC_BEAN.pattern());
    private static final Pattern VALUE_NAME = Pattern.compile("[A-Za-z0-9_]+");

    private record Part(String text, Expression expression, String beanPrefix) {}

    private final CamelContext context;
    private final WrittenGuard.Rules rules;
    private final ToDynamicDefinition toD;
    private final List<Part> parts = new ArrayList<>();

    DynamicUriCheck(CamelContext context, ToDynamicDefinition toD, WrittenGuard.Rules rules) {
        this.context = context;
        this.rules = rules;
        this.toD = toD;
        String uri = toD.getUri();
        // Where each picked bean's ${ starts, to the bean's prefix.
        java.util.Map<Integer, String> picked = new java.util.HashMap<>();
        Matcher m = PICKED.matcher(uri);
        while (m.find()) picked.put(m.end(1), m.group(1));

        int from = 0;
        while (true) {
            int start = uri.indexOf("${", from);
            if (start < 0) break;
            int end = uri.indexOf('}', start);
            if (end < 0) break;
            String text = uri.substring(start, end + 1);
            String prefix = picked.get(start);
            Expression expression = context.resolveLanguage("simple").createExpression(text);
            expression.init(context);
            parts.add(new Part(text, expression, prefix));
            from = end + 1;
        }
    }

    // The step's label in a trace.
    @Override
    public String toString() {
        return "check the next toD's ${…} values";
    }

    /**
     * The id a trace and an error show for this check: its toD's, since the
     * check is the proxy's own step, which the route's author never wrote,
     * and its generated id ({@code process2}) would point at nothing in the
     * document. Null before Camel has given the toD an id.
     */
    String stepId() {
        return toD.getId();
    }

    /** The label a trace and an error show for this check, naming its toD. */
    String label() {
        return "check the ${…} values of " + toD.getLabel();
    }

    /** Whether {@code uri} has a part this check would look at. */
    static boolean needed(String uri) {
        return uri != null && uri.contains("${");
    }

    @Override
    public void process(Exchange exchange) {
        for (Part part : parts) {
            String value = part.expression().evaluate(exchange, String.class);
            if (value == null) value = "";
            if (part.beanPrefix() != null) {
                String name = part.beanPrefix() + value;
                if (!VALUE_NAME.matcher(value).matches() || !rules.bean(name)
                        || context.getRegistry().lookupByName(name) == null) {
                    throw new IllegalArgumentException("#" + part.beanPrefix() + part.text()
                            + " named no bean a written route may use (allowed: " + rules.shown() + ")");
                }
            } else if (value.indexOf('?') >= 0 || value.indexOf('&') >= 0 || value.indexOf('#') >= 0) {
                throw new IllegalArgumentException(part.text() + " gave a value with ?, & or #, which the toD "
                        + "would read as options of its endpoint");
            } else if (value.contains("{{") || value.contains("}}")) {
                // Camel fills in {{…}} when it resolves the URI the toD built:
                // a value from the request must not name a property or secret.
                throw new IllegalArgumentException(part.text() + " gave a value with {{ or }}, which Camel "
                        + "would fill in as a property placeholder");
            }
        }
    }
}
