package alterneraproxy.pluginhost;

import com.rabbitmq.client.Channel;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.Function;
import org.apache.camel.Exchange;
import org.apache.camel.Message;

/**
 * A {@code spring-rabbitmq} consumer as a source. Each delivery is settled
 * on its own channel, by its delivery tag, which the component puts on the
 * exchange ({@code CamelSpringRabbitmqChannel}, {@code
 * CamelSpringRabbitmqDeliveryTag}): ack is {@code basicAck}, reject {@code
 * basicNack} without requeue (the queue's dead-letter exchange, if it has
 * one, else dropped), requeue {@code basicNack} with requeue (RabbitMQ
 * redelivers at once, marked redelivered).
 *
 * <p>The route must consume with {@code acknowledgeMode=MANUAL} and {@code
 * asyncConsumer=true}: with the default AUTO an async consumer acks a
 * delivery on arrival, so a parked one would be lost, and a sync consumer
 * holds a listener thread per parked delivery, so only one ever parks. It
 * must set {@code prefetchCount}, the bound on what parks.
 */
final class RabbitMqSource implements SourceKind {
    private static final String CHANNEL = "CamelSpringRabbitmqChannel";
    private static final String DELIVERY_TAG = "CamelSpringRabbitmqDeliveryTag";
    private static final String REDELIVERED = "CamelSpringRabbitmqRedelivered";
    private static final String MESSAGE_ID = "CamelSpringRabbitmqMessageId";
    private static final String TIMESTAMP = "CamelSpringRabbitmqTimestamp";
    // A quorum queue counts a message's earlier deliveries.
    private static final String DELIVERY_COUNT = "x-delivery-count";
    // The component's headers a message's attributes carry, by the name they carry them under.
    private static final Map<String, String> FACTS = Map.of(
            "rabbitmq.exchange", "CamelSpringRabbitmqExchangeName",
            "rabbitmq.routing_key", "CamelSpringRabbitmqRoutingKey",
            "rabbitmq.redelivered", REDELIVERED,
            "rabbitmq.delivery_tag", DELIVERY_TAG,
            "rabbitmq.content_type", "CamelSpringRabbitmqContentType",
            "rabbitmq.correlation_id", "CamelSpringRabbitmqCorrelationId",
            "rabbitmq.reply_to", "CamelSpringRabbitmqReplyTo",
            "rabbitmq.type", "CamelSpringRabbitmqType",
            "rabbitmq.app_id", "CamelSpringRabbitmqAppId",
            "rabbitmq.priority", "CamelSpringRabbitmqPriority");

    @Override
    public String scheme() {
        return "spring-rabbitmq";
    }

    @Override
    public String refusal(Function<String, Object> option) {
        if (!"MANUAL".equalsIgnoreCase(text(option.apply("acknowledgeMode")))) {
            return "a RabbitMQ source's route consumes with acknowledgeMode=MANUAL: with the default AUTO "
                    + "a parked message is acked on arrival and lost";
        }
        if (!"true".equalsIgnoreCase(text(option.apply("asyncConsumer")))) {
            return "a RabbitMQ source's route consumes with asyncConsumer=true: a sync consumer parks "
                    + "one message at a time";
        }
        if (prefetch(option) < 1) {
            return "a RabbitMQ source's route sets prefetchCount, the most messages it holds unsettled: "
                    + "prefetchCount={{alternera:source:prefetch}} takes the schedule's";
        }
        return null;
    }

    @Override
    public int prefetch(Function<String, Object> option) {
        try {
            return Integer.parseInt(text(option.apply("prefetchCount")).trim());
        } catch (RuntimeException e) {
            return -1;
        }
    }

    private static String text(Object value) {
        return value == null ? "" : value.toString();
    }

    @Override
    public void ack(Exchange exchange) throws Exception {
        channel(exchange).basicAck(tag(exchange), false);
    }

    @Override
    public void reject(Exchange exchange) throws Exception {
        channel(exchange).basicNack(tag(exchange), false, false);
    }

    @Override
    public void requeue(Exchange exchange) throws Exception {
        channel(exchange).basicNack(tag(exchange), false, true);
    }

    @Override
    public boolean alive(Exchange exchange) {
        Channel channel = exchange.getProperty(CHANNEL, Channel.class);
        return channel != null && channel.isOpen();
    }

    private static Channel channel(Exchange exchange) {
        Channel channel = exchange.getProperty(CHANNEL, Channel.class);
        if (channel == null) throw new IllegalStateException("the delivery carries no channel to settle on");
        return channel;
    }

    private static long tag(Exchange exchange) {
        Long tag = exchange.getMessage().getHeader(DELIVERY_TAG, Long.class);
        if (tag == null) throw new IllegalStateException("the delivery carries no delivery tag");
        return tag;
    }

    @Override
    public String id(Exchange exchange) {
        return exchange.getMessage().getHeader(MESSAGE_ID, String.class);
    }

    @Override
    public Integer receiveCount(Exchange exchange) {
        Message message = exchange.getMessage();
        Long earlier = message.getHeader(DELIVERY_COUNT, Long.class);
        if (earlier != null && earlier >= 0) return (int) Math.min(earlier + 1, Integer.MAX_VALUE);
        return Boolean.TRUE.equals(message.getHeader(REDELIVERED, Boolean.class)) ? 2 : 1;
    }

    @Override
    public Long sentAt(Exchange exchange) {
        Object timestamp = exchange.getMessage().getHeader(TIMESTAMP);
        if (timestamp instanceof Date date) return date.getTime();
        if (timestamp instanceof Number number) return number.longValue();
        return null;
    }

    @Override
    public Map<String, String> facts(Exchange exchange) {
        Map<String, String> facts = new LinkedHashMap<>();
        Message message = exchange.getMessage();
        FACTS.forEach((name, header) -> {
            Object value = message.getHeader(header);
            if (value instanceof CharSequence || value instanceof Number || value instanceof Boolean) {
                facts.put(name, value.toString());
            }
        });
        return facts;
    }
}
