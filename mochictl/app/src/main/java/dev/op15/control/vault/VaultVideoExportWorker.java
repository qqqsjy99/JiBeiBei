package dev.op15.control.vault;

import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;
import android.media.MediaExtractor;
import android.system.Os;
import android.system.StructStatVfs;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedReader;
import java.io.EOFException;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

import javax.crypto.Cipher;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * Exports OPLUS private-vault videos as ordinary playable files.
 *
 * The parent process stays uid 0 so it can write to the removable volume.
 * A separate helper process assumes the vault application uid only long enough
 * to unwrap the file AES key through Android Keystore.
 */
public final class VaultVideoExportWorker {
    private static final String JOURNAL = ".op15-vault-videos.tsv";
    private static final int ENCRYPTED_PREFIX = 1024;
    private static final int BUFFER_SIZE = 1 << 20;

    private static final class Item {
        final long id;
        final String displayName;
        final String originalPath;
        final String rootPath;
        final String sourcePath;
        final long originalSize;
        final long sourceSize;
        final long sourceModified;
        final int layout;
        final String mime;

        Item(
            long id,
            String displayName,
            String originalPath,
            String rootPath,
            String sourcePath,
            long originalSize,
            long sourceSize,
            long sourceModified,
            int layout,
            String mime
        ) {
            this.id = id;
            this.displayName = displayName;
            this.originalPath = originalPath;
            this.rootPath = rootPath;
            this.sourcePath = sourcePath;
            this.originalSize = originalSize;
            this.sourceSize = sourceSize;
            this.sourceModified = sourceModified;
            this.layout = layout;
            this.mime = mime;
        }
    }

    private static final class JournalEntry {
        final long id;
        final long sourceSize;
        final long sourceModified;
        final String relativePath;
        final long outputSize;

        JournalEntry(
            long id,
            long sourceSize,
            long sourceModified,
            String relativePath,
            long outputSize
        ) {
            this.id = id;
            this.sourceSize = sourceSize;
            this.sourceModified = sourceModified;
            this.relativePath = relativePath;
            this.outputSize = outputSize;
        }
    }

    private static final class Options {
        String mode = "";
        String database = "";
        String prefs = "";
        String target = "";
        String progress = "";
        int uid = -1;
        int limit = -1;
        boolean chain = false;
        int chainStartPc = 90;
        int chainEndPc = 99;
    }

    private static final class ProgressBase {
        final long doneKb;
        final long totalKb;
        final long processedKb;
        final long selectedKb;
        final long matchedKb;
        final long pendingKb;
        final int pc;
        final boolean ordinaryComplete;
        final boolean storageRebuild;

        ProgressBase(
            long doneKb,
            long totalKb,
            long processedKb,
            long selectedKb,
            long matchedKb,
            long pendingKb,
            int pc,
            boolean ordinaryComplete,
            boolean storageRebuild
        ) {
            this.doneKb = doneKb;
            this.totalKb = totalKb;
            this.processedKb = processedKb;
            this.selectedKb = selectedKb;
            this.matchedKb = matchedKb;
            this.pendingKb = pendingKb;
            this.pc = pc;
            this.ordinaryComplete = ordinaryComplete;
            this.storageRebuild = storageRebuild;
        }
    }

    private static final class ProgressReporter {
        final File file;
        final long selectedBytes;
        final long matchedBytes;
        final long writtenBefore;
        final long matchedItems;
        final long totalItems;
        final String displayName;
        final File target;
        final long startedAt;
        final Options options;
        final ProgressBase chainBase;
        long lastPublished;

        ProgressReporter(
            File file,
            long selectedBytes,
            long matchedBytes,
            long writtenBefore,
            long matchedItems,
            long totalItems,
            Item item,
            File target,
            long startedAt,
            Options options,
            ProgressBase chainBase
        ) {
            this.file = file;
            this.selectedBytes = selectedBytes;
            this.matchedBytes = matchedBytes;
            this.writtenBefore = writtenBefore;
            this.matchedItems = matchedItems;
            this.totalItems = totalItems;
            this.displayName = item.displayName;
            this.target = target;
            this.startedAt = startedAt;
            this.options = options;
            this.chainBase = chainBase;
            this.lastPublished = 0L;
        }

        void publish(long itemWrittenBytes, boolean force) {
            long now = System.currentTimeMillis();
            if (!force && now - lastPublished < 500L) return;
            long writtenThisRun = writtenBefore + itemWrittenBytes;
            long elapsed = Math.max(1L, now - startedAt);
            long speed = writtenThisRun * 1000L / elapsed;
            long pending = Math.max(0L, selectedBytes - matchedBytes);
            long remaining = Math.max(0L, pending - writtenThisRun);
            long eta = speed > 0 ? remaining / speed : 0L;
            try {
                writeProgress(
                    file,
                    selectedBytes,
                    matchedBytes,
                    writtenThisRun,
                    speed,
                    matchedItems,
                    totalItems,
                    "正在导出可播放视频原件",
                    "vault:" + displayName,
                    availableBytes(target),
                    eta,
                    "running",
                    options,
                    chainBase
                );
                lastPublished = now;
            } catch (IOException error) {
                System.err.println("cannot publish vault progress: " + error.getMessage());
            }
        }
    }

    private VaultVideoExportWorker() {}

    private static Options parseOptions(String[] args) {
        Options options = new Options();
        if (args.length == 0) return options;
        options.mode = args[0];
        for (int i = 1; i < args.length; i++) {
            String arg = args[i];
            int equals = arg.indexOf('=');
            if (equals < 1) continue;
            String key = arg.substring(0, equals);
            String value = arg.substring(equals + 1);
            switch (key) {
                case "db": options.database = value; break;
                case "prefs": options.prefs = value; break;
                case "target": options.target = value; break;
                case "progress": options.progress = value; break;
                case "uid": options.uid = Integer.parseInt(value); break;
                case "limit": options.limit = Integer.parseInt(value); break;
                case "chain": options.chain = "1".equals(value); break;
                case "start_pc": options.chainStartPc = Integer.parseInt(value); break;
                case "end_pc": options.chainEndPc = Integer.parseInt(value); break;
                default: break;
            }
        }
        options.chainStartPc = Math.max(0, Math.min(98, options.chainStartPc));
        options.chainEndPc = Math.max(options.chainStartPc + 1, Math.min(99, options.chainEndPc));
        return options;
    }

    private static String text(Cursor cursor, String column) {
        int index = cursor.getColumnIndex(column);
        if (index < 0 || cursor.isNull(index)) return "";
        return cursor.getString(index);
    }

    private static long number(Cursor cursor, String column, long fallback) {
        int index = cursor.getColumnIndex(column);
        if (index < 0 || cursor.isNull(index)) return fallback;
        return cursor.getLong(index);
    }

    private static List<Item> readItems(String databasePath) {
        List<Item> items = new ArrayList<>();
        SQLiteDatabase database = SQLiteDatabase.openDatabase(
            databasePath,
            null,
            SQLiteDatabase.OPEN_READONLY
        );
        try (Cursor cursor = database.rawQuery(
            "SELECT _id, _display_name, orignal_path, root_path, encryption_path, " +
                "orignal_size, cipher_layout_version, mime_type " +
                "FROM file " +
                "WHERE media_type=1 AND image_deleted=0 " +
                "AND IFNULL(fileRecycled,0)=0 AND IFNULL(deleted,0)=0 " +
                "AND encryption_path IS NOT NULL AND length(encryption_path)>0 " +
                "ORDER BY IFNULL(datetaken,0), _id",
            null
        )) {
            while (cursor.moveToNext()) {
                long id = number(cursor, "_id", -1);
                String sourcePath = text(cursor, "encryption_path");
                if (id < 0 || sourcePath.isEmpty()) continue;
                File source = new File(sourcePath);
                long size = source.isFile() ? source.length() : 0L;
                long modified = source.isFile() ? source.lastModified() : 0L;
                String display = text(cursor, "_display_name");
                String originalPath = text(cursor, "orignal_path");
                if (display.isEmpty()) display = new File(originalPath).getName();
                if (display.isEmpty()) display = "vault-video-" + id + ".mp4";
                int layout = (int) number(cursor, "cipher_layout_version", 1);
                if (layout != 1 && layout != 2) layout = 1;
                items.add(new Item(
                    id,
                    display,
                    originalPath,
                    text(cursor, "root_path"),
                    sourcePath,
                    number(cursor, "orignal_size", 0),
                    size,
                    modified,
                    layout,
                    text(cursor, "mime_type")
                ));
            }
        } finally {
            database.close();
        }
        return items;
    }

    private static Map<Long, JournalEntry> readJournal(File target) throws IOException {
        Map<Long, JournalEntry> entries = new HashMap<>();
        File journal = new File(target, JOURNAL);
        if (!journal.isFile()) return entries;
        try (BufferedReader reader = Files.newBufferedReader(
            journal.toPath(),
            StandardCharsets.UTF_8
        )) {
            String line;
            while ((line = reader.readLine()) != null) {
                String[] fields = line.split("\t", -1);
                if (fields.length != 5) continue;
                try {
                    long id = Long.parseLong(fields[0]);
                    entries.put(id, new JournalEntry(
                        id,
                        Long.parseLong(fields[1]),
                        Long.parseLong(fields[2]),
                        fields[3],
                        Long.parseLong(fields[4])
                    ));
                } catch (NumberFormatException ignored) {
                    // Ignore one incomplete journal tail after an unexpected power loss.
                }
            }
        }
        return entries;
    }

    private static boolean journalEntryValid(Item item, JournalEntry entry, File target) {
        if (entry == null || item.sourceSize <= 16 || entry.sourceSize != item.sourceSize) return false;
        if (entry.sourceModified != 0 && item.sourceModified != 0
            && entry.sourceModified != item.sourceModified) return false;
        File output = safeResolve(target, entry.relativePath);
        if (output == null || !output.isFile() || output.length() != entry.outputSize) return false;
        long expected = item.originalSize > 0 ? item.originalSize : item.sourceSize - 16L;
        return entry.outputSize == expected && hasVideoSignature(output);
    }

    private static boolean sourceReady(Item item) {
        return item.sourceSize > 16
            && item.originalSize >= 0
            && item.originalSize == item.sourceSize - 16L;
    }

    private static String sanitizeComponent(String raw) {
        String value = raw == null ? "" : raw;
        StringBuilder safe = new StringBuilder(value.length());
        for (int i = 0; i < value.length(); i++) {
            char ch = value.charAt(i);
            if (ch == '\\' || ch == '/' || ch == ':' || ch == '*' || ch == '?'
                || ch == '"' || ch == '<' || ch == '>' || ch == '|'
                || ch == '\t' || ch == '\r' || ch == '\n' || ch == 0) {
                safe.append('_');
            } else {
                safe.append(ch);
            }
        }
        value = safe.toString().trim();
        while (value.endsWith(".")) value = value.substring(0, value.length() - 1).trim();
        if (value.equals(".") || value.equals("..")) value = "";
        if (value.isEmpty()) value = "video";
        String upper = value.toUpperCase(Locale.ROOT);
        if (upper.matches("CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]")) value = "_" + value;
        return truncateUtf8(value, 180);
    }

    private static String truncateUtf8(String value, int maxBytes) {
        if (value.getBytes(StandardCharsets.UTF_8).length <= maxBytes) return value;
        String extension = "";
        int dot = value.lastIndexOf('.');
        if (dot > 0 && value.length() - dot <= 16) {
            extension = value.substring(dot);
            value = value.substring(0, dot);
        }
        while (!value.isEmpty()
            && (value + extension).getBytes(StandardCharsets.UTF_8).length > maxBytes) {
            value = value.substring(0, value.length() - 1);
        }
        if (value.isEmpty()) value = "video";
        return value + extension;
    }

    private static String preferredRelativePath(Item item) {
        String original = item.originalPath.replace('\\', '/');
        String root = item.rootPath.replace('\\', '/');
        while (root.endsWith("/")) root = root.substring(0, root.length() - 1);
        String relative = original;
        if (!root.isEmpty() && original.startsWith(root + "/")) {
            relative = original.substring(root.length() + 1);
        } else {
            relative = new File(original).getName();
        }
        List<String> parts = new ArrayList<>();
        String[] rawParts = relative.split("/");
        int start = Math.max(0, rawParts.length - 8);
        for (int i = start; i < rawParts.length; i++) {
            if (rawParts[i].isEmpty()) continue;
            parts.add(sanitizeComponent(rawParts[i]));
        }
        if (parts.isEmpty()) parts.add(sanitizeComponent(item.displayName));
        int last = parts.size() - 1;
        parts.set(last, sanitizeComponent(parts.get(last)));
        return String.join(File.separator, parts);
    }

    private static File safeResolve(File target, String relative) {
        try {
            if (relative.isEmpty() || relative.startsWith("/") || relative.contains("..")) return null;
            File root = target.getCanonicalFile();
            File candidate = new File(root, relative).getCanonicalFile();
            String rootPath = root.getPath() + File.separator;
            if (!candidate.getPath().equals(root.getPath())
                && !candidate.getPath().startsWith(rootPath)) return null;
            return candidate;
        } catch (IOException | SecurityException ignored) {
            return null;
        }
    }

    private static String uniqueRelativePath(
        File target,
        String preferred,
        Set<String> reserved
    ) throws IOException {
        String candidate = preferred;
        File output = safeResolve(target, candidate);
        int suffix = 2;
        while (output == null || output.exists() || reserved.contains(candidate)) {
            String fileName = new File(preferred).getName();
            String parent = new File(preferred).getParent();
            int dot = fileName.lastIndexOf('.');
            String stem = dot > 0 ? fileName.substring(0, dot) : fileName;
            String extension = dot > 0 ? fileName.substring(dot) : "";
            String numbered = stem + " (" + suffix + ")" + extension;
            candidate = parent == null ? numbered : parent + File.separator + numbered;
            output = safeResolve(target, candidate);
            suffix++;
            if (suffix > 100000) throw new IOException("cannot allocate unique vault output name");
        }
        return candidate;
    }

    private static byte[] readPrefix(File file, int length) throws IOException {
        byte[] output = new byte[length];
        int offset = 0;
        try (FileInputStream input = new FileInputStream(file)) {
            while (offset < length) {
                int read = input.read(output, offset, length - offset);
                if (read < 0) break;
                offset += read;
            }
        }
        return offset == output.length ? output : Arrays.copyOf(output, offset);
    }

    private static boolean hasVideoSignature(File file) {
        try {
            byte[] bytes = readPrefix(file, 16);
            if (bytes.length >= 8
                && bytes[4] == 'f' && bytes[5] == 't'
                && bytes[6] == 'y' && bytes[7] == 'p') return true;
            if (bytes.length >= 4
                && bytes[0] == 0x1a && bytes[1] == 0x45
                && bytes[2] == (byte) 0xdf && bytes[3] == (byte) 0xa3) return true;
            if (bytes.length >= 4
                && bytes[0] == 'R' && bytes[1] == 'I'
                && bytes[2] == 'F' && bytes[3] == 'F') return true;
            return bytes.length >= 3
                && bytes[0] == 'F' && bytes[1] == 'L' && bytes[2] == 'V';
        } catch (IOException ignored) {
            return false;
        }
    }

    private static void validatePlayable(File file) throws IOException {
        if (!hasVideoSignature(file)) throw new IOException("video container signature is invalid");
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(file.getAbsolutePath());
            if (extractor.getTrackCount() < 1) throw new IOException("video container has no tracks");
        } catch (IOException error) {
            throw new IOException("system media parser rejected " + file.getName(), error);
        } finally {
            extractor.release();
        }
    }

    private static void decrypt(
        byte[] key,
        Item item,
        File output,
        ProgressReporter reporter
    ) throws Exception {
        File part = new File(output.getPath() + ".op15-part");
        File parent = output.getParentFile();
        if (parent != null && !parent.isDirectory() && !parent.mkdirs()) {
            throw new IOException("cannot create vault output directory");
        }
        try (RandomAccessFile input = new RandomAccessFile(item.sourcePath, "r")) {
            long size = input.length();
            if (size <= 16) throw new IOException("encrypted vault file is empty");
            byte[] iv = new byte[16];
            long encryptedStart;
            long encryptedEnd;
            long plainEnd;
            if (item.layout == 2) {
                input.seek(size - 16);
                input.readFully(iv);
                encryptedStart = 0;
                encryptedEnd = Math.min((long) ENCRYPTED_PREFIX, size - 16);
                plainEnd = size - 16;
            } else {
                input.readFully(iv);
                encryptedStart = 16;
                encryptedEnd = Math.min(16L + ENCRYPTED_PREFIX, size);
                plainEnd = size;
            }
            Cipher cipher = Cipher.getInstance("AES/CTR/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"), new IvParameterSpec(iv));
            try (BufferedOutputStream out = new BufferedOutputStream(
                new FileOutputStream(part),
                BUFFER_SIZE
            )) {
                input.seek(encryptedStart);
                byte[] buffer = new byte[BUFFER_SIZE];
                long remaining = encryptedEnd - encryptedStart;
                long produced = 0L;
                while (remaining > 0) {
                    int read = input.read(buffer, 0, (int) Math.min(buffer.length, remaining));
                    if (read < 0) throw new EOFException("encrypted prefix ended early");
                    byte[] plain = cipher.update(buffer, 0, read);
                    if (plain != null && plain.length > 0) {
                        out.write(plain);
                        produced += plain.length;
                    }
                    remaining -= read;
                    reporter.publish(produced, false);
                }
                byte[] finalBytes = cipher.doFinal();
                if (finalBytes != null && finalBytes.length > 0) {
                    out.write(finalBytes);
                    produced += finalBytes.length;
                }
                input.seek(encryptedEnd);
                remaining = plainEnd - encryptedEnd;
                while (remaining > 0) {
                    int read = input.read(buffer, 0, (int) Math.min(buffer.length, remaining));
                    if (read < 0) throw new EOFException("plain vault tail ended early");
                    out.write(buffer, 0, read);
                    produced += read;
                    remaining -= read;
                    reporter.publish(produced, false);
                }
                reporter.publish(produced, true);
            }
        }
        long expected = item.originalSize > 0 ? item.originalSize : item.sourceSize - 16L;
        if (part.length() != expected) {
            part.delete();
            throw new IOException("decrypted size mismatch");
        }
        validatePlayable(part);
        Files.move(
            part.toPath(),
            output.toPath(),
            StandardCopyOption.REPLACE_EXISTING,
            StandardCopyOption.ATOMIC_MOVE
        );
    }

    private static List<byte[]> loadKeys(Options options) throws Exception {
        String classPath = System.getenv("CLASSPATH");
        if (classPath == null || classPath.isEmpty()) {
            throw new IOException("CLASSPATH is unavailable");
        }
        ProcessBuilder processBuilder = new ProcessBuilder(
            "/system/bin/app_process",
            "/system/bin",
            "--nice-name=op15-vault-key",
            VaultVideoKeyWorker.class.getName(),
            options.prefs,
            Integer.toString(options.uid)
        );
        processBuilder.environment().put("CLASSPATH", classPath);
        Process process = processBuilder.start();
        StringBuilder errors = new StringBuilder();
        Thread errorReader = new Thread(() -> {
            try (BufferedReader reader = new BufferedReader(
                new InputStreamReader(process.getErrorStream(), StandardCharsets.UTF_8)
            )) {
                String line;
                while ((line = reader.readLine()) != null) {
                    if (errors.length() < 2000) errors.append(line).append('\n');
                }
            } catch (IOException ignored) {
                // The exit code and empty key list remain the authoritative failure.
            }
        }, "op15-vault-key-stderr");
        errorReader.setDaemon(true);
        errorReader.start();

        List<byte[]> keys = new ArrayList<>();
        try (BufferedReader reader = new BufferedReader(
            new InputStreamReader(process.getInputStream(), StandardCharsets.UTF_8)
        )) {
            String line;
            while ((line = reader.readLine()) != null) {
                if (line.startsWith("KEY ")) {
                    keys.add(Base64.getDecoder().decode(line.substring(4)));
                }
            }
        }
        int code = process.waitFor();
        errorReader.join(1000);
        if (code != 0 || keys.isEmpty()) {
            throw new IOException("vault keystore helper failed: " + errors.toString().trim());
        }
        return keys;
    }

    private static long saturatedAdd(long left, long right) {
        if (right > 0 && left > Long.MAX_VALUE - right) return Long.MAX_VALUE;
        if (right < 0 && left < Long.MIN_VALUE - right) return Long.MIN_VALUE;
        return left + right;
    }

    private static ProgressBase readProgressBase(File progressFile) {
        if (progressFile == null || !progressFile.isFile()) return null;
        Map<String, String> values = new HashMap<>();
        try {
            for (String line : Files.readAllLines(progressFile.toPath(), StandardCharsets.UTF_8)) {
                int equals = line.indexOf('=');
                if (equals > 0) values.put(line.substring(0, equals), line.substring(equals + 1));
            }
        } catch (IOException ignored) {
            return null;
        }
        boolean ordinaryComplete = false;
        try {
            File marker = new File(progressFile.getParentFile(), ".prog.chain.ordinary");
            if (marker.isFile()) {
                ordinaryComplete = "1".equals(
                    new String(
                        Files.readAllBytes(marker.toPath()),
                        StandardCharsets.UTF_8
                    ).trim()
                );
            }
        } catch (IOException ignored) {
            ordinaryComplete = false;
        }
        return new ProgressBase(
            parseLong(values.get("done")),
            parseLong(values.get("total")),
            parseLong(values.get("processed")),
            parseLong(values.get("selected_kb")),
            parseLong(values.get("matched_kb")),
            parseLong(values.get("pending_kb")),
            (int) Math.max(0L, Math.min(99L, parseLong(values.get("pc")))),
            ordinaryComplete,
            "1".equals(values.get("storage_rebuild"))
        );
    }

    private static long parseLong(String value) {
        if (value == null || value.isEmpty()) return 0L;
        try {
            return Math.max(0L, Long.parseLong(value));
        } catch (NumberFormatException ignored) {
            return 0L;
        }
    }

    private static void writeProgress(
        File progressFile,
        long selectedBytes,
        long matchedBytes,
        long writtenThisRun,
        long speedBytes,
        long processedItems,
        long totalItems,
        String phase,
        String item,
        long freeBytes,
        long etaSeconds,
        String state,
        Options options,
        ProgressBase chainBase
    ) throws IOException {
        if (progressFile == null) return;
        long processed = Math.min(selectedBytes, matchedBytes + writtenThisRun);
        int localPercent = selectedBytes <= 0
            ? (state.equals("done") ? 100 : 0)
            : (int) Math.min(100L, processed * 100L / selectedBytes);
        int percent = localPercent;
        String publishedState = state;
        long outputDoneKb = writtenThisRun / 1024L;
        long outputTotalKb = selectedBytes / 1024L;
        long outputProcessedKb = processed / 1024L;
        long outputSelectedKb = selectedBytes / 1024L;
        long outputMatchedKb = matchedBytes / 1024L;
        long outputPendingKb = Math.max(0L, selectedBytes - matchedBytes) / 1024L;
        if (options.chain) {
            int span = Math.max(1, options.chainEndPc - options.chainStartPc);
            percent = options.chainStartPc + (int) Math.min(
                span,
                (long) localPercent * span / 100L
            );
            if (chainBase != null) {
                percent = Math.max(percent, chainBase.pc);
                outputDoneKb = saturatedAdd(chainBase.processedKb, processed / 1024L);
                outputTotalKb = saturatedAdd(chainBase.totalKb, selectedBytes / 1024L);
                outputProcessedKb = saturatedAdd(chainBase.processedKb, processed / 1024L);
                outputSelectedKb = saturatedAdd(chainBase.selectedKb, selectedBytes / 1024L);
                long vaultMatchedKb = matchedBytes / 1024L;
                long vaultPendingKb = Math.max(0L, selectedBytes - matchedBytes) / 1024L;
                if (chainBase.ordinaryComplete) {
                    outputMatchedKb = saturatedAdd(chainBase.selectedKb, vaultMatchedKb);
                    outputPendingKb = vaultPendingKb;
                } else {
                    outputMatchedKb = saturatedAdd(chainBase.matchedKb, vaultMatchedKb);
                    outputPendingKb = saturatedAdd(chainBase.pendingKb, vaultPendingKb);
                }
            }
            percent = Math.max(0, Math.min(99, percent));
            // The shell wrapper owns the one terminal frame for the combined
            // task. The video worker's successful completion is still not the
            // end of the user-visible backup.
            if (!"error".equals(state) && !"cancel".equals(state)) {
                publishedState = "running";
            }
        }
        StringBuilder out = new StringBuilder();
        out.append("st=").append(publishedState).append('\n');
        out.append("ph=").append(phase).append('\n');
        out.append("item=").append(item).append('\n');
        out.append("done=").append(outputDoneKb).append('\n');
        out.append("total=").append(outputTotalKb).append('\n');
        out.append("speed=").append(Math.max(0L, speedBytes / 1024L)).append('\n');
        out.append("pc=").append(percent).append('\n');
        out.append("eta=").append(Math.max(0L, etaSeconds)).append('\n');
        out.append("scan=0\n");
        out.append("scope=backup\n");
        out.append("processed=").append(outputProcessedKb).append('\n');
        out.append("planned=1\n");
        out.append("selected_kb=").append(outputSelectedKb).append('\n');
        out.append("matched_kb=").append(outputMatchedKb).append('\n');
        out.append("pending_kb=").append(outputPendingKb).append('\n');
        out.append("free_kb=").append(Math.max(0L, freeBytes) / 1024L).append('\n');
        if (options.chain && chainBase != null && chainBase.storageRebuild) {
            out.append("storage_rebuild=1\n");
        }
        out.append("phase_items=").append(processedItems).append('/').append(totalItems).append('\n');
        File part = new File(progressFile.getPath() + ".tmp");
        try (FileOutputStream output = new FileOutputStream(part)) {
            output.write(out.toString().getBytes(StandardCharsets.UTF_8));
            output.getFD().sync();
        }
        Files.move(
            part.toPath(),
            progressFile.toPath(),
            StandardCopyOption.REPLACE_EXISTING,
            StandardCopyOption.ATOMIC_MOVE
        );
    }

    private static long availableBytes(File target) {
        try {
            StructStatVfs stat = Os.statvfs(target.getAbsolutePath());
            return stat.f_bavail * stat.f_frsize;
        } catch (Exception ignored) {
            return 0L;
        }
    }

    private static void appendJournal(File target, JournalEntry entry) throws IOException {
        File journal = new File(target, JOURNAL);
        String line = entry.id + "\t" + entry.sourceSize + "\t" + entry.sourceModified + "\t"
            + entry.relativePath + "\t" + entry.outputSize + "\n";
        try (FileOutputStream output = new FileOutputStream(journal, true)) {
            output.write(line.getBytes(StandardCharsets.UTF_8));
            output.getFD().sync();
        }
    }

    private static void compactJournal(File target, Map<Long, JournalEntry> entries) throws IOException {
        File journal = new File(target, JOURNAL);
        File temporary = new File(target, JOURNAL + ".tmp");
        List<JournalEntry> ordered = new ArrayList<>(entries.values());
        ordered.sort(Comparator.comparingLong(value -> value.id));
        try (BufferedOutputStream output = new BufferedOutputStream(new FileOutputStream(temporary))) {
            for (JournalEntry entry : ordered) {
                String line = entry.id + "\t" + entry.sourceSize + "\t" + entry.sourceModified + "\t"
                    + entry.relativePath + "\t" + entry.outputSize + "\n";
                output.write(line.getBytes(StandardCharsets.UTF_8));
            }
        }
        Files.move(
            temporary.toPath(),
            journal.toPath(),
            StandardCopyOption.REPLACE_EXISTING,
            StandardCopyOption.ATOMIC_MOVE
        );
    }

    private static void printSummary(
        String status,
        long items,
        long bytes,
        long exportedItems,
        long exportedBytes,
        long pendingItems,
        long pendingBytes,
        long missing,
        String target
    ) {
        System.out.println("status=" + status);
        System.out.println("items=" + items);
        System.out.println("bytes=" + bytes);
        System.out.println("exported_items=" + exportedItems);
        System.out.println("exported_bytes=" + exportedBytes);
        System.out.println("pending_items=" + pendingItems);
        System.out.println("pending_bytes=" + pendingBytes);
        System.out.println("missing_items=" + missing);
        System.out.println("target=" + target);
    }

    private static void runScan(Options options) throws Exception {
        List<Item> items = readItems(options.database);
        long totalBytes = 0;
        long missing = 0;
        for (Item item : items) {
            totalBytes += Math.max(0L, item.sourceSize > 16 ? item.sourceSize - 16L : item.originalSize);
            if (!sourceReady(item)) missing++;
        }

        File target = options.target.isEmpty() || options.target.equals("-")
            ? null
            : new File(options.target);
        boolean targetAvailable = target != null && target.isDirectory();
        long exportedItems = -1;
        long exportedBytes = -1;
        long pendingItems = -1;
        long pendingBytes = -1;
        if (targetAvailable) {
            Map<Long, JournalEntry> journal = readJournal(target);
            exportedItems = 0;
            exportedBytes = 0;
            pendingItems = 0;
            pendingBytes = 0;
            for (Item item : items) {
                long itemBytes = item.sourceSize > 16 ? item.sourceSize - 16L : item.originalSize;
                if (journalEntryValid(item, journal.get(item.id), target)) {
                    exportedItems++;
                    exportedBytes += itemBytes;
                } else {
                    pendingItems++;
                    pendingBytes += Math.max(0L, itemBytes);
                }
            }
        }
        printSummary(
            targetAvailable ? "ok" : "source_only",
            items.size(),
            totalBytes,
            exportedItems,
            exportedBytes,
            pendingItems,
            pendingBytes,
            missing,
            target == null ? "" : target.getAbsolutePath()
        );
    }

    private static void runExport(Options options) throws Exception {
        if (options.target.isEmpty()) throw new IllegalArgumentException("target is required");
        if (options.uid < 0) throw new IllegalArgumentException("vault uid is required");
        File target = new File(options.target);
        if (!target.isDirectory() && !target.mkdirs()) {
            throw new IOException("cannot create vault video target");
        }
        File progressFile = options.progress.isEmpty() ? null : new File(options.progress);
        ProgressBase chainBase = options.chain ? readProgressBase(progressFile) : null;
        List<Item> items = readItems(options.database);
        Map<Long, JournalEntry> journal = readJournal(target);
        long totalBytes = 0;
        long matchedBytes = 0;
        long matchedItems = 0;
        long missingItems = 0;
        for (Item item : items) {
            long itemBytes = item.sourceSize > 16 ? item.sourceSize - 16L : item.originalSize;
            totalBytes += Math.max(0L, itemBytes);
            if (journalEntryValid(item, journal.get(item.id), target)) {
                matchedItems++;
                matchedBytes += Math.max(0L, itemBytes);
            }
            if (!sourceReady(item)) missingItems++;
        }
        long pendingBytes = Math.max(0L, totalBytes - matchedBytes);
        long freeBytes = availableBytes(target);
        writeProgress(
            progressFile,
            totalBytes,
            matchedBytes,
            0,
            0,
            matchedItems,
            items.size(),
            "核对已导出的保险箱视频",
            "vault:videos",
            freeBytes,
            0,
            "running",
            options,
            chainBase
        );

        long plannedBytes = pendingBytes;
        if (options.limit >= 0) {
            plannedBytes = 0;
            int selected = 0;
            for (Item item : items) {
                if (selected >= options.limit) break;
                if (journalEntryValid(item, journal.get(item.id), target)) continue;
                plannedBytes += Math.max(
                    0L,
                    item.sourceSize > 16 ? item.sourceSize - 16L : item.originalSize
                );
                selected++;
            }
        }
        if (plannedBytes > freeBytes && freeBytes > 0) {
            throw new IOException("removable disk does not have enough free space");
        }

        List<byte[]> keys = loadKeys(options);
        long writtenBytes = 0;
        long writtenItems = 0;
        long failedItems = 0;
        long startedAt = System.currentTimeMillis();
        long lastPublished = 0L;
        Set<String> reserved = new HashSet<>();
        for (JournalEntry entry : journal.values()) reserved.add(entry.relativePath);

        for (Item item : items) {
            if (options.limit >= 0 && writtenItems >= options.limit) break;
            JournalEntry oldEntry = journal.get(item.id);
            if (journalEntryValid(item, oldEntry, target)) continue;
            if (!sourceReady(item)) {
                failedItems++;
                continue;
            }
            String preferred = oldEntry == null
                ? preferredRelativePath(item)
                : oldEntry.relativePath;
            String relative = uniqueRelativePath(target, preferred, reserved);
            File output = safeResolve(target, relative);
            if (output == null) {
                failedItems++;
                continue;
            }
            long sourceModifiedBefore = item.sourceModified;
            ProgressReporter itemProgress = new ProgressReporter(
                progressFile,
                totalBytes,
                matchedBytes,
                writtenBytes,
                matchedItems,
                items.size(),
                item,
                target,
                startedAt,
                options,
                chainBase
            );
            boolean published = false;
            Exception lastError = null;
            for (byte[] key : keys) {
                try {
                    decrypt(key, item, output, itemProgress);
                    published = true;
                    break;
                } catch (Exception error) {
                    lastError = error;
                    new File(output.getPath() + ".op15-part").delete();
                }
            }
            if (!published) {
                failedItems++;
                System.err.println("vault video failed: id=" + item.id
                    + " name=" + item.displayName
                    + " reason=" + (lastError == null ? "decrypt failed" : lastError.getMessage()));
                continue;
            }
            File source = new File(item.sourcePath);
            if (source.length() != item.sourceSize
                || (source.lastModified() != 0 && sourceModifiedBefore != 0
                    && source.lastModified() != sourceModifiedBefore)) {
                output.delete();
                failedItems++;
                System.err.println("vault video changed while exporting: id=" + item.id);
                continue;
            }
            JournalEntry completed = new JournalEntry(
                item.id,
                item.sourceSize,
                item.sourceModified,
                relative,
                output.length()
            );
            try {
                appendJournal(target, completed);
            } catch (IOException error) {
                output.delete();
                failedItems++;
                System.err.println("cannot publish vault journal entry: id=" + item.id
                    + " reason=" + error.getMessage());
                continue;
            }
            journal.put(item.id, completed);
            reserved.add(relative);
            writtenItems++;
            writtenBytes += output.length();
            long now = System.currentTimeMillis();
            long elapsedMillis = Math.max(1L, now - startedAt);
            long speed = writtenBytes * 1000L / elapsedMillis;
            long remaining = Math.max(0L, pendingBytes - writtenBytes);
            long eta = speed > 0 ? remaining / speed : 0;
            if (now - lastPublished >= 500L || writtenItems == 1L) {
                writeProgress(
                    progressFile,
                    totalBytes,
                    matchedBytes,
                    writtenBytes,
                    speed,
                    matchedItems + writtenItems,
                    items.size(),
                    "正在导出可播放视频原件",
                    "vault:" + item.id + ":" + item.displayName,
                    availableBytes(target),
                    eta,
                    "running",
                    options,
                    chainBase
                );
                lastPublished = now;
            }
        }
        compactJournal(target, journal);
        long exportedItems = matchedItems + writtenItems;
        long exportedBytes = matchedBytes + writtenBytes;
        long pendingItems = Math.max(0L, items.size() - exportedItems);
        long finalPendingBytes = Math.max(0L, totalBytes - exportedBytes);
        String status = failedItems == 0 && pendingItems == 0 && missingItems == 0
            ? "done"
            : "warning";
        writeProgress(
            progressFile,
            totalBytes,
            matchedBytes,
            writtenBytes,
            0,
            exportedItems,
            items.size(),
            status.equals("done")
                ? "私密保险箱视频已全部导出"
                : "导出结束，部分视频需要重试",
            "vault:videos",
            availableBytes(target),
            0,
            status,
            options,
            chainBase
        );
        printSummary(
            status,
            items.size(),
            totalBytes,
            exportedItems,
            exportedBytes,
            pendingItems,
            finalPendingBytes,
            missingItems + failedItems,
            target.getAbsolutePath()
        );
        if (!status.equals("done")) System.exit(6);
    }

    public static void main(String[] args) {
        Options options = parseOptions(args);
        try {
            switch (options.mode) {
                case "scan":
                    runScan(options);
                    break;
                case "export":
                    runExport(options);
                    break;
                default:
                    throw new IllegalArgumentException("unknown vault worker mode");
            }
        } catch (Throwable error) {
            System.err.println("vault video worker: " + error.getClass().getSimpleName()
                + ": " + error.getMessage());
            if (!options.progress.isEmpty()) {
                try {
                    File progress = new File(options.progress);
                    writeProgress(
                        progress,
                        0,
                        0,
                        0,
                        0,
                        0,
                        0,
                        "保险箱视频导出失败",
                        "vault:error",
                        0,
                        0,
                        "error",
                        options,
                        options.chain ? readProgressBase(progress) : null
                    );
                } catch (IOException ignored) {
                    // The shell wrapper also records the non-zero exit code.
                }
            }
            System.exit(1);
        }
    }
}
