module Tana
  class Server
    # Fits max_connections to the descriptor limit of the process. Above
    # it, accept and each file or socket of the app would fail.
    module Descriptors
      # For the listeners, pipes, logs and libraries of a process.
      BASE = 64

      # Raises the soft limit as far as the hard limit allows, then lowers
      # config.max_connections when the limit has no room for it. Returns
      # the warning to print, or nil.
      #: (Config, ?reactor: bool) -> String?
      def self.fit(config, reactor: false)
        connections = config.max_connections
        return nil if !Process.respond_to?(:getrlimit)

        soft, hard = Process.getrlimit(:NOFILE)
        if connections <= 0
          raise_limit(soft, hard, hard)
          return nil
        end
        # A request can hold a file or a database socket.
        reserve = BASE + (reactor ? config.max_active_requests : config.max_threads * 2)
        soft = raise_limit(soft, hard, connections + reserve)
        reserve = soft / 4 if reserve > soft / 4
        room = soft - reserve
        return nil if connections <= room

        config.max_connections = room < 1 ? 1 : room
        "tana: warning: the descriptor limit is #{soft}; max_connections lowered from #{connections} to #{config.max_connections}\n"
      end

      #: (Integer, Integer, Integer) -> Integer
      def self.raise_limit(soft, hard, wanted)
        return soft if soft >= wanted

        target = wanted < hard ? wanted : hard
        Process.setrlimit(:NOFILE, target, hard)
        target
      rescue SystemCallError, ArgumentError
        soft
      end
    end
  end
end
