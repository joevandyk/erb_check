# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "erb_check/cli"

# End to end with real Sorbet: each partial's locals_sig is suggested from the types its callers pass.
RSpec.describe "erb_check suggest-sigs" do
  SUGGEST_STUBS = <<~RBI
    # typed: true
    module ActionView; class Base; def render(*args, **kwargs, &blk); end; end; end
    module ActionController; class Base; def render(*args, **kwargs, &blk); end; end; end
    class Widget
      sig { returns(Integer) }
      def count; end
    end
    module Secret
      class Hidden; end
      private_constant :Hidden
      sig { returns(Hidden) }
      def self.make; end
    end
  RBI

  def suggest_files
    {
      ".erbcheck.yml" => YAML.dump("roots" => %w[app/views], "route_helper_modules" => [],
                                   "sorbet" => [sorbet_binary, "--silence-dev-message"]),
      "sorbet/config" => "--dir\n.\n--ignore=sorbet/erb_check/\n",
      "stubs.rbi" => SUGGEST_STUBS,
      "app/controllers/widgets_controller.rb" => <<~RUBY,
        # typed: true
        class WidgetsController < ActionController::Base
          def show; end
          def legacy
            render partial: "widgets/card", locals: { widget: Widget.new, note: nil }
          end
          def other
            render partial: "widgets/loose", locals: T.unsafe({})
          end
        end
      RUBY
      "app/controllers/gadgets_controller.rb" => "# typed: true\nclass GadgetsController < ActionController::Base\n  def show; end\nend\n",
      "app/views/widgets/show.html.erb" => <<~ERB,
        <%= render "widgets/card", widget: featured_widget, note: "hi", size: 3 %>
        <%= render "widgets/pair", left: featured_widget, right: featured_widget.count %>
        <% thing = T.unsafe(1) %><%= render "widgets/loose", thing: thing %>
        <%= render "widgets/typed", widget: featured_widget %>
        <%= render "widgets/secret", hidden: Secret.make %>
      ERB
      "app/views/gadgets/show.html.erb" => "<%= render \"widgets/pair\", left: featured_widget, right: \"r\" %>\n",
      "app/views/widgets/_card.html.erb" => "<%# locals: (widget:, note: \"x\", size: nil) -%>\n<p><%= widget.count %></p>\n",
      "app/views/widgets/_pair.html.erb" => "  <%# locals: (left:, right:) %>\n<p><%= left.count %></p>\n",
      "app/views/widgets/_loose.html.erb" => "<%# locals: (thing:) -%>\n<%= thing %>\n",
      "app/views/widgets/_typed.html.erb" => "<%# locals: (widget:) -%>\n<%# locals_sig: sig { params(widget: ::Widget).void } %>\n",
      "app/views/widgets/_secret.html.erb" => "<%# locals: (hidden:) -%>\n<%= hidden %>\n",
    }
  end

  def suggest_snapshot
    snapshot(controllers: [
      { name: "WidgetsController", path: "widgets", actions: %w[show legacy], helper_methods: [["featured_widget", "Widget"]] },
      { name: "GadgetsController", path: "gadgets", actions: %w[show], helper_methods: [["featured_widget", "Widget"]] },
    ])
  end

  def run_in(root, *args)
    out = StringIO.new
    status = ErbCheck::CLI.new([*args, "--app", root], out:).run
    [status, out.string]
  end

  def with_suggest_app(files = suggest_files)
    with_app(files) do |root|
      FileUtils.mkdir_p(File.join(root, "sorbet/erb_check"))
      File.write(File.join(root, "sorbet/erb_check/snapshot.json"), JSON.generate(suggest_snapshot))
      yield root
    end
  end

  it "suggests each partial's locals_sig from the types every caller passes, saying which locals it left out" do
    with_suggest_app do |root|
      status, output = run_in(root, "suggest-sigs")
      expect(status).to eq(0), output
      suggestions = output.lines.grep(/\.erb:|left out/).map(&:chomp)
      expect(suggestions).to eq([
        # A Ruby caller passes nil for note, and size defaults to nil.
        "app/views/widgets/_card.html.erb:1: <%# locals_sig: sig { params(widget: ::Widget, note: T.nilable(::String), " \
        "size: T.nilable(::Integer)).void } -%>",
        "app/views/widgets/_loose.html.erb:1: no locals_sig",
        "  thing left out: no type at app/controllers/widgets_controller.rb:8, app/views/widgets/show.html.erb:3",
        "app/views/widgets/_pair.html.erb:1:   <%# locals_sig: sig { params(left: ::Widget).void } %>",
        "  right left out: callers disagree: ::String at app/views/gadgets/show.html.erb:1, " \
        "::Integer at app/views/widgets/show.html.erb:2",
        "app/views/widgets/_secret.html.erb:1: no locals_sig",
        "  hidden left out: its callers' type ::Secret::Hidden can't be named outside them",
      ]), output
      # _typed has a locals_sig already.
      expect(output).to include("2 templates get a locals_sig; 2 with strict locals and no locals_sig get none")
      expect(Dir.glob("sorbet/erb_check/suggest*", base: root)).to be_empty
      expect(File.read(File.join(root, "app/views/widgets/_card.html.erb"))).not_to include("locals_sig")
    end
  end

  it "with --write, inserts each suggestion after the partial's locals line, and Sorbet then checks the callers" do
    with_suggest_app do |root|
      status, output = run_in(root, "suggest-sigs", "--write")
      expect(status).to eq(0), output
      expect(output).to include("Wrote 2 locals_sig lines")
      expect(File.read(File.join(root, "app/views/widgets/_pair.html.erb"))).to eq(
        "  <%# locals: (left:, right:) %>\n  <%# locals_sig: sig { params(left: ::Widget).void } %>\n<p><%= left.count %></p>\n",
      )
      expect(File.read(File.join(root, "app/views/widgets/_card.html.erb")).lines[1]).to start_with("<%# locals_sig: sig { params(widget: ::Widget")

      status, output = run_in(root, "check")
      expect(output).to include("0 template errors"), output
      # The control: a caller passing the wrong type is now reported where it passes it.
      File.write(File.join(root, "app/views/gadgets/show.html.erb"), "<%= render \"widgets/pair\", left: 1, right: 2 %>\n")
      status, output = run_in(root, "check")
      expect(status).to eq(1)
      expect(output).to include("app/views/gadgets/show.html.erb:1:34: Expected `Widget` but found `Integer(1)` for argument `left`")
    end
  end

  it "limits suggestions to the paths, directories or globs given" do
    with_suggest_app do |root|
      _, output = run_in(root, "suggest-sigs", "app/views/widgets/_pair.html.erb")
      expect(output.lines.grep(/locals_sig:/).map { |l| l[/\A\S+?:/] }).to eq(["app/views/widgets/_pair.html.erb:"])
      _, output = run_in(root, "suggest-sigs", "app/views/widgets/_c*")
      expect(output.lines.grep(/locals_sig:/).map { |l| l[/\A\S+?:/] }).to eq(["app/views/widgets/_card.html.erb:"])
      _, output = run_in(root, "suggest-sigs", "app/views/gadgets")
      expect(output.lines.grep(/locals_sig:/)).to be_empty
    end
  end
end
