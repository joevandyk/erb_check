# frozen_string_literal: true

require "spec_helper"

# End to end with real Sorbet: values controllers and helpers pass in render calls are checked against the partial's
# locals_sig, and reported where they're written.
RSpec.describe "erb_check check on Ruby callers" do
  RUBY_CALLER_STUBS = <<~RBI
    # typed: true
    module ActionView; class Base; def render(*args, **kwargs, &blk); end; end; end
    module ActionController; class Base; def render(*args, **kwargs, &blk); end; end; end
    class Widget
      sig { returns(Integer) }
      def count; end
    end
  RBI

  def ruby_caller_files
    {
      "stubs.rbi" => RUBY_CALLER_STUBS,
      "app/controllers/widgets_controller.rb" => <<~RUBY,
        # typed: true
        class WidgetsController < ActionController::Base
          def show; end
          def legacy
            render partial: "widgets/card", locals: { widget: "nope" }
          end
          def list
            render partial: "widgets/card", collection: [1, 2], as: :widget
          end
          def fine
            render partial: "widgets/card", locals: { widget: Widget.new }
            render partial: "widgets/card", collection: [Widget.new], as: :widget
            # The controller's own error, on a value's line, is Sorbet's to report, not a rejected local.
            render partial: "widgets/card", locals: { widget: Widget.new.cuont }
            # A local no locals_sig types takes anything.
            render partial: "widgets/plain", locals: { thing: 1 }
            render partial: "widgets/card", locals: { widget: Widget.new, note: 1 }
          end
        end
      RUBY
      "app/controllers/gadgets_controller.rb" => "# typed: true\nclass GadgetsController < ActionController::Base\n  def show; end\nend\n",
      "app/helpers/widgets_helper.rb" => <<~RUBY,
        # typed: true
        module WidgetsHelper
          extend T::Sig
          sig { params(widget: Widget).returns(T.untyped) }
          def widget_card(widget)
            render "widgets/card", widget: widget.count
          end
        end
      RUBY
      "app/views/widgets/show.html.erb" => "<p>show</p>\n",
      "app/views/gadgets/show.html.erb" => "<p>show</p>\n",
      "app/views/widgets/_plain.html.erb" => "<%# locals: (thing:) -%>\n<%= thing %>\n",
      "app/views/widgets/_card.html.erb" => <<~ERB,
        <%# locals: (widget:, note: nil) -%>
        <%# locals_sig: sig { params(widget: ::Widget).void } %>
        <p><%= widget.count %></p>
      ERB
    }
  end

  def ruby_caller_snapshot
    snapshot(controllers: [
      { name: "WidgetsController", path: "widgets", actions: %w[show legacy list fine], helper_modules: ["WidgetsHelper"] },
      { name: "GadgetsController", path: "gadgets", actions: %w[show] },
    ])
  end

  it "reports a value a controller or helper passes that the partial's locals_sig rejects, at the value's line" do
    with_app(ruby_caller_files) do |root|
      _, findings, compiler, = check(root, ruby_caller_snapshot)
      card = "app/views/widgets/_card.html.erb's locals_sig declares [ERB1004]"
      expect(findings).to contain_exactly(
        "app/controllers/widgets_controller.rb:5: Expected `Widget` but found `String(\"nope\")` for argument `widget`, which #{card}",
        "app/controllers/widgets_controller.rb:8: Expected `T::Enumerable[Widget]` but found `[Integer(1), Integer(2)]` " \
        "for argument `widget`, which #{card}",
        "app/helpers/widgets_helper.rb:6: Expected `Widget` but found `Integer` for argument `widget`, which #{card}",
      )
      # The helper's render is followed for the controllers whose views include it, and no others.
      helper = compiler.graph.usages("app/views/widgets/_card.html.erb").select { |u| u.caller.end_with?("widgets_helper.rb:6") }
      expect(helper.map(&:controller)).to eq(["WidgetsController"])
      expect(compiler.graph.unresolved).to be_empty
      expect(Dir.glob("sorbet/erb_check/caller_checks", base: root)).to be_empty
    end
  end
end
