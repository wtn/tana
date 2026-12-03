require "test_helper"
require "socket"

module NginxTest
  include TanaTest

  NGINX = ENV.fetch("NGINX", "nginx")

  def wait_for_port(port, timeout: 8)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue SystemCallError
      flunk "nothing listens on #{port}\n#{File.read(@log)}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
      retry
    end
  end

  def start_nginx(port, locations, tls: false)
    skip "nginx is not installed" unless system(NGINX, "-v", out: File::NULL, err: File::NULL)

    paths = %w[client_body proxy fastcgi uwsgi scgi].map { |path| "#{path}_temp_path #{path};" }
    File.write(File.join(@dir, "nginx.conf"), <<~CONF)
      daemon off;
      worker_processes 1;
      pid nginx.pid;
      error_log stderr;
      events {}
      http {
        access_log off;
        #{paths.join("\n")}
        server {
          listen 127.0.0.1:#{port}#{tls ? " ssl" : ""};
          #{locations}
        }
      }
    CONF
    command = [NGINX, "-p", @dir, "-c", "nginx.conf"]
    output = IO.popen([*command, "-t"], err: [:child, :out], &:read)
    skip "nginx lacks upstream HTTP/2" if output.include?('invalid value "2" in "proxy_http_version" directive')
    assert_predicate $?, :success?, output
    @nginx = Process.spawn(*command, out: [@log, "a"], err: [:child, :out])
    wait_for_port(port)
  end
end
