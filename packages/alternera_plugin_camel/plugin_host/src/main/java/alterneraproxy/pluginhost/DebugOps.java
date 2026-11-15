package alterneraproxy.pluginhost;

import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

/**
 * Operations that make the host misbehave on purpose, offered only with
 * {@code --debug-ops}: the proxy's tests use them to check that a crash,
 * a slow call or a broken frame never reaches further than the host.
 */
final class DebugOps {
    private final Channel channel;

    DebugOps(Channel channel) {
        this.channel = channel;
    }

    static List<Map<String, Object>> catalogue() {
        return List.of(
                op("debug.echo", "Answers with its input."),
                op("debug.body", "Over HTTP: answers with the body it was sent, with its content type."),
                op("debug.pid", "Answers with the host's OS pid."),
                op("debug.sleep", "Sleeps input.ms milliseconds, then answers.",
                        input("ms", false, "Milliseconds to sleep; 1000 when left out.")),
                op("debug.exit", "Halts the JVM with status input.code.",
                        input("code", false, "The exit status; 1 when left out.")),
                op("debug.garbage", "Writes bytes that are not a frame."),
                op("debug.oversize", "Writes a frame header announcing input.bytes bytes.",
                        input("bytes", false, "The length the header announces; the largest int when left out.")),
                op("debug.stdout", "Writes to the real stdout (fd 1), then answers."));
    }

    // An operation with no inputs declares none: the catalogue lists only
    // what an operation says it takes (a route's are read from it instead).
    private static Map<String, Object> op(String name, String description, Map<?, ?>... inputs) {
        if (inputs.length == 0) return Map.of("name", name, "description", description, "route", "");
        return Map.of("name", name, "description", description, "route", "", "inputs", List.of(inputs));
    }

    private static Map<String, Object> input(String name, boolean required, String description) {
        return Map.of("name", name, "as", "field", "required", required, "description", description);
    }

    Object run(String op, Object input) throws Exception {
        Map<?, ?> args = input instanceof Map<?, ?> m ? m : Map.of();
        switch (op) {
            case "debug.echo":
                return input;
            case "debug.pid":
                return ProcessHandle.current().pid();
            case "debug.sleep":
                Thread.sleep(number(args, "ms", 1000));
                return "slept";
            case "debug.exit":
                Runtime.getRuntime().halt((int) number(args, "code", 1));
                return null;
            case "debug.garbage":
                channel.writeRaw("this is not a frame\n".getBytes(StandardCharsets.UTF_8));
                return "sent";
            case "debug.oversize":
                channel.writeRaw(ByteBuffer.allocate(4).putInt((int) number(args, "bytes", Integer.MAX_VALUE)).array());
                return "sent";
            case "debug.stdout":
                writeStdout("plain text on fd 1, which is not the channel\n");
                return "written";
            default:
                throw new IllegalArgumentException("no debug operation " + op);
        }
    }

    private static void writeStdout(String text) throws IOException {
        @SuppressWarnings("resource") // fd 1 belongs to the process
        FileOutputStream stdout = new FileOutputStream(FileDescriptor.out);
        stdout.write(text.getBytes(StandardCharsets.UTF_8));
        stdout.flush();
    }

    private static long number(Map<?, ?> args, String key, long fallback) {
        return args.get(key) instanceof Number n ? n.longValue() : fallback;
    }
}
