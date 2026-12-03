# frozen_string_literal: true

require_relative "lib/erb_check/version"

Gem::Specification.new do |spec|
  spec.name = "erb_check"
  spec.version = ErbCheck::VERSION
  spec.summary = "Type-check the Ruby in Rails ERB templates with Sorbet"
  spec.description = "Compiles each ERB template the way Rails does, maps every Ruby fragment back to the " \
                     "template, and runs Sorbet over the result with each template's real view context, " \
                     "strict locals and ViewComponent slots."
  spec.authors = ["Crowd Cow"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/joevandyk/erb_check"
  spec.metadata = { "source_code_uri" => spec.homepage, "changelog_uri" => "#{spec.homepage}/blob/main/CHANGELOG.md",
                    "rubygems_mfa_required" => "true" }
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["lib/**/*.rb", "exe/*", "docs/**/*.md", "README.md", "LICENSE.txt", "CHANGELOG.md"]
  spec.bindir = "exe"
  spec.executables = ["erb_check"]

  spec.add_dependency "actionpack", ">= 7.1", "< 9"
  spec.add_dependency "actionview", ">= 7.1", "< 9"
  spec.add_dependency "erubi", ">= 1.11"
  spec.add_dependency "herb", ">= 0.11", "< 0.12"
  spec.add_dependency "prism", ">= 1.0"
  spec.add_dependency "rbs", ">= 3.4", "< 5"
end
