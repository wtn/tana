require "tana/http2/field_name"
require "tana/server/counters"
require "tana/server/request_log"

module Tana
  class Server
    # Formats server stats and counter events as Prometheus exposition
    # text or JSON for the opt-in metrics endpoint.
    module Metrics
      PROMETHEUS_CONTENT_TYPE = "text/plain; version=0.0.4; charset=utf-8".freeze
      JSON_CONTENT_TYPE = "application/json".freeze
      ACCEPT = "accept".freeze
      ACCEPT_JSON = "application/json".freeze
      FORWARDED = "forwarded".freeze
      FORWARDED_PREFIX = "x-forwarded-".freeze

      #: (Config, String?, bool, Fields, ?bool) -> bool
      def self.enabled?(config, peer, tls_verified, fields, proxy_protocol = false)
        path = config.metrics_path
        return false unless path && fields.value_equal?(HTTP2::FieldName::PATH, path)
        return false if proxy_protocol
        return false unless local?(peer)
        return false if config.proxy&.trusted_peer?(peer, tls_verified, proxy_protocol)
        return false if forwarded?(fields)

        fields.value_equal?(HTTP2::FieldName::METHOD, "GET".freeze) || fields.value_equal?(HTTP2::FieldName::METHOD, "HEAD".freeze)
      end

      # A local proxy that adds no forwarding field exposes the path.
      #: (Config) -> void
      def self.warn_proxy(config)
        return unless config.metrics_path && config.proxy.nil?

        $stderr.write(
          "tana: warning: metrics_path #{config.metrics_path.inspect} is enabled without a trusted proxy; " \
          "exclude it from any local reverse proxy or use a control socket instead\n",
        )
      end

      #: (Fields) -> bool
      def self.forwarded?(fields)
        index = 0
        while index < fields.count
          name = fields.name(index)
          return true if name == FORWARDED || name.start_with?(FORWARDED_PREFIX)

          index += 1
        end
        false
      end

      def self.local?(peer)
        peer.nil? || peer == "::1" || peer.start_with?("127.")
      end

      # Metric definitions: [stats_key, prometheus_name, type].
      SERIES = [
        ["connections_active", "tana_connections_active", "gauge"],
        ["connections_total", "tana_connections_total", "counter"],
        ["requests_active", "tana_requests_active", "gauge"],
        ["requests_total", "tana_requests_total", "counter"],
        ["pool_busy", "tana_pool_busy", "gauge"],
        ["body_buffered_bytes", "tana_body_buffered_bytes", "gauge"],
        ["body_spooled_bytes", "tana_body_spooled_bytes", "gauge"],
        ["pool_queued", "tana_pool_queued", "gauge"],
        ["pool_spares", "tana_pool_spares", "gauge"],
        ["pool_rejected_total", "tana_pool_rejected_total", "counter"],
        ["pool_expired_total", "tana_pool_expired_total", "counter"],
        ["max_threads", "tana_max_threads", "gauge"],
        ["fibers_active", "tana_fibers_active", "gauge"],
        ["max_connections", "tana_max_connections", "gauge"],
        ["tunnels", "tana_tunnels_active", "gauge"],
      ].freeze

      # The stats that only grow, kept for the workers that exited.
      COUNTER_STATS = ["connections_total", "requests_total", "pool_rejected_total", "pool_expired_total"].freeze

      # The le labels of Counters::BOUNDS_US.
      BOUND_LABELS = [
        "0.001", "0.0025", "0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "0.5",
        "1", "2.5", "5", "10",
      ].freeze

      # [prometheus name, buckets offset, sum offset]
      HISTOGRAMS = [
        ["tana_request_duration_seconds", Counters::DURATION_AT, Counters::DURATION_SUM],
        ["tana_request_queue_seconds", Counters::QUEUE_AT, Counters::QUEUE_SUM],
      ].freeze

      # The name of the snapshot file of the workers that exited.
      RETIRED = "retired".freeze
      WORKER_PREFIX = "worker-".freeze

      # An empty hash of stats or events, typed for Spinel.
      #: () -> Hash[String, Integer]
      def self.counts
        counts = {}
        counts[RETIRED] = 0
        counts.delete(RETIRED)
        counts
      end

      # The body of the metrics endpoint. In a cluster (config.metrics_dir
      # set), stats, events and histograms of the other workers and of
      # the workers that exited are added to those of this worker.
      #: (Hash[String, Integer], Hash[String, Integer], Array[Integer], Config, bool) -> String
      def self.body(stats, events, histograms, config, as_json)
        wid = config.worker_id
        pid = wid >= 0 ? Process.pid : 0
        workers = 0
        dir = config.metrics_dir
        workers = merge_directory(dir, WORKER_PREFIX + wid.to_s + "-" + pid.to_s, stats, events, histograms) + 1 unless dir.nil?
        if as_json
          json(stats, events, histograms, worker_id: wid, pid: pid, workers: workers)
        else
          prometheus(stats, events, histograms, worker_id: wid, pid: pid, workers: workers)
        end
      end

      # True when the request Accept header asks for application/json.
      #: (Fields) -> bool
      def self.json?(fields)
        accept = fields[ACCEPT]
        return false if accept.nil?

        accept.downcase.include?(ACCEPT_JSON)
      end

      # Formats stats and event counters in Prometheus text format.
      # With workers > 0, the values are the sums over that many workers.
      #: (Hash[String, Integer], Hash[String, Integer], Array[Integer], ?worker_id: Integer, ?pid: Integer, ?workers: Integer) -> String
      def self.prometheus(stats, events, histograms, worker_id: -1, pid: 0, workers: 0)
        out = String.new(encoding: Encoding::UTF_8)
        if worker_id >= 0
          out << "# TYPE tana_worker_info gauge\n"
          out << "tana_worker_info{worker=\"" << worker_id.to_s << "\",pid=\"" << pid.to_s << "\"} 1\n"
        end
        if workers > 0
          out << "# TYPE tana_cluster_workers_reporting gauge\n"
          out << "tana_cluster_workers_reporting " << workers.to_s << "\n"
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
        h = 0
        while h < HISTOGRAMS.length
          name = HISTOGRAMS[h][0]
          at = HISTOGRAMS[h][1]
          out << "# TYPE " << name << " histogram\n"
          cumulative = 0
          b = 0
          while b < Counters::BUCKETS
            cumulative += histograms[at + b]
            label = b < BOUND_LABELS.length ? BOUND_LABELS[b] : "+Inf"
            out << name << "_bucket{le=\"" << label << "\"} " << cumulative.to_s << "\n"
            b += 1
          end
          out << name << "_sum " << seconds(histograms[HISTOGRAMS[h][2]]) << "\n"
          out << name << "_count " << cumulative.to_s << "\n"
          h += 1
        end
        out
      end

      # Microseconds as seconds with six decimals.
      #: (Integer) -> String
      def self.seconds(micros)
        fraction = (micros % 1_000_000).to_s
        fraction = "0" + fraction while fraction.bytesize < 6
        (micros / 1_000_000).to_s + "." + fraction
      end

      # Formats stats and event counters as a flat JSON object.
      #: (Hash[String, Integer], Hash[String, Integer], Array[Integer], ?worker_id: Integer, ?pid: Integer, ?workers: Integer) -> String
      def self.json(stats, events, histograms, worker_id: -1, pid: 0, workers: 0)
        out = String.new("{", encoding: Encoding::UTF_8)
        first = true
        if worker_id >= 0
          out << "\"worker\":" << worker_id.to_s << ",\"pid\":" << pid.to_s
          first = false
        end
        if workers > 0
          out << "," unless first
          out << "\"workers_reporting\":" << workers.to_s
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
          out << "\"" << RequestLog.escape_json_string(key) << "\":" << events[key].to_s
          j += 1
        end
        out << "},\"histograms\":{"
        h = 0
        while h < HISTOGRAMS.length
          at = HISTOGRAMS[h][1]
          out << "," if h > 0
          out << "\"" << HISTOGRAMS[h][0].delete_prefix("tana_") << "\":{\"le\":["
          b = 0
          while b < BOUND_LABELS.length
            out << "," if b > 0
            out << BOUND_LABELS[b]
            b += 1
          end
          out << "],\"counts\":["
          count = 0
          b = 0
          while b < Counters::BUCKETS
            out << "," if b > 0
            out << histograms[at + b].to_s
            count += histograms[at + b]
            b += 1
          end
          out << "],\"sum\":" << seconds(histograms[HISTOGRAMS[h][2]]) << ",\"count\":" << count.to_s << "}"
          h += 1
        end
        out << "}}\n"
        out
      end

      # The text of a worker snapshot file: one line per stat, event and
      # the histograms. The last space separates the event from the count.
      #: (Hash[String, Integer], Hash[String, Integer], Array[Integer]) -> String
      def self.snapshot(stats, events, histograms)
        out = String.new(encoding: Encoding::UTF_8)
        i = 0
        while i < SERIES.length
          key = SERIES[i][0]
          value = stats[key]
          out << "stat " << key << " " << value.to_s << "\n" unless value.nil?
          i += 1
        end
        events.each { |name, count| out << "event " << name << " " << count.to_s << "\n" }
        out << "hist"
        histograms.each { |count| out << " " << count.to_s }
        out << "\n"
        out
      end

      # Adds the values of a snapshot text to stats, events and
      # histograms. With counters_only, the gauges are left out.
      #: (String, Hash[String, Integer], Hash[String, Integer], Array[Integer], bool) -> void
      def self.merge_snapshot(text, stats, events, histograms, counters_only)
        text.split("\n").each do |line|
          parts = line.split(" ")
          if parts[0] == "stat" && parts.length == 3
            key = parts[1]
            next if key == "max_threads" || key == "max_connections"
            next if counters_only && !COUNTER_STATS.include?(key)

            stats[key] = (stats[key] || 0) + parts[2].to_i
          elsif line.start_with?("event ") && parts.length >= 3
            key = line.byteslice(6, line.byterindex(" ") - 6)
            events[key] = (events[key] || 0) + parts.last.to_i
          elsif parts[0] == "hist" && parts.length == histograms.length + 1
            i = 0
            while i < histograms.length
              histograms[i] += parts[i + 1].to_i
              i += 1
            end
          end
        end
      end

      # Adds the snapshot files of dir to stats, events and histograms,
      # except the file own (the worker that answers). Returns the count
      # of worker files added.
      #: (String, String, Hash[String, Integer], Hash[String, Integer], Array[Integer]) -> Integer
      def self.merge_directory(dir, own, stats, events, histograms)
        workers = 0
        names = Dir.children(dir).sort
        names.each do |name|
          next if name == own
          next unless name == RETIRED || name.start_with?(WORKER_PREFIX)

          text = File.read(File.join(dir, name))
          if name == RETIRED
            merge_snapshot(text, stats, events, histograms, true)
          else
            merge_snapshot(text, stats, events, histograms, false)
            workers += 1
          end
        rescue SystemCallError, IOError
          next
        end
        workers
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
