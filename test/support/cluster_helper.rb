module ClusterTest
  def fetch_h1(path)
    s = UNIXSocket.new(path)
    s.timeout = 5.0
    begin
      s.write("GET /pid HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n")
      raw = s.read
      _, body = raw.split("\r\n\r\n", 2)
      body
    ensure
      s.close
    end
  end
end
