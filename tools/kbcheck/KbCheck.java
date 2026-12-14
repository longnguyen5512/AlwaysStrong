import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.lang.reflect.Method;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.SecureRandom;
import java.security.Security;
import java.security.cert.Certificate;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Date;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TimeZone;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public final class KbCheck {
    private static final String ATTEST_OID = "1.3.6.1.4.1.11129.2.1.17";
    private static final String TMP_ALIAS = "as_kbcheck_tmp";

    private KbCheck() {}

    public static void main(String[] args) {
        if (args.length < 1) {
            System.err.println("Usage: KbCheck <verify-xml|attest> ...");
            System.exit(1);
        }
        String cmd = args[0];
        if ("verify-xml".equals(cmd)) {
            if (args.length < 2) {
                System.out.println("ERR=missing_xml_path");
                System.exit(1);
            }
            String xmlPath = args[1];
            String crlPath = args.length >= 3 ? args[2] : "";
            System.exit(runVerifyXml(xmlPath, crlPath));
        } else if ("attest".equals(cmd)) {
            String crlPath = args.length >= 2 ? args[1] : "";
            String expectedVbHash = args.length >= 3 ? args[2] : "";
            System.exit(runAttest(crlPath, expectedVbHash));
        } else {
            System.out.println("ERR=unknown_cmd:" + cmd);
            System.exit(1);
        }
    }

    private static int runVerifyXml(String xmlPath, String crlPath) {
        try {
            File xmlFile = new File(xmlPath);
            if (!xmlFile.isFile() || xmlFile.length() == 0) {
                System.out.println("XML_OK=0");
                System.out.println("ERR=missing_keybox");
                return 2;
            }
            String xml = Files.readString(xmlFile.toPath(), StandardCharsets.UTF_8);
            boolean isAosp = xml.contains("DeviceID=\"sw\"")
                    || xml.contains("DeviceID='sw'")
                    || xml.toLowerCase(Locale.US).contains("software attestation");

            Map<String, String> crl = loadCrl(crlPath);
            boolean crlLoaded = !crl.isEmpty();

            List<List<X509Certificate>> chains = parseXmlChains(xml);
            Set<String> algos = parseAlgorithms(xml);

            int certCount = 0;
            boolean expiryOk = true;
            boolean sigOk = true;
            String crlStatus = crlLoaded ? "VALID" : "UNKNOWN";
            String revokedSerial = "";
            String leafSerial = "";
            Date earliestNotAfter = null;
            String rootCn = "";
            Date now = new Date();

            for (List<X509Certificate> chain : chains) {
                if (chain.isEmpty()) continue;
                for (int i = 0; i < chain.size(); i++) {
                    X509Certificate cert = chain.get(i);
                    certCount++;
                    String ser = normSerial(cert.getSerialNumber());
                    if (leafSerial.isEmpty() && i == 0) leafSerial = ser;

                    Date na = cert.getNotAfter();
                    if (na != null && (earliestNotAfter == null || na.before(earliestNotAfter))) {
                        earliestNotAfter = na;
                    }
                    try {
                        cert.checkValidity(now);
                    } catch (Exception e) {
                        expiryOk = false;
                    }

                    if (i + 1 < chain.size()) {
                        try {
                            cert.verify(chain.get(i + 1).getPublicKey());
                        } catch (Exception e) {
                            sigOk = false;
                        }
                    }

                    if (crlLoaded) {
                        String st = lookupCrl(crl, cert.getSerialNumber());
                        if ("REVOKED".equals(st) || "SUSPENDED".equals(st)) {
                            crlStatus = st;
                            if (revokedSerial.isEmpty()) revokedSerial = ser;
                        }
                    }
                }
                if (rootCn.isEmpty()) {
                    rootCn = extractCn(chain.get(chain.size() - 1));
                }
            }

            if (certCount == 0) {
                sigOk = false;
                expiryOk = false;
            }

            boolean valid = !isAosp && certCount > 0 && expiryOk && sigOk
                    && !"REVOKED".equals(crlStatus) && !"SUSPENDED".equals(crlStatus);

            SimpleDateFormat df = new SimpleDateFormat("yyyy-MM-dd", Locale.US);
            df.setTimeZone(TimeZone.getTimeZone("UTC"));
            String notAfterStr = earliestNotAfter != null ? df.format(earliestNotAfter) : "";

            System.out.println("XML_OK=" + (valid ? "1" : "0"));
            System.out.println("IS_AOSP=" + (isAosp ? "1" : "0"));
            System.out.println("CERT_COUNT=" + certCount);
            System.out.println("CHAIN_COUNT=" + chains.size());
            System.out.println("ALGOS=" + String.join(",", algos));
            System.out.println("SIG_OK=" + (sigOk ? "1" : "0"));
            System.out.println("EXPIRY_OK=" + (expiryOk ? "1" : "0"));
            System.out.println("CRL_LOADED=" + (crlLoaded ? "1" : "0"));
            System.out.println("CRL_STATUS=" + crlStatus);
            System.out.println("REVOKED_SERIAL=" + revokedSerial);
            System.out.println("LEAF_SERIAL=" + leafSerial);
            System.out.println("LEAF_NOT_AFTER=" + notAfterStr);
            System.out.println("ROOT_CN=" + sanitizeVal(rootCn));
            return valid ? 0 : 2;
        } catch (Throwable t) {
            System.out.println("XML_OK=0");
            System.out.println("ERR=" + sanitizeVal(t.getClass().getSimpleName() + ":" + t.getMessage()));
            return 1;
        }
    }

    private static void ensureAndroidKeyStoreProvider() {
        if (Security.getProvider("AndroidKeyStore") != null) return;
        for (String cls : new String[]{
                "android.security.keystore2.AndroidKeyStoreProvider",
                "android.security.keystore.AndroidKeyStoreProvider"
        }) {
            try {
                Class<?> c = Class.forName(cls);
                Method m = c.getDeclaredMethod("install");
                m.setAccessible(true);
                m.invoke(null);
                if (Security.getProvider("AndroidKeyStore") != null) return;
            } catch (Throwable ignored) {}
        }
    }

    private static int runAttest(String crlPath, String expectedVbHash) {
        KeyStore ks = null;
        try {
            ensureAndroidKeyStoreProvider();
            Map<String, String> crl = loadCrl(crlPath);
            boolean crlLoaded = !crl.isEmpty();

            byte[] nonce = new byte[32];
            new SecureRandom().nextBytes(nonce);

            ks = KeyStore.getInstance("AndroidKeyStore");
            ks.load(null);
            try {
                if (ks.containsAlias(TMP_ALIAS)) ks.deleteEntry(TMP_ALIAS);
            } catch (Exception ignored) {}

            KeyPairGenerator kpg = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore");
            KeyGenParameterSpec spec = new KeyGenParameterSpec.Builder(TMP_ALIAS, KeyProperties.PURPOSE_SIGN)
                    .setDigests(KeyProperties.DIGEST_SHA256)
                    .setAttestationChallenge(nonce)
                    .build();
            kpg.initialize(spec);
            kpg.generateKeyPair();

            Certificate[] rawChain = ks.getCertificateChain(TMP_ALIAS);
            if (rawChain == null || rawChain.length == 0) {
                System.out.println("ATTEST_OK=0");
                System.out.println("ATTEST_ERR=empty_cert_chain");
                return 2;
            }

            List<X509Certificate> chain = new ArrayList<>();
            Date now = new Date();
            boolean expiryOk = true;
            String crlStatus = crlLoaded ? "VALID" : "UNKNOWN";
            String revokedSerial = "";
            String leafSerial = "";

            for (int i = 0; i < rawChain.length; i++) {
                X509Certificate cert = (X509Certificate) rawChain[i];
                chain.add(cert);
                String ser = normSerial(cert.getSerialNumber());
                if (i == 0) leafSerial = ser;
                try {
                    cert.checkValidity(now);
                } catch (Exception e) {
                    expiryOk = false;
                }
                if (crlLoaded) {
                    String st = lookupCrl(crl, cert.getSerialNumber());
                    if ("REVOKED".equals(st) || "SUSPENDED".equals(st)) {
                        crlStatus = st;
                        if (revokedSerial.isEmpty()) revokedSerial = ser;
                    }
                }
            }

            String rootCn = extractCn(chain.get(chain.size() - 1));
            X509Certificate leaf = chain.get(0);
            byte[] extVal = leaf.getExtensionValue(ATTEST_OID);

            String secLevel = "Unknown";
            String kmLevel = "Unknown";
            String deviceLocked = "";
            String vbState = "";
            String vbHash = "";
            String vbKey = "";
            int attVer = -1;

            if (extVal != null && extVal.length > 0) {
                DerReader outer = new DerReader(extVal);
                DerTlv oct = outer.next();
                if (oct != null && oct.tag == 0x04) {
                    AttestExt info = parseAttestExtension(oct.value);
                    attVer = info.attestationVersion;
                    secLevel = secLevelName(info.attestationSecurityLevel);
                    kmLevel = secLevelName(info.keymasterSecurityLevel);
                    if (info.hasRootOfTrust) {
                        deviceLocked = String.valueOf(info.deviceLocked);
                        vbState = vbStateName(info.verifiedBootState);
                        vbHash = info.verifiedBootHash;
                        vbKey = info.verifiedBootKey;
                    }
                }
            }

            String normExpected = expectedVbHash == null ? "" : expectedVbHash.trim().toLowerCase(Locale.US);
            boolean vbHashMatch = !normExpected.isEmpty() && normExpected.equals(vbHash.toLowerCase(Locale.US));

            System.out.println("ATTEST_OK=1");
            System.out.println("ATTEST_VER=" + attVer);
            System.out.println("SEC_LEVEL=" + secLevel);
            System.out.println("KM_LEVEL=" + kmLevel);
            System.out.println("DEVICE_LOCKED=" + deviceLocked);
            System.out.println("VB_STATE=" + vbState);
            System.out.println("VB_HASH=" + vbHash);
            System.out.println("VB_KEY=" + vbKey);
            System.out.println("VB_HASH_MATCH=" + (vbHashMatch ? "1" : "0"));
            System.out.println("ATTEST_CHAIN_LEN=" + chain.size());
            System.out.println("ATTEST_EXPIRY_OK=" + (expiryOk ? "1" : "0"));
            System.out.println("ATTEST_CRL_STATUS=" + crlStatus);
            System.out.println("ATTEST_REVOKED_SERIAL=" + revokedSerial);
            System.out.println("ATTEST_LEAF_SERIAL=" + leafSerial);
            System.out.println("ATTEST_ROOT_CN=" + sanitizeVal(rootCn));
            return 0;
        } catch (Throwable t) {
            System.out.println("ATTEST_OK=0");
            System.out.println("ATTEST_ERR=" + sanitizeVal(t.getClass().getSimpleName() + ":" + t.getMessage()));
            return 2;
        } finally {
            if (ks != null) {
                try { ks.deleteEntry(TMP_ALIAS); } catch (Throwable ignored) {}
            }
        }
    }

    private static List<List<X509Certificate>> parseXmlChains(String xml) throws Exception {
        CertificateFactory cf = CertificateFactory.getInstance("X.509");
        List<List<X509Certificate>> chains = new ArrayList<>();
        Pattern chainPat = Pattern.compile("<CertificateChain>(.*?)</CertificateChain>", Pattern.DOTALL);
        Pattern pemPat = Pattern.compile("-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", Pattern.DOTALL);
        Matcher cm = chainPat.matcher(xml);
        boolean foundChain = false;
        while (cm.find()) {
            foundChain = true;
            String block = cm.group(1);
            List<X509Certificate> chain = new ArrayList<>();
            Matcher pm = pemPat.matcher(block);
            while (pm.find()) {
                chain.add(parsePemCert(cf, pm.group(1)));
            }
            if (!chain.isEmpty()) chains.add(chain);
        }
        if (!foundChain) {
            List<X509Certificate> chain = new ArrayList<>();
            Matcher pm = pemPat.matcher(xml);
            while (pm.find()) {
                chain.add(parsePemCert(cf, pm.group(1)));
            }
            if (!chain.isEmpty()) chains.add(chain);
        }
        return chains;
    }

    private static X509Certificate parsePemCert(CertificateFactory cf, String rawBody) throws Exception {
        StringBuilder clean = new StringBuilder("-----BEGIN CERTIFICATE-----\n");
        for (String line : rawBody.split("\\r?\\n")) {
            String trimmed = line.trim();
            if (!trimmed.isEmpty()) clean.append(trimmed).append('\n');
        }
        clean.append("-----END CERTIFICATE-----\n");
        return (X509Certificate) cf.generateCertificate(
                new ByteArrayInputStream(clean.toString().getBytes(StandardCharsets.UTF_8)));
    }

    private static Set<String> parseAlgorithms(String xml) {
        Set<String> algos = new LinkedHashSet<>();
        Matcher m = Pattern.compile("<Key[^>]*algorithm=[\"']([^\"']+)[\"']", Pattern.CASE_INSENSITIVE).matcher(xml);
        while (m.find()) {
            String a = m.group(1).toLowerCase(Locale.US);
            if (a.contains("ec")) algos.add("EC");
            else if (a.contains("rsa")) algos.add("RSA");
            else algos.add(a.toUpperCase(Locale.US));
        }
        return algos;
    }

    private static Map<String, String> loadCrl(String crlPath) {
        Map<String, String> map = new HashMap<>();
        if (crlPath == null || crlPath.isEmpty()) return map;
        try {
            File f = new File(crlPath);
            if (!f.isFile() || f.length() == 0) return map;
            String raw = Files.readString(f.toPath(), StandardCharsets.UTF_8);
            Pattern p = Pattern.compile("\"([0-9a-fA-F]+)\"\\s*:\\s*\\{([^}]*)\\}");
            Pattern stPat = Pattern.compile("\"status\"\\s*:\\s*\"([A-Z_]+)\"");
            Matcher m = p.matcher(raw);
            while (m.find()) {
                String hex = stripLeadingZeros(m.group(1).toLowerCase(Locale.US));
                Matcher sm = stPat.matcher(m.group(2));
                if (sm.find()) {
                    map.put(hex, sm.group(1));
                }
            }
        } catch (Exception ignored) {}
        return map;
    }

    private static String lookupCrl(Map<String, String> crl, BigInteger serial) {
        if (serial == null) return "VALID";
        String hex = stripLeadingZeros(serial.toString(16).toLowerCase(Locale.US));
        String st = crl.get(hex);
        if (st == null) {
            st = crl.get(serial.toString(16).toLowerCase(Locale.US));
        }
        return st != null ? st : "VALID";
    }

    private static String normSerial(BigInteger serial) {
        if (serial == null) return "";
        return stripLeadingZeros(serial.toString(16).toLowerCase(Locale.US));
    }

    private static String stripLeadingZeros(String s) {
        int i = 0;
        while (i < s.length() - 1 && s.charAt(i) == '0') i++;
        return s.substring(i);
    }

    private static String extractCn(X509Certificate cert) {
        if (cert == null) return "";
        String dn = cert.getSubjectX500Principal().getName();
        Matcher m = Pattern.compile("(?:^|,)\\s*CN=([^,]+)").matcher(dn);
        return m.find() ? m.group(1).trim() : dn;
    }

    private static String sanitizeVal(String s) {
        if (s == null) return "";
        return s.replace('\r', ' ').replace('\n', ' ').trim();
    }

    private static String secLevelName(int v) {
        switch (v) {
            case 0: return "Software";
            case 1: return "TEE";
            case 2: return "StrongBox";
            default: return "Unknown(" + v + ")";
        }
    }

    private static String vbStateName(int v) {
        switch (v) {
            case 0: return "Verified";
            case 1: return "SelfSigned";
            case 2: return "Unverified";
            case 3: return "Failed";
            default: return "Unknown(" + v + ")";
        }
    }

    private static String toHex(byte[] b) {
        if (b == null) return "";
        StringBuilder sb = new StringBuilder(b.length * 2);
        for (byte x : b) {
            sb.append(Character.forDigit((x >> 4) & 0xF, 16));
            sb.append(Character.forDigit(x & 0xF, 16));
        }
        return sb.toString();
    }

    private static final class AttestExt {
        int attestationVersion = -1;
        int attestationSecurityLevel = -1;
        int keymasterSecurityLevel = -1;
        boolean hasRootOfTrust = false;
        String verifiedBootKey = "";
        boolean deviceLocked = false;
        int verifiedBootState = -1;
        String verifiedBootHash = "";
    }

    private static AttestExt parseAttestExtension(byte[] seqBytes) {
        AttestExt out = new AttestExt();
        DerReader top = new DerReader(seqBytes);
        DerTlv rootSeq = top.next();
        if (rootSeq == null || rootSeq.tag != 0x30) return out;
        DerReader r = new DerReader(rootSeq.value);
        List<DerTlv> elems = new ArrayList<>();
        DerTlv t;
        while ((t = r.next()) != null) elems.add(t);
        if (elems.size() >= 8) {
            out.attestationVersion = readInt(elems.get(0).value);
            out.attestationSecurityLevel = readInt(elems.get(1).value);
            out.keymasterSecurityLevel = readInt(elems.get(3).value);
            if (!parseAuthListForRot(elems.get(7).value, out)) {
                parseAuthListForRot(elems.get(6).value, out);
            }
        }
        return out;
    }

    private static boolean parseAuthListForRot(byte[] authSeqBytes, AttestExt out) {
        DerReader r = new DerReader(authSeqBytes);
        DerTlv t;
        while ((t = r.next()) != null) {
            if (t.tagClass == 2 && t.tagNumber == 704) {
                DerReader rotR = new DerReader(t.value);
                DerTlv rotSeq = rotR.next();
                if (rotSeq != null && rotSeq.tag == 0x30) {
                    DerReader fields = new DerReader(rotSeq.value);
                    DerTlv f0 = fields.next();
                    DerTlv f1 = fields.next();
                    DerTlv f2 = fields.next();
                    DerTlv f3 = fields.next();
                    if (f0 != null) out.verifiedBootKey = toHex(f0.value);
                    if (f1 != null && f1.value.length > 0) out.deviceLocked = (f1.value[0] != 0);
                    if (f2 != null) out.verifiedBootState = readInt(f2.value);
                    if (f3 != null) out.verifiedBootHash = toHex(f3.value);
                    out.hasRootOfTrust = true;
                    return true;
                }
            }
        }
        return false;
    }

    private static int readInt(byte[] b) {
        if (b == null || b.length == 0) return 0;
        int val = 0;
        for (byte x : b) {
            val = (val << 8) | (x & 0xFF);
        }
        return val;
    }

    private static final class DerTlv {
        final int tag;
        final int tagClass;
        final int tagNumber;
        final byte[] value;

        DerTlv(int tag, int tagClass, int tagNumber, byte[] value) {
            this.tag = tag;
            this.tagClass = tagClass;
            this.tagNumber = tagNumber;
            this.value = value;
        }
    }

    private static final class DerReader {
        private final byte[] buf;
        private int pos = 0;

        DerReader(byte[] buf) {
            this.buf = buf;
        }

        DerTlv next() {
            if (buf == null || pos >= buf.length) return null;
            int first = buf[pos++] & 0xFF;
            int tagClass = (first >> 6) & 0x03;
            int tagNum = first & 0x1F;
            if (tagNum == 0x1F) {
                tagNum = 0;
                while (pos < buf.length) {
                    int b = buf[pos++] & 0xFF;
                    tagNum = (tagNum << 7) | (b & 0x7F);
                    if ((b & 0x80) == 0) break;
                }
            }
            if (pos >= buf.length) return null;
            int lenByte = buf[pos++] & 0xFF;
            int len;
            if ((lenByte & 0x80) == 0) {
                len = lenByte;
            } else {
                int numBytes = lenByte & 0x7F;
                if (numBytes == 0 || pos + numBytes > buf.length) return null;
                len = 0;
                for (int i = 0; i < numBytes; i++) {
                    len = (len << 8) | (buf[pos++] & 0xFF);
                }
            }
            if (len < 0 || pos + len > buf.length) return null;
            byte[] val = Arrays.copyOfRange(buf, pos, pos + len);
            pos += len;
            return new DerTlv(first, tagClass, tagNum, val);
        }
    }
}
