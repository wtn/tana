module Tana
  class Server
    # Shared application wrapper stack used consistently across CLI serve,
    # Cluster workers, Rackup::Handler::Tana, and CLI tune.
    module AppStack
      def self.wrap(app, config)
        if config.compress
          require "tana/server/compress"
          app = Server::Compress.new(app, min_size: config.compress_min_size)
        end
        if config.public_dir || config.public_prefix || config.x_sendfile || config.asset_cache_bytes > 0
          require "tana/server/static"
          app = Server::Static.new(
            app,
            root: config.public_dir,
            public_prefix: config.public_prefix,
            precompressed: true,
            x_sendfile: config.x_sendfile,
            x_sendfile_root: config.x_sendfile_root,
            cache_bytes: config.asset_cache_bytes,
          )
        end
        app
      end
    end
  end
end
