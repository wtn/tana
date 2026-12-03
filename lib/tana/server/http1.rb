require "tana/body"
require "tana/error"
require "tana/fields"
require "tana/http1/chunked"
require "tana/http1/request"
require "tana/http1/websocket"
require "tana/http2/connection"
require "tana/http2/field_name"
require "tana/http2/frame"
require "tana/http2/hpack/block"
require "tana/http2/request_fields"
require "tana/request"
require "tana/response"
require "tana/server"
require "tana/server/http1/body_reader"
require "tana/server/http1/replies"
require "tana/server/http1/base_transport"
require "tana/server/http1/serving"
require "tana/server/pool"
require "tana/server/write_budget"
require "tana/transport"
require "tana/websocket"
require "tana/websocket/connection"

module Tana
  class Server
    # Strict HTTP/1.1 (and HTTP/1.0) server handler over Tana::Transport.
    # Supports keep-alive, Content-Length and chunked request/response
    # framing, trailers, 100-continue, 103 Early Hints, and RFC 6455
    # WebSocket upgrades on the same listener as HTTP/2.
    module HTTP1
      # Enables HTTP/1.1 (including WebSocket upgrades) on the listeners
      # of server. Call before Server#start.
      #: (Server) -> void
      def self.enable(server)
        server.http1_handler = Handler.new(server)
      end

      #: (String) -> String
      def self.accept_value(key)
        Tana::HTTP1.accept_value(key)
      end

      # HTTP/1.1 connection manager registered as Server#http1_handler.
      class Handler
        #: (Server) -> void
        def initialize(server)
          @server = server
          @mutex = Mutex.new
          @connections = {}
        end

        # io is the socket detached from Session; bytes are the initial
        # bytes read while sniffing the protocol.
        # @rbs return: void
        def call(io, peer_address, scheme, bytes, tls_verified = false, proxy_protocol = false)
          connection = Connection.new(@server, self, io, peer_address, scheme, bytes, tls_verified, proxy_protocol)
          @mutex.synchronize { @connections[connection.id] = connection }
          if block_given?
            # Retire the session after registration, before serving on its reader.
            yield
            connection.run
          else
            begin
              connection.start
            rescue ThreadError
              ended(connection)
              @server.counters.count("refused.accept")
              @server.connection_finished(peer_address)
              io.close
            end
          end
        end

        # Notifies open HTTP/1.1 connections to finish and waits up to
        # deadline (a monotonic time) before closing them.
        #: (Float) -> void
        def stop(deadline)
          connections = @mutex.synchronize { @connections.values }
          connections.each { |connection| connection.going_away }
          connections.each do |connection|
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            connection.join(left > 0.0 ? left : 0.0)
            connection.close
          end
        end

        # @rbs return: void
        def ended(connection)
          @mutex.synchronize { @connections.delete(connection.id) }
        end
      end

      # One HTTP/1.1 connection: reads sequential requests, buffers small
      # bodies, runs app requests inline when a pool slot is free (falling
      # back to Pool#submit when saturated), and reuses parser, transport,
      # and I/O buffers across keep-alive requests.
      class Connection
        include Serving
        include WriteBudget

        DISPATCH_READER = "dispatch.reader".freeze
        DISPATCH_POOL = "dispatch.pool".freeze
        THREAD_NAME = "tana-http1".freeze
        TUNNEL_THREAD = "tana-tunnel".freeze
        CONN_CONTEXT = "http1 connection".freeze

        attr_reader :id #: Integer

        # @rbs return: void
        def initialize(server, handler, io, peer_address, scheme, bytes, tls_verified = false, proxy_protocol = false)
          @server = server
          @handler = handler
          @io = io
          @peer_address = peer_address
          @scheme = scheme
          @tls_verified = tls_verified
          @proxy_protocol = proxy_protocol
          @plain = scheme == Request::HTTP
          @buffer = String.new(bytes, encoding: Encoding::BINARY)
          @chunk = HTTP2::HPACK::Block::EMPTY_BINARY.dup
          @parser = Tana::HTTP1::Request.new
          @transport = Transport.new(self, io, server, @buffer, @chunk)
          @inline_worker = Pool::Worker.new
          @id = server.next_connection_id
          @mutex = Mutex.new
          @finished = false
          @ended = nil
          @response = nil
          @idle = false
          @closing = false
          @request_count = 0
          @write_wait = 0.0
          @head_request = false
          @refused = false
          @finished_request = nil
          @finished_response = nil
          @finished_queue = 0.0
        end

        #: () -> void
        def start
          Thread.new { run }
        end

        #: () -> void
        def going_away
          idle = false
          response = nil
          @mutex.synchronize do
            @closing = true
            idle = @idle
            response = @response
          end
          websocket = response&.websocket
          websocket&.shutdown(WebSocket::GOING_AWAY, Replies::EMPTY)
          if idle
            begin
              @io.close_read
            rescue IOError, SystemCallError
              nil
            end
          end
          nil
        end

        #: (Float) -> void
        def join(seconds)
          deadline = now + seconds
          @mutex.synchronize do
            until @finished
              left = deadline - now
              break if left <= 0.0

              @ended ||= ConditionVariable.new
              @ended.wait(@mutex, left)
            end
          end
          nil
        end

        #: () -> void
        def close
          @mutex.synchronize { @closing = true }
          @transport.close
          @io.close
        rescue IOError, SystemCallError
          nil
        end

        #: () -> bool
        def closing?
          @mutex.synchronize { @closing }
        end

        # Executes one HTTP/1.1 request (inline or on a pool worker thread).
        #: (Transport) -> void
        def execute(transport)
          Thread.current.name = TUNNEL_THREAD if transport.websocket?
          if @server.config.request_timing?
            wait = now - transport.queued_at
            transport.queue_seconds = wait > 0.0 ? wait : 0.0
          end
          call_app(transport, transport.queue_seconds)
        ensure
          transport.mark_done if transport.pooled?
        end

        # Called by Transport#refuse when the pool queue rejects the request.
        # The thread of the connection sends the 503, since a client that does
        # not read must not hold the one thread that expires the queue.
        #: (Transport) -> void
        def refuse_pool(transport)
          @server.counters.count("refused.pool", @id)
          @server.counters.request_finished(@id)
          transport.refused = true
          transport.mark_done
        end

        #: () -> void
        def run
          previous = Thread.current.name
          Thread.current.name = THREAD_NAME
          @server.pool.register_inline(@inline_worker)
          while true
            break if @request_count > 0 && (closing? || @server.stopping?)

            status = serve_one
            break unless status
          end
          linger
        rescue IOError, SystemCallError
          nil
        rescue Error => e
          @server.error(e, CONN_CONTEXT) unless e.rule == STREAM_CANCELLED || e.rule == TIMEOUT_WRITE
        rescue StandardError, ScriptError, SystemStackError => e
          @server.error(e, CONN_CONTEXT)
        ensure
          @server.pool.unregister_inline(@inline_worker)
          close
          @server.connection_finished(@peer_address)
          @handler.ended(self)
          Thread.current.name = previous
          @mutex.synchronize do
            @finished = true
            @ended&.broadcast
          end
        end

        private

        #: () -> Float
        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        #: (Transport) -> void
        def dispatch(transport)
          pool = @server.pool
          if pool.try_acquire_inline
            @server.counters.request_started(DISPATCH_READER, @id)
            priority = pool.app_priority
            thread = Thread.current
            thread.priority = priority if priority != 0
            thread.thread_variable_set(Pool::CURRENT_WORKER, @inline_worker)
            @inline_worker.mark_started(now)
            begin
              execute(transport)
            ensure
              thread.thread_variable_set(Pool::CURRENT_WORKER, nil)
              @inline_worker.mark_finished
              thread.priority = 0 if priority != 0
              pool.release_inline
            end
          else
            transport.mark_pooled(now)
            @server.counters.request_started(DISPATCH_POOL, @id)
            pool.submit(transport)
            transport.wait_done
            return refuse(transport) if transport.refused
          end
          deliver_deferred(transport) if transport.deferred?
          nil
        end

        #: (Transport) -> void
        def refuse(transport)
          transport.disable_keep_alive
          transport.plain(503, Replies::EMPTY, Replies::EMPTY)
        rescue Error
          nil
        end

        #: (Transport) -> void
        def deliver_deferred(transport)
          transport.flush_deferred_body unless transport.cancelled?
        ensure
          transport.release_deferred
          finished(transport)
        end

        def track_response(response)
          @mutex.synchronize { @response = response }
        end

        def request_parser
          @parser
        end

        #: (Float, bool) -> void
        def wait_for_head(seconds, idle)
          @mutex.synchronize { @idle = true } if idle
          @io.wait_readable(seconds)
          nil
        ensure
          @mutex.synchronize { @idle = false } if idle
        end

        #: (String) -> void
        def write_raw(bytes)
          write_bytes(bytes, @server.config.write_timeout)
        end

        #: (String, Float) -> void
        def write_bytes(bytes, timeout)
          raise IOError, "write timed out" unless write_to_socket(bytes, timeout)
        end
      end

      # Reusable per-connection Tana::Transport over an HTTP/1.1 socket.
      class Transport < BaseTransport
        FIELD_PREFIXES = HTTP2::FieldName::NAMES.map { |name| (name + COLON_SPACE).freeze }.freeze
        WAKE = "w".freeze
        FILE_CHUNK = 262_144

        STATUS_DEFAULT = "Status".freeze
        REASONS = begin
          table = Array.new(600, STATUS_DEFAULT)
          table[100] = "Continue".freeze
          table[101] = "Switching Protocols".freeze
          table[102] = "Processing".freeze
          table[103] = "Early Hints".freeze
          table[200] = "OK".freeze
          table[201] = "Created".freeze
          table[202] = "Accepted".freeze
          table[204] = "No Content".freeze
          table[205] = "Reset Content".freeze
          table[206] = "Partial Content".freeze
          table[301] = "Moved Permanently".freeze
          table[302] = "Found".freeze
          table[303] = "See Other".freeze
          table[304] = "Not Modified".freeze
          table[307] = "Temporary Redirect".freeze
          table[308] = "Permanent Redirect".freeze
          table[400] = "Bad Request".freeze
          table[401] = "Unauthorized".freeze
          table[403] = "Forbidden".freeze
          table[404] = "Not Found".freeze
          table[405] = "Method Not Allowed".freeze
          table[406] = "Not Acceptable".freeze
          table[408] = "Request Timeout".freeze
          table[409] = "Conflict".freeze
          table[410] = "Gone".freeze
          table[411] = "Length Required".freeze
          table[412] = "Precondition Failed".freeze
          table[413] = "Payload Too Large".freeze
          table[414] = "URI Too Long".freeze
          table[415] = "Unsupported Media Type".freeze
          table[416] = "Range Not Satisfiable".freeze
          table[417] = "Expectation Failed".freeze
          table[422] = "Unprocessable Content".freeze
          table[426] = "Upgrade Required".freeze
          table[428] = "Precondition Required".freeze
          table[429] = "Too Many Requests".freeze
          table[431] = "Request Header Fields Too Large".freeze
          table[451] = "Unavailable For Legal Reasons".freeze
          table[500] = "Internal Server Error".freeze
          table[501] = "Not Implemented".freeze
          table[502] = "Bad Gateway".freeze
          table[503] = "Service Unavailable".freeze
          table[504] = "Gateway Timeout".freeze
          table.freeze
        end

        attr_reader :fields #: Fields
        attr_reader :version #: String
        attr_reader :stream_id #: Integer
        attr_reader :started_at #: Float
        attr_accessor :queued_at #: Float
        attr_accessor :queue_seconds #: Float
        attr_accessor :refused #: bool

        #: (Integer) -> String
        def self.reason(status)
          (status >= 0 && status < 600) ? REASONS[status] : STATUS_DEFAULT
        end

        # @rbs return: void
        def initialize(connection, io, server, buffer, read_scratch)
          super
          @queued_at = 0.0
          @queue_seconds = 0.0
          @mutex = Mutex.new
          @done_cv = nil
          @pooled = false
          @done = false
          @refused = false
          @progress_at = 0
          @deferred = nil
          @flushing = false
          @client_key = nil
          @waiting = false
          @blocked_seconds = 0.0
          @blocked_bytes = 0
          @blocked_from = 0
          @wake_reader = nil
          @wake_writer = nil
        end

        #: (Fields, Tana::HTTP1::Request, Integer) -> void
        def prepare(fields, parser, stream_id)
          super
          @queued_at = @started_at
          @queue_seconds = 0.0
          @pooled = false
          @done = false
          @refused = false
          release_deferred
          @client_key = nil
          @blocked_seconds = 0.0
          @blocked_bytes = 0
        end

        #: () -> bool
        def pooled?
          @pooled
        end

        #: (Float) -> void
        def mark_pooled(time)
          @pooled = true
          @queued_at = time
          @done_cv ||= ConditionVariable.new
          nil
        end

        #: () -> Integer
        def reset_code
          @mutex.synchronize { @reset_code }
        end

        #: () -> bool
        def cancelled?
          @mutex.synchronize { @closed || @reset_code >= 0 }
        end

        # IO.copy_stream has no time limit, so each read goes through the timed writer.
        #: (Integer, Fields, File, Integer, Integer) -> bool
        def send_file_stream(status, fields, file, offset, length)
          return false if @upgraded || !@io.is_a?(IO)

          @keep_alive = false if @server.stopping? || @connection.closing? || !@body_complete
          @chunked_out = false
          format_head_into(@out, status, fields, connection_header, EMPTY, true)
          write_all(@out)
          file.seek(offset)
          chunk = String.new(encoding: Encoding::BINARY)
          remaining = length
          while remaining > 0
            piece = file.read(remaining < FILE_CHUNK ? remaining : FILE_CHUNK, chunk)
            if piece.nil?
              @keep_alive = false
              raise Error.new("STREAM-CANCELLED", "sendfile truncated")
            end
            write_all(piece)
            remaining -= piece.bytesize
          end
          true
        rescue IOError, SystemCallError
          @keep_alive = false
          raise Error.new("STREAM-CANCELLED", "the connection is closed")
        end

        #: () -> bool
        def deferred?
          !@deferred.nil?
        end

        # Sends the rest of the response on the thread of the connection,
        # after the app thread is free.
        #: () -> void
        def flush_deferred_body
          body = @deferred
          return if body.nil?

          @flushing = true
          write_all(body)
        ensure
          @flushing = false
          release_deferred
        end

        #: () -> void
        def release_deferred
          body = @deferred
          return if body.nil?

          @deferred = nil
          @server.response_budget.release(response_key, body.bytesize)
        end

        # Pool job callbacks (used when pool slots are saturated).
        #: () -> void
        def run
          @connection.execute(self)
        end

        #: () -> void
        def refuse
          @connection.refuse_pool(self)
        end

        #: () -> void
        def mark_done
          @mutex.synchronize do
            @done = true
            @done_cv&.broadcast
          end
          nil
        end

        #: () -> void
        def wait_done
          cv = @done_cv
          return if cv.nil?

          @mutex.synchronize do
            cv.wait(@mutex) until @done
          end
          nil
        end

        # WebSocket tunnel wait/wake/send_some (used after 101 upgrade).
        #: (Float) -> Integer
        def wait(seconds)
          return 1 if !@buffer.empty? || @eof
          return 1 if !@write_needs_read && fill_tunnel

          prepare_upgrade
          wake_r = @wake_reader
          writers = @wants_write ? [@io] : []
          ready = IO.select([@io, wake_r], writers, nil, seconds)
          return 0 if ready.nil?

          if ready[0].include?(wake_r)
            wake_r.read_nonblock(64, exception: false)
            return 2
          end
          if @write_needs_read
            @write_needs_read = false
            return 2
          end
          unless ready[1].empty?
            @wants_write = false
            return 2
          end
          fill_tunnel
          1
        rescue IOError, SystemCallError
          @eof = true
          1
        end

        #: () -> void
        def wake
          writer = @mutex.synchronize { @wake_writer }
          writer.write_nonblock(WAKE, exception: false) unless writer.nil?
          nil
        rescue IOError, SystemCallError
          nil
        end

        #: (Integer, String, String) -> void
        def plain(status, body, lines)
          conn = connection_header
          out = "HTTP/1.1 #{status} #{Transport.reason(status)}\r\ndate: #{@server.date}\r\n" \
                "content-type: text/plain\r\ncontent-length: #{body.bytesize}\r\n#{conn}#{lines}\r\n#{body}"
          write_all(out)
        end

        #: (Integer) -> void
        def reset(code)
          @mutex.synchronize { @reset_code = code }
          @keep_alive = false
          close
        end

        #: () -> void
        def close
          wake_r = nil
          wake_w = nil
          already = @mutex.synchronize do
            if @closed
              true
            else
              @closed = true
              wake_r = @wake_reader
              wake_w = @wake_writer
              @wake_reader = nil
              @wake_writer = nil
              false
            end
          end
          return if already

          begin
            @io.close unless @keep_alive
          rescue IOError, SystemCallError
            nil
          end
          wake_r&.close
          wake_w&.close
          nil
        rescue IOError, SystemCallError
          nil
        end

        private

        # Writes what the socket takes, and keeps the rest within the
        # response budget for flush_deferred_body.
        #: (String) -> void
        def write_last(bytes)
          return write_all(bytes) if @websocket

          # The socket may take a part that ends inside a character.
          bytes = bytes.b unless bytes.encoding == Encoding::BINARY
          total = bytes.bytesize
          offset = 0
          while offset < total
            written = @io.write_nonblock(offset == 0 ? bytes : bytes.byteslice(offset, total - offset), exception: false)
            break if written == :wait_writable || written == :wait_readable

            offset += Integer(written)
          end
          return if offset == total

          remaining = total - offset
          if @server.response_budget.reserve(response_key, remaining)
            @deferred = WriteBudget.tail(bytes, offset)
            @server.counters.count("response.deferred", @connection.id)
          else
            write_all(offset == 0 ? bytes : bytes.byteslice(offset, remaining))
          end
        rescue IOError, SystemCallError
          @keep_alive = false
          raise Error.new("STREAM-CANCELLED", "the connection is closed")
        end

        #: () -> String
        def response_key
          @client_key ||= @server.response_budget.address(@connection.peer_address, @fields, @connection.tls_verified, @connection.proxy_protocol)
        end

        #: (String) -> void
        def write_all(bytes)
          @progress_at = 0
          super
          Pool.progress unless @flushing || bytes.empty?
        ensure
          if @waiting
            @waiting = false
            @blocked_bytes += bytes.bytesize - @blocked_from
            @server.output_waits.leave(response_key)
          end
        end

        # An app thread that waits for a slow client gives up when its
        # client address holds too many threads.
        #: (Float, Integer) -> void
        def write_blocked(seconds, offset)
          if @flushing
            return unless @server.response_budget.shed?(response_key, @deferred ? @deferred.bytesize : 0)

            @server.counters.count("limit.output", @connection.id)
            give_up("the response budget is needed for other clients")
          end
          return if @websocket

          if offset > @progress_at
            @progress_at = offset
            Pool.progress
          end
          unless @waiting
            @server.output_waits.enter(response_key)
            @waiting = true
            @blocked_from = offset
          end
          @blocked_seconds += seconds
          exhausted = @server.response_budget.exhausted?(response_key)
          return unless @server.output_waits.shed?(response_key, @blocked_seconds, @blocked_bytes + offset - @blocked_from, exhausted)

          @server.counters.count("limit.output_wait", @connection.id)
          give_up("the client reads too slowly for the busy app threads")
        end

        #: (String) -> void
        def give_up(message)
          @keep_alive = false
          close
          raise Error.new("TIMEOUT-WRITE", message)
        end

        #: (Fields, Integer) -> bool
        def self.has_field_id?(fields, target_id)
          fields.block.find_id(target_id, 0) >= 0
        end

        #: (String, Integer, Fields, String, String, String, bool, ?Integer) -> void
        def self.format_head_into(out, status, fields, date, extra1, extra2, include_date, content_length = -1)
          out.clear
          if status == 200 && include_date && !has_field_id?(fields, DATE_ID)
            out << HTTP11_200_DATE << date << CRLF
          else
            status_str = (status >= 0 && status < 600) ? HTTP2::Connection::STATUS_STRINGS[status] : status.to_s
            out << HTTP11_PREFIX << status_str << SPACE << reason(status) << CRLF
            out << DATE_PREFIX << date << CRLF if include_date && !has_field_id?(fields, DATE_ID)
          end
          out << extra1 unless extra1.empty?
          out << extra2 unless extra2.empty?
          if content_length >= 0
            length_text = content_length < 256 ? Response::SMALL_LENGTHS[content_length] : content_length.to_s
            out << CL_PREFIX << length_text << CRLF
          end
          append_fields(out, fields)
          out << CRLF
          nil
        end

        #: (String, Fields) -> void
        def self.append_fields(out, fields)
          block = fields.block
          bytes = block.bytes
          count = block.count
          i = 0
          while i < count
            id = block.name_id(i)
            if id > 0
              out << FIELD_PREFIXES[id]
            else
              out.bytesplice(out.bytesize, 0, bytes, block.name_offset(i), block.name_length(i))
              out << COLON_SPACE
            end
            vlen = block.value_length(i)
            out.bytesplice(out.bytesize, 0, bytes, block.value_offset(i), vlen) if vlen > 0
            out << CRLF
            i += 1
          end
          nil
        end

        #: () -> void
        def prepare_upgrade
          @mutex.synchronize do
            return unless @wake_reader.nil?

            @wake_reader, @wake_writer = IO.pipe
          end
        end

        #: () -> void
        def finish_write
          @io.close_write unless @mutex.synchronize { @closed }
          nil
        rescue IOError, SystemCallError
          nil
        end
      end
    end
  end
end
