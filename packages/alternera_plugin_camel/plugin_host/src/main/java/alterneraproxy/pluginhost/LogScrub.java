package alterneraproxy.pluginhost;

import java.io.ByteArrayOutputStream;
import java.io.OutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Takes the written definitions' secret values out of the host's log. A
 * route that logs, or sends to a {@code log:} endpoint whose name holds a
 * {@code {{secret.NAME}}}, prints the value: Camel's log component names
 * its logger after the endpoint. The host's stdout and stderr (the log
 * file the proxy opened) go through {@link #wrap}, which holds the bytes of
 * a line until its newline and writes it with the secrets of every
 * definition held and every check running replaced by their references
 * ({@link Scrubber}). Flushing does not cut a line, so a value written in
 * two pieces is still matched whole. A line longer than {@value #MAX_LINE}
 * bytes is written in parts, cut between characters, so a secret across
 * such a cut could stay; a line still open when the host exits is lost.
 */
final class LogScrub {
    static final int MAX_LINE = 64 * 1024;

    private static final Map<Object, Scrubber> LIVE = new ConcurrentHashMap<>();
    private static volatile Scrubber all = Scrubber.NONE;

    private LogScrub() {}

    /** Scrubs the log of {@code scrubber}'s secrets while {@code owner} holds them. */
    static void put(Object owner, Scrubber scrubber) {
        if (scrubber.isEmpty()) return;
        LIVE.put(owner, scrubber);
        rebuild();
    }

    static void remove(Object owner) {
        if (LIVE.remove(owner) != null) rebuild();
    }

    /**
     * {@code text} with the secrets of every definition held and every
     * check running replaced: for a message whose definition is not known
     * where it is written (a call's unexpected failure).
     */
    static String scrub(String text) {
        return all.scrub(text);
    }

    private static synchronized void rebuild() {
        all = Scrubber.union(LIVE.values());
    }

    /** {@code out}, each line scrubbed before it reaches it. */
    static PrintStream wrap(PrintStream out) {
        // No autoflush: PrintStream would flush after every piece it
        // writes, and a flush must not cut a line.
        return new PrintStream(new Lines(out), false, StandardCharsets.UTF_8);
    }

    private static final class Lines extends OutputStream {
        private final PrintStream out;
        private final ByteArrayOutputStream line = new ByteArrayOutputStream();

        Lines(PrintStream out) {
            this.out = out;
        }

        @Override
        public synchronized void write(int b) {
            // Past the limit, cut before a byte that starts a character.
            if (line.size() >= MAX_LINE && (b & 0xC0) != 0x80) emit();
            line.write(b);
            if (b == '\n') emit();
        }

        @Override
        public synchronized void write(byte[] bytes, int offset, int length) {
            int end = offset + length;
            int start = offset;
            for (int i = offset; i < end; i++) {
                if (bytes[i] == '\n') {
                    append(bytes, start, i + 1 - start);
                    emit();
                    start = i + 1;
                }
            }
            append(bytes, start, end - start);
        }

        // Bytes with no newline among them, cut at the limit.
        private void append(byte[] bytes, int offset, int length) {
            for (int i = offset; i < offset + length; ) {
                int room = Math.max(MAX_LINE - line.size(), 0);
                if (room == 0) {
                    write(bytes[i++]);
                    continue;
                }
                int n = Math.min(room, offset + length - i);
                line.write(bytes, i, n);
                i += n;
            }
        }

        @Override
        public synchronized void flush() {
            out.flush();
        }

        private void emit() {
            if (line.size() == 0) return;
            Scrubber scrubber = all;
            if (scrubber.isEmpty()) {
                out.write(line.toByteArray(), 0, line.size());
            } else {
                out.print(scrubber.scrub(line.toString(StandardCharsets.UTF_8)));
            }
            out.flush();
            line.reset();
        }

        @Override
        public synchronized void close() {
            emit();
            out.flush();
        }
    }
}
