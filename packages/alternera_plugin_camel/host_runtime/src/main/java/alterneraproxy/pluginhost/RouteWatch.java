package alterneraproxy.pluginhost;

import java.io.IOException;
import java.nio.file.FileSystems;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardWatchEventKinds;
import java.nio.file.WatchKey;
import java.nio.file.WatchService;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.TimeUnit;

/**
 * Reloads the routes when their files change ({@code --watch}): the
 * directories of the {@code file:} route patterns are watched, and a change
 * followed by {@value #QUIET_MS} ms without another runs {@code reload}
 * once, so an editor's save of several files is one reload. A pattern that
 * is not on the file system ({@code classpath:}) is not watched.
 */
final class RouteWatch {
    static final long QUIET_MS = 300;

    private RouteWatch() {}

    /** Starts the watch on a daemon thread; logs and returns when nothing can be watched. */
    static void start(List<String> patterns, Runnable reload) {
        Set<Path> dirs = new LinkedHashSet<>();
        for (String pattern : patterns) {
            Path dir = directory(pattern);
            if (dir != null && Files.isDirectory(dir)) dirs.add(dir);
            else System.err.println("plugin host: --watch cannot follow " + pattern + ", not a file: pattern in a directory");
        }
        if (dirs.isEmpty()) return;

        WatchService watch;
        try {
            watch = FileSystems.getDefault().newWatchService();
            for (Path dir : dirs) {
                dir.register(watch, StandardWatchEventKinds.ENTRY_CREATE, StandardWatchEventKinds.ENTRY_MODIFY,
                        StandardWatchEventKinds.ENTRY_DELETE);
            }
        } catch (IOException e) {
            System.err.println("plugin host: --watch could not start: " + e);
            return;
        }
        System.err.println("plugin host: watching " + dirs + " for route changes");

        Thread thread = new Thread(() -> {
            try {
                while (true) {
                    WatchKey key = watch.take();
                    drain(key);
                    // Quiet for QUIET_MS: one reload for a burst of writes.
                    WatchKey more;
                    while ((more = watch.poll(QUIET_MS, TimeUnit.MILLISECONDS)) != null) drain(more);
                    reload.run();
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }, "route-watch");
        thread.setDaemon(true);
        thread.start();
    }

    private static void drain(WatchKey key) {
        key.pollEvents();
        key.reset();
    }

    // file:/a/b/*.yaml → /a/b; file:/a/b/c.yaml → /a/b; file:/a/b → /a/b.
    static Path directory(String pattern) {
        if (!pattern.startsWith("file:")) return null;
        String path = pattern.substring("file:".length());
        int wild = indexOfWildcard(path);
        if (wild >= 0) path = path.substring(0, Math.max(path.lastIndexOf('/', wild), 0));
        Path p = Path.of(path.isEmpty() ? "/" : path).toAbsolutePath().normalize();
        return Files.isDirectory(p) ? p : p.getParent();
    }

    private static int indexOfWildcard(String path) {
        int star = path.indexOf('*');
        int question = path.indexOf('?');
        if (star < 0) return question;
        if (question < 0) return star;
        return Math.min(star, question);
    }
}
