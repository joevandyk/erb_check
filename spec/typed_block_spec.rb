# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "erb_check/cli"

# Locals typed in RBS by a `#:` comment above each one inside Rails' own `locals:` declaration. The suite reads
# `locals:` as Rails 8.1 does (spec_helper); examples about an older Rails stub its one-line pattern.
RSpec.describe "typed locals" do
  RAILS_8_0_LOCALS = /\#\s+locals:\s+\((.*)\)/

  TYPED_CARD = <<~ERB
    <%# locals: (
      #: ::Widget
      widget:,
      size: nil,
      #: bool
      compact: false
    ) -%>
    <p><%= widget.count %></p>
  ERB

  def problems(source) = ErbCheck::Contracts.new(source).problems.map { |p| [p.line, p.code] }

  describe ErbCheck::Contracts do
    it "types each local from the `#:` comment directly above it, keeping where its RBS is" do
      contracts = ErbCheck::Contracts.new(TYPED_CARD)
      types = contracts.typed_params
      expect(types.transform_values { |t| t.rbs.text }).to eq("widget" => "::Widget", "compact" => "bool")
      expect(types.transform_values(&:pieces)).to eq("widget" => [[contracts.source.index("::Widget"), 8]], "compact" => ["T::Boolean"])
      expect(contracts.source.byteslice(0, types["compact"].rbs.offset).count("\n") + 1).to eq(5)
      expect(contracts.params.map(&:name)).to eq(%w[widget size compact])
      expect(contracts.typed?).to be(true)
      expect(contracts.problems).to eq([])
    end

    it "takes no type from a `#:` comment that isn't on the line directly above a local, and says so" do
      source = "<%# locals: (\n  #: ::Widget\n\n  widget:,\n  size: nil, #: Integer\n  compact: false\n) -%>\n"
      contracts = ErbCheck::Contracts.new(source)
      expect(contracts.typed_params).to eq({})
      expect(problems(source)).to eq([[2, "ERB1007"], [5, "ERB1007"]])
    end

    it "reports a type that isn't RBS, or that Sorbet doesn't support, and leaves the local untyped" do
      { "Array<::Widget>" => "it isn't an RBS type", "1" => "Sorbet reads the literal type `1` as untyped",
        "_Each" => "Sorbet doesn't support `_Each`" }.each do |rbs, reason|
        source = TYPED_CARD.sub("#: ::Widget", "#: #{rbs}")
        contracts = ErbCheck::Contracts.new(source)
        expect(problems(source)).to eq([[2, "ERB1008"]])
        expect(contracts.problems.first.message).to include("Can't use `#{rbs}` as the type of widget: #{reason}")
        expect(contracts.typed_names).to eq(%w[compact])
      end
    end

    it "reports a locals_sig line, whatever its form, and takes no types from it" do
      ["sig { params(widget: ::Widget).void }", "widget: ::Widget"].each do |written|
        source = "<%# locals: (widget:) -%>\n<%# locals_sig: #{written} %>\n"
        expect(problems(source)).to eq([[2, "ERB1003"]])
        expect(ErbCheck::Contracts.new(source).typed_names).to eq([])
      end
      expect(problems(TYPED_CARD.sub("-%>\n", "-%>\n<%# locals_sig: sig { params(widget: ::String).void } %>\n"))).to eq([[8, "ERB1003"]])
    end

    it "reports a declaration Rails reads only up to a `)` ending a line, at that line" do
      grouped = TYPED_CARD.sub("#: ::Widget", "#: (::Widget | String)")
      expect(problems(grouped)).to eq([[2, "ERB1006"]])
      expect(ErbCheck::Contracts.new(grouped).problems.first.message).to include("up to the `)` ending line 2")
      # Text after the `)` keeps Rails reading; a `?` after a group, too.
      expect(problems(TYPED_CARD.sub("#: ::Widget", "#: (::Widget | String) # or its name"))).to eq([])
      expect(problems(TYPED_CARD.sub("#: ::Widget", "#: (::Widget | String)?"))).to eq([])
      # Rails' own case: a default ending in a call.
      expect(problems("<%# locals: (\n  widget:,\n  size: Integer(\"1\")\n) -%>\n")).to eq([[3, "ERB1006"]])
      # A `#:` after the last local comments out the rest of the signature Rails writes on that line.
      expect(problems("<%# locals: (\n  widget:\n  #: ::Widget\n) -%>\n")).to eq([[3, "ERB1006"]])
      expect(problems("<%# locals: (widget:, compact: false) -%>\n")).to eq([])
    end

    it "reports a multi-line block a Rails that reads `locals:` on one line ignores" do
      stub_const("ErbCheck::Contracts::STRICT_LOCALS", RAILS_8_0_LOCALS)
      contracts = ErbCheck::Contracts.new(TYPED_CARD)
      expect(contracts.strict_locals).to be_nil
      expect(problems(TYPED_CARD)).to eq([[1, "ERB1005"]])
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
          <%= render "widgets/nilable", widget: 1, list: [Widget.new] %>
          <%= render "widgets/grouped", widget: 1 %>
          <%= render "widgets/sig", widget: 1 %>
          <%= render "widgets/unknown", widget: 1, list: 1 %>
        ERB
        "app/views/widgets/_card.html.erb" => "#{TYPED_CARD}<%= compact.nope %><%= size.anything %>\n",
        "app/views/widgets/_nilable.html.erb" => <<~ERB,
          <%# locals: (
            #: ::Widget?
            widget:,
            #: Array[::Widget] | nil
            list: nil
          ) -%>
          <%= widget.count %><%= list.first %>
        ERB
        "app/views/widgets/_grouped.html.erb" => "<%# locals: (\n  #: (::Widget | String)\n  widget:\n) -%>\n<%= widget.nope %>\n",
        "app/views/widgets/_sig.html.erb" => <<~ERB,
          <%# locals: (widget:) -%>
          <%# locals_sig: sig { params(widget: ::Widget).void } %>
          <%= widget.nope %>
        ERB
        "app/views/widgets/_unknown.html.erb" => "<%# locals: (\n  #: ::Nope\n  widget:,\n  #: Array[::Nope]?\n  list:\n) -%>\n",
      }
    end

    def app_snapshot = snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show legacy] }])

    it "checks the RBS types in the template, at its callers, in controllers, and at the type itself" do
      with_app(app_files) do |root|
        diagnostics, findings, _, output = check(root, app_snapshot)
        lines = diagnostics.map { |d| "#{d.path}:#{d.line}:#{d.column&.+(1)} #{d.message}" }
        puts lines, findings if ENV["SHOW"]

        expect(lines).to include(
          a_string_matching(%r{\Aapp/views/widgets/_card\.html\.erb:9:\d+ Method `nope` does not exist on `(True|False)Class`}),
          a_string_matching(%r{\Aapp/views/widgets/show\.html\.erb:2:\d+ Expected `Widget` but found `Integer\(1\)` for argument `widget`}),
          a_string_matching(%r{\Aapp/views/widgets/_nilable\.html\.erb:7:\d+ Method `count` does not exist on `NilClass` component of `T.nilable\(Widget\)`}),
          a_string_matching(%r{\Aapp/views/widgets/_nilable\.html\.erb:7:\d+ Method `first` does not exist on `NilClass` component of `T.nilable\(T::Array\[Widget\]\)`}),
          a_string_matching(%r{\Aapp/views/widgets/show\.html\.erb:3:\d+ Expected `T.nilable\(Widget\)` but found `Integer\(1\)` for argument `widget`}),
          a_string_matching(%r{\Aapp/views/widgets/_unknown\.html\.erb:2:6 Unable to resolve constant `Nope`}),
          a_string_matching(%r{\Aapp/views/widgets/_unknown\.html\.erb:4:12 Unable to resolve constant `Nope`}),
        )
        expect(findings).to include(
          a_string_matching(%r{\Aapp/controllers/widgets_controller\.rb:5: Expected `Widget` but found `String\("nope"\)`.*_card\.html\.erb's locals declare \[ERB1004\]}),
          a_string_matching(%r{\Aapp/views/widgets/_grouped\.html\.erb:2: Rails reads this `locals:` declaration only up to .* \[ERB1006\]}),
          a_string_matching(%r{\Aapp/views/widgets/_sig\.html\.erb:2: erb_check no longer reads locals_sig.* \[ERB1003\]}),
        )
        # An untyped local takes anything, a locals_sig types nothing, and a template Rails can't compile isn't checked.
        expect(lines.join("\n")).not_to match(/_card\.html\.erb:9:\d+ Method `anything`|_sig|_grouped|show\.html\.erb:[145]:/)
        expect(lines.grep(/ERB0002|generated code/)).to be_empty, output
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
        "app/views/widgets/_nilable.html.erb" => <<~ERB,
          <%# locals: (widget:, list: nil) -%>
          <%# locals_sig: sig { params(widget: T.nilable(T.any(::Widget, String)), list: T.nilable(T::Array[::Widget])).void } -%>
        ERB
        "app/views/widgets/_shorthand.html.erb" => "<%# locals: (widget:) -%>\n<%# locals_sig: widget: ::Widget %>\n",
        "app/views/widgets/_proc.html.erb" => "<%# locals: (callback:) -%>\n<%# locals_sig: sig { params(callback: T.proc.void).void } %>\n",
        "app/views/widgets/_garbage.html.erb" => "<%# locals: (widget:) -%>\n<%# locals_sig: a widget %>\n",
        # Its RBS, `::A | ::B & (::C | ::D)`, would end a line inside `locals:` with `)`.
        "app/views/widgets/_ending.html.erb" => "<%# locals: (widget:) -%>\n<%# locals_sig: widget: T.any(::A, T.all(::B, T.any(::C, ::D))) %>\n",
        "app/views/widgets/_untouched.html.erb" => "<%# locals: (widget:) -%>\n",
        # A default ending in a call would end the block's last line with `)`.
        "app/views/widgets/_default.html.erb" => "<%# locals: (widget:, size: Integer(\"1\")) -%>\n<%# locals_sig: widget: ::Widget %>\n",
        "app/views/widgets/_both.html.erb" => "#{TYPED_CARD}<%# locals_sig: sig { params(widget: ::Widget).void } %>\n",
      }
    end

    it "prints the diff that moves each locals_sig into `locals:` as RBS, and lists the templates it can't convert" do
      with_app(convert_files) do |root|
        status, output = run_in(root, "convert-locals")
        expect(status).to eq(0)
        # The blank line after the declaration stays.
        expect(output).to include(<<~DIFF)
          --- a/app/views/widgets/_card.html.erb
          +++ b/app/views/widgets/_card.html.erb
          @@ -1,6 +1,11 @@
           <div>
          -  <%# locals: (widget:, size: nil, compact: false) -%>
          -  <%# locals_sig: sig { params(widget: ::Widget, compact: T::Boolean).void } %>
          +  <%# locals: (
          +    #: ::Widget
          +    widget:,
          +    size: nil,
          +    #: bool
          +    compact: false
          +  ) -%>
          #{" "}
             <p><%= widget.count %></p>
           </div>
        DIFF
        expect(output).to include("+  #: (::Widget | String)?\n", "+  #: Array[::Widget]?\n", "+  #: ::Widget\n")
        expect(output).to include(
          "Can't convert app/views/widgets/_proc.html.erb: the type of callback can't be written in RBS: RBS can't express `T.proc.void`",
          "Can't convert app/views/widgets/_garbage.html.erb: its locals_sig isn't a list of `name: Type`",
          "Can't convert app/views/widgets/_both.html.erb: its `locals:` has `#:` types already",
          "Can't convert app/views/widgets/_ending.html.erb: Rails 8.1 would stop reading `locals:` at the `)` ending `#: ::A | ::B & (::C | ::D)`",
          "Can't convert app/views/widgets/_default.html.erb: Rails 8.1 would stop reading `locals:` at the `)` ending `size: Integer(\"1\")`",
          "4 templates to convert; 5 can't be",
        )
        expect(File.read(File.join(root, "app/views/widgets/_card.html.erb"))).to eq(SIG_CARD)
      end
    end

    it "with --write, rewrites the templates, which then type the same locals the same way" do
      with_app(convert_files) do |root|
        status, output = run_in(root, "convert-locals", "--write", "app/views/widgets/_card.html.erb", "app/views/widgets/_plain.html.erb",
                                "app/views/widgets/_nilable.html.erb")
        expect(status).to eq(0)
        expect(output).to eq("3 templates converted; 0 can't be\n")
        card = ErbCheck::Contracts.new(File.read(File.join(root, "app/views/widgets/_card.html.erb")))
        expect(card.typed_params.transform_values { |t| t.pieces.map { |p| p.is_a?(Array) ? card.source.byteslice(*p) : p }.join })
          .to eq("widget" => "::Widget", "compact" => "T::Boolean")
        nilable = ErbCheck::Contracts.new(File.read(File.join(root, "app/views/widgets/_nilable.html.erb")))
        expect(nilable.typed_params.transform_values { |t| t.pieces.map { |p| p.is_a?(Array) ? nilable.source.byteslice(*p) : p }.join })
          .to eq("widget" => "T.nilable(T.any(::Widget, String))", "list" => "T.nilable(T::Array[::Widget])")
        expect([card.problems, nilable.problems]).to eq([[], []])
        expect(card.source).not_to include("locals_sig")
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
