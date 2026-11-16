package alterneraproxy.pluginhost;

import java.util.Map;
import org.apache.camel.AsyncCallback;
import org.apache.camel.Consumer;
import org.apache.camel.Endpoint;
import org.apache.camel.Exchange;
import org.apache.camel.Processor;
import org.apache.camel.Producer;
import org.apache.camel.support.DefaultAsyncProducer;
import org.apache.camel.support.DefaultComponent;
import org.apache.camel.support.DefaultEndpoint;

/**
 * The {@code alternera:} component: {@code alternera:source:<name>} is the
 * end of a consumer route whose deliveries a consume schedule pulls ({@link
 * Sources}). Its producer parks each exchange and does not complete it, so
 * an async consumer holds no thread while a delivery waits.
 *
 * <p>Options: {@code maxParkedMs}, how long a delivery may wait for a
 * receive before the session closes and gives everything back (default
 * {@value #DEFAULT_MAX_PARKED_MS}, under RabbitMQ's 30-minute limit on an
 * unsettled delivery), and {@code maxParked}, the largest prefetch the
 * route may take (default {@value #DEFAULT_MAX_PARKED}).
 */
final class SourceComponent extends DefaultComponent {
    static final long DEFAULT_MAX_PARKED_MS = 1_200_000;
    static final int DEFAULT_MAX_PARKED = 1_000;

    /** An endpoint's options. */
    record Options(long maxParkedMs, int maxParked) {
        static final Options DEFAULT = new Options(DEFAULT_MAX_PARKED_MS, DEFAULT_MAX_PARKED);
    }

    private final Sources sources;

    SourceComponent(Sources sources) {
        this.sources = sources;
    }

    @Override
    protected Endpoint createEndpoint(String uri, String remaining, Map<String, Object> parameters) throws Exception {
        if (!remaining.startsWith("source:") || remaining.length() == "source:".length()) {
            throw new IllegalArgumentException("an alternera endpoint is alternera:source:<name>, not alternera:" + remaining);
        }
        String name = remaining.substring("source:".length());
        long maxParkedMs = getAndRemoveParameter(parameters, "maxParkedMs", Long.class, DEFAULT_MAX_PARKED_MS);
        int maxParked = getAndRemoveParameter(parameters, "maxParked", Integer.class, DEFAULT_MAX_PARKED);
        if (maxParkedMs < 1) throw new IllegalArgumentException("maxParkedMs is a positive number of ms");
        if (maxParked < 1) throw new IllegalArgumentException("maxParked is a positive number");
        Options options = new Options(maxParkedMs, maxParked);
        sources.endpoint(name, options);
        return new SourceEndpoint(uri, this, sources, name);
    }

    /** One source's endpoint: a producer only. */
    static final class SourceEndpoint extends DefaultEndpoint {
        private final Sources sources;
        private final String name;

        SourceEndpoint(String uri, SourceComponent component, Sources sources, String name) {
            super(uri, component);
            this.sources = sources;
            this.name = name;
        }

        @Override
        public Producer createProducer() {
            return new DefaultAsyncProducer(this) {
                @Override
                public boolean process(Exchange exchange, AsyncCallback callback) {
                    sources.park(name, exchange, callback);
                    // Completed later, by a settle or a give-back.
                    return false;
                }
            };
        }

        @Override
        public Consumer createConsumer(Processor processor) {
            throw new UnsupportedOperationException("alternera:source:" + name + " is a route's end, not its start");
        }

        @Override
        public boolean isSingleton() {
            return true;
        }
    }
}
