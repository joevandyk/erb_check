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

  it "records the app's modules a controller includes, inherited ones too, and not Rails' own" do
    with_app("app/controllers/concerns/widget_cards.rb" => "module WidgetCards; end\n") do |root|
      load File.join(root, "app/controllers/concerns/widget_cards.rb")
      parent = Class.new(ActionController::Base) { include WidgetCards }
      child = Class.new(parent)

      expect(described_class.new(root).send(:app_modules, child)).to eq(["WidgetCards"])
      expect(described_class.new(root).send(:app_modules, Class.new(ActionController::Base))).to eq([])
    ensure
      Object.send(:remove_const, :WidgetCards) if Object.const_defined?(:WidgetCards, false)
    end
  end

  describe "herb_formats" do
    around do |example|
      original = ActionView::Template.registered_template_handler(:erb)
      example.run
    ensure
      ActionView::Template.register_template_handler(:erb, original)
    end

    def herb_formats_with(handler)
      ActionView::Template.register_template_handler(:erb, handler)
      described_class.new(Dir.pwd).send(:herb_formats)
    end

    def herb(source) = ErbCheck::Backends.compile(source, format: "html", herb_formats: ["html"], filename: "t").src

    # Herb for HTML and Rails' Erubi for the rest, the way Rails main and ReActionView's intercept_erb do.
    def herb_for_html(wrap: ->(src) { src })
      lambda do |template, source|
        src = template.format == :html ? herb(source) : ActionView::Template::Handlers::ERB.call(template, source)
        wrap.call(src)
      end
    end

    it "finds no Herb formats with Rails' own ERB handler" do
      expect(herb_formats_with(ActionView::Template::Handlers::ERB.new)).to eq([])
    end

    it "finds the formats the registered handler compiles with Herb" do
      expect(herb_formats_with(herb_for_html)).to eq(["html"])
    end

    it "finds Herb's output inside the filename comments development adds" do
      wrap = lambda do |src|
        "@output_buffer.safe_append='<!-- BEGIN t -->';#{src.delete_suffix('@output_buffer')}" \
          "@output_buffer.safe_append='<!-- END t -->';@output_buffer"
      end
      expect(herb_formats_with(herb_for_html(wrap:))).to eq(["html"])
    end

    it "counts output that runs each tag through Herb's runtime, as ReActionView's debug mode does, as Herb" do
      wrap = ->(src) { src.sub("(value)", "(::Herb::Engine::Runtime::Session.at(\"t\", 2, 0) { value })") }
      expect(herb_formats_with(herb_for_html(wrap:))).to eq(["html"])
    end

    it "fails, naming the handler, when the output is neither engine's" do
      handler = ->(_template, _source) { "@output_buffer.append=(value.to_s);@output_buffer" }
      expect { herb_formats_with(handler) }.to raise_error(ErbCheck::RailsSnapshot::Error, /can't tell whether/)
    end
  end
end
