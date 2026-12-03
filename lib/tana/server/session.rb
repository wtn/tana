require "tana/body"
require "tana/http2/connection"
require "tana/error"
require "tana/http2/field_name"
require "tana/fields"
require "tana/http2/frame"
require "tana/http2/hpack/block"
require "tana/request"
require "tana/response"
require "tana/server/config"
require "tana/server/metrics"
require "tana/server/deferred_responses"
require "tana/server/output_budget"
require "tana/server/session_timeouts"
require "tana/server/transport"
require "tana/websocket"
require "tana/websocket/connection"

module Tana
  class Server
    # One HTTP/2 connection: a pool reader thread, an optional lazy writer
    # thread started on the first pending or contended write, and a mutex
    # guarding the Tana::HTTP2::Connection engine (never held across I/O).
    class Session
      include DeferredResponses
      include OutputBudget
      include SessionTimeouts

      READ_SIZE = 65_536
      SNIFF_SIZE = 4_096
      CANCELLED = "STREAM-CANCELLED".freeze
      EMPTY_FIELDS = Fields.new(HTTP2::HPACK::Block.new)
      TUNNEL_THREAD = "tana-tunnel".freeze
      LIMIT_BODY = "LIMIT-BODY".freeze
      CONTINUE_100 = "100-continue".freeze
      DATE = "date".freeze
      HEAD = "HEAD".freeze

      HEALTHY = "ok\n".freeze
      UNHEALTHY = "unavailable\n".freeze
      GET = "GET".freeze
      DISPATCH_READER = "dispatch.reader".freeze
      DISPATCH_POOL = "dispatch.pool".freeze
      DISPATCH_TUNNEL = "dispatch.tunnel".freeze
      HEALTH = "health".freeze
      HTTP1_0 = " HTTP/1.0".freeze
      HTTP1_1 = " HTTP/1.1".freeze
      # The most bytes of a first line that is looked at as HTTP/1.x.
      FIRST_LINE_LIMIT = 8192

      attr_reader :peer_address #: String?
      attr_reader :body_budget
      attr_reader :id #: Integer

      # @rbs return: void
      def initialize(io, server, peer_address, id, scheme = Request::HTTP, tls_verified = false, proxy_protocol = false)
        @io = io
        @scheme = scheme
        @tls_verified = tls_verified
        @proxy_protocol = proxy_protocol
        @http2 = false
        @first = HTTP2::HPACK::Block::EMPTY_BINARY.dup
        @detached = false
        @id = id
        @server = server
        @config = server.config
        @body_budget = server.body_budget
        @spool_budget = server.spool_budget
        @response_budget = server.response_budget
        @deferred = {}
        # Requests that wait for a free app thread of this connection.
        @held = []
        @finished_streams = []
        @output_wait = 0.0
        @connection_key = nil
        @line_scanned = 0
        @counters = server.counters
        @peer_address = peer_address
        unless @config.protocol == :h1
          @pending_headers = PendingHeaders.new(@config, server.header_budget, peer_address, tls_verified, proxy_protocol)
          @engine = HTTP2::Connection.new(
            max_concurrent_streams: @config.max_concurrent_streams,
            initial_window_size: @config.initial_window_size,
            connection_window_size: @config.connection_window_size,
            max_header_list_size: @config.max_header_list_size,
            trusted_proxy: @pending_headers.shared?,
          )
          @engine.pending_headers = @pending_headers
          health_path = @config.health_path
          @engine.health_path = health_path unless health_path.nil?
        end
        @mutex = Mutex.new
        @output_ready = ConditionVariable.new
        @output_taken = ConditionVariable.new
        @transports = {}
        @to_dispatch = []
        @pool_requests = 0
        @pool_limit = @config.max_threads > 1 ? @config.max_threads - 1 : 1
        @dead = false
        @closing = false
        @draining = false
        @stop_writer = false
        @reading_ends = false
        @write_lock = Mutex.new
        @read_buffer = HTTP2::HPACK::Block::EMPTY_BINARY.dup
        @ended = ConditionVariable.new
        @finished = false
        @pending = HTTP2::HPACK::Block::EMPTY
        @want_write = false
        @writer_kick = false
        @writer = nil
        @started_at = now
        @last_input = @started_at
        @last_active = @started_at
        @ping_deadline = -1.0
      end

      # Starts reading on a thread of the pool. The writer thread is started
      # lazily on the first pending or contended write.
      #: () -> void
      def start
        # The SETTINGS frame of the server stays in the engine until
        # the client has sent the start of the HTTP/2 preface: a client
        # that speaks HTTP/1.1 gets no HTTP/2 bytes.
        @mutex.synchronize { @engine.start(now) } if @engine
        @server.pool.start_reader(self)
      rescue ThreadError
        @server.counters.count("refused.accept")
        finish
      rescue StandardError
        finish
        raise
      end

      # True after the connection ended.
      #: () -> bool
      def dead?
        @mutex.synchronize { @dead }
      end

      # Sends the first GOAWAY of a drain. The connection takes new
      # requests until drain.
      #: () -> void
      def goaway
        return unless @engine

        locked do
          @engine.goaway
          @want_write = true
        end
      end

      # Sends the final GOAWAY. The connection ends when its streams end.
      #: () -> void
      def drain
        locked do
          @draining = true
          if @engine
            @engine.goaway_final
            @want_write = true
          end
        end
        return unless idle?

        # An idle connection has only the GOAWAY frames in flight.
        sending = @http2 && (!@pending.empty? || Server.unsent(@io) > GOAWAY_SIZE)
        sending ? end_reading : @io.close_read
      rescue IOError, SystemCallError
        nil
      end

      GOAWAY_SIZE = 64

      #: () -> bool
      def idle?
        @mutex.synchronize { @transports.empty? }
      end

      # Waits up to deadline (a monotonic time) until the engine has
      # read the first HTTP/2 request, or the connection ends, as after
      # the HTTP/1.1 handler took the socket.
      #: (Float) -> void
      def await_protocol(deadline)
        until @mutex.synchronize { (@http2 && @engine.last_stream_id > 0) || @dead || @finished }
          return if now >= deadline

          sleep(0.005)
        end
      end

      # Ends the connection now.
      #: () -> void
      def close
        finish
        @io.close
      rescue IOError, SystemCallError
        nil
      end

      # Waits for the end of the connection, up to timeout seconds.
      #: (?Float) -> void
      def join(timeout = nil)
        stop = timeout ? now + timeout : -1.0
        writer = nil
        @mutex.synchronize do
          until @finished
            left = stop < 0.0 ? nil : stop - now
            break if left && left <= 0.0

            @ended.wait(@mutex, left)
          end
          writer = @writer
        end
        if writer
          left = stop < 0.0 ? nil : stop - now
          writer.join(left) if left.nil? || left > 0.0
        end
      end

      # Adds the bytes to the first bytes of the connection and says
      # what the client speaks. 1 for HTTP/1.x: a first line that ends
      # with HTTP/1.0 or HTTP/1.1. 2 for HTTP/2: the start of the
      # preface (RFC 9113 3.4), and also bytes that are neither, which
      # the engine then refuses as an invalid preface. 400 or 414 for an
      # HTTP/1.x line to refuse. 0 while the bytes do not say yet.
      #: (String) -> Integer
      def first_bytes(buffer)
        @first.append_as_bytes(buffer)
        length = @first.bytesize
        i = 0
        while i < length && i < 4 && @first.getbyte(i) == HTTP2::Frame::PREFACE.getbyte(i)
          i += 1
        end
        return 2 if i == 4
        return 0 if i == length

        # No preface: a request line of HTTP/1.x has printable bytes up
        # to its CRLF.
        i = @line_scanned
        while i < length
          byte = @first.getbyte(i)
          break if byte == 0x0d
          return Server.first_line_status(@first, byte) if byte < 0x20 || byte >= 0x7f || i >= FIRST_LINE_LIMIT

          i += 1
        end
        @line_scanned = i
        return 0 if i + 1 >= length
        return 2 if @first.getbyte(i + 1) != 0x0a || i < HTTP1_0.bytesize

        version = @first.byteslice(i - HTTP1_0.bytesize, HTTP1_0.bytesize)
        version == HTTP1_0 || version == HTTP1_1 ? 1 : 2
      end

      # Called by Tana::Server::Pool on the thread that reads the
      # connection. Reads until a request is ready that the calling
      # thread is to run, after the pool gave the reading to another
      # thread, and returns the request. Returns nil at the end of the
      # connection.
      #: () -> Transport?
      def read_loop
        while true
          transport = nil
          begin
            begin
              transport = read_requests
            rescue IOError, SystemCallError
              raise unless @draining
            end
            if transport.nil?
              flush if @closing || @draining
              linger if @closing
              Server.wait_sent(@io, @config.linger_timeout) if @draining && !@closing && !@detached
            end
          rescue IOError, SystemCallError
            nil
          rescue StandardError => e
            @server.error(e, "connection reader")
          end
          if transport.nil?
            @mutex.synchronize do
              @to_dispatch.each { |pending| @pending_headers.release(Integer(pending.stream_id)) }
              @to_dispatch.clear
            end
            finish
            return nil
          end
          # Reader state (@io, @read_buffer, @to_dispatch) is untouched
          # after take_over hands reading to a spare thread.
          if !@closing && @server.pool.take_over(self)
            @server.counters.request_started(DISPATCH_READER, @id)
            return transport
          end
          @server.counters.request_started(DISPATCH_POOL, @id)
          @server.pool.submit(transport)
        end
      end

      private

      #: () -> Float
      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # With the mutex held: raises on a dead connection or a reset stream.
      #: (Transport) -> void
      def check(transport)
        raise Error.new(CANCELLED, "the connection is closed") if @dead
        return if transport.reset_code < 0

        raise Error.new(CANCELLED, "the stream was reset with code #{transport.reset_code}")
      end

      # Reads the socket and feeds the engine until the end of the
      # connection (nil) or a request for the calling thread. Each turn
      # reads first and waits when the socket has no bytes, so a thread
      # that takes over a connection with a request in the socket does
      # not wait.
      #: () -> Transport?
      def read_requests
        buffer = @read_buffer
        until @closing
          break unless wait_for_output_drain

          result = @io.read_nonblock(@http2 ? READ_SIZE : SNIFF_SIZE, buffer, exception: false)
          break if result.nil?

          if result == :wait_readable
            unless @engine
              preface = @started_at + @config.preface_timeout
              idle = @last_active + @config.idle_timeout
              left = earlier(preface, idle) - now
              next if left > 0.0 && @io.wait_readable(left)

              @counters.count(preface <= idle ? "timeout.preface" : "timeout.idle") unless @draining
              return nil
            end

            deadline = @mutex.synchronize { next_deadline }
            timeout = deadline < 0.0 ? nil : deadline - now
            if timeout.nil? || timeout > 0.0
              next if @io.wait_readable(timeout)
            end

            locked do
              next if @dead

              time = now
              @engine.tick(time)
              timeouts(time)
              refuse_held(time)
              events
            end
          else
            unless @http2
              protocol = first_bytes(buffer)
              next if protocol == 0
              return nil if @io.respond_to?(:alpn_protocol) && Server.alpn_mismatch?(@io.alpn_protocol, protocol)
              protocol = 400 if protocol == 2 && !@engine && !@first.start_with?("PRI ")

              if protocol == 1
                # HTTP/1.x: the server takes the socket.
                @mutex.synchronize { @detached = true }
                @server.http1(@io, @peer_address, @scheme, @first, @tls_verified, @proxy_protocol) { finish }
                return nil
              end
              if protocol > 2
                @server.counters.count("rejected.input", @id)
                Server.refuse_first_line(@io, protocol, @config.linger_timeout, @server.date)
                return nil
              end
              return nil unless @engine

              buffer.replace(@first)
              @mutex.synchronize do
                @http2 = true
                @want_write = true
              end
            end
            locked do
              next if @dead

              @last_input = now
              @ping_deadline = -1.0
              @engine.date = @server.date
              @engine.receive(buffer, @last_input) { events }
              deadline = next_deadline
              if deadline >= 0.0 && @last_input >= deadline
                @engine.tick(@last_input)
                timeouts(@last_input)
                refuse_held(@last_input)
              end
              events
            end
          end
          break if dead?

          transport = dispatch
          return transport if transport
          break if @mutex.synchronize { @draining && @transports.empty? }
        end
        nil
      end

      # Pauses reading while queued output is at or above output_high_water.
      #: () -> bool
      def wait_for_output_drain
        limit = @config.output_high_water
        return true if limit <= 0

        deadline = -1.0
        @mutex.synchronize do
          while @http2 && !@dead && !@closing && @engine.output_size >= limit
            kick_writer
            deadline = now + @config.write_timeout if deadline < 0.0
            left = deadline - now
            if left <= 0.0
              @server.counters.count("timeout.write", @id)
              @closing = true
              return false
            end
            @output_taken.wait(@mutex, left)
          end
          !@dead && !@closing
        end
      end

      # Runs the block with the mutex held, then writes the output the
      # block left in the engine.
      #: () { () -> void } -> void
      def locked
        want = false
        finished = false
        @mutex.synchronize do
          begin
            yield
          ensure
            want = @want_write
            finished = !@finished_streams.empty?
          end
        end
        nil
      ensure
        write_now if want
        report_finished if finished
      end

      # Marks the connection dead, wakes each waiting thread and closes
      # the socket.
      #: () -> void
      def finish
        @mutex.synchronize do
          return if @dead

          @dead = true
          @pending_headers&.clear
          @held.clear
          @deferred.keys.each do |id|
            transport = @deferred[id]
            undeferred(transport) if transport
          end
          @transports.each_value do |transport|
            release_preconsumed(transport)
            transport.broadcast
          end
          @output_ready.broadcast
          @output_taken.broadcast
        end
        report_finished
        if @detached
          # The socket went to the HTTP/1.1 handler of the server.
          @server.detached(self)
        else
          begin
            @io.close
          rescue IOError, SystemCallError
            nil
          end
          @server.ended(self)
        end
        @mutex.synchronize do
          @finished = true
          @ended.broadcast
        end
      end
    end
  end
end

require "tana/server/session/transport_io"
require "tana/server/session/dispatch"
require "tana/server/session/writer"
require "tana/server/session/deferred"
