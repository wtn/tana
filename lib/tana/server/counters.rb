module Tana
  class Server
    # The counters of a server: connections and requests, active and
    # total, and named events such as timeouts and refusals. Request
    # and event updates are striped across shards by connection id so
    # concurrent sessions do not contend on one global mutex.
    class Counters
      SHARDS = 16
      MASK = SHARDS - 1

      class Shard
        def initialize
          @mutex = Mutex.new
          @requests_active = 0
          @requests_total = 0
          @events = {}
        end

        #: (String?) -> void
        def request_started(event_name)
          @mutex.synchronize do
            @requests_active += 1
            @requests_total += 1
            @events[event_name] = (@events[event_name] || 0) + 1 if event_name
          end
        end

        #: () -> void
        def request_finished
          @mutex.synchronize { @requests_active -= 1 }
        end

        #: (String) -> void
        def count(name)
          @mutex.synchronize { @events[name] = (@events[name] || 0) + 1 }
        end

        #: () -> Integer
        def requests_active
          @mutex.synchronize { @requests_active }
        end

        #: () -> Integer
        def requests_total
          @mutex.synchronize { @requests_total }
        end

        #: (String) -> Integer
        def event(name)
          @mutex.synchronize { @events[name] || 0 }
        end

        #: () { (String, Integer) -> void } -> void
        def each_event
          snapshot = @mutex.synchronize { @events.dup }
          snapshot.each { |key, value| yield key, value }
        end
      end

      #: () -> void
      def initialize
        @mutex = Mutex.new
        @connections_active = 0
        @connections_total = 0
        @shards = Array.new(SHARDS) { Shard.new }
      end

      #: () -> void
      def connection_started
        @mutex.synchronize do
          @connections_active += 1
          @connections_total += 1
        end
      end

      #: () -> void
      def connection_finished
        @mutex.synchronize { @connections_active -= 1 }
      end

      #: (?String?, ?Integer) -> void
      def request_started(event_name = nil, stripe = 0)
        @shards[stripe & MASK].request_started(event_name)
      end

      #: (?Integer) -> void
      def request_finished(stripe = 0)
        @shards[stripe & MASK].request_finished
      end

      # Adds 1 to a named event, such as "timeout.idle".
      #: (String, ?Integer) -> void
      def count(name, stripe = 0)
        @shards[stripe & MASK].count(name)
      end

      #: () -> Integer
      def connections_active
        @mutex.synchronize { @connections_active }
      end

      #: () -> Integer
      def connections_total
        @mutex.synchronize { @connections_total }
      end

      #: () -> Integer
      def requests_active
        total = 0
        i = 0
        while i < SHARDS
          total += @shards[i].requests_active
          i += 1
        end
        total
      end

      #: () -> Integer
      def requests_total
        total = 0
        i = 0
        while i < SHARDS
          total += @shards[i].requests_total
          i += 1
        end
        total
      end

      # The count of a named event.
      #: (String) -> Integer
      def event(name)
        total = 0
        i = 0
        while i < SHARDS
          total += @shards[i].event(name)
          i += 1
        end
        total
      end

      # Merged snapshot of all event counters across shards.
      #: () -> Hash[String, Integer]
      def events_snapshot
        dest = {}
        i = 0
        while i < SHARDS
          @shards[i].each_event do |key, value|
            dest[key] = (dest[key] || 0) + value
          end
          i += 1
        end
        dest
      end

      # The process title: connections active and total, requests
      # active and total.
      #: () -> String
      def title
        active = 0
        total = 0
        @mutex.synchronize do
          active = @connections_active
          total = @connections_total
        end
        "tana: connections #{active}/#{total} requests #{requests_active}/#{requests_total}"
      end
    end
  end
end
