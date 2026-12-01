package alterneraproxy.pluginhost;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.Function;
import org.apache.camel.Exchange;
import org.apache.camel.Message;

/**
 * Any consumer but RabbitMQ's as a source: the message is settled by how its
 * exchange completes, which is what every Camel consumer understands. An
 * {@code ack} completes the exchange as done, so the consumer commits it (a
 * file is moved or deleted, a Kafka offset committed, a JMS session
 * committed); a {@code reject} and a {@code retry}, each once its delay is
 * over, and a give-back complete it failed, with a {@link SourceVerdictException} and the
 * verdict in the exchange property {@value SourceVerdictException#PROPERTY},
 * so the route's error handling decides (a dead letter channel, a {@code
 * moveFailed}, a rollback). A delay is kept on the host, the exchange
 * uncompleted, as for RabbitMQ.
 *
 * <p>There is no broker channel to watch: a delivery is alive until its
 * exchange completes. The consumer bounds what parks as it bounds its
 * in-flight exchanges (a sync consumer, such as {@code file} or {@code
 * timer}, has one per consumer thread); past the endpoint's {@code
 * maxParked} a delivery is given back as it parks. A pulled one that waited
 * past {@code maxParkedMs} is given back on its own, the session left open;
 * a pushed one waits for the proxy's credit however long that takes, since
 * it waits for runs that are under way, and giving it back would fail it
 * unrun.
 */
final class GenericSource implements SourceKind {
    private final String scheme;

    GenericSource(String scheme) {
        this.scheme = scheme;
    }

    @Override
    public String scheme() {
        return scheme;
    }

    @Override
    public String refusal(Function<String, Object> option) {
        return null;
    }

    @Override
    public int prefetch(Function<String, Object> option) {
        return -1;
    }

    @Override
    public void ack(Exchange exchange) {
        exchange.setProperty(SourceVerdictException.PROPERTY, "ack");
    }

    @Override
    public void reject(Exchange exchange) {
        fail(exchange, "reject", "the trigger's run rejected the message");
    }

    // A failed exchange is read again unless the route sets it aside: the
    // reject waits its delay, so a route without that does not loop.
    @Override
    public boolean rejectWaits() {
        return true;
    }

    @Override
    public void requeue(Exchange exchange) {
        fail(exchange, "retry", "the trigger's run asks for the message again");
    }

    @Override
    public void giveBack(Exchange exchange) {
        fail(exchange, "given_back", "the source gave the message back unsettled");
    }

    static void fail(Exchange exchange, String verdict, String message) {
        exchange.setProperty(SourceVerdictException.PROPERTY, verdict);
        exchange.setException(new SourceVerdictException(verdict, message));
    }

    // Failing one exchange counts nothing against the others.
    @Override
    public boolean closesToGiveBack() {
        return false;
    }

    @Override
    public boolean alive(Exchange exchange) {
        return true;
    }

    @Override
    public String id(Exchange exchange) {
        return exchange.getMessage().getMessageId();
    }

    @Override
    public Integer receiveCount(Exchange exchange) {
        Message message = exchange.getMessage();
        // JMS counts a message's deliveries itself.
        Integer jms = message.getHeader("JMSXDeliveryCount", Integer.class);
        if (jms != null && jms > 0) return jms;
        Integer redelivered = message.getHeader(Exchange.REDELIVERY_COUNTER, Integer.class);
        return redelivered != null && redelivered >= 0 ? redelivered + 1 : null;
    }

    @Override
    public Long sentAt(Exchange exchange) {
        Long at = exchange.getMessage().getHeader(Exchange.MESSAGE_TIMESTAMP, Long.class);
        return at != null && at > 0 ? at : null;
    }

    /**
     * The component, and the component's own headers ({@code Camel…}, such as
     * {@code CamelFileName}), which the message's attributes otherwise leave
     * out: for most consumers they are what says where a message came from.
     */
    @Override
    public Map<String, String> facts(Exchange exchange) {
        Map<String, String> facts = new LinkedHashMap<>();
        facts.put("camel.component", scheme);
        exchange.getMessage().getHeaders().forEach((name, value) -> {
            if (name.startsWith("Camel")
                    && (value instanceof CharSequence || value instanceof Number || value instanceof Boolean)) {
                facts.put(name, value.toString());
            }
        });
        return facts;
    }
}
