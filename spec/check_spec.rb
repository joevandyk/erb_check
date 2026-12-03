# frozen_string_literal: true

require "spec_helper"

# End to end on a small app with real Sorbet: planted mistakes are reported at the template's own line and
# column, the same code written correctly is not, and each template is checked in the contexts that reach it.
RSpec.describe "erb_check check" do
  STUBS = <<~RBI
    # typed: true
    module ActionView; class Base; def render(*args, **kwargs, &blk); end; end; end
    module ActionController; class Base; def render(*args, **kwargs, &blk); end; end; end
    class Widget
      sig { returns(T.nilable(String)) }
      def name; end
      sig { returns(Integer) }
      def count; end
    end
    module WidgetsHelper
      sig { params(widget: Widget).returns(String) }
      def widget_title(widget); end
    end
  RBI

  CONTROLLERS = {
    "app/controllers/widgets_controller.rb" => <<~RUBY,
      # typed: true
      class WidgetsController < ActionController::Base
        def show; end
        def legacy
          render partial: "widgets/legacy", locals: { widget: Widget.new, note: "x" }
        end
      end
    RUBY
    "app/controllers/gadgets_controller.rb" => <<~RUBY,
      # typed: true
      class GadgetsController < ActionController::Base
        def show; end
      end
    RUBY
  }.freeze

  def app_snapshot
    snapshot(
      controllers: [
        { name: "WidgetsController", path: "widgets", actions: %w[show legacy], helper_modules: ["WidgetsHelper"],
          helper_methods: [["featured_widget", "Widget"], ["admin?", "T::Boolean"]] },
        { name: "GadgetsController", path: "gadgets", actions: %w[show], helper_modules: ["WidgetsHelper"],
          helper_methods: [["featured_widget", "Widget"]] },
      ],
      components: [{ "name" => "CardComponent", "file" => "app/components/card_component.rb",
                     "templates" => ["app/components/card_component.html.erb"],
                     "slot_methods" => [{ "name" => "header", "parameters" => [] }, { "name" => "header?", "parameters" => [] },
                                        { "name" => "with_header", "parameters" => [%w[rest args], %w[block block]] }] }],
    )
  end

  def files
    CONTROLLERS.merge(
      "stubs.rbi" => STUBS,
      "app/components/card_component.rb" => "# typed: true\nclass CardComponent\n  TITLE = \"Cards\"\nend\n",
      "app/components/card_component.html.erb" => <<~ERB,
        <div>
          <%= TITLE %><% if header? %><%= header %><% end %>
          <%= footer? %>
        </div>
      ERB
      "app/views/widgets/show.html.erb" => <<~ERB,
        <h1><%= featured_widget.name&.upcase %></h1>
        <%= featured_widget.name.upcase %>
        <%= widget_title %>
        <%= widget_title(featured_widget) %>
        <%= render "shared/badge", widget: featured_widget %>
        <%= render "widgets/card", widget: featured_widget %>
        <%= render "widgets/card", compact: true %>
      ERB
      "app/views/gadgets/show.html.erb" => <<~ERB,
        <%= render "shared/badge", widget: featured_widget %>
      ERB
      "app/views/shared/_badge.html.erb" => <<~ERB,
        <%# locals: (widget:) -%>
        <span><%= widget.count + 1 %></span>
        <%= admin? %>
      ERB
      "app/views/widgets/_card.html.erb" => <<~ERB,
        <%# locals: (
          #: Widget
          widget:,
          #: bool
          compact: false
        ) -%>
        <p class="<%= compact ? 'small' : 'big' %>"><%= widget.count.succ %></p>
        <%= widget.misspelled %>
      ERB
      "app/views/widgets/_legacy.html.erb" => <<~ERB,
        <%= note %> <%= widget.count %>
        <%= missing_local %>
      ERB
    )
  end

  # "path:line:column" of the n-th occurrence of `token` on that template line, 1-based column.
  def at(files, path, line, token, occurrence: 0)
    text = files.fetch(path).lines[line - 1]
    column = -1
    (occurrence + 1).times { column = text.index(token, column + 1) }
    "#{path}:#{line}:#{column + 1}"
  end

  it "reports planted mistakes at their template line and column, in the contexts that reach them" do
    app = files
    with_app(app) do |root|
      diagnostics, findings, compiler, output = check(root, app_snapshot)
      lines = diagnostics.map { |d| "#{d.path}:#{d.line}:#{d.column&.+(1)} #{d.message}" }
      puts lines if ENV["SHOW"]

      expect(lines).to include(
        "#{at(app, 'app/views/widgets/show.html.erb', 2, 'upcase')} Method `upcase` does not exist on `NilClass` component of `T.nilable(String)`",
        "#{at(app, 'app/views/widgets/show.html.erb', 3, 'widget_title')} Not enough arguments provided for method `WidgetsHelper#widget_title`. Expected: `1`, got: `0`",
        "#{at(app, 'app/views/widgets/_card.html.erb', 8, 'misspelled')} Method `misspelled` does not exist on `Widget`",
        "#{at(app, 'app/views/widgets/_legacy.html.erb', 2, 'missing_local')} Method `missing_local` does not exist on `the template`",
        "#{at(app, 'app/components/card_component.html.erb', 3, 'footer?')} Method `footer?` does not exist on `CardComponent`",
        "#{at(app, 'app/views/shared/_badge.html.erb', 3, 'admin?')} Method `admin?` does not exist on `the template`",
      )
      # admin? is a helper only WidgetsController has, so the shared badge fails in GadgetsController's context.
      badge = diagnostics.find { |d| d.path == "app/views/shared/_badge.html.erb" }
      expect(badge.contexts).to eq(["GadgetsController"])
      expect(badge.to_s.lines[1]).to eq("  (checked as GadgetsController; no error as WidgetsController)\n")
      # A template only one controller renders names no context.
      expect(diagnostics.find { |d| d.path == "app/views/widgets/_card.html.erb" }.to_s).not_to include("checked as")
      expect(compiler.units.count { |u| u.template == "app/views/shared/_badge.html.erb" }).to eq(2)
      expect(findings).to eq(["app/views/widgets/show.html.erb:7: Renders app/views/widgets/_card.html.erb without required locals widget [ERB1001]"])
      # The correct twin of each mistake passes: nil-safe call, helper with its argument, typed locals, a
      # component's constant and slot, and the legacy partial's locals from its caller.
      expect(lines.join("\n")).not_to match(%r{show\.html\.erb:[14]:|_card\.html\.erb:7:|_badge\.html\.erb:2:|card_component\.html\.erb:2:|_legacy\.html\.erb:1:})
      expect(diagnostics.size).to eq(6), output
    end
  end

  it "checks the values a template passes against the partial's types, where it passes them" do
    app = files.merge("app/views/gadgets/show.html.erb" => <<~ERB)
      <%= render "widgets/card", widget: featured_widget.count, compact: "yes" %>
      <%= render "widgets/card", widget: featured_widget, compact: true %>
      <%= render "shared/badge", widget: 1 %>
      <% [featured_widget].each do |w| %><%= render "widgets/card", widget: w %><% end %>
      <%= render partial: "widgets/card", collection: [1], as: :widget %>
      <%= render partial: "widgets/card", collection: [featured_widget], as: :widget, locals: { compact: 1 } %>
      <%= render partial: "widgets/card", object: featured_widget.count, as: :widget %>
    ERB
    with_app(app) do |root|
      diagnostics, _, _, output = check(root, app_snapshot)
      gadgets = diagnostics.select { |d| d.path == "app/views/gadgets/show.html.erb" }
      puts gadgets if ENV["SHOW"]

      expect(gadgets.map { |d| "#{d.path}:#{d.line}:#{d.column + 1}" }).to contain_exactly(
        at(app, "app/views/gadgets/show.html.erb", 1, "featured_widget"), at(app, "app/views/gadgets/show.html.erb", 1, '"yes"'),
        # A collection's items are checked against the local they become.
        at(app, "app/views/gadgets/show.html.erb", 5, "[1]"),
        # A good collection passes; the locals given beside it, and an object, are checked too.
        at(app, "app/views/gadgets/show.html.erb", 6, "1 }"), at(app, "app/views/gadgets/show.html.erb", 7, "featured_widget"),
      ), output
      expect(gadgets.map(&:message)).to all(match(/Expected `(Widget|T::Boolean|T::Enumerable\[Widget\])` but found `(Integer|Integer\(1\)|String\("yes"\)|\[Integer\(1\)\])` for argument `(widget|compact)`/))
      # The partial's own checks still run, once.
      expect(diagnostics.count { |d| d.path == "app/views/widgets/_card.html.erb" }).to eq(1)
    end
  end

  it "gives a partial without strict locals the local an object or collection render passes it" do
    app = files.merge(
      "app/views/widgets/show.html.erb" => "<%= render featured_widget %>\n<%= render [featured_widget] %>\n",
      "app/views/widgets/_widget.html.erb" => "<%= widget.count %> <%= widget_counter %> <%= widget_iteration %>\n<%= widgte %>\n",
      "app/views/widgets/_line.html.erb" => "<%= item.count %>\n",
      "app/views/gadgets/show.html.erb" => "<%= render 'shared/badge', widget: featured_widget %>\n" \
                                           "<%= render partial: 'widgets/line', collection: [featured_widget], as: :item %>\n",
    )
    with_app(app) do |root|
      diagnostics, _, _, output = check(root, app_snapshot)
      widget = diagnostics.select { |d| d.path.start_with?("app/views/widgets/_widget", "app/views/widgets/_line") }

      # The misspelled local is the control: the partial is checked, and only it fails.
      expect(widget.map { |d| "#{d.path}:#{d.line} #{d.message}" }).to eq(
        ["app/views/widgets/_widget.html.erb:2 Method `widgte` does not exist on `the template`"],
      ), output
    end
  end

  it "gives a partial only the locals its literal callers pass, when every caller is literal" do
    app = files.merge(
      "app/views/widgets/show.html.erb" => "<%= render 'widgets/title' %>\n<%= render 'widgets/badge', label: 1 %>\n",
      "app/views/widgets/_title.html.erb" => "<%= title.upcase %>\n",
      "app/views/widgets/_badge.html.erb" => "<%= label %> <%= badge %>\n",
    )
    with_app(app) do |root|
      diagnostics, _, _, output = check(root, app_snapshot)
      shown = diagnostics.select { |d| d.path.match?(%r{widgets/_(title|badge)}) }.map { |d| "#{d.path}:#{d.line} #{d.message}" }

      expect(shown).to contain_exactly("app/views/widgets/_title.html.erb:1 Method `title` does not exist on `the template`",
                                       "app/views/widgets/_badge.html.erb:1 Method `badge` does not exist on `the template`"), output
    end
  end

  it "prints template errors without Sorbet's autocorrect offers, and erb_check's own codes in brackets" do
    app = files.merge("app/views/widgets/show.html.erb" => "<%= featured_widget.cuont %>\n<%= featured_widget.name.upcase %>\n")
    with_app(app) do |root|
      diagnostics, _, _, output = check(root, app_snapshot)
      shown = diagnostics.select { |d| d.path == "app/views/widgets/show.html.erb" }.map(&:to_s)

      # The controls: Sorbet did offer autocorrects for both errors.
      expect(output).to include("Use `-a` to autocorrect", "Replace with")
      expect(shown.size).to eq(2)
      expect(shown.first).to include("Method `cuont` does not exist on `Widget`", "Did you mean `count`?", "https://srb.help/7003")
      expect(shown.join("\n")).not_to include("-a", "Replace with", "Autocorrect")
    end
    finding = ErbCheck::Diagnostics::Diagnostic.new(path: "a.html.erb", line: 1, column: nil, code: "ERB1001", message: "m",
                                                     detail: "", contexts: [], template: true)
    expect(finding.to_s).to eq("a.html.erb:1: m [ERB1001]")
  end

  it "checks a .herb template, compiled with Herb, in an app whose ERB compiles with Erubi" do
    app = files.merge("app/views/widgets/_teaser.html.herb" => <<~ERB)
      <%# locals: (
        #: ::Widget
        widget:
      ) -%>
      <p><%= widget.nmae %></p>
      <p><%= widget.count %></p>
    ERB
    with_app(app) do |root|
      diagnostics, = check(root, app_snapshot.merge("herb_formats" => []))
      lines = diagnostics.map { |d| "#{d.path}:#{d.line}:#{d.column&.+(1)} #{d.message}" }
      expect(lines).to include(
        "#{at(app, 'app/views/widgets/_teaser.html.herb', 5, 'nmae')} Method `nmae` does not exist on `Widget`",
      )
      expect(lines.grep(/_teaser/).size).to eq(1)
      # Herb strips the tag's spaces from the code it emits; Erubi keeps them.
      program = File.read(Dir.glob(File.join(root, "sorbet/erb_check/generated/**/_teaser.html.herb.*.rb")).first)
      expect(program).to include("append=(widget.nmae)")
      expect(program).not_to include("( widget.nmae )")
    end
  end

  it "compiles a template that passes a partial locals it can't read" do
    app = files.merge("app/views/gadgets/show.html.erb" => "<%= render partial: 'widgets/card', locals: T.unsafe({}) %>\n<%= 1.nope %>\n")
    with_app(app) do |root|
      diagnostics, = check(root, app_snapshot)
      expect(diagnostics.select { |d| d.path == "app/views/gadgets/show.html.erb" }.map(&:line)).to eq([2])
    end
  end

  it "checks a template that types only some locals, in the locals' order" do
    app = files.merge("app/views/widgets/_tag.html.erb" => <<~ERB, "app/views/widgets/show.html.erb" => "<%= render 'widgets/tag', widget: 1 %>\n")
      <%# locals: (
        widget:,
        #: bool
        compact: false,
        size: nil
      ) -%>
      <%= widget.anything %><%= compact.nope %>
    ERB
    with_app(app) do |root|
      diagnostics, = check(root, app_snapshot)
      # widget stays untyped; compact gets its type.
      tag = diagnostics.select { |d| d.path.include?("_tag") }
      expect(tag.map { |d| "#{d.line}:#{d.column + 1}" }.uniq).to eq(["7:35"]), tag.join("\n")
      expect(tag.map(&:message)).to all(match(/Method `nope` does not exist on `(True|False)Class` component of `T::Boolean`/))
    end
  end

  it "reports a locals_sig line of any form at its line, and takes no types from it" do
    app = files.merge("app/views/widgets/_old.html.erb" => <<~ERB, "app/views/widgets/_older.html.erb" => <<~ERB)
      <%# locals: (widget:) -%>
      <%# locals_sig: sig { params(widget: ::Widget).void } %>
      <%= widget.nmae %>
    ERB
      <%# locals: (widget:) -%>
      <%# locals_sig: widget: ::Widget %>
    ERB
    with_app(app) do |root|
      diagnostics, findings, = check(root, app_snapshot)
      message = "erb_check no longer reads locals_sig; run `erb_check convert-locals --write` to move its types into `locals:` [ERB1003]"
      expect(findings).to include("app/views/widgets/_old.html.erb:2: #{message}", "app/views/widgets/_older.html.erb:2: #{message}")
      # widget is untyped, so its misspelled method isn't checked.
      expect(diagnostics.map(&:path)).not_to include("app/views/widgets/_old.html.erb")
    end
  end

  describe "a component's inline erb_template" do
    INLINE = {
      "stubs_view_component.rbi" => <<~RBI,
        # typed: true
        module ViewComponent; class Base; def self.erb_template(source); end; end; end
      RBI
      # The squiggly heredoc strips six spaces from each line, more from none, and keeps the extra indentation.
      "app/components/admin/notice_component.rb" => <<~RUBY,
        # typed: true
        module Admin
          class NoticeComponent < ViewComponent::Base
            extend T::Sig

            sig { returns(String) }
            def title = "Notice"

            erb_template <<~ERB
              <h1><%= title.upcase %></h1>
              <% if title %>
                <p><%= title.upcsae %></p>

              <% end %>
            ERB
          end
        end
      RUBY
      "app/components/plain_component.rb" => <<~RUBY,
        # typed: true
        class PlainComponent < ViewComponent::Base
          erb_template "<p><%= TITLE.size %></p> <p><%= TITLE.szie %></p>"
          TITLE = "Plain"
        end
      RUBY
      "app/components/interpolated_component.rb" => <<~'RUBY',
        # typed: true
        class InterpolatedComponent < ViewComponent::Base
          erb_template <<~ERB
            <p class="#{name}"><%= nmae %></p>
          ERB
        end
      RUBY
    }.freeze

    def inline_snapshot
      components = %w[Admin::NoticeComponent PlainComponent InterpolatedComponent].map do |name|
        file = "app/components/#{name.gsub('::', '/').gsub(/(?<=[a-z])(?=[A-Z])/, '_').downcase}.rb"
        { "name" => name, "file" => file, "templates" => [], "slot_methods" => [] }
      end
      app_snapshot.merge("components" => app_snapshot["components"] + components)
    end

    it "reports its errors at their line and column in the .rb file, and not their correct twins" do
      app = files.merge(INLINE)
      with_app(app) do |root|
        diagnostics, findings, compiler, output = check(root, inline_snapshot)
        inline = diagnostics.select { |d| d.path.end_with?("_component.rb") }
        lines = inline.map { |d| "#{d.path}:#{d.line}:#{d.column&.+(1)} #{d.message}" }
        puts lines if ENV["SHOW"]

        expect(lines).to contain_exactly(
          "#{at(app, 'app/components/admin/notice_component.rb', 12, 'upcsae')} Method `upcsae` does not exist on `String`",
          "#{at(app, 'app/components/plain_component.rb', 3, 'szie')} Method `szie` does not exist on `String`",
        ), output
        expect(inline).to all(be_template)
        expect(compiler.units.map(&:template)).to include("app/components/admin/notice_component.rb", "app/components/plain_component.rb")
        expect(findings).to include("app/components/interpolated_component.rb:3: erb_check couldn't compile this template: " \
                                    "its heredoc interpolates or has escapes, so erb_check can't map it back to the file [ERB0001]")
      end
    end
  end

  it "reports the same diagnostics in the same order whatever order Sorbet printed them" do
    # The badge's new line fails in both its contexts, so Sorbet reports it once per program.
    app = files.merge("app/views/shared/_badge.html.erb" => files["app/views/shared/_badge.html.erb"] + "<%= 1.nope %>\n")
    with_app(app) do |root|
      diagnostics, _, _, output = check(root, app_snapshot)
      both = diagnostics.find { |d| d.message.include?("nope") }
      expect(both.contexts).to eq(%w[GadgetsController WidgetsController])
      expect(both.to_s.lines[1]).to eq("  (checked as GadgetsController, WidgetsController)\n")
      summary, body = output.lines.partition { |l| l.start_with?("Errors: ") }
      blocks = body.slice_before { |l| (m = ErbCheck::Diagnostics::HEADER.match(l.chomp)) && m[:code] }.to_a
      expect(blocks.size).to be > 2, output

      [blocks.reverse, blocks.rotate(2)].each do |shuffled|
        reordered = ErbCheck::Diagnostics.new(ErbCheck::Config.new(root, {})).parse((shuffled.flatten + summary).join).diagnostics
        expect(reordered.map(&:to_s)).to eq(diagnostics.map(&:to_s))
      end
      expect(diagnostics.map { |d| [d.path, d.line] }).to eq(diagnostics.map { |d| [d.path, d.line] }.sort)
      # Sorbet leaves the blank line off only its last error; a merged error must not depend on which came last.
      expect(diagnostics.map(&:detail).grep(/\n\z/)).to eq([])
    end
  end

  it "reports code dead in one context only when every context that checks the template finds it dead" do
    app = CONTROLLERS.merge(
      "stubs.rbi" => STUBS,
      "app/views/widgets/show.html.erb" => "<%= render 'shared/panel' %>\n",
      "app/views/gadgets/show.html.erb" => "<%= render 'shared/panel' %>\n",
      "app/views/shared/_panel.html.erb" => <<~ERB,
        <% if maybe_widget %>yes<% else %><%= "none" %><% end %>
        <%= maybe_widget&.count %>
        <% if 1 %>a<% else %><%= "dead" %><% end %>
      ERB
    )
    # GadgetsController's helper may return nil; WidgetsController's never does.
    data = snapshot(controllers: [
      { name: "WidgetsController", path: "widgets", actions: %w[show], helper_methods: [%w[maybe_widget Widget]] },
      { name: "GadgetsController", path: "gadgets", actions: %w[show], helper_methods: [["maybe_widget", "T.nilable(Widget)"]] },
    ])
    with_app(app) do |root|
      diagnostics, _, _, output = check(root, data)

      # The control: Sorbet reports lines 1 and 2 as needless in WidgetsController's program, line 3 in both.
      expect(output.scan(/_panel\.html\.erb\.\h+\.rb:\d+: (?:This code is unreachable|.*can never be nil) /).size).to eq(4), output
      expect(diagnostics.map { |d| [d.line, d.code, d.contexts] }).to eq([[3, "7006", %w[GadgetsController WidgetsController]]]), output
    end
  end

  it "reports a clean app as clean" do
    clean = {
      "stubs.rbi" => STUBS, "app/controllers/widgets_controller.rb" => CONTROLLERS["app/controllers/widgets_controller.rb"],
      "app/views/widgets/show.html.erb" => "<%= featured_widget.count + 1 %>\n<%= render 'widgets/legacy', widget: featured_widget, note: 1 %>\n",
      "app/views/widgets/_legacy.html.erb" => "<%= note %> <%= widget.count %>\n"
    }
    with_app(clean) do |root|
      diagnostics, findings, _, output = check(root, app_snapshot)

      expect(diagnostics).to be_empty, output
      expect(findings).to be_empty
    end
  end

  it "treats an error in generated code as erb_check's failure, which the baseline won't hide" do
    with_app("app/views/widgets/show.html.erb" => "<%= x %>\n") do |root|
      config = ErbCheck::Config.new(root, {})
      generated = "sorbet/erb_check/generated/app/views/widgets/show.html.erb.abc.rb"
      FileUtils.mkdir_p(File.join(root, File.dirname(generated)))
      File.write(File.join(root, generated), "# typed: true\nclass ErbCheck::Generated::Tabc < ::ErbCheck::Contexts::C1\nend\n")
      File.write(File.join(root, "#{generated}.map.json"),
                 JSON.generate(template: "app/views/widgets/show.html.erb", generated:, segments: []))
      diagnostics = ErbCheck::Diagnostics.new(config).parse(<<~OUT).diagnostics
        #{generated}:2: Unable to resolve constant `C1` https://srb.help/5002
             2 |class ErbCheck::Generated::Tabc < ::ErbCheck::Contexts::C1
                                                                       ^^
        Errors: 1
      OUT

      expect(diagnostics.map { |d| [d.path, d.code] }).to eq([["app/views/widgets/show.html.erb", ErbCheck::Diagnostics::COMPILER_FAILURE]])
      baseline = ErbCheck::Baseline.new(File.join(root, "baseline.json"))
      expect(baseline.write(diagnostics, ->(_) { "" })).to eq(0)
      expect(baseline.compare(diagnostics, ->(_) { "" }).first.size).to eq(1)
    end
  end
end
