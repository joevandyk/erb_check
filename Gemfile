# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# CI runs the suite against each supported Rails.
if (rails = ENV["RAILS_VERSION"])
  gem "actionpack", "~> #{rails}.0"
  gem "actionview", "~> #{rails}.0"
end

gem "rake", "~> 13.0"
gem "rspec", "~> 3.13"
gem "sorbet-runtime", require: false
gem "sorbet-static", require: false
