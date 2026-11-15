package alterneraproxy.pluginhost;

import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import org.apache.camel.CamelContext;

/**
 * The beans a written document defines ({@code beans:}), a connection
 * pool most often. Each bean is keyed by its content: an HMAC, under a key
 * this process draws at random, of the tenant, the type and the resolved
 * properties. Two definitions with the same bean, two steps or two
 * revisions of one, share one instance, so an edit to a route opens no new
 * pool. The instance is bound in the context's registry as {@code
 * alternera.w.<hash>.<name>}, and the document's {@code #name} options are
 * rewritten to that name ({@link WrittenRoutes}): a bean bound in a route's
 * local scope is not what an endpoint's {@code #name} resolves to, and
 * Camel caches endpoints by URI, so a name per content keeps two pools
 * apart and one tenant's {@code #crm} away from another's.
 *
 * <p>A bean is held by the definitions that use it. When the last lets go
 * (an eviction, a reload, a failed define, a check's end) it waits {@code
 * bean_idle_seconds}, then is unbound and closed, unless a definition took
 * it again meanwhile.
 *
 * <p>What a document may create is the host's rules' {@code bean_types},
 * created with its public no-argument constructor, each property set
 * through its public setter from text: a {@code String}, a number or a
 * boolean, never a class name, a JNDI name or an object. A value that
 * starts with {@code jdbc:} must match one of {@code jdbc_urls} (absent:
 * none), after its placeholders are resolved. A type with a {@code
 * maximumPoolSize} gets at most {@code max_pool_size}, and that when the
 * document sets none.
 */
final class WrittenBeans {
    static final String PREFIX = "alternera.w.";
    private static final Pattern PROPERTY = Pattern.compile("[a-z][A-Za-z0-9]{0,63}");
    // Setters that load a class or look a name up, not set a value.
    private static final Pattern REFUSED_PROPERTY = Pattern.compile("(?i).*jndi.*|.*class(?:name)?");
    private static final String POOL_SIZE = "maximumPoolSize";

    private static final class Held {
        final String registryName;
        final String name;
        final String tenant;
        final Object bean;
        final Set<String> users = new HashSet<>();
        long idleSince;

        Held(String registryName, String name, String tenant, Object bean) {
            this.registryName = registryName;
            this.name = name;
            this.tenant = tenant;
            this.bean = bean;
        }
    }

    private final CamelContext context;
    private final WrittenGuard.Rules rules;
    private final byte[] key = new byte[32];
    private final Map<String, Held> held = new HashMap<>();
    private final ScheduledExecutorService sweeper;

    WrittenBeans(CamelContext context, WrittenGuard.Rules rules) {
        this.context = context;
        this.rules = rules;
        new SecureRandom().nextBytes(key);
        long every = Math.max(1, Math.min(30, rules.beanIdleSeconds() / 4));
        this.sweeper = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread thread = new Thread(r, "written-beans");
            thread.setDaemon(true);
            return thread;
        });
        sweeper.scheduleWithFixedDelay(this::sweep, every, every, TimeUnit.SECONDS);
        for (String type : rules.beanTypes()) {
            try {
                type(context, type);
            } catch (Uncreatable e) {
                System.err.println("plugin host: written routes: bean type " + type + ": " + e.getMessage()
                        + "; a step that defines one is refused");
            }
        }
    }

    /** Whether this process is a GraalVM native image. */
    static boolean nativeImage() {
        return "runtime".equals(System.getProperty("org.graalvm.nativeimage.imagecode"));
    }

    /** Why a bean type cannot be created here. */
    static final class Uncreatable extends Exception {
        Uncreatable(String message) {
            super(message);
        }
    }

    /**
     * The class {@code name}, with a public no-argument constructor and its
     * public methods readable. A native image reads only the types it has
     * reflection metadata for (recorded by record_native_metadata.sh);
     * another one throws a {@link LinkageError} there
     * ({@code MissingReflectionRegistrationError}).
     */
    static Class<?> type(CamelContext context, String name) throws Uncreatable {
        try {
            Class<?> type = context.getClassResolver().resolveMandatoryClass(name);
            type.getConstructor();
            type.getMethods();
            return type;
        } catch (NoSuchMethodException e) {
            throw new Uncreatable("it has no public constructor without arguments");
        } catch (ClassNotFoundException | LinkageError e) {
            // In a native image a type of the build without metadata, and
            // one not in the build at all, both end here.
            throw new Uncreatable(nativeImage() ? "this native image has no metadata for the type"
                    : e instanceof ClassNotFoundException ? "it is not on the class path"
                    : e instanceof NoClassDefFoundError ? "a class it needs is not on the class path: "
                            + e.getMessage()
                    : "it cannot be loaded: " + e.getClass().getSimpleName() + ": " + e.getMessage());
        }
    }

    /** A bean ready to create: its type and properties resolved and checked. */
    record Resolved(WrittenGuard.BeanSpec spec, Class<?> type, Map<String, Method> setters,
            Map<String, String> properties) {}

    /**
     * Every problem of the document's beans, each with its line, added to
     * {@code found}; the beans that pass, resolved. Creates nothing.
     */
    List<Resolved> findings(List<WrittenGuard.BeanSpec> specs, Map<String, String> values,
            List<WrittenGuard.Refused> found) {
        List<Resolved> resolved = new ArrayList<>();
        for (WrittenGuard.BeanSpec spec : specs) {
            try {
                resolved.add(resolve(spec, values));
            } catch (WrittenGuard.Refused refused) {
                found.add(refused);
            }
        }
        return resolved;
    }

    /** {@link #findings}, refusing with the first problem. */
    List<Resolved> resolve(List<WrittenGuard.BeanSpec> specs, Map<String, String> values) throws WrittenGuard.Refused {
        List<WrittenGuard.Refused> found = new ArrayList<>();
        List<Resolved> resolved = findings(specs, values, found);
        if (!found.isEmpty()) throw found.get(0);
        return resolved;
    }

    private Resolved resolve(WrittenGuard.BeanSpec spec, Map<String, String> values) throws WrittenGuard.Refused {
        String where = "the bean " + spec.name();
        Integer line = spec.line();
        if (rules.beans().contains(spec.name())) {
            throw new WrittenGuard.Refused(where + " has the name of a bean of this host's; name it otherwise", line, null);
        }
        if (rules.beanTypes().isEmpty()) {
            throw new WrittenGuard.Refused("this host takes no beans written in a step (its written_routes has no "
                    + "bean_types)", line, null);
        }
        if (!rules.beanTypes().contains(spec.type())) {
            throw new WrittenGuard.Refused(where + ": the type " + spec.type() + " is not one this host lets a step "
                    + "create (allowed: " + String.join(", ", rules.beanTypes().stream().sorted().toList()) + ")",
                    line, null);
        }
        Class<?> type;
        try {
            type = type(context, spec.type());
        } catch (Uncreatable e) {
            throw new WrittenGuard.Refused(where + ": this host cannot create a " + spec.type() + ": "
                    + e.getMessage(), line, null);
        }

        Map<String, Method> setters = new LinkedHashMap<>();
        Map<String, String> properties = new TreeMap<>();
        for (Map.Entry<String, String> property : spec.properties().entrySet()) {
            String name = property.getKey();
            if (!PROPERTY.matcher(name).matches() || REFUSED_PROPERTY.matcher(name).matches()) {
                throw new WrittenGuard.Refused(where + ": the property " + name + " is not one a step may set", line,
                        null);
            }
            Method setter = setter(type, name);
            if (setter == null) {
                throw new WrittenGuard.Refused(where + ": a " + type.getSimpleName() + " has no property " + name
                        + " a step may set (text, a number or true/false)", line, null);
            }
            String value = substitute(property.getValue(), values);
            setters.put(name, setter);
            properties.put(name, value);
            // Checked as written, so " jdbc:…" matches no pattern; and a
            // property named like a URL is checked whatever it starts with.
            boolean address = value.strip().regionMatches(true, 0, "jdbc:", 0, 5)
                    || name.toLowerCase(java.util.Locale.ROOT).endsWith("url");
            if (address && rules.jdbcUrls().stream().noneMatch(p -> p.matcher(value).matches())) {
                throw new WrittenGuard.Refused(where + ": " + name + " names a database this host does not let a "
                        + "step connect to (its written_routes jdbc_urls)", line, null);
            }
        }

        Method poolSize = setter(type, POOL_SIZE);
        if (poolSize != null) {
            String size = properties.get(POOL_SIZE);
            if (size == null) {
                setters.put(POOL_SIZE, poolSize);
                properties.put(POOL_SIZE, String.valueOf(rules.maxPoolSize()));
            } else {
                try {
                    if (Integer.parseInt(size.trim()) > rules.maxPoolSize()) {
                        throw new WrittenGuard.Refused(where + ": " + POOL_SIZE + " is at most "
                                + rules.maxPoolSize() + " on this host", line, null);
                    }
                } catch (NumberFormatException e) {
                    throw new WrittenGuard.Refused(where + ": " + POOL_SIZE + " is a number", line, null);
                }
            }
        }
        for (Map.Entry<String, String> property : properties.entrySet()) {
            try {
                convert(property.getValue(), setters.get(property.getKey()).getParameterTypes()[0]);
            } catch (IllegalArgumentException e) {
                throw new WrittenGuard.Refused(where + ": " + property.getKey() + " is "
                        + setters.get(property.getKey()).getParameterTypes()[0].getSimpleName(), line, null);
            }
        }
        return new Resolved(spec, type, setters, properties);
    }

    // The value with its {{NAME}} and {{secret.NAME}} put in: the guard
    // has refused any other placeholder, and a key not in the values.
    private static String substitute(String value, Map<String, String> values) {
        Matcher m = WrittenGuard.PLACEHOLDER.matcher(value);
        return m.replaceAll(r -> Matcher.quoteReplacement(values.getOrDefault(r.group(1), r.group())));
    }

    // The public setter of `name` that takes text, a number or a boolean.
    private static Method setter(Class<?> type, String name) {
        String method = "set" + Character.toUpperCase(name.charAt(0)) + name.substring(1);
        Method found = null;
        for (Method candidate : type.getMethods()) {
            if (!candidate.getName().equals(method) || candidate.getParameterCount() != 1
                    || Modifier.isStatic(candidate.getModifiers())) {
                continue;
            }
            Class<?> parameter = candidate.getParameterTypes()[0];
            if (parameter == String.class) return candidate;
            if (settable(parameter)) found = candidate;
        }
        return found;
    }

    /**
     * The properties a step may set on a {@code type} ({@link #resolve}'s
     * rules), each with what it takes: {@code text}, {@code integer},
     * {@code number} or {@code boolean}. For the editor's completion
     * ({@link WrittenVocabulary}).
     */
    static Map<String, String> settableProperties(Class<?> type) {
        Map<String, String> found = new TreeMap<>();
        for (Method candidate : type.getMethods()) {
            String method = candidate.getName();
            if (!method.startsWith("set") || method.length() < 4 || candidate.getParameterCount() != 1
                    || Modifier.isStatic(candidate.getModifiers())) {
                continue;
            }
            String name = Character.toLowerCase(method.charAt(3)) + method.substring(4);
            if (!PROPERTY.matcher(name).matches() || REFUSED_PROPERTY.matcher(name).matches()) continue;
            Method setter = setter(type, name);
            if (setter == null) continue;
            Class<?> parameter = setter.getParameterTypes()[0];
            found.put(name, parameter == String.class ? "text"
                    : parameter == boolean.class || parameter == Boolean.class ? "boolean"
                    : parameter == double.class || parameter == Double.class ? "number"
                    : "integer");
        }
        return found;
    }

    private static boolean settable(Class<?> type) {
        return type == int.class || type == Integer.class || type == long.class || type == Long.class
                || type == boolean.class || type == Boolean.class || type == double.class || type == Double.class;
    }

    private static Object convert(String value, Class<?> type) {
        String text = value.trim();
        if (type == String.class) return value;
        if (type == int.class || type == Integer.class) return Integer.valueOf(text);
        if (type == long.class || type == Long.class) return Long.valueOf(text);
        if (type == double.class || type == Double.class) return Double.valueOf(text);
        if (text.equals("true")) return true;
        if (text.equals("false")) return false;
        throw new IllegalArgumentException(text);
    }

    /**
     * The beans of a definition, held for {@code user} (its hash): each
     * name to the registry name its options are rewritten to, created or
     * shared; {@code tenant} null for a check, which names none. On a
     * failure the beans already held for {@code user} stay held: the
     * caller lets go with {@link #release}.
     */
    synchronized Map<String, String> acquire(String user, String tenant, List<Resolved> beans)
            throws WrittenGuard.Refused {
        Map<String, String> names = new LinkedHashMap<>();
        for (Resolved bean : beans) {
            String hash = hash(tenant, bean);
            String registryName = PREFIX + hash + "." + bean.spec().name();
            Held entry = held.get(registryName);
            if (entry == null) {
                entry = new Held(registryName, bean.spec().name(), tenant, create(bean));
                context.getRegistry().bind(registryName, entry.bean);
                held.put(registryName, entry);
                System.err.printf("plugin host: opened written bean %s (%s) %s%n", bean.spec().name(), hash,
                        owner(tenant));
            }
            entry.users.add(user);
            names.put(bean.spec().name(), registryName);
        }
        return names;
    }

    /** {@code user} holds none of its beans any more; a bean no one holds is closed when idle. */
    synchronized void release(String user) {
        long now = System.nanoTime();
        for (Held entry : held.values()) {
            if (entry.users.remove(user) && entry.users.isEmpty()) entry.idleSince = now;
        }
    }

    /** How many beans are open. */
    synchronized int size() {
        return held.size();
    }

    // Closes the beans no definition has held for bean_idle_seconds.
    private void sweep() {
        List<Held> idle = new ArrayList<>();
        synchronized (this) {
            long now = System.nanoTime();
            long limit = TimeUnit.SECONDS.toNanos(rules.beanIdleSeconds());
            held.values().removeIf(entry -> {
                boolean gone = entry.users.isEmpty() && now - entry.idleSince >= limit;
                if (gone) idle.add(entry);
                return gone;
            });
            // Under the lock: an acquire of the same content after this
            // binds a new instance under the name, which must stay bound.
            for (Held entry : idle) context.getRegistry().unbind(entry.registryName);
        }
        for (Held entry : idle) close(entry);
    }

    private void close(Held entry) {
        try {
            // An endpoint Camel keeps (a toD's, cached by its URI) would hand
            // the closed instance to the same URI's next definition, which a
            // bean of the same content is bound under again.
            for (org.apache.camel.Endpoint endpoint : context.getEndpoints()) {
                if (endpoint.getEndpointUri().contains(entry.registryName.substring(0, PREFIX.length() + 32))) {
                    context.removeEndpoint(endpoint);
                }
            }
            if (entry.bean instanceof AutoCloseable closeable) closeable.close();
            System.err.printf("plugin host: closed written bean %s (%s) %s, unused%n", entry.name,
                    entry.registryName.substring(PREFIX.length(), PREFIX.length() + 32), owner(entry.tenant));
        } catch (Exception e) {
            System.err.println("plugin host: could not close written bean " + entry.name + ": " + e);
        }
    }

    private static String owner(String tenant) {
        return tenant == null ? "for a check" : "of tenant " + tenant;
    }

    private Object create(Resolved bean) throws WrittenGuard.Refused {
        try {
            Object instance = bean.type().getConstructor().newInstance();
            for (Map.Entry<String, String> property : bean.properties().entrySet()) {
                Method setter = bean.setters().get(property.getKey());
                setter.invoke(instance, convert(property.getValue(), setter.getParameterTypes()[0]));
            }
            return instance;
        } catch (LinkageError e) {
            // A native image calls only the setters it has metadata for
            // (the host project's native-image directory for its bean types).
            throw new WrittenGuard.Refused("the bean " + bean.spec().name() + " could not be created: "
                    + (nativeImage() ? "this native image has no metadata for setting one of its properties"
                            : e.getClass().getSimpleName() + ": " + e.getMessage()),
                    bean.spec().line(), null);
        } catch (ReflectiveOperationException | RuntimeException e) {
            Throwable cause = CamelRuntime.rootCause(e);
            throw new WrittenGuard.Refused("the bean " + bean.spec().name() + " could not be created: "
                    + cause.getClass().getSimpleName() + ": " + cause.getMessage(), bean.spec().line(), null);
        }
    }

    // The bean's key: the tenant, type and resolved properties, under this
    // process's key, so the name it is bound under says nothing of them.
    private String hash(String tenant, Resolved bean) {
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(key, "HmacSHA256"));
            StringBuilder content = new StringBuilder();
            content.append(tenant == null ? "" : tenant).append('\0').append(bean.type().getName());
            bean.properties().forEach((k, v) -> content.append('\0').append(k).append('=').append(v));
            byte[] digest = mac.doFinal(content.toString().getBytes(StandardCharsets.UTF_8));
            return HexFormat.of().formatHex(digest, 0, 16);
        } catch (Exception e) {
            throw new IllegalStateException("HmacSHA256 is not available", e);
        }
    }
}
