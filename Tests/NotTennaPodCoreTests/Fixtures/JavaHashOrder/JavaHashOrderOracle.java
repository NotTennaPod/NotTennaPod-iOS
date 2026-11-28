// Writes java-hash-order.json: the iteration order of a default java.util.HashMap<String, Float> through resizes and tree bins,
// and the order AntennaPod's CombinedSearcher.weightSearchResults gives the same URLs (its HashMap, a stable sort by score).
// Run: javac -d out JavaHashOrderOracle.java && java --add-opens java.base/java.util=ALL-UNNAMED -cp out JavaHashOrderOracle > java-hash-order.json
// The checkpoints read the map's own table by reflection, to record the regime each step reached.
import java.lang.reflect.Field;
import java.util.*;

public class JavaHashOrderOracle {
    static final String A = "https://example.test/collide/", B = "https://example.test/other-59/";

    // "Aa" and "BB" share String.hashCode (2112), so every key of a group has one hash and one bucket at every capacity.
    static List<String> group(String prefix, int blocks) {
        List<String> keys = new ArrayList<>(List.of(""));
        for (int i = 0; i < blocks; i++) {
            List<String> next = new ArrayList<>();
            for (String k : keys) { next.add(k + "Aa"); next.add(k + "BB"); }
            keys = next;
        }
        List<String> out = new ArrayList<>();
        for (String k : keys) out.add(prefix + k + ".xml");
        return out;
    }

    static int fill = 0;
    static String fill() { return "https://example.test/feed-" + (fill++) + ".xml"; }

    public static void main(String[] args) throws Exception {
        List<String> a = group(A, 4), b = group(B, 2);
        List<String> puts = new ArrayList<>();
        List<String> checkpoints = new ArrayList<>();
        HashMap<String, Float> map = new HashMap<>();
        Runnable none = () -> {};
        int ai = 0, bi = 0;
        String[][] plan = {
            {"a", "8"}, {"f", "4"}, {"check", "eight colliding URLs in one list bin, capacity 16"},
            {"a", "1"}, {"check", "a ninth in the bin below capacity 64 resizes instead: 32"},
            {"a", "1"}, {"check", "a tenth resizes again: 64"},
            {"a", "1"}, {"check", "an eleventh at capacity 64 makes the bin a tree"},
            {"b", "2"}, {"check", "two URLs of another hash join the tree"},
            {"dup", "A3"}, {"dup", "B1"}, {"dup", "F2"},
            {"a", "2"}, {"fillTo", "49"}, {"check", "past 48 entries the table doubles to 128: the tree splits, the larger half stays a tree, the other becomes a list"},
            {"a", "3"}, {"b", "1"}, {"dup", "A12"}, {"check", "more URLs join the tree and the list"},
        };
        for (String[] step : plan) {
            switch (step[0]) {
                case "a" -> { for (int i = 0; i < Integer.parseInt(step[1]); i++) put(map, puts, a.get(ai++)); }
                case "b" -> { for (int i = 0; i < Integer.parseInt(step[1]); i++) put(map, puts, b.get(bi++)); }
                case "f" -> { for (int i = 0; i < Integer.parseInt(step[1]); i++) put(map, puts, fill()); }
                case "fillTo" -> { while (map.size() < Integer.parseInt(step[1])) put(map, puts, fill()); }
                case "dup" -> {
                    char g = step[1].charAt(0); int n = Integer.parseInt(step[1].substring(1)) - 1;
                    put(map, puts, g == 'A' ? a.get(n) : g == 'B' ? b.get(n) : "https://example.test/feed-" + n + ".xml");
                }
                case "check" -> checkpoints.add(checkpoint(map, a.get(0), b.get(0), step[1], puts.size()));
            }
        }
        // CombinedSearcher.weightSearchResults with one provider per put, each of weight 1 and holding that URL alone:
        // a URL put twice scores 2, every other URL 1; Collections.sort is stable over the HashMap's entry order.
        HashMap<String, Float> ranking = new HashMap<>();
        for (String url : puts) ranking.put(url, (ranking.containsKey(url) ? ranking.get(url) : 0f) + 1f / (0 + 1f));
        List<Map.Entry<String, Float>> sorted = new ArrayList<>(ranking.entrySet());
        Collections.sort(sorted, (o1, o2) -> Double.compare(o2.getValue(), o1.getValue()));
        List<String> combined = new ArrayList<>();
        for (Map.Entry<String, Float> e : sorted) combined.add(e.getKey());

        StringBuilder out = new StringBuilder("{\n");
        out.append("  \"generator\": \"JavaHashOrderOracle.java\",\n");
        out.append("  \"java\": ").append(q(System.getProperty("java.vendor") + " " + System.getProperty("java.version"))).append(",\n");
        out.append("  \"checkpoints\": ").append(list(checkpoints)).append(",\n");
        out.append("  \"puts\": ").append(list(puts)).append(",\n");
        out.append("  \"iteration\": ").append(list(new ArrayList<>(map.keySet()))).append(",\n");
        out.append("  \"combined\": ").append(list(combined)).append("\n}\n");
        System.out.print(out);
    }

    static void put(HashMap<String, Float> map, List<String> puts, String key) { map.put(key, 1f); puts.add(key); }

    static String checkpoint(HashMap<String, Float> map, String a, String b, String note, int puts) throws Exception {
        Field f = HashMap.class.getDeclaredField("table"); f.setAccessible(true);
        Object[] table = (Object[]) f.get(map);
        return note + " | puts " + puts + ", size " + map.size() + ", capacity " + table.length
            + ", the first group's bucket: " + bin(table, a) + ", the second group's bucket: " + bin(table, b);
    }

    static String bin(Object[] table, String key) throws Exception {
        int h = key.hashCode(); h ^= (h >>> 16);
        Object node = table[h & (table.length - 1)];
        if (node == null) return "empty";
        Field next = node.getClass().getSuperclass().getName().endsWith("LinkedHashMap$Entry")
            ? Class.forName("java.util.HashMap$Node").getDeclaredField("next") : node.getClass().getDeclaredField("next");
        next.setAccessible(true);
        int n = 0; for (Object x = node; x != null; x = next.get(x)) n++;
        return (node.getClass().getSimpleName().equals("TreeNode") ? "tree" : "list") + " of " + n;
    }

    static String q(String s) {
        StringBuilder b = new StringBuilder("\"");
        for (char c : s.toCharArray()) b.append(c == '"' || c == '\\' ? "\\" + c : String.valueOf(c));
        return b.append('"').toString();
    }
    static String list(List<String> xs) {
        StringBuilder b = new StringBuilder("[\n");
        for (int i = 0; i < xs.size(); i++) b.append("    ").append(q(xs.get(i))).append(i + 1 < xs.size() ? ",\n" : "\n");
        return b.append("  ]").toString();
    }
}
