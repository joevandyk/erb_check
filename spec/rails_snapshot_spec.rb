# frozen_string_literal: true

require "spec_helper"
require "action_controller"
require "sorbet-runtime"
require "erb_check/rails_snapshot"

RSpec.describe ErbCheck::RailsSnapshot do
  it "records a helper_method that has a sig where it was written, not in sorbet-runtime's wrapper" do
    with_app("app/concepts/signed_in.rb" => <<~RUBY) do |root|
      module SignedIn
        extend T::Sig
        sig { params(name: String).returns(String) }
        def greeting(name) = name
      end
    RUBY
      load File.join(root, "app/concepts/signed_in.rb")
      klass = Class.new(ActionController::Base) { include SignedIn }

      # The control: sorbet-runtime's wrapper is what Ruby reports before the method's first call.
      expect(klass.instance_method(:greeting).source_location.first).not_to start_with(root)

      method = described_class.new(root).send(:helper_method, klass, :greeting)
      expect(method).to include("owner" => "SignedIn", "in_app" => true, "parameters" => [%w[req name]])
    ensure
      Object.send(:remove_const, :SignedIn) if Object.const_defined?(:SignedIn, false)
    end
  end
end
