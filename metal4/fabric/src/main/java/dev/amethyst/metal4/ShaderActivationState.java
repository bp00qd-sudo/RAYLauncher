package dev.amethyst.metal4;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.channels.Channels;
import java.nio.channels.FileChannel;
import java.nio.channels.OverlappingFileLockException;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.time.Duration;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Objects;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;

import static java.nio.file.StandardCopyOption.ATOMIC_MOVE;
import static java.nio.file.StandardCopyOption.REPLACE_EXISTING;
import static java.nio.file.StandardOpenOption.CREATE;
import static java.nio.file.StandardOpenOption.TRUNCATE_EXISTING;
import static java.nio.file.StandardOpenOption.WRITE;

/**
 * Persists the single active renderer's startup attempt and per-pack history. The render owner
 * reserves a generation before starting work and calls the drain transitions only after related
 * CPU and GPU work has finished. Closing the store alone preserves any unconfirmed attempt.
 */
public final class ShaderActivationState implements AutoCloseable {
    private static final int MAGIC = 0x414D5331; // AMS1
    private static final int REQUIRED_PRESENTATIONS = 120;
    private static final long REQUIRED_WORLD_NANOS = Duration.ofSeconds(10).toNanos();
    private static final Status NEW_PACK = new Status(false, 0, false);

    public enum Mode { METAL4, IRIS }

    public record Key(String instance, Mode mode, String packId, String contentHash, String preset) {
        public Key {
            requireLabel(instance);
            Objects.requireNonNull(mode, "mode");
            requireLabel(packId);
            requireLabel(contentHash);
            requireLabel(preset);
        }

        private static void requireLabel(String label) {
            if (label == null || label.isBlank() || label.length() > 4096) {
                throw new IllegalArgumentException("Invalid shader activation key component");
            }
        }
    }

    public record Status(boolean verified, int interruptions, boolean loadingFailed) {
        public boolean quarantined() {
            return loadingFailed || interruptions >= (verified ? 2 : 1);
        }
    }

    public record Attempt(Key key, UUID generation) {}

    private enum Stage { TITLE_PRELOAD, TITLE_IDLE, WORLD, FAILED_DRAIN }

    private record Snapshot(Map<Key, Status> history, Attempt pending) {}

    private final Path file;
    private final FileChannel lockFile;
    private final Optional<Attempt> recoveredAttempt;
    private Snapshot snapshot;
    private Attempt active;
    private Stage stage;
    private boolean closed;

    private final Set<Long> presentations = new HashSet<>();
    private boolean prewarmed;
    private boolean foregroundWorld;
    private boolean observed;
    private long lastObservation;
    private long worldNanos;

    private ShaderActivationState(Path file, FileChannel lockFile) throws IOException {
        this.file = file;
        this.lockFile = lockFile;
        snapshot = readSnapshot();
        recoveredAttempt = Optional.ofNullable(snapshot.pending());
        if (snapshot.pending() != null) {
            Key key = snapshot.pending().key();
            Status old = status(key);
            int interruptions = old.interruptions() == Integer.MAX_VALUE
                ? Integer.MAX_VALUE : old.interruptions() + 1;
            saveStatus(key, new Status(old.verified(), interruptions, old.loadingFailed()), null);
        }
    }

    /** Opens the store and atomically charges any leftover attempt exactly once. */
    public static ShaderActivationState open(Path file) throws IOException {
        Path absolute = file.toAbsolutePath().normalize();
        Files.createDirectories(absolute.getParent());
        Path canonical = absolute.getParent().toRealPath().resolve(absolute.getFileName());
        Path lockPath = canonical.resolveSibling(canonical.getFileName() + ".lock");
        FileChannel lock = FileChannel.open(lockPath, CREATE, WRITE);
        try {
            if (lock.tryLock() == null) throw new IOException("Shader activation state is already open");
            return new ShaderActivationState(canonical, lock);
        } catch (OverlappingFileLockException exception) {
            lock.close();
            throw new IOException("Shader activation state is already open", exception);
        } catch (IOException | RuntimeException exception) {
            try {
                lock.close();
            } catch (IOException closeError) {
                exception.addSuppressed(closeError);
            }
            throw exception;
        }
    }

    /** Lets the launcher display the interrupted load notice for this startup. */
    public Optional<Attempt> recoveredAttempt() {
        return recoveredAttempt;
    }

    public synchronized Status status(Key key) {
        return snapshot.history().getOrDefault(key, NEW_PACK);
    }

    /** Reserves title preloading. The caller can explicitly retry a quarantined selection. */
    public synchronized Optional<Attempt> begin(Key key, boolean manualRetry) throws IOException {
        ensureOpen();
        if (active != null) throw new IllegalStateException("Drain the active shader generation first");
        Objects.requireNonNull(key, "key");
        if (status(key).quarantined() && !manualRetry) return Optional.empty();
        return Optional.of(reserve(key, Stage.TITLE_PRELOAD));
    }

    /** Clears the marker on the idle title screen after preload or world work has drained. */
    public synchronized boolean titleIdleAfterDrain(Attempt attempt) throws IOException {
        if (!isActive(attempt) || (stage != Stage.TITLE_PRELOAD && stage != Stage.WORLD)) return false;
        if (snapshot.pending() != null) save(new Snapshot(snapshot.history(), null));
        stage = Stage.TITLE_IDLE;
        resetObservation();
        return true;
    }

    /** Reserves a new generation before starting world work following title preload. */
    public synchronized Optional<Attempt> enterWorld(Attempt idle) throws IOException {
        if (!isActive(idle) || stage != Stage.TITLE_IDLE) return Optional.empty();
        return Optional.of(reserve(idle.key(), Stage.WORLD));
    }

    /** Replaces the generation in one write after draining it. Reloading preserves retry history. */
    public synchronized Optional<Attempt> reloadAfterDrain(Attempt old, Key key, boolean manualRetry) throws IOException {
        if (!isActive(old) || stage == Stage.FAILED_DRAIN) return Optional.empty();
        Objects.requireNonNull(key, "key");
        boolean samePack = old.key().equals(key);
        if (!samePack && status(key).quarantined() && !manualRetry) {
            finishAfterDrain(old);
            return Optional.empty();
        }

        Attempt attempt = new Attempt(key, UUID.randomUUID());
        if (samePack) {
            save(new Snapshot(snapshot.history(), attempt));
        } else {
            saveStatus(old.key(), clearedStatus(old.key()), attempt);
        }
        activate(attempt, stage == Stage.WORLD ? Stage.WORLD : Stage.TITLE_PRELOAD);
        return Optional.of(attempt);
    }

    /** Records completion of the mandatory warmup for this world generation. */
    public synchronized void prewarmSucceeded(Attempt attempt, long nanos) {
        if (isActive(attempt) && stage == Stage.WORLD && !prewarmed && advanceObservation(nanos)) {
            prewarmed = true;
        }
    }

    /** Supplies ordered timestamps on the same monotonic clock as warmup and presentation callbacks. */
    public synchronized boolean setForegroundWorld(Attempt attempt, boolean rendering, long nanos) throws IOException {
        if (!isObserving(attempt) || !advanceObservation(nanos)) return false;
        foregroundWorld = rendering;
        return verifyWhenReady(attempt);
    }

    /** The presenter calls this only after a real world frame in this generation reached the display. */
    public synchronized boolean presentedRealWorldFrame(Attempt attempt, long frameId, long nanos) throws IOException {
        if (!isObserving(attempt) || !prewarmed || !foregroundWorld || !advanceObservation(nanos)) return false;
        if (presentations.size() < REQUIRED_PRESENTATIONS) presentations.add(frameId);
        return verifyWhenReady(attempt);
    }

    /** Immediately records an explicit compilation or pipeline failure before fallback. */
    public synchronized boolean loadingFailed(Attempt attempt) throws IOException {
        if (!isActive(attempt) || stage == Stage.TITLE_IDLE || stage == Stage.FAILED_DRAIN) return false;
        Status old = status(attempt.key());
        saveStatus(attempt.key(), new Status(old.verified(), old.interruptions(), true), null);
        stage = Stage.FAILED_DRAIN;
        return true;
    }

    /** Graceful deactivation or exit. An explicit load failure remains eligible for manual retry. */
    public synchronized boolean finishAfterDrain(Attempt attempt) throws IOException {
        if (!isActive(attempt)) return false;
        if (stage != Stage.FAILED_DRAIN) saveStatus(attempt.key(), clearedStatus(attempt.key()), null);
        active = null;
        stage = null;
        resetObservation();
        return true;
    }

    private boolean isActive(Attempt attempt) {
        ensureOpen();
        return active != null && active.equals(attempt);
    }

    private boolean isObserving(Attempt attempt) {
        return isActive(attempt) && stage == Stage.WORLD && snapshot.pending() != null;
    }

    private boolean advanceObservation(long nanos) {
        if (observed) {
            long elapsed = nanos - lastObservation;
            if (elapsed < 0) return false;
            if (prewarmed && foregroundWorld) {
                worldNanos += Math.min(elapsed, REQUIRED_WORLD_NANOS - worldNanos);
            }
        }
        observed = true;
        lastObservation = nanos;
        return true;
    }

    private boolean verifyWhenReady(Attempt attempt) throws IOException {
        if (worldNanos < REQUIRED_WORLD_NANOS || presentations.size() < REQUIRED_PRESENTATIONS) return false;
        saveStatus(attempt.key(), new Status(true, 0, false), null);
        resetObservation();
        return true;
    }

    private Attempt reserve(Key key, Stage next) throws IOException {
        Attempt attempt = new Attempt(key, UUID.randomUUID());
        save(new Snapshot(snapshot.history(), attempt));
        activate(attempt, next);
        return attempt;
    }

    private void activate(Attempt attempt, Stage next) {
        active = attempt;
        stage = next;
        resetObservation();
    }

    private void resetObservation() {
        presentations.clear();
        prewarmed = false;
        foregroundWorld = false;
        observed = false;
        worldNanos = 0;
    }

    private Status clearedStatus(Key key) {
        return new Status(status(key).verified(), 0, false);
    }

    private void saveStatus(Key key, Status value, Attempt pending) throws IOException {
        Map<Key, Status> history = new HashMap<>(snapshot.history());
        if (value.equals(NEW_PACK)) {
            history.remove(key);
        } else {
            history.put(key, value);
        }
        save(new Snapshot(history, pending));
    }

    private Snapshot readSnapshot() throws IOException {
        try (DataInputStream input = new DataInputStream(Files.newInputStream(file))) {
            if (input.readInt() != MAGIC) throw new IOException("Unsupported shader activation state format");
            Map<Key, Status> history = new HashMap<>();
            int records = input.readInt();
            if (records < 0) throw new IOException("Invalid shader activation record count");
            for (int record = 0; record < records; record++) {
                Key key = readKey(input);
                Status status = new Status(input.readBoolean(), input.readInt(), input.readBoolean());
                if (status.interruptions() < 0 || history.put(key, status) != null) {
                    throw new IOException("Invalid shader activation history");
                }
            }
            Attempt pending = input.readBoolean()
                ? new Attempt(readKey(input), new UUID(input.readLong(), input.readLong())) : null;
            if (input.read() != -1) throw new IOException("Unexpected data in shader activation state");
            return new Snapshot(history, pending);
        } catch (NoSuchFileException exception) {
            return new Snapshot(Map.of(), null);
        } catch (IllegalArgumentException exception) {
            throw new IOException("Invalid shader activation key", exception);
        }
    }

    private static Key readKey(DataInputStream input) throws IOException {
        return new Key(input.readUTF(), Mode.valueOf(input.readUTF()), input.readUTF(), input.readUTF(), input.readUTF());
    }

    private static void writeKey(DataOutputStream output, Key key) throws IOException {
        output.writeUTF(key.instance());
        output.writeUTF(key.mode().name());
        output.writeUTF(key.packId());
        output.writeUTF(key.contentHash());
        output.writeUTF(key.preset());
    }

    private void save(Snapshot next) throws IOException {
        Path temporary = Files.createTempFile(file.getParent(), "shader-activation-", ".tmp");
        try {
            try (FileChannel channel = FileChannel.open(temporary, WRITE, TRUNCATE_EXISTING);
                 DataOutputStream output = new DataOutputStream(Channels.newOutputStream(channel))) {
                output.writeInt(MAGIC);
                output.writeInt(next.history().size());
                for (Map.Entry<Key, Status> entry : next.history().entrySet()) {
                    writeKey(output, entry.getKey());
                    Status status = entry.getValue();
                    output.writeBoolean(status.verified());
                    output.writeInt(status.interruptions());
                    output.writeBoolean(status.loadingFailed());
                }
                Attempt pending = next.pending();
                output.writeBoolean(pending != null);
                if (pending != null) {
                    writeKey(output, pending.key());
                    output.writeLong(pending.generation().getMostSignificantBits());
                    output.writeLong(pending.generation().getLeastSignificantBits());
                }
                output.flush();
                channel.force(true);
            }
            Files.move(temporary, file, ATOMIC_MOVE, REPLACE_EXISTING);
            snapshot = next;
        } finally {
            Files.deleteIfExists(temporary);
        }
    }

    private void ensureOpen() {
        if (closed) throw new IllegalStateException("Shader activation state is closed");
    }

    @Override
    public synchronized void close() throws IOException {
        closed = true;
        lockFile.close();
    }
}
