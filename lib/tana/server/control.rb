require "fileutils"
require "json"
require "socket"

module Tana
  class Server
    # Local UNIX-socket control plane for inspecting stats and triggering
    # operational actions (status, stats, restart, reload, threads, stop)
    # without exposing metrics on TCP or looking up PIDs.
    class Control
      ACTIONS = ["status", "stats", "restart", "reload", "threads", "stop"].freeze
      MAX_LINE = 256

      def self.send_command(path, command, timeout: 5.0)
        sock = UNIXSocket.new(path)
        sock.timeout = timeout if sock.respond_to?(:timeout=)
        begin
          sock.write("#{command}\n")
          sock.gets || ""
        ensure
          sock.close unless sock.closed?
        end
      end

      def initialize(path, server: nil, lifecycle: nil, cluster: nil)
        @path = path
        @server = server
        @lifecycle = lifecycle
        @cluster = cluster
        @socket = nil
        @socket_dev = nil
        @socket_ino = nil
        @thread = nil
        @stopping = false
      end

      def start(replace: false)
        dir = File.dirname(@path)
        FileUtils.mkdir_p(dir) unless dir == "." || Dir.exist?(dir)
        if replace
          tmp = File.join(dir, ".t#{Process.pid}")
          if tmp.bytesize < 104
            File.unlink(tmp) if File.exist?(tmp)
            @socket = UNIXServer.new(tmp)
            File.chmod(0o600, tmp)
            File.rename(tmp, @path)
          else
            File.unlink(@path) if File.exist?(@path) && File.socket?(@path)
            @socket = UNIXServer.new(@path)
            File.chmod(0o600, @path)
          end
        else
          if File.exist?(@path) && File.socket?(@path)
            raise Errno::EADDRINUSE, "control socket already active: #{@path}" if socket_live?(@path)

            File.unlink(@path)
          end
          @socket = UNIXServer.new(@path)
          File.chmod(0o600, @path)
        end
        stat = File.stat(@path)
        @socket_dev = stat.dev
        @socket_ino = stat.ino
        @thread = Thread.new { accept_loop }
        @path
      end

      private

      def socket_live?(path)
        probe = UNIXSocket.new(path)
        probe.close
        true
      rescue Errno::ECONNREFUSED, Errno::ENOENT
        false
      rescue SystemCallError
        true
      end

      public

      def stop
        @stopping = true
        @socket&.close unless @socket&.closed?
        @thread&.join(1.0)
        if @path && @socket_ino && File.exist?(@path) && File.socket?(@path)
          stat = File.stat(@path)
          File.unlink(@path) if stat.dev == @socket_dev && stat.ino == @socket_ino
        end
      rescue IOError, SystemCallError
        nil
      end

      private

      def accept_loop
        until @stopping
          begin
            client = @socket.accept
          rescue IOError, SystemCallError
            break if @stopping || @socket.closed?

            next
          end
          handle(client)
        end
      end

      def handle(client)
        client.timeout = 2.0 if client.respond_to?(:timeout=)
        line = client.gets("\n", MAX_LINE)
        cmd = line ? line.strip.downcase : ""
        payload = dispatch(cmd)
        client.write("#{JSON.generate(payload)}\n")
      rescue IOError, SystemCallError
        nil
      ensure
        begin
          client.close unless client.closed?
        rescue IOError, SystemCallError
          nil
        end
      end

      def dispatch(cmd)
        case cmd
        when "status"
          if @cluster
            pids = @cluster.worker_pids
            { "ok" => true, "pid" => Process.pid, "workers_live" => pids.length, "workers_configured" => @cluster.worker_count }
          else
            { "ok" => true, "pid" => Process.pid, "healthy" => @server ? @server.healthy? : true }
          end
        when "stats"
          if @cluster
            { "ok" => true, "stats" => @cluster.stats }
          elsif @server
            data = @server.stats.dup
            data["events"] = @server.counters.events_snapshot
            { "ok" => true, "stats" => data }
          else
            { "ok" => false, "error" => "no server attached" }
          end
        when "restart"
          if @cluster
            @cluster.rolling_restart
            { "ok" => true, "action" => "restart" }
          else
            { "ok" => false, "error" => "restart requires cluster mode" }
          end
        when "reload"
          if @cluster
            @cluster.reload_tls
            { "ok" => true, "action" => "reload" }
          elsif @lifecycle
            @lifecycle.reload
            { "ok" => true, "action" => "reload" }
          else
            { "ok" => false, "error" => "reload unavailable" }
          end
        when "threads"
          if @cluster
            @cluster.dump_threads
            { "ok" => true, "action" => "threads" }
          elsif @lifecycle
            @lifecycle.dump_threads
            { "ok" => true, "action" => "threads" }
          else
            { "ok" => false, "error" => "threads unavailable" }
          end
        when "stop"
          if @cluster
            @cluster.stop
            { "ok" => true, "action" => "stop" }
          elsif @lifecycle
            @lifecycle.stop
            { "ok" => true, "action" => "stop" }
          else
            { "ok" => false, "error" => "stop unavailable" }
          end
        else
          { "ok" => false, "error" => "unknown command #{cmd.inspect}" }
        end
      end
    end
  end
end
