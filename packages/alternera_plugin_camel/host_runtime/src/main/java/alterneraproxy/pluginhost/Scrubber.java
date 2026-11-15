package alterneraproxy.pluginhost;

import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Takes a written definition's secret values out of what the host says
 * about it: a call's trace and error, its answer headers, the messages of a
 * define or a check, and the host's log ({@link LogScrub}). A {@code
 * {{secret.NAME}}} resolves while Camel builds the route, so its value ends
 * up in endpoint URIs, which the trace labels, Camel's exceptions and a
 * {@code log:} endpoint's logger name quote. Camel normalises a URI, so a
 * value may show percent-encoded there: each value is matched as written
 * and in its encoded forms ({@link #forms}), and every match is replaced by
 * its reference, {@code {{secret.NAME}}}, in one pass, the longest form
 * first, so one value that holds another goes whole.
 *
 * <p>A value shorter than {@value #MIN_BYTES} characters is left as it is:
 * it would match too much ordinary text to read, and is no secret worth
 * the name. The body a route answers is the route's output and is not
 * scrubbed: a route that puts a secret there means to.
 */
final class Scrubber {
    static final int MIN_BYTES = 4;
    static final String SECRET_PREFIX = "secret.";

    static final Scrubber NONE = new Scrubber(Map.of());

    // Each form of each secret to the reference that replaces it.
    private final Map<String, String> forms;
    // One alternation of every form, the longest first; null when none.
    private final Pattern pattern;

    private Scrubber(Map<String, String> forms) {
        this.forms = forms;
        this.pattern = forms.isEmpty() ? null : Pattern.compile(forms.keySet().stream()
                .sorted(Comparator.comparingInt(String::length).reversed())
                .map(Pattern::quote)
                .reduce((a, b) -> a + "|" + b)
                .orElseThrow());
    }

    /** The scrubber of a definition's values: its {@code secret.NAME} keys. */
    static Scrubber of(Map<String, String> values) {
        if (values == null || values.isEmpty()) return NONE;
        Map<String, String> forms = new LinkedHashMap<>();
        values.forEach((key, value) -> {
            if (key.startsWith(SECRET_PREFIX) && value != null && value.length() >= MIN_BYTES) {
                String reference = "{{" + key + "}}";
                for (String form : forms(value)) forms.putIfAbsent(form, reference);
            }
        });
        return forms.isEmpty() ? NONE : new Scrubber(Map.copyOf(forms));
    }

    /**
     * How a value may show: as written; form-encoded (a space as {@code +});
     * percent-encoded (a space as {@code %20}); and each encoded one with
     * lower-case hex digits.
     */
    static List<String> forms(String value) {
        List<String> forms = new ArrayList<>();
        forms.add(value);
        String form = URLEncoder.encode(value, StandardCharsets.UTF_8);
        String percent = form.replace("+", "%20");
        for (String encoded : List.of(form, percent, lowerHex(form), lowerHex(percent))) {
            if (!forms.contains(encoded)) forms.add(encoded);
        }
        return forms;
    }

    private static final Pattern HEX = Pattern.compile("%[0-9A-F]{2}");

    private static String lowerHex(String encoded) {
        return HEX.matcher(encoded).replaceAll(m -> m.group().toLowerCase(Locale.ROOT));
    }

    /** Every secret of {@code scrubbers}. */
    static Scrubber union(Collection<Scrubber> scrubbers) {
        Map<String, String> forms = new LinkedHashMap<>();
        for (Scrubber scrubber : scrubbers) scrubber.forms.forEach(forms::putIfAbsent);
        return forms.isEmpty() ? NONE : new Scrubber(Map.copyOf(forms));
    }

    boolean isEmpty() {
        return pattern == null;
    }

    String scrub(String text) {
        if (text == null || pattern == null) return text;
        return pattern.matcher(text).replaceAll(m -> Matcher.quoteReplacement(forms.get(m.group())));
    }

    /** Each value of {@code map} that is text, scrubbed; anything else as it is. */
    Map<String, Object> scrubValues(Map<String, Object> map) {
        if (pattern == null) return map;
        Map<String, Object> scrubbed = new LinkedHashMap<>();
        map.forEach((key, value) -> scrubbed.put(key, value instanceof String text ? scrub(text) : value));
        return scrubbed;
    }

    /** The answer's headers, each value scrubbed. */
    Map<String, String> scrubHeaders(Map<String, String> headers) {
        if (pattern == null) return headers;
        Map<String, String> scrubbed = new LinkedHashMap<>();
        headers.forEach((name, value) -> scrubbed.put(name, scrub(value)));
        return scrubbed;
    }
}
