package alterneraproxy.pluginhost;

import java.util.Map;
import java.util.function.Function;
import org.apache.camel.Exchange;

/**
 * What a source needs from the component its route consumes with: the
 * consumer settings a source requires, how to settle one delivery at the
 * broker, and what a delivery says about itself. RabbitMQ has a kind of
 * its own, settled on the delivery's channel; every other consumer is a
 * {@link GenericSource}, settled by how its exchange completes ({@link #of}).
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

    /**
     * Whether a reject may still bring the message back (a consumer settled
     * by how its exchange completes reads a failed one again unless the route
     * sets it aside), so the source waits the reject's delay first, as for a
     * retry. RabbitMQ's reject is the broker's last word: it goes at once.
     */
    default boolean rejectWaits() {
        return false;
    }

    /**
     * Ready it to complete unsettled, before the source completes it: for
     * RabbitMQ nothing (its channel's close delivers it again), for a
     * consumer settled by the exchange's outcome a failure, so it is not
     * taken for done.
     */
    default void giveBack(Exchange exchange) {}

    /**
     * Whether a delivery that waited past maxParkedMs is given back by
     * closing its session (RabbitMQ: a requeue one by one counts towards a
     * quorum queue's delivery limit, a closed channel does not), rather than
     * on its own.
     */
    default boolean closesToGiveBack() {
        return true;
    }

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

    /** The kind for a consumer endpoint's scheme. */
    static SourceKind of(String scheme) {
        return switch (scheme) {
            case "spring-rabbitmq" -> new RabbitMqSource();
            default -> new GenericSource(scheme);
        };
    }

    /**
     * Readies an exchange that is completed with no session to take it (its
     * route runs while it is being stopped): a RabbitMQ delivery comes again
     * once its channel closes; any other would be taken for done.
     */
    static void giveBackUnparked(Exchange exchange) {
        String uri = exchange.getFromEndpoint() == null ? "" : exchange.getFromEndpoint().getEndpointUri();
        if (!uri.startsWith("spring-rabbitmq:")) {
            GenericSource.fail(exchange, "given_back", "the source is not open: nothing took the message");
        }
    }
}
