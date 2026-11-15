package alterneraproxy.pluginhost;

import com.fasterxml.jackson.databind.JsonNode;
import java.io.IOException;
import java.io.InputStream;
import java.io.Reader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import java.util.TreeSet;

/**
 * The tenant variables the host's own routes read: the values of the
 * names its entry lists, which the proxy sends in a {@link
 * Channel#VARIABLES} frame before the hello, {@code {"values": {"NAME":
 * …, "secret.NAME": …}}}. Never in the environment or the arguments, which
 * the node's other processes of the same user may read and children
 * inherit. Camel gets them as properties, so a route on disk writes
 * {@code {{NAME}}} and {@code {{secret.NAME}}} as a written route does.
 *
 * <p>A name that the host's properties file also defines is refused at
 * start ({@link #refuseClashes}): which of the two would win is no rule an
 * operator should have to know.
 */
final class DiskVariables {
    private DiskVariables() {}

    /** The values of a {@code variables} frame. */
    static Map<String, String> parse(byte[] payload) throws IOException {
        JsonNode values = PluginHost.JSON.readTree(payload).path("values");
        if (!values.isObject()) throw new IOException("a variables frame without a values object");
        Map<String, String> parsed = new LinkedHashMap<>();
        Iterator<Map.Entry<String, JsonNode>> fields = values.fields();
        while (fields.hasNext()) {
            Map.Entry<String, JsonNode> field = fields.next();
            if (!field.getValue().isTextual()) {
                throw new IOException("variable " + field.getKey() + " is not text");
            }
            parsed.put(field.getKey(), field.getValue().asText());
        }
        return parsed;
    }

    /** The values as Camel properties. */
    static Properties properties(Map<String, String> values) {
        Properties properties = new Properties();
        properties.putAll(values);
        return properties;
    }

    /**
     * Throws when a name of {@code values} is also a key of the properties
     * {@code locations} (Camel's comma-separated list, each {@code file:} or
     * {@code classpath:}, a bare one being on the class path, {@code
     * optional:} before any). A location that cannot be read is Camel's to
     * refuse, not this check's. With no {@code --properties}, Camel Main
     * reads {@code application.properties} from the class path when there is
     * one, so that is checked instead.
     */
    static void refuseClashes(Map<String, String> values, String locations) throws IOException {
        if (values.isEmpty()) return;
        if (locations == null) locations = "optional:classpath:application.properties";
        TreeSet<String> clashes = new TreeSet<>();
        for (String location : locations.split(",")) {
            Properties defined = read(location.trim());
            for (String name : values.keySet()) if (defined.containsKey(name)) clashes.add(name);
        }
        if (!clashes.isEmpty()) {
            throw new IllegalStateException("the host's entry lists " + String.join(", ", clashes)
                    + " in variables, and its properties file " + locations
                    + " defines it too: say each in one place");
        }
    }

    private static Properties read(String location) throws IOException {
        String path = location.startsWith("optional:") ? location.substring("optional:".length()) : location;
        Properties properties = new Properties();
        if (path.startsWith("file:")) {
            try (Reader reader = Files.newBufferedReader(Path.of(path.substring("file:".length())),
                    StandardCharsets.UTF_8)) {
                properties.load(reader);
            } catch (NoSuchFileException e) {
                return properties;
            }
        } else if (path.startsWith("classpath:") || !path.contains(":")) {
            String resource = path.startsWith("classpath:") ? path.substring("classpath:".length()) : path;
            try (InputStream in = DiskVariables.class.getClassLoader().getResourceAsStream(resource)) {
                if (in != null) properties.load(in);
            }
        }
        return properties;
    }

    /** The names of {@code values}, for the log: never a value. */
    static List<String> names(Map<String, String> values) {
        return new ArrayList<>(new TreeSet<>(values.keySet()));
    }
}
