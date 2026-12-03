# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "erb_check/cli"

# Locals typed by a `#:` comment above each one inside Rails' own `locals:` declaration. Rails 8.1 reads the
# declaration across lines; each example states which Rails it reads as, so they run on every Rails in CI.
RSpec.describe "typed locals blocks" do
  RAILS_8_0_LOCALS = /\#\s+locals:\s+\((.*)\)/

  before { stub_const("ErbCheck::Contracts::STRICT_LOCALS", ErbCheck::Contracts::MULTILINE_LOCALS) }

  TYPED_CARD = <<~ERB
    <%# locals: (
      #: ::Widget
      widget:,
      size: nil,
      #: T::Boolean
      compact: false
    ) -%>
    <p><%= widget.count %></p>
  ERB

  def problems(source) = ErbCheck::Contracts.new(source).problems.map { |p| [p.line, p.code] }

  describe ErbCheck::Contracts do
    it "types each local from the `#:` comment directly above it, at the comment's own bytes" do
      contracts = ErbCheck::Contracts.new(TYPED_CARD)
      types = contracts.typed_params
      expect(types.transform_values(&:text)).to eq("widget" => "::Widget", "compact" => "T::Boolean")
      types.each_value { |span| expect(contracts.source.byteslice(span.offset, span.text.bytesize)).to eq(span.text) }
      expect(contracts.source.byteslice(0, types["compact"].offset).count("\n") + 1).to eq(5)
      expect(contracts.params.map(&:name)).to eq(%w[widget size compact])
      expect(contracts.typed?).to be(true)
      expect(contracts.problems).to eq([])
    end

    it "takes no type from a `#:` comment that isn't on the line directly above a local, and says so" do
      source = "<%# locals: (\n  #: ::Widget\n\n  widget:,\n  size: nil, #: Integer\n  compact: false\n) -%>\n"
      contracts = ErbCheck::Contracts.new(source)
      expect(contracts.typed_params).to eq({})
      expect(problems(source)).to eq([[2, "ERB1008"], [5, "ERB1008"]])
    end

    it "reports a template typed both ways at its locals_sig, and reads the typed block" do
      both = TYPED_CARD.sub("-%>\n", "-%>\n<%# locals_sig: sig { params(widget: ::String).void } %>\n")
      expect(problems(both)).to eq([[8, "ERB1005"]])
      expect(ErbCheck::Contracts.new(both).typed_params["widget"].text).to eq("::Widget")
    end

    it "reports a declaration Rails reads only up to a `)` ending a line, at that line" do
      nilable = TYPED_CARD.sub("#: ::Widget", "#: T.nilable(::Widget)")
      expect(problems(nilable)).to eq([[2, "ERB1007"]])
      expect(ErbCheck::Contracts.new(nilable).problems.first.message).to include("up to the `)` ending line 2")
      # Text after the `)` keeps Rails reading, and so does a call in the middle of a line.
      expect(problems(TYPED_CARD.sub("#: ::Widget", "#: T.nilable(::Widget) # nil for guests"))).to eq([])
      # A `#:` after the last local comments out the rest of the signature Rails writes on that line.
      expect(problems("<%# locals: (\n  widget:\n  #: ::Widget\n) -%>\n")).to eq([[3, "ERB1007"]])
      expect(problems("<%# locals: (widget:, compact: false) -%>\n")).to eq([])
    end

    it "reports a multi-line block a Rails that reads `locals:` on one line ignores" do
      stub_const("ErbCheck::Contracts::STRICT_LOCALS", RAILS_8_0_LOCALS)
      contracts = ErbCheck::Contracts.new(TYPED_CARD)
      expect(contracts.strict_locals).to be_nil
      expect(problems(TYPED_CARD)).to eq([[1, "ERB1006"]])
      expect(problems("<%# locals: (widget:) -%>\n")).to eq([])
    end
  end

  describe "erb_check check" do
    TYPED_BLOCK_STUBS = <<~RBI
      # typed: true
      module ActionView; class Base; def render(*args, **kwargs, &blk); end; end; end
      module ActionController; class Base; def render(*args, **kwargs, &blk); end; end; end
      class Widget
        sig { returns(Integer) }
        def count; end
      end
    RBI

    def app_files
      {
        "stubs.rbi" => TYPED_BLOCK_STUBS,
        "app/controllers/widgets_controller.rb" => <<~RUBY,
          # typed: true
          class WidgetsController < ActionController::Base
            def show; end
            def legacy
              render partial: "widgets/card", locals: { widget: "nope" }
            end
          end
        RUBY
        "app/views/widgets/show.html.erb" => <<~ERB,
          <%= render "widgets/card", widget: Widget.new, compact: true %>
          <%= render "widgets/card", widget: 1, size: "any" %>
          <%= render "widgets/nilable", widget: 1 %>
          <%= render "widgets/both", widget: Widget.new %>
          <%= render "widgets/unknown", widget: 1 %>
        ERB
        "app/views/widgets/_card.html.erb" => "#{TYPED_CARD}<%= compact.nope %><%= size.anything %>\n",
        "app/views/widgets/_nilable.html.erb" => "<%# locals: (\n  #: T.nilable(::Widget)\n  widget:\n) -%>\n<%= widget.nope %>\n",
        "app/views/widgets/_both.html.erb" => <<~ERB,
          <%# locals: (
            #: ::Widget
            widget:
          ) -%>
          <%# locals_sig: sig { params(widget: ::String).void } %>
          <%= widget.count %>
        ERB
        "app/views/widgets/_unknown.html.erb" => "<%# locals: (\n  #: ::Nope\n  widget:\n) -%>\n",
      }
    end

    def app_snapshot = snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show legacy] }])

    it "checks a typed block's types in the template, at its callers, in controllers, and at the comment itself" do
      with_app(app_files) do |root|
        diagnostics, findings, _, output = check(root, app_snapshot)
        lines = diagnostics.map { |d| "#{d.path}:#{d.line}:#{d.column&.+(1)} #{d.message}" }
        puts lines, findings if ENV["SHOW"]

        expect(lines).to include(
          a_string_matching(%r{\Aapp/views/widgets/_card\.html\.erb:9:\d+ Method `nope` does not exist on `(True|False)Class`}),
          a_string_matching(%r{\Aapp/views/widgets/show\.html\.erb:2:\d+ Expected `Widget` but found `Integer\(1\)` for argument `widget`}),
          a_string_matching(%r{\Aapp/views/widgets/_unknown\.html\.erb:2:6 Unable to resolve constant `Nope`}),
        )
        expect(findings).to include(
          a_string_matching(%r{\Aapp/controllers/widgets_controller\.rb:5: Expected `Widget` but found `String\("nope"\)`.*_card\.html\.erb's locals declare \[ERB1004\]}),
          a_string_matching(%r{\Aapp/views/widgets/_nilable\.html\.erb:2: Rails reads this `locals:` declaration only up to .* \[ERB1007\]}),
          a_string_matching(%r{\Aapp/views/widgets/_both\.html\.erb:5: .* \[ERB1005\]}),
        )
        # An untyped local takes anything; the typed block wins over the ignored locals_sig; a template Rails
        # can't compile isn't checked.
        expect(lines.join("\n")).not_to match(/_card\.html\.erb:9:\d+ Method `anything`|_both|_nilable|show\.html\.erb:[134]:/)
        expect(findings.grep(/ERB0002/)).to be_empty, output
      end
    end
  end

  describe "erb_check convert-locals" do
    def run_in(root, *args)
      out = StringIO.new
      status = ErbCheck::CLI.new([*args, "--app", root], out:).run
      [status, out.string]
    end

    SIG_CARD = <<~ERB
      <div>
        <%# locals: (widget:, size: nil, compact: false) -%>
        <%# locals_sig: sig { params(widget: ::Widget, compact: T::Boolean).void } %>
        <p><%= widget.count %></p>
      </div>
    ERB

    def convert_files
      {
        "app/views/widgets/_card.html.erb" => SIG_CARD,
        "app/views/widgets/_plain.html.erb" => "<%# locals_sig: sig { params(widget: ::Widget).void } %>\n<%# locals: (widget:) %>\n<%= widget %>\n",
        "app/views/widgets/_nilable.html.erb" => "<%# locals: (widget:) -%>\n<%# locals_sig: sig { params(widget: T.nilable(::Widget)).void } -%>\n",
        "app/views/widgets/_malformed.html.erb" => "<%# locals: (widget:) -%>\n<%# locals_sig: widget: ::Widget %>\n",
        "app/views/widgets/_untouched.html.erb" => "<%# locals: (widget:) -%>\n",
        "app/views/widgets/_both.html.erb" => "#{TYPED_CARD}<%# locals_sig: sig { params(widget: ::Widget).void } %>\n",
      }
    end

    it "prints the diff that moves each locals_sig into `locals:`, and lists the templates it can't convert" do
      with_app(convert_files) do |root|
        status, output = run_in(root, "convert-locals")
        expect(status).to eq(0)
        expect(output).to include(<<~DIFF)
          --- a/app/views/widgets/_card.html.erb
          +++ b/app/views/widgets/_card.html.erb
          @@ -1,5 +1,10 @@
           <div>
          -  <%# locals: (widget:, size: nil, compact: false) -%>
          -  <%# locals_sig: sig { params(widget: ::Widget, compact: T::Boolean).void } %>
          +  <%# locals: (
          +    #: ::Widget
          +    widget:,
          +    size: nil,
          +    #: T::Boolean
          +    compact: false
          +  ) -%>
             <p><%= widget.count %></p>
           </div>
        DIFF
        expect(output).to include("Can't convert app/views/widgets/_nilable.html.erb: Rails 8.1 stops reading `locals:` at a `)` ending a line, as the type of widget would")
        expect(output).to include("Can't convert app/views/widgets/_malformed.html.erb: its locals_sig isn't `sig { params(...).void }`")
        expect(output).to include("Can't convert app/views/widgets/_both.html.erb: it types its locals in `locals:` already")
        expect(output).to include("2 templates to convert; 3 can't be")
        expect(File.read(File.join(root, "app/views/widgets/_card.html.erb"))).to eq(SIG_CARD)
      end
    end

    it "with --write, rewrites the templates, which then read the same types" do
      with_app(convert_files) do |root|
        before = ErbCheck::Contracts.new(SIG_CARD).typed_params.transform_values(&:text)
        status, output = run_in(root, "convert-locals", "--write", "app/views/widgets/_card.html.erb", "app/views/widgets/_plain.html.erb")
        expect(status).to eq(0)
        expect(output).to eq("2 templates converted; 0 can't be\n")
        card = File.read(File.join(root, "app/views/widgets/_card.html.erb"))
        expect(ErbCheck::Contracts.new(card).typed_block.transform_values(&:text)).to eq(before)
        expect(ErbCheck::Contracts.new(card).problems).to eq([])
        expect(card).not_to include("locals_sig")
        expect(File.read(File.join(root, "app/views/widgets/_plain.html.erb"))).to eq("<%# locals: (\n  #: ::Widget\n  widget:\n) %>\n<%= widget %>\n")
        expect(File.read(File.join(root, "app/views/widgets/_untouched.html.erb"))).to eq("<%# locals: (widget:) -%>\n")
        # Already converted: nothing left to do.
        _, output = run_in(root, "convert-locals", "app/views/widgets/_card.html.erb")
        expect(output).to eq("0 templates to convert; 0 can't be\n")
      end
    end

    it "converts nothing on a Rails that reads `locals:` on one line" do
      stub_const("ErbCheck::Contracts::STRICT_LOCALS", RAILS_8_0_LOCALS)
      with_app(convert_files) do |root|
        _, output = run_in(root, "convert-locals", "app/views/widgets/_card.html.erb")
        expect(output).to include("Can't convert app/views/widgets/_card.html.erb: Rails #{ActionView.version} reads `locals:` only on one line")
      end
    end
  end
end
