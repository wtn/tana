require "tana/http2/field_name"

module Tana
  class Server
    # Formats server stats and counter events as Prometheus exposition
    # text or JSON for the opt-in metrics endpoint.
    module Metrics
      PROMETHEUS_CONTENT_TYPE = "text/plain; version=0.0.4; charset=utf-8".freeze
      JSON_CONTENT_TYPE = "application/json".freeze
      ACCEPT = "accept".freeze
      ACCEPT_JSON = "application/json".freeze

      # Metric definitions: [stats_key, prometheus_name, type].
      SERIES = [
        ["connections_active", "tana_connections_active", "gauge"],
        ["connections_total", "tana_connections_total", "counter"],
        ["requests_active", "tana_requests_active", "gauge"],
        ["requests_total", "tana_requests_total", "counter"],
        ["pool_busy", "tana_pool_busy", "gauge"],
        ["pool_queued", "tana_pool_queued", "gauge"],
        ["pool_spares", "tana_pool_spares", "gauge"],
        ["max_threads", "tana_max_threads", "gauge"],
        ["fibers_active", "tana_fibers_active", "gauge"],
        ["max_connections", "tana_max_connections", "gauge"],
        ["tunnels", "tana_tunnels_active", "gauge"],
      ].freeze

      # True when the request Accept header asks for application/json.
      #: (Fields) -> bool
      def self.json?(fields)
        accept = fields[ACCEPT]
        return false if accept.nil?

        accept.downcase.include?(ACCEPT_JSON)
      end

      # Formats stats and event counters in Prometheus text format.
      #: (Hash[String, Integer], Hash[String, Integer], ?worker_id: Integer, ?pid: Integer) -> String
      def self.prometheus(stats, events, worker_id: -1, pid: 0)
        out = String.new(encoding: Encoding::UTF_8)
        if worker_id >= 0
          out << "# TYPE tana_worker_info gauge\n"
          out << "tana_worker_info{worker=\"" << worker_id.to_s << "\",pid=\"" << pid.to_s << "\"} 1\n"
        end
        i = 0
        while i < SERIES.length
          entry = SERIES[i]
          value = stats[entry[0]]
          unless value.nil?
            name = entry[1]
            out << "# TYPE " << name << " " << entry[2] << "\n"
            out << name << " " << value.to_s << "\n"
          end
          i += 1
        end
        unless events.empty?
          out << "# TYPE tana_events_total counter\n"
          keys = events.keys.sort
          j = 0
          while j < keys.length
            key = keys[j]
            out << "tana_events_total{event=\"" << escape(key) << "\"} " << events[key].to_s << "\n"
            j += 1
          end
        end
        out
      end

      # Formats stats and event counters as a flat JSON object.
      #: (Hash[String, Integer], Hash[String, Integer], ?worker_id: Integer, ?pid: Integer) -> String
      def self.json(stats, events, worker_id: -1, pid: 0)
        out = String.new("{", encoding: Encoding::UTF_8)
        first = true
        if worker_id >= 0
          out << "\"worker\":" << worker_id.to_s << ",\"pid\":" << pid.to_s
          first = false
        end
        i = 0
        while i < SERIES.length
          key = SERIES[i][0]
          value = stats[key]
          unless value.nil?
            out << "," unless first
            first = false
            out << "\"" << key << "\":" << value.to_s
          end
          i += 1
        end
        out << "," unless first
        out << "\"events\":{"
        keys = events.keys.sort
        j = 0
        while j < keys.length
          key = keys[j]
          out << "," if j > 0
          out << "\"" << escape(key) << "\":" << events[key].to_s
          j += 1
        end
        out << "}}\n"
        out
      end

      #: (String) -> String
      def self.escape(text)
        out = String.new(encoding: Encoding::UTF_8)
        i = 0
        while i < text.bytesize
          byte = text.getbyte(i)
          if byte == 0x5c # \
            out << "\\\\"
          elsif byte == 0x22 # "
            out << "\\\""
          elsif byte == 0x0a # \n
            out << "\\n"
          else
            out << byte.chr
          end
          i += 1
        end
        out
      end
    end
  end
end
