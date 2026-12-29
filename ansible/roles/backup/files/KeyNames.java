import java.io.FileInputStream;
import java.security.Key;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.util.Base64;
import java.util.Collections;

/**
 * Prints the alias of every secret key in a midPoint keystore (JCEKS) and the name midPoint
 * gives that key inside encrypted values: the Base64 of the SHA-1 of the key. An encrypted
 * value in the database can be read only with the key it names, so a restored keystore is
 * the right one when it holds every key name the restored database refers to.
 * The keys themselves are not printed. Run as a source file: java KeyNames.java keystore.jceks
 */
public class KeyNames {
    public static void main(String[] args) throws Exception {
        char[] storePassword = System.getenv("KEYSTORE_PASSWORD").toCharArray();
        char[] keyPassword = System.getenv("KEY_PASSWORD").toCharArray();
        KeyStore store = KeyStore.getInstance("JCEKS");
        try (FileInputStream in = new FileInputStream(args[0])) {
            store.load(in, storePassword);
        }
        for (String alias : Collections.list(store.aliases())) {
            if (!store.isKeyEntry(alias)) {
                continue;
            }
            Key key = store.getKey(alias, keyPassword);
            if (key == null || key.getEncoded() == null) {
                continue;
            }
            byte[] digest = MessageDigest.getInstance("SHA-1").digest(key.getEncoded());
            System.out.println(alias + " " + Base64.getEncoder().encodeToString(digest));
        }
    }
}
