source "https://rubygems.org"

gemspec

gem "irb"
gem "rake", ">= 13.0"

gem "llhttp", require: false
gem "minitest"
gem "rack", ">= 3.1"
gem "rackup", ">= 2"

group :io_event, optional: true do
  gem "io-event", require: false
end

gem "selenium-webdriver", "~> 4.53", require: false

case ENV["TANA_TEST_GEMS"]
when "default"
  %w[json stringio prism].each do |library|
    # Ruby 4.1 has Prism as a bundled gem.
    specs = Gem::Specification.find_all_by_name(library)
    shipped = specs.find(&:default_gem?) || specs.max_by(&:version)
    gem library, shipped.version.to_s, require: false
  end
when "latest"
  %w[json stringio prism].each { |library| gem library, require: false }
end
