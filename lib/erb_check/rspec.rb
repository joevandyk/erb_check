# frozen_string_literal: true

require_relative "runtime_locals"

# Fails an example when a template it renders is passed a local that isn't of the local's `#:` type. Require it
# from spec/rails_helper.rb after the app loads.
ErbCheck::RuntimeLocals.install

RSpec.configure do |config|
  config.after do
    mismatches = ErbCheck::RuntimeLocals.take_mismatches.uniq
    raise ErbCheck::RuntimeLocals::Mismatch, mismatches.join("\n") if mismatches.any?
  end
end
