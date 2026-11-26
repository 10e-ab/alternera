package alterneraproxy.pluginhost;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;

/**
 * The channel to the proxy: fds 3 (in) and 4 (out), which the BEAM opens for
 * a port started with {@code :nouse_stdio}. Stdout and stderr stay free for
 * logs, so a library that prints cannot corrupt a frame.
 *
 * <p>A frame is a 4-byte big-endian length (of what follows), a 1-byte type,
 * an 8-byte call id and the payload, JSON for every type that has one. The
 * id travels outside the payload so the proxy's Host process can route a
 * reply without decoding it.
 */
final class Channel {
    static final int HEADER = 9;

    static final byte HELLO = 1;
    static final byte CALL = 2;
    static final byte REPLY = 3;
    static final byte CANCEL = 4;
    static final byte PING = 5;
    static final byte PONG = 6;
    /** Proxy to host: read the routes again. The host answers with a {@link #CATALOGUE} of the same id. */
    static final byte RELOAD = 7;
    /** Host to proxy: the operations after a reload, of the reload's id, or of id 0 after a watched change. */
    static final byte CATALOGUE = 8;
    /**
     * Proxy to host: a written route document ({@link WrittenRoutes}). The
     * host answers with a {@link #REPLY} of the same id.
     */
    static final byte DEFINE = 9;
    /**
     * Proxy to host: check a written document without defining it, {@code
     * {"tenant","text","values","entry"}}, answered with a {@link #REPLY}.
     */
    static final byte CHECK = 10;
    /**
     * Proxy to host: what the editor completes in a written document
     * ({@link WrittenVocabulary}), an empty payload, answered with a {@link
     * #REPLY}.
     */
    static final byte VOCABULARY = 11;
    /**
     * Proxy to host: a listed disk data source's tables, columns or
     * procedures ({@link WrittenDatabases}), {@code {"bean"}} with a {@code
     * "table"} or {@code "procedure"} of {@code {"schema","name"}}, answered
     * with a {@link #REPLY}.
     */
    static final byte DESCRIBE = 12;
    /**
     * Proxy to host, before the hello and only when the host's entry lists
     * tenant variables: their values, {@code {"values": {…}}}, which the
     * host's own routes read ({@link DiskVariables}). Not answered.
     */
    static final byte VARIABLES = 13;
    /**
     * Proxy to host: a source call on the frame channel, {@code {"source",
     * "verb", …}} with the verb's own keys ({@code open}, {@code settle},
     * {@code extend}, {@code close}), answered with a {@link #REPLY} whose
     * values are what the same call answers over HTTP ({@link Sources}).
     */
    static final byte SOURCE = 14;
    /**
     * Host to proxy, id 0, not answered: what a pushing source sends ({@link
     * Sources}), JSON {@code {"sink", "messages": […]}}, or {@code {"sink",
     * "closed": why}} when its session ended.
     */
    static final byte MESSAGES = 15;

    record Frame(byte type, long id, byte[] payload) {}

    private final DataInputStream in;
    private final DataOutputStream out;
    private final int maxFrame;

    Channel(int maxFrame) throws IOException {
        this.in = new DataInputStream(new BufferedInputStream(new FileInputStream("/dev/fd/3"), 1 << 16));
        this.out = new DataOutputStream(new BufferedOutputStream(new FileOutputStream("/dev/fd/4"), 1 << 16));
        this.maxFrame = maxFrame;
    }

    /** The next frame, or null at end of file: the proxy is gone. */
    Frame read() throws IOException {
        int len;
        try {
            len = in.readInt();
        } catch (EOFException e) {
            return null;
        }
        if (len < HEADER || len > maxFrame) {
            throw new IOException("frame length " + len + " outside " + HEADER + ".." + maxFrame);
        }
        byte type = in.readByte();
        long id = in.readLong();
        byte[] payload = new byte[len - HEADER];
        in.readFully(payload);
        return new Frame(type, id, payload);
    }

    synchronized void write(byte type, long id, byte[] payload) throws IOException {
        out.writeInt(HEADER + payload.length);
        out.writeByte(type);
        out.writeLong(id);
        out.write(payload);
        out.flush();
    }

    /** Bytes outside the framing, for the debug operations that test the proxy's guard. */
    synchronized void writeRaw(byte[] bytes) throws IOException {
        out.write(bytes);
        out.flush();
    }
}
