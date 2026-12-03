// Requests of java.net.HttpURLConnection for the forms scenario of
// capture.rb.
//   javac -d tmp/captures/java test/captures/tool/clients/Forms.java
//   java -cp tmp/captures/java Forms http://127.0.0.1:47381
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;

public class Forms {
  static void drain(HttpURLConnection connection) throws Exception {
    InputStream in = connection.getInputStream();
    byte[] buffer = new byte[4096];
    while (in.read(buffer) >= 0) {
    }
    in.close();
  }

  static String form() throws Exception {
    return "q=" + URLEncoder.encode("café au lait", "UTF-8") + "&" + URLEncoder.encode("tags[]", "UTF-8") + "="
        + URLEncoder.encode("a&b", "UTF-8") + "&pct=" + URLEncoder.encode("100%", "UTF-8");
  }

  public static void main(String[] args) throws Exception {
    String base = args[0];
    HttpURLConnection get = (HttpURLConnection) new URL(base + "/java/get?" + form()).openConnection();
    drain(get);

    HttpURLConnection post = (HttpURLConnection) new URL(base + "/java/urlencoded").openConnection();
    post.setRequestMethod("POST");
    post.setDoOutput(true);
    OutputStream out = post.getOutputStream();
    out.write(form().getBytes("UTF-8"));
    out.close();
    drain(post);
  }
}
