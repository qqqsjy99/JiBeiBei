package dev.op15.control.vault;

import android.os.Looper;
import android.system.Os;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.security.Provider;
import java.security.Security;
import java.util.ArrayList;
import java.util.Base64;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import javax.crypto.Cipher;
import javax.crypto.SecretKey;
import javax.crypto.spec.IvParameterSpec;
import javax.xml.parsers.DocumentBuilderFactory;

import org.w3c.dom.Document;
import org.w3c.dom.Element;
import org.w3c.dom.NodeList;

/**
 * Runs in a narrowly scoped helper process.
 *
 * The exporter itself stays uid 0 so it can write to the exFAT volume. This
 * helper switches to the private-vault uid, unwraps the file key through the
 * Android Keystore, and sends only the short-lived AES key to the parent over
 * an anonymous process pipe. The key is never written to disk or logged.
 */
public final class VaultVideoKeyWorker {
    private static final class KeystoreProvider extends Provider {
        KeystoreProvider(String spi) {
            super("AndroidKeyStoreVaultWorker", 1.0d, "OP15 vault key reader");
            put("KeyStore.AndroidKeyStore", spi);
        }
    }

    private VaultVideoKeyWorker() {}

    private static Map<String, String> readPrefs(String path) throws Exception {
        Map<String, String> out = new HashMap<>();
        Document document = DocumentBuilderFactory.newInstance()
            .newDocumentBuilder()
            .parse(new File(path));
        NodeList nodes = document.getElementsByTagName("string");
        for (int i = 0; i < nodes.getLength(); i++) {
            Element element = (Element) nodes.item(i);
            String name = element.getAttribute("name");
            if (!name.isEmpty()) out.put(name, element.getTextContent());
        }
        return out;
    }

    private static byte[] decodeKey(String wrapped, SecretKey wrapper) throws Exception {
        String[] parts = wrapped.split("%IV1%", 2);
        if (parts.length != 2) throw new IllegalArgumentException("wrapped vault key has no IV");
        byte[] encrypted = Base64.getDecoder().decode(parts[0]);
        byte[] iv = Base64.getDecoder().decode(parts[1]);
        Cipher cipher = Cipher.getInstance("AES/CTR/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, wrapper, new IvParameterSpec(iv));
        String base64Key = new String(cipher.doFinal(encrypted), StandardCharsets.UTF_8);
        byte[] key = Base64.getDecoder().decode(base64Key);
        if (key.length != 16 && key.length != 24 && key.length != 32) {
            throw new IllegalArgumentException("unsupported vault AES key length");
        }
        return key;
    }

    private static void installKeystoreProviders() throws Exception {
        Looper.prepareMainLooper();
        Class.forName("android.app.ActivityThread")
            .getMethod("systemMain")
            .invoke(null);

        String[] names = {
            "android.security.keystore2.AndroidKeyStoreSpi",
            "android.security.keystore.AndroidKeyStoreSpi",
        };
        boolean installed = false;
        for (String name : names) {
            try {
                Class.forName(name);
                Security.addProvider(new KeystoreProvider(name));
                installed = true;
                break;
            } catch (Throwable ignored) {
                // Try the next provider exposed by this Android release.
            }
        }
        if (!installed) throw new IllegalStateException("AndroidKeyStore provider unavailable");

        // Android 17 requires the BC workaround provider while unwrapping keys.
        try {
            Class<?> workaround =
                Class.forName("android.security.keystore2.AndroidKeyStoreBCWorkaroundProvider");
            java.lang.reflect.Constructor<?> ctor = workaround.getDeclaredConstructor();
            ctor.setAccessible(true);
            Security.insertProviderAt((Provider) ctor.newInstance(), 1);
        } catch (Throwable ignored) {
            // Older releases expose the keystore provider without this companion.
        }
    }

    public static void main(String[] args) {
        if (args.length != 2) {
            System.err.println("usage: VaultVideoKeyWorker PREFS XML_UID");
            System.exit(2);
        }
        try {
            int uid = Integer.parseInt(args[1]);
            installKeystoreProviders();
            Os.setuid(uid);
            if (Os.getuid() != uid) throw new SecurityException("vault uid switch failed");

            Map<String, String> prefs = readPrefs(args[0]);
            KeyStore keyStore = KeyStore.getInstance("AndroidKeyStore");
            keyStore.load(null);

            String[][] aliases = {
                {"file_encryption_key", "encrypted_file_secret_key"},
                {"file_encryption_key_backup", "encrypted_file_backup_secret_key"},
            };
            List<byte[]> keys = new ArrayList<>();
            for (String[] pair : aliases) {
                String wrapped = prefs.get(pair[1]);
                if (wrapped == null || !wrapped.contains("%IV1%")) continue;
                if (!keyStore.containsAlias(pair[0])) continue;
                KeyStore.Entry entry = keyStore.getEntry(pair[0], null);
                SecretKey wrapper = ((KeyStore.SecretKeyEntry) entry).getSecretKey();
                keys.add(decodeKey(wrapped, wrapper));
            }
            if (keys.isEmpty()) throw new IllegalStateException("no usable vault file key");
            for (byte[] key : keys) {
                // The exporter verifies the decrypted media before publishing.
                System.out.println("KEY " + Base64.getEncoder().encodeToString(key));
            }
            System.out.flush();
        } catch (Throwable error) {
            System.err.println("vault key helper: " + error.getClass().getSimpleName()
                + ": " + error.getMessage());
            System.exit(1);
        }
    }
}
