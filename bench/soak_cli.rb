# The tana command with the soak app linked in, for a compiled cluster:
#   spinel -I lib bench/soak_cli.rb -o tmp/soak_cli
#   ruby bench/soak.rb --cli tmp/soak_cli
# Link the TLS socket before Spinel processes the CLI's lazy requires.
require "tana/server/tls"
require "tana/cli/command"
require_relative "soak_app"

Tana.app = SoakApp.new
SoakApp.configure(Tana.config)
exit(Tana::CLI::Command.run(ARGV, File.expand_path($PROGRAM_NAME)))
