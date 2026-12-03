require "io/nonblock"
require "socket"
require "tmpdir"
require "fileutils"
require "tana/server"
require "tana/server/descriptors"
require "tana/server/metrics"

module Tana
  class Server
    # Multi-process cluster supervisor for CRuby. Binds listening sockets
    # once in the supervisor, forks N workers (either threaded Tana::Server
    # or single-threaded Tana::Server::Reactor), supervises crashes, and
    # performs zero-downtime rolling restarts on SIGUSR1.
    class Cluster
      ListenerSpec = Struct.new(:socket, :unix, :path, :tls_context, :proxy_protocol)

      # Returns the current process resident set size (RSS) in MiB.
      def self.rss_mb
        if File.readable?("/proc/self/status")
          File.foreach("/proc/self/status") do |line|
            next unless line.start_with?("VmRSS:")

            kb = line.byteslice(6, line.bytesize - 6).to_i
            return kb / 1024.0
          end
        end
        out = IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read)
        out.to_i / 1024.0
      rescue SystemCallError, IOError
        0.0
      end

      # The request limit of the worker in slot: max plus up to a tenth
      # of max spread over the slots, so that the workers of an even
      # load do not recycle at the same time.
      def self.request_limit(max, slot, workers)
        return max if max <= 0

        max + (max * slot / (10 * workers))
      end

      attr_reader :worker_count, :config, :restarts
      attr_writer :control

      def initialize(
        workers:,
        app: nil,
        app_loader: nil,
        config: Config.new,
        reactor: nil,
        http1: nil,
        http1_websocket: nil,
        preload: false,
        before_fork: nil,
        after_fork: nil,
        notify_socket: nil,
        notify_file: nil,
        watchdog_usec: 0,
        ready_timeout: 15.0,
        respawn_delay: 0.1,
        access_log_io: $stdout,
        max_requests: nil,
        max_rss_mb: nil,
        rss_reader: nil,
        on_reload_tls: nil,
        dump_io: $stderr,
        reexec_argv: nil,
        on_ready: nil
      )
        raise ArgumentError, "workers must be >= 1" if workers.to_i < 1
        raise ArgumentError, "app or app_loader is required" if app.nil? && app_loader.nil?

        @worker_count = workers.to_i
        @app = app
        @app_loader = app_loader
        @config = config
        @reactor = reactor
        @http1 = http1
        @http1_websocket = http1_websocket
        @preload = preload || !app.nil?
        @before_fork = before_fork
        @after_fork = after_fork
        @notify_socket = notify_socket
        @notify_file = notify_file
        @ready_timeout = ready_timeout
        @respawn_delay = [respawn_delay, 0.01].max
        @backoff = Array.new(@worker_count, @respawn_delay)
        @ready_at = Array.new(@worker_count)
        @watchdog_interval = watchdog_usec / 2_000_000.0
        @next_ping = nil
        @access_log_io = access_log_io
        @max_requests = max_requests
        @max_rss_mb = max_rss_mb
        @rss_reader = rss_reader
        @on_reload_tls = on_reload_tls
        @dump_io = dump_io
        @reexec_argv = reexec_argv
        @on_ready = on_ready

        @pending_unlinks = {}
        @healthy_workers = {}
        @listeners = []
        @extra_fds = {}
        @slots = Array.new(@worker_count)
        @workers = {}
        @retiring = {}
        @respawn_at = {}
        @restarts = 0
        @stopping = false
        @restart_requested = false
        @reload_tls_requested = false
        @dump_threads_requested = false
        @reexec_requested = false
        @reexeced = false
        @sig_r, @sig_w = IO.pipe
        @recycle_r = nil
        @recycle_w = nil
        @recycle_buffer = +""
        @replace_requests = []
        @snapshot_text = nil
      end

      def listen_tcp(host, port, reuse_port: false)
        socket =
          if reuse_port
            require "tana/server/socket_activation"
            SocketActivation.bind_tcp(host, port, reuse_port: true)
          else
            TCPServer.new(host, port)
          end
        @listeners << ListenerSpec.new(socket, false, nil, nil, false)
        socket.local_address.ip_port
      end

      def listen_unix(path, mode: 0o600)
        socket = Server::Listener.bind_unix(path, mode: mode)
        @listeners << ListenerSpec.new(socket, true, path, nil, false)
      end

      def listen_tls(host, port, context, proxy_protocol: false, reuse_port: false)
        require "tana/server/tls"
        socket =
          if reuse_port
            require "tana/server/socket_activation"
            SocketActivation.bind_tcp(host, port, reuse_port: true)
          else
            TCPServer.new(host, port)
          end
        @listeners << ListenerSpec.new(socket, false, nil, context, proxy_protocol)
        socket.local_address.ip_port
      end

      def listen_fd(fd, tls_context: nil, proxy_protocol: false)
        require "tana/server/socket_activation"
        socket = SocketActivation.wrap(fd)
        unix = socket.is_a?(UNIXServer)
        require "tana/server/tls" if tls_context && !unix
        owned = ENV.fetch("TANA_OWNED_UNIX_FDS", "").split(",")
        @pending_unlinks[@listeners.size] = socket.path if unix && owned.include?(fd.to_s)
        @listeners << ListenerSpec.new(socket, unix, nil, unix ? nil : tls_context, proxy_protocol)
        unix ? 0 : socket.local_address.ip_port
      end

      def extra_fd(env_name, io)
        @extra_fds[env_name] = io
      end

      def worker_pids
        @slots.compact
      end

      def stats
        pids = worker_pids
        result = {
          "mode" => "cluster",
          "pid" => Process.pid,
          "workers_configured" => @worker_count,
          "workers_live" => pids.length,
          "worker_pids" => pids,
          "restarts" => @restarts,
          "rss_mb" => Cluster.rss_mb.round(1),
        }
        aggregate = metrics_aggregate
        result["aggregate"] = aggregate if aggregate
        result
      end

      # The sums of the worker snapshots and of the workers that exited:
      # the stats of Server#stats, "events", "histograms" (the layout of
      # Counters#histograms) and "workers_reporting". nil before the
      # cluster runs.
      def metrics_aggregate
        dir = @metrics_dir
        return nil if dir.nil? || !Dir.exist?(dir)

        stats = Metrics.counts
        events = Metrics.counts
        histograms = Array.new(Counters::HISTOGRAM_SIZE, 0)
        workers = Metrics.merge_directory(dir, "", stats, events, histograms)
        stats.merge("events" => events, "histograms" => histograms, "workers_reporting" => workers)
      end

      def stop
        @stopping = true
        signal_pipe("S")
      end

      def rolling_restart
        @restart_requested = true
        signal_pipe("R")
      end

      def reloadable?
        !@on_reload_tls.nil?
      end

      def reload_tls
        @reload_tls_requested = true
        signal_pipe("H")
      end

      def dump_threads
        @dump_threads_requested = true
        signal_pipe("T")
      end

      def reexec
        @reexec_requested = true
        signal_pipe("U")
      end

      def run(trap: true)
        if @preload && @app.nil?
          loaded = @app_loader.call
          if loaded.is_a?(Array) && loaded.size == 2 && loaded[1].is_a?(Config)
            @app, @config = loaded
          else
            @app = loaded
          end
        end

        @metrics_dir = Dir.mktmpdir("tana-metrics")
        @config.metrics_dir = @metrics_dir
        @recycle_r, @recycle_w = IO.pipe

        # Forked workers share the listener flags. A temporary change around
        # accept_nonblock can leave another worker blocked in accept.
        @listeners.each { |spec| spec.socket.nonblock = true }
        hook = @before_fork || @config.before_fork
        hook&.call

        if trap
          Signal.trap("TERM") { stop }
          Signal.trap("INT") { stop }
          Signal.trap("USR1") { rolling_restart }
          Signal.trap("HUP") { reload_tls if @on_reload_tls }
          Signal.trap("TTIN") { dump_threads } if Signal.list.key?("TTIN")
          Signal.trap("INFO") { dump_threads } if Signal.list.key?("INFO")
          Signal.trap("USR2") { reexec } if @reexec_argv && Signal.list.key?("USR2")
          Signal.trap("CHLD") { signal_pipe("C") }
        end

        boot_failed = false
        @worker_count.times do |slot|
          break if @stopping

          pid = spawn_worker(slot, wait: true)
          unless pid
            boot_failed = !@stopping
            @stopping = true
            break
          end
          @slots[slot] = pid
        end

        if @stopping
          shutdown_workers
          return boot_failed ? 1 : 0
        end

        @on_ready&.call
        notify("READY=1")
        acknowledge_reexec_ready
        @next_ping = now + @watchdog_interval if @watchdog_interval > 0
        update_title

        until @stopping
          wait = watchdog_wait(next_wait_interval)
          ready = IO.select([@sig_r, @recycle_r], nil, nil, wait)
          if ready
            drain_signal_pipe if ready[0].include?(@sig_r)
            drain_recycle_pipe if ready[0].include?(@recycle_r)
          end
          reap_children
          break if @stopping

          replace_recycled_workers
          kill_overdue_workers

          if @restart_requested
            @restart_requested = false
            perform_rolling_restart
            break if @stopping
          end

          if @reload_tls_requested
            @reload_tls_requested = false
            perform_reload_tls
          end

          if @dump_threads_requested
            @dump_threads_requested = false
            perform_dump_threads
          end

          if @reexec_requested
            @reexec_requested = false
            perform_reexec
            break if @stopping
          end

          respawn_due_slots
          update_title
        end

        notify("STOPPING=1") unless @reexeced
        shutdown_workers
        0
      ensure
        close_listeners
        @sig_r.close unless @sig_r.closed?
        @sig_w.close unless @sig_w.closed?
        FileUtils.remove_entry(@metrics_dir, true) if @metrics_dir
        @recycle_r.close if @recycle_r && !@recycle_r.closed?
        @recycle_w.close if @recycle_w && !@recycle_w.closed?
      end

      private

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def signal_pipe(byte)
        @sig_w.write_nonblock(byte, exception: false) unless @sig_w.closed?
      rescue IOError, SystemCallError
        nil
      end

      def drain_signal_pipe
        while true
          chunk = @sig_r.read_nonblock(64, exception: false)
          break if chunk.nil? || chunk == :wait_readable

          @stopping = true if chunk.include?("S")
          @restart_requested = true if chunk.include?("R")
          @reload_tls_requested = true if chunk.include?("H")
          @dump_threads_requested = true if chunk.include?("T")
          @reexec_requested = true if chunk.include?("U")
        end
      rescue IOError, SystemCallError
        nil
      end

      def spawn_worker(slot, wait: true)
        supervisor = Process.pid
        ready_r, ready_w = IO.pipe
        pid = fork do
          Signal.trap("TERM", "DEFAULT")
          Signal.trap("INT", "DEFAULT")
          Signal.trap("USR1", "DEFAULT")
          Signal.trap("HUP", "DEFAULT")
          Signal.trap("TTIN", "DEFAULT") if Signal.list.key?("TTIN")
          Signal.trap("INFO", "DEFAULT") if Signal.list.key?("INFO")
          Signal.trap("USR2", "DEFAULT") if Signal.list.key?("USR2")
          Signal.trap("CHLD", "DEFAULT")
          @sig_r.close unless @sig_r.closed?
          @sig_w.close unless @sig_w.closed?
          @recycle_r.close unless @recycle_r.closed?
          ready_r.close
          @control&.close_in_worker
          reexec_ready_pipe&.close
          run_worker(slot, ready_w, supervisor)
        end
        ready_w.close
        @workers[pid] = slot

        return pid unless wait

        if wait_for_ready(pid, ready_r)
          @ready_at[slot] = now
          pid
        else
          @workers.delete(pid)
          terminate_pid(pid, 1.0)
          nil
        end
      ensure
        ready_r.close if ready_r && !ready_r.closed?
      end

      def wait_for_ready(pid, ready_r)
        deadline = now + @ready_timeout
        while true
          return false if @stopping

          left = deadline - now
          return false if left <= 0.0

          if ready_r.wait_readable(watchdog_wait([left, 0.25].min))
            byte = ready_r.read_nonblock(1, exception: false)
            return true if byte == "R"
            return false if byte.nil?
          end
          return false if @stopping

          exited =
            begin
              Process.waitpid(pid, Process::WNOHANG)
            rescue Errno::ECHILD
              pid
            end
          return false if exited
        end
      end

      def run_worker(slot, ready_w, supervisor)
        Process.setproctitle("tana: worker #{slot}")
        stop_r, stop_w = IO.pipe
        Signal.trap("TERM") { stop_w.write_nonblock("x", exception: false) }
        Signal.trap("INT") { stop_w.write_nonblock("x", exception: false) }
        # The supervisor sends USR1 to a worker only once its replacement is ready.
        Signal.trap("USR1") { stop_w.write_nonblock("r", exception: false) }
        Signal.trap("HUP") { stop_w.write_nonblock("h", exception: false) } if @on_reload_tls
        Signal.trap("TTIN") { stop_w.write_nonblock("t", exception: false) } if Signal.list.key?("TTIN")
        Signal.trap("INFO") { stop_w.write_nonblock("t", exception: false) } if Signal.list.key?("INFO")

        app = @app
        config = @config
        if app.nil?
          loaded = @app_loader.call
          if loaded.is_a?(Array) && loaded.size == 2 && loaded[1].is_a?(Config)
            app, config = loaded
          else
            app = loaded
          end
        end

        config.access_log_format = :json if config.access_log == :json
        after = @after_fork || config.after_fork
        after&.call(slot)
        config.worker_id = slot
        config.metrics_dir = @metrics_dir

        owned_log = nil
        config.access_log_format = :json if config.access_log == :json
        if config.access_log && !config.access_log.respond_to?(:log)
          require "tana/server/access_log"
          config.access_log, owned = Server::AccessLog.build(config.access_log, default_io: @access_log_io)
          owned_log = config.access_log if owned
        end

        use_reactor = @reactor.nil? ? config.reactor : @reactor
        use_http1 = @http1.nil? ? config.http1 : @http1
        use_http1_ws = !use_http1 && (@http1_websocket.nil? ? config.http1_websocket : @http1_websocket)
        server = build_worker_server(app, config, use_reactor, use_http1, use_http1_ws)
        attach_worker_listeners(server, use_reactor)
        exit!(1) if Process.ppid != supervisor
        warning = Descriptors.fit(config, reactor: use_reactor)
        $stderr.write(warning) if warning && slot == 0
        server.start

        ready_w.write("R")
        ready_w.close

        max_requests = Cluster.request_limit(@max_requests.nil? ? config.worker_max_requests : @max_requests, slot, @worker_count)
        max_rss_mb = @max_rss_mb.nil? ? config.worker_max_rss_mb : @max_rss_mb
        ticks = 0
        worker_stopping = false
        handoff = false
        replace_at = nil
        next_snapshot = 0.0
        next_health = 0.0
        poll = @watchdog_interval > 0 ? [0.25, @watchdog_interval / 2].min : 0.25
        until worker_stopping
          if now >= next_snapshot
            write_metrics_snapshot(server, slot)
            next_snapshot = now + 1.0
          end
          if @watchdog_interval > 0 && now >= next_health
            if server.healthy?
              @recycle_w.write_nonblock("#{slot} #{Process.pid} #{now}\n", exception: false)
            end
            next_health = now + @watchdog_interval / 2
          end
          if stop_r.wait_readable(poll)
            bytes = stop_r.read_nonblock(64, exception: false)
            if bytes.nil?
              worker_stopping = true
            elsif bytes != :wait_readable
              i = 0
              while i < bytes.bytesize
                b = bytes.getbyte(i)
                if b == 0x78 || b == 0x72 # "x" or "r"
                  handoff = b == 0x72
                  worker_stopping = true
                  break
                elsif b == 0x68 && @on_reload_tls # "h"
                  begin
                    fresh = @on_reload_tls.call
                    server.reload_tls(fresh) unless fresh.nil?
                  rescue StandardError => e
                    server.error(e, "reload")
                  end
                elsif b == 0x74 # "t"
                  write_thread_dump("worker #{slot} thread dump")
                end
                i += 1
              end
            end
            next
          end
          exit!(1) if Process.ppid != supervisor
          raise "reactor thread exited" if use_reactor && !server.alive?

          reason = nil
          if max_requests > 0 && server.counters.requests_total >= max_requests
            reason = "#{max_requests} requests"
          elsif max_rss_mb > 0
            ticks += 1
            if @rss_reader || (ticks % 4 == 0)
              rss = @rss_reader ? @rss_reader.call.to_f : Cluster.rss_mb
              reason = "#{rss.round(1)}MB RSS (limit #{max_rss_mb}MB)" if rss >= max_rss_mb
            end
          end
          if reason && replace_at.nil?
            $stderr.write("tana: worker #{slot} (pid #{Process.pid}) reached #{reason}, recycling\n")
            replace_at = now
            # Preserve completed work if the worker exits before the final snapshot.
            write_metrics_snapshot(server, slot)
            break unless request_replacement(slot)
          end
          # Retry failed boots while the current worker keeps serving.
          replace_at = nil if replace_at && now - replace_at > @ready_timeout + 5.0
        end
        server.stop_accepting if replace_at || handoff
        server.drain
        write_metrics_snapshot(server, slot)
        if owned_log
          owned_log.close
        elsif config.access_log.respond_to?(:close)
          config.access_log.close
        end
        exit!(0)
      rescue StandardError => e
        $stderr.write("tana: worker #{slot} failed: #{e.class}: #{e.message}\n")
        ready_w.close unless ready_w.closed?
        exit!(1)
      end

      def build_worker_server(app, config, use_reactor, use_http1, use_http1_ws)
        require "tana/server/app_stack"
        raw_app = app
        app = Server::AppStack.wrap(raw_app, config)
        if use_reactor
          require "tana/server/reactor"
          server = Server::Reactor.new(app, config)
        else
          server = Server.new(app, config)
          if use_http1
            require "tana/server/http1"
            Server::HTTP1.enable(server)
          elsif use_http1_ws
            require "tana/server/upgrade"
            Server::Upgrade.enable(server)
          end
        end
        raw_app.on_error = ->(error, context) { server.error(error, context) } if raw_app.respond_to?(:on_error=)
        raw_app.on_event = ->(name) { server.counters.count(name) } if raw_app.respond_to?(:on_event=)
        server
      end

      def attach_worker_listeners(server, use_reactor)
        @listeners.each do |spec|
          if spec.tls_context
            if use_reactor
              server.listen_tls_socket(spec.socket, spec.tls_context, proxy_protocol: spec.proxy_protocol)
            else
              require "tana/server/tls"
              server.add_listener(Server::TLS::Listener.new(server, spec.socket, spec.tls_context, proxy_protocol: spec.proxy_protocol))
            end
          elsif use_reactor
            server.listen_socket(spec.socket, unix: spec.unix, unlink: false)
          else
            server.add_listener(Server::Listener.new(server, spec.socket, spec.unix, false))
          end
        end
      end

      # In a worker at its limit: asks the supervisor for a replacement.
      # False when the request could not be sent.
      def request_replacement(slot)
        @recycle_w.write("#{slot} #{Process.pid}\n")
        true
      rescue IOError, SystemCallError
        false
      end

      def drain_recycle_pipe
        while true
          chunk = @recycle_r.read_nonblock(4096, exception: false)
          break if chunk.nil? || chunk == :wait_readable

          @recycle_buffer << chunk
        end
        while (newline = @recycle_buffer.index("\n"))
          slot, pid, heartbeat = @recycle_buffer.slice!(0, newline + 1).split
          slot = slot.to_i
          pid = pid.to_i
          if heartbeat
            @healthy_workers[slot] = [pid, heartbeat.to_f] if @workers[pid] == slot
          else
            @replace_requests << [slot, pid]
          end
        end
      rescue IOError, SystemCallError
        nil
      end

      # Starts the replacement of each worker that asked for one, and
      # sends TERM to the old worker once the new one is ready. The old
      # worker serves until then. A slot whose last replaced worker
      # still drains waits, so a slot has at most two workers.
      def replace_recycled_workers
        waiting = []
        while (request = @replace_requests.shift)
          slot, old_pid = request
          next if @stopping || slot.negative? || slot >= @worker_count || @slots[slot] != old_pid

          if @retiring.any? { |pid, _| pid != old_pid && @workers[pid] == slot }
            waiting << request
            next
          end

          new_pid = spawn_worker(slot, wait: true)
          next unless new_pid

          @slots[slot] = new_pid
          @respawn_at.delete(slot)
          @backoff[slot] = @respawn_delay
          @restarts += 1
          @retiring[old_pid] = now + drain_budget
          begin
            Process.kill("TERM", old_pid)
          rescue Errno::ESRCH
            nil
          end
          $stderr.write("tana: worker #{slot} (pid #{old_pid}) replaced by pid #{new_pid}\n")
        end
        @replace_requests.concat(waiting)
      end

      # Kills a replaced worker that drains past its budget.
      def kill_overdue_workers
        current = now
        @retiring.each do |pid, deadline|
          next unless deadline.is_a?(Float) && current > deadline

          begin
            Process.kill("KILL", pid)
          rescue Errno::ESRCH
            nil
          end
          @retiring[pid] = true
        end
      end

      # The snapshot file of a worker in the metrics directory.
      def metrics_file(slot, pid)
        File.join(@metrics_dir, "#{Metrics::WORKER_PREFIX}#{slot}-#{pid}")
      end

      # In a worker: writes the stats, events and histograms of the
      # server to its snapshot file, by rename.
      def write_metrics_snapshot(server, slot)
        return if @metrics_dir.nil?

        text = Metrics.snapshot(server.stats, server.counters.events_snapshot, server.counters.histograms)
        return if text == @snapshot_text

        temp = File.join(@metrics_dir, ".#{slot}-#{Process.pid}.tmp")
        File.write(temp, text)
        File.rename(temp, metrics_file(slot, Process.pid))
        @snapshot_text = text
      rescue SystemCallError, IOError
        nil
      end

      # In the supervisor, after a worker exits: adds the counters of its
      # last snapshot to the retired file and removes the snapshot.
      def retire_metrics(pid)
        return if @metrics_dir.nil?

        suffix = "-#{pid}"
        name = Dir.children(@metrics_dir).find { |entry| entry.start_with?(Metrics::WORKER_PREFIX) && entry.end_with?(suffix) }
        return if name.nil?

        path = File.join(@metrics_dir, name)
        retired = File.join(@metrics_dir, Metrics::RETIRED)
        stats = Metrics.counts
        events = Metrics.counts
        histograms = Array.new(Counters::HISTOGRAM_SIZE, 0)
        Metrics.merge_snapshot(File.read(retired), stats, events, histograms, true) if File.exist?(retired)
        Metrics.merge_snapshot(File.read(path), stats, events, histograms, true)
        temp = File.join(@metrics_dir, ".retired.tmp")
        File.write(temp, Metrics.snapshot(stats, events, histograms))
        File.rename(temp, retired)
        File.unlink(path)
      rescue SystemCallError, IOError
        nil
      end

      def reap_children
        @workers.keys.each do |pid|
          status = nil
          begin
            reaped = Process.waitpid2(pid, Process::WNOHANG)
            next unless reaped

            status = reaped[1]
          rescue Errno::ECHILD
            # The worker has already been reaped.
          end
          retire_metrics(pid)

          @retiring.delete(pid)
          slot = @workers.delete(pid)
          next if slot.nil? || @stopping
          next unless @slots[slot] == pid

          @slots[slot] = nil
          @restarts += 1
          clean_exit = status && status.exited? && status.exitstatus == 0
          if clean_exit
            @backoff[slot] = @respawn_delay
            @respawn_at[slot] = now
            $stderr.write("tana: worker #{slot} (pid #{pid}) recycled, respawning\n")
          else
            ready = @ready_at[slot]
            @backoff[slot] = @respawn_delay if ready && now - ready >= 30.0
            schedule_respawn(slot)
            $stderr.write("tana: worker #{slot} (pid #{pid}) exited, respawning\n")
          end
        end
      end

      def schedule_respawn(slot)
        delay = @backoff[slot]
        @respawn_at[slot] = now + delay
        @backoff[slot] = [delay * 2, 30.0].min
      end

      def respawn_due_slots
        return if @respawn_at.empty?

        current = now
        @respawn_at.keys.each do |slot|
          next if @respawn_at[slot] > current

          @respawn_at.delete(slot)
          next unless @slots[slot].nil?

          pid = spawn_worker(slot, wait: true)
          if pid
            @slots[slot] = pid
          else
            schedule_respawn(slot)
          end
        end
      end

      def perform_rolling_restart
        $stderr.write("tana: rolling restart (#{@worker_count} workers)\n")
        @worker_count.times do |slot|
          break if @stopping

          old_pid = @slots[slot]
          new_pid = spawn_worker(slot, wait: true)
          break unless new_pid

          @slots[slot] = new_pid
          @respawn_at.delete(slot)
          @backoff[slot] = @respawn_delay
          if old_pid
            @retiring[old_pid] = true
            terminate_pid(old_pid, drain_budget, "USR1")
            @retiring.delete(old_pid)
            @workers.delete(old_pid)
          end
          reap_children
          update_title
        end
      end

      def shutdown_workers
        pids = (@workers.keys + @retiring.keys).uniq
        pids.each do |pid|
          Process.kill(@reexeced ? "USR1" : "TERM", pid)
        rescue Errno::ESRCH
          nil
        end

        deadline = now + drain_budget
        remaining = pids.dup
        until remaining.empty? || now >= deadline
          remaining.reject! do |pid|
            exited =
              begin
                Process.waitpid(pid, Process::WNOHANG)
              rescue Errno::ECHILD
                pid
              end
            !exited.nil?
          end
          sleep(0.02) unless remaining.empty?
        end

        remaining.each do |pid|
          begin
            Process.kill("KILL", pid)
          rescue Errno::ESRCH
            nil
          end
          begin
            Process.waitpid(pid)
          rescue Errno::ECHILD
            nil
          end
        end
        @workers.clear
        @retiring.clear
        @slots.fill(nil)
      end

      def terminate_pid(pid, timeout, signal = "TERM")
        Process.kill(signal, pid)
      rescue Errno::ESRCH
        return
      ensure
        deadline = now + timeout
        while now < deadline
          exited =
            begin
              Process.waitpid(pid, Process::WNOHANG)
            rescue Errno::ECHILD
              pid
            end
          if exited
            retire_metrics(pid)
            return
          end

          sleep(watchdog_wait(0.02))
        end
        begin
          Process.kill("KILL", pid)
          Process.waitpid(pid)
        rescue Errno::ESRCH, Errno::ECHILD
          nil
        end
        retire_metrics(pid)
      end

      def drain_budget
        @config.goaway_delay + @config.drain_timeout + 2.0
      end

      def watchdog_wait(seconds)
        return seconds unless @next_ping && !@stopping

        current = now
        if current >= @next_ping
          drain_recycle_pipe if @recycle_r
          healthy = @healthy_workers.any? do |slot, (pid, at)|
            @slots[slot] == pid && current - at <= @watchdog_interval * 2
          end
          notify("WATCHDOG=1") if healthy
          @next_ping = current + @watchdog_interval
        end
        [seconds, @next_ping - current].min
      end

      def next_wait_interval
        return 1.0 if @respawn_at.empty?

        earliest = @respawn_at.values.min
        diff = earliest - now
        diff > 0.0 ? (diff < 1.0 ? diff : 1.0) : 0.01
      end

      def update_title
        live = @slots.count { |pid| !pid.nil? }
        Process.setproctitle("tana: cluster #{live}/#{@worker_count} workers")
      end

      def perform_reload_tls
        return unless @on_reload_tls

        fresh = @on_reload_tls.call
        return if fresh.nil?

        @listeners.each { |spec| spec.tls_context = fresh if spec.tls_context }
        worker_pids.each do |pid|
          Process.kill("HUP", pid)
        rescue Errno::ESRCH
          nil
        end
      rescue StandardError => e
        $stderr.write("tana: reload tls: #{e.class}: #{e.message}\n")
      end

      def perform_dump_threads
        write_thread_dump("thread dump")
        worker_pids.each do |pid|
          Process.kill("TTIN", pid)
        rescue Errno::ESRCH
          nil
        end
      end

      def write_thread_dump(heading)
        out = String.new("tana: #{heading} (pid #{Process.pid}, #{Thread.list.length} threads)\n")
        Thread.list.each do |thread|
          label = thread.name ? "#{thread.name} (#{thread.inspect})" : thread.inspect
          out << "  #{label} status=#{thread.status}\n"
          bt = thread.backtrace
          bt&.each { |frame| out << "    #{frame}\n" }
        end
        @dump_io.write(out)
      rescue IOError, SystemCallError
        nil
      end

      def reexec_ready_pipe
        fd_text = ENV.delete("TANA_REEXEC_READY_FD")
        return if fd_text.nil? || fd_text.empty?

        IO.for_fd(fd_text.to_i, "w")
      end

      def acknowledge_reexec_ready
        io = reexec_ready_pipe
        return unless io

        io.write("R")
        @pending_unlinks.each { |index, path| @listeners[index].path = path }
        io.close
      rescue IOError, SystemCallError
        nil
      end

      def perform_reexec
        return unless @reexec_argv && !@reexec_argv.empty?

        $stderr.write("tana: re-execing supervisor with #{@listeners.length} listener(s)\n")
        sockets = @listeners.map(&:socket)
        ready_r, ready_w = IO.pipe
        child = nil
        begin
          child = fork do
            ready_r.close
            env = {
              "LISTEN_PID" => Process.pid.to_s,
              "LISTEN_FDS" => sockets.length.to_s,
            }
            redirects = { close_others: true }
            next_fd = 3
            sockets.each do |sock|
              redirects[next_fd] = sock
              next_fd += 1
            end
            @extra_fds.each do |env_name, io|
              next if io.nil? || io.closed?

              redirects[next_fd] = io
              env[env_name] = next_fd.to_s
              next_fd += 1
            end
            redirects[next_fd] = ready_w
            owned = @listeners.each_index.select { |i| @listeners[i].path }
            env["TANA_OWNED_UNIX_FDS"] = owned.map { |i| i + 3 }.join(",")
            env["TANA_REEXEC_READY_FD"] = next_fd.to_s
            begin
              exec(env, *@reexec_argv, redirects)
            rescue StandardError => e
              $stderr.write("tana: reexec exec failed: #{e.class}: #{e.message}\n")
              exit!(127)
            end
          end
          ready_w.close
          if wait_for_ready(child, ready_r)
            Process.detach(child)
            @reexeced = true
            @stopping = true
          else
            terminate_pid(child, 1.0)
            $stderr.write("tana: reexec replacement failed to become ready, keeping current cluster\n")
          end
        ensure
          ready_r.close unless ready_r.closed?
          ready_w.close unless ready_w.closed?
        end
      rescue StandardError => e
        $stderr.write("tana: reexec failed: #{e.class}: #{e.message}\n")
      end

      def close_listeners
        @listeners.each do |spec|
          begin
            spec.socket.close unless spec.socket.closed?
          rescue IOError, SystemCallError
            nil
          end
          next if @reexeced

          begin
            File.unlink(spec.path) if spec.unix && spec.path && File.socket?(spec.path)
          rescue SystemCallError
            nil
          end
        end
      end

      def notify(message)
        File.write(@notify_file, "#{message}\n", mode: "a") if @notify_file
        path = @notify_socket
        return if path.nil? || path.empty?

        path = "\0#{path.byteslice(1, path.bytesize - 1)}" if path.start_with?("@")
        socket = Socket.new(:UNIX, :DGRAM)
        begin
          socket.send(message, 0, Socket.pack_sockaddr_un(path))
        ensure
          socket.close
        end
      rescue SystemCallError => e
        $stderr.write("tana: notify: #{e.class}: #{e.message}\n")
      end
    end
  end
end
