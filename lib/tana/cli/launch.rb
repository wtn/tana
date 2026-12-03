require "tana"
require "tana/server"

module Tana
  # The app and settings of `tana serve`. An app file or Rails initializer
  # sets them via Tana.app and Tana.configure / Tana.config:
  #
  #   Tana.app = Hello.new
  #   Tana.configure do |config|
  #     config.mode = :reactor
  #     config.workers = 4
  #   end

  # @rbs return: void
  def self.app=(app)
    @app = app
  end

  def self.app
    @app
  end
end
