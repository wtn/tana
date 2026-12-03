require_relative "lib/tana/version"

Gem::Specification.new do |spec|
  spec.name = "tana"
  spec.version = Tana::VERSION
  spec.authors = ["William T. Nelson"]
  spec.email = ["35801+wtn@users.noreply.github.com"]

  spec.summary = "Web application server"
  spec.homepage = "https://github.com/wtn/tana"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 4.0.0"

  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "bug_tracker_uri" => "#{spec.homepage}/issues",
    "rubygems_mfa_required" => "true",
  }

  spec.files = [
    "LICENSE.txt",
    "README.md",
    "exe/tana",
    *Dir.glob("docs/{index.md,guides/*.md,reference/*.md}", base: __dir__),
    *Dir.glob("lib/**/*.rb", base: __dir__),
  ]
  spec.bindir = "exe"
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ["lib"]
end
