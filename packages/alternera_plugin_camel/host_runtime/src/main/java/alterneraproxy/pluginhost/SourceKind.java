package alterneraproxy.pluginhost;

import java.util.Map;
import java.util.function.Function;
import org.apache.camel.Exchange;

/**
 * What a source needs from the component its route consumes with: the
 * consumer settings a source requires, how to settle one delivery at the
 * broker, and what a delivery says about itself. One per component a source
 * supports ({@link #of}); a route that consumes with any other is refused at
 * open, because each component means something else by failing an exchange.
 */
interface SourceKind {
    /** The component's scheme, such as {@code spring-rabbitmq}. */
    String scheme();

    /**
     * Why the route's consumer cannot feed a source, from its endpoint's
     * options (each by name, as the endpoint holds it, or null), or null
     * when it can.
     */
    String refusal(Function<String, Object> option);

    /** The most deliveries the consumer has unsettled at once, from its options, or -1 when unbounded. */
    int prefetch(Function<String, Object> option);

    /** Done with it: the broker forgets it. */
    void ack(Exchange exchange) throws Exception;

    /** It cannot be processed: the broker's dead-letter route, or dropped. */
    void reject(Exchange exchange) throws Exception;

    /** Deliver it again. */
    void requeue(Exchange exchange) throws Exception;

    /** Whether a settle can still reach the broker: false once its channel closed (the broker redelivers). */
    boolean alive(Exchange exchange);

    /** The message's id, or null for Camel's exchange id. */
    String id(Exchange exchange);

    /** Deliveries of it so far, this one included, or null when the broker does not say. */
    Integer receiveCount(Exchange exchange);

    /** When it was sent, in ms since the epoch, or null. */
    Long sentAt(Exchange exchange);

    /** What the broker says of the delivery, as attributes beside the message's own headers. */
    Map<String, String> facts(Exchange exchange);

    /** The kind for a consumer endpoint's scheme, or null when no source supports it. */
    static SourceKind of(String scheme) {
        return switch (scheme) {
            case "spring-rabbitmq" -> new RabbitMqSource();
            default -> null;
        };
    }

    /** The schemes a source supports, for a refusal's message. */
    static String supported() {
        return "spring-rabbitmq";
    }
}
