# frozen_string_literal: true

require "spec_helper"
require "timeout"

# The editor proxy end to end, with real Sorbet behind it: diagnostics, hovers and definitions arrive at the
# template's own positions in UTF-16 columns, and unsaved edits are checked as typed.
RSpec.describe ErbCheck::LSP do
  STUBS_RBI = <<~RBI
    # typed: true
    module ActionView; class Base; def render(*args, **kwargs, &blk); end; end; end
    module ActionController; class Base; def render(*args, **kwargs, &blk); end; end; end
    class Widget
      sig { returns(Integer) }
      def count; end
    end
  RBI

  # Three UTF-16 units before `<%=`: the emoji is two units and four bytes, so a column the proxy fails to convert
  # lands two places off.
  BROKEN = "<p>😀 <%= featured_widget.cuont %></p>\n<p><%= featured_widget.count %></p>\n"

  # A fake editor on the other end of the proxy's stdio.
  class Editor
    attr_reader :root

    def initialize(root, config, log: StringIO.new)
      @root = root
      client_in, @to_proxy = IO.pipe
      @from_proxy, client_out = IO.pipe
      @proxy = Thread.new { ErbCheck::LSP.new(config, input: client_in, output: client_out, log:).run }
      @transport = ErbCheck::LSP::Transport.new(@from_proxy, @to_proxy)
      @inbox = Queue.new
      Thread.new { while (m = @transport.read) do @inbox << m end }
      @seen = []
      @id = 0
    end

    def uri(path) = "file://#{File.join(root, path)}"

    def notify(method, params) = @transport.write("method" => method, "params" => params)

    def request(method, params)
      id = (@id += 1)
      @transport.write("id" => id, "method" => method, "params" => params)
      wait_for { |m| m["id"] == id && !m.key?("method") }["result"]
    end

    # The first message (including ones already seen and not consumed) that satisfies the block.
    def wait_for(timeout: 30)
      Timeout.timeout(timeout) do
        loop do
          if (index = @seen.index { |m| yield m })
            return @seen.delete_at(index)
          end

          @seen << @inbox.pop
        end
      end
    end

    def diagnostics_for(path, &)
      wait_for { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri(path) && yield(m.dig("params", "diagnostics")) }
        .dig("params", "diagnostics")
    end

    def finish
      request("shutdown", nil)
      notify("exit", nil)
      Timeout.timeout(30) { @proxy.value }
    end
  end

  def at(line, character) = { "line" => line, "character" => character }

  it "withdraws controller ivar types when Ruby changes in the editor" do
    controller = "app/controllers/widgets_controller.rb"
    template = "app/views/widgets/show.html.erb"
    source = "# typed: true\nclass WidgetsController < ActionController::Base\n  def show; @widget = Widget.new; end\nend\n"
    with_app("stubs.rbi" => STUBS_RBI, controller => source, template => "<%= @widget.cuont %>") do |root|
      config = ErbCheck::Config.new(root, { "roots" => %w[app/views], "route_helper_modules" => [],
                                           "sorbet" => [sorbet_binary, "--no-config", "--silence-dev-message", "--dir", "."] })
      data = snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show] }])
      data["controllers"].first["ivar_flow"] = {
        "methods" => { "show" => [controller, 3] }, "callbacks" => [],
        "sources" => { controller => Digest::SHA256.hexdigest(source) },
      }
      FileUtils.mkdir_p(config.output_path)
      File.write(config.output_path("snapshot.json"), JSON.generate(data))
      editor = Editor.new(root, config)
      editor.request("initialize", "processId" => nil, "rootUri" => "file://#{root}", "capabilities" => {})
      editor.notify("initialized", {})
      expect(editor.diagnostics_for(template, &:any?).first["message"]).to include("does not exist on `Widget`")
      editor.notify("textDocument/didOpen", "textDocument" => { "uri" => editor.uri(controller), "languageId" => "ruby",
                                                                "version" => 1, "text" => source })
      editor.notify("textDocument/didChange", "textDocument" => { "uri" => editor.uri(controller), "version" => 2 },
                                              "contentChanges" => [{ "text" => source.sub("Widget.new", "Object.new") }])
      expect(editor.diagnostics_for(template, &:empty?)).to eq([])
      expect(editor.finish).to eq(0)
    end
  end

  it "reads the generated programs from their directory when sorbet/config ignores it" do
    files = {
      "stubs.rbi" => STUBS_RBI,
      "sorbet/config" => "--dir\n.\n# comment\n--ignore=sorbet/erb_check/\n--ignore\n/sorbet/erb_check\n",
      "app/controllers/widgets_controller.rb" => "# typed: true\nclass WidgetsController < ActionController::Base\n  def show; end\nend\n",
      "app/views/widgets/show.html.erb" => BROKEN,
    }
    with_app(files) do |root|
      config = ErbCheck::Config.new(root, { "roots" => %w[app/views], "route_helper_modules" => [],
                                            "sorbet" => [sorbet_binary, "--silence-dev-message"] })
      expect(config.sorbet_config_seeing_output).to eq([["--no-config", "--dir", "."], ["sorbet/erb_check/", "/sorbet/erb_check"]])
      FileUtils.mkdir_p(config.output_path)
      File.write(config.output_path("snapshot.json"), JSON.generate(
        snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show],
                                 helper_methods: [%w[featured_widget Widget]] }]),
      ))
      editor = Editor.new(root, config)
      editor.request("initialize", "processId" => nil, "rootUri" => "file://#{root}", "capabilities" => {})
      editor.notify("initialized", {})

      diagnostics = editor.diagnostics_for("app/views/widgets/show.html.erb", &:any?)
      expect(diagnostics.map { |d| d["message"] }).to eq(["Method `cuont` does not exist on `Widget`"])
      hover = editor.request("textDocument/hover", "textDocument" => { "uri" => editor.uri("app/views/widgets/show.html.erb") },
                                                   "position" => at(1, 24))
      expect(hover.dig("contents", "value")).to include("Integer")
      expect(editor.finish).to eq(0)
    end
  end

  it "drops only the --ignore patterns that hide the generated programs, however sorbet/config writes them" do
    config = "--dir\n.\n--ignore=tmp/,sorbet/erb_check/\n--ignore=erb_check\n--ignore\n/sorbet/,vendor/\n--ignore=check\n" \
             "--ignore=/generated/\n--parser=prism\n"
    with_app("sorbet/config" => config) do |root|
      seen = ErbCheck::Config.new(root, {}).sorbet_config_seeing_output
      expect(seen).to eq([["--no-config", "--dir", ".", "--ignore=tmp/", "--ignore=vendor/", "--ignore=check",
                           "--ignore=/generated/", "--parser=prism"], %w[sorbet/erb_check/ erb_check /sorbet/]])
    end
  end

  it "leaves a component's .rb file to Sorbet, without its inline template's errors" do
    component = "app/components/card_component.rb"
    source = <<~RUBY
      # typed: true
      class CardComponent
        def self.erb_template(source); end
        erb_template <<~ERB
          <%= 1.nope %>
        ERB
        def title = 1
      end
    RUBY
    with_app("stubs.rbi" => STUBS_RBI, component => source) do |root|
      config = ErbCheck::Config.new(root, { "roots" => %w[app/components], "route_helper_modules" => [],
                                            "sorbet" => [sorbet_binary, "--no-config", "--silence-dev-message", "--dir", "."] })
      FileUtils.mkdir_p(config.output_path)
      File.write(config.output_path("snapshot.json"), JSON.generate(
        snapshot(controllers: [], components: [{ "name" => "CardComponent", "file" => component, "templates" => [], "slot_methods" => [] }]),
      ))
      editor = Editor.new(root, config)
      editor.request("initialize", "processId" => nil, "rootUri" => "file://#{root}", "capabilities" => {})
      editor.notify("initialized", {})
      editor.notify("textDocument/didOpen", "textDocument" => { "uri" => editor.uri(component), "languageId" => "ruby",
                                                                "version" => 1, "text" => source.sub("title = 1", "title = 1.ruby_nope") })

      # Sorbet's error in the unsaved Ruby, and none from the template, which would point into generated code.
      expect(editor.diagnostics_for(component, &:any?).map { |d| d["message"] }).to match([start_with("Method `ruby_nope` does not exist")])
      expect(Dir.glob("sorbet/erb_check/generated/**/*.rb", base: root)).to be_empty
      editor.finish # Sorbet exits non-zero with an error outstanding in Ruby.
    end
  end

  it "checks a template as the editor types, at the template's positions" do
    files = {
      "stubs.rbi" => STUBS_RBI,
      "app/controllers/widgets_controller.rb" => "# typed: true\nclass WidgetsController < ActionController::Base\n  def show; end\nend\n",
      "app/views/widgets/show.html.erb" => BROKEN,
    }
    with_app(files) do |root|
      config = ErbCheck::Config.new(root, { "roots" => %w[app/views], "route_helper_modules" => [],
                                            "sorbet" => [sorbet_binary, "--no-config", "--silence-dev-message", "--dir", "."] })
      FileUtils.mkdir_p(config.output_path)
      File.write(config.output_path("snapshot.json"), JSON.generate(
                                                        snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show],
                                                                                 helper_methods: [%w[featured_widget Widget]] }]),
                                                      ))
      editor = Editor.new(root, config)
      template = "app/views/widgets/show.html.erb"
      editor.request("initialize", "processId" => nil, "rootUri" => "file://#{root}", "capabilities" => {})
      editor.notify("initialized", {})

      # The file on disk: `cuont` starts at UTF-16 column 26 (byte 28) of the template's first line.
      on_disk = editor.diagnostics_for(template, &:any?)
      expect(on_disk.map { |d| [d["range"], d["message"]] }).to eq(
        [[{ "start" => at(0, 26), "end" => at(0, 31) }, "Method `cuont` does not exist on `Widget`"]],
      )

      # Fixed in the editor, unsaved: the error goes. Then a new one typed on line 2 arrives where it was typed.
      editor.notify("textDocument/didOpen", "textDocument" => { "uri" => editor.uri(template), "languageId" => "erb", "version" => 1,
                                                                "text" => BROKEN.sub("cuont", "count") })
      expect(editor.diagnostics_for(template, &:empty?)).to eq([])
      editor.notify("textDocument/didChange", "textDocument" => { "uri" => editor.uri(template), "version" => 2 },
                                              "contentChanges" => [{ "text" => "<p>😀 <%= featured_widget.count %></p>\n<p>😀<%= featured_widget.count.nope %></p>\n" }])
      typed = editor.diagnostics_for(template, &:any?)
      expect(typed.map { |d| d["range"] }).to eq([{ "start" => at(1, 31), "end" => at(1, 35) }])
      expect(typed.first["message"]).to start_with("Method `nope` does not exist on `Integer`")

      # Hover on `count` (line 0, inside the Ruby): Sorbet's answer with the range moved back to the template.
      hover = editor.request("textDocument/hover", "textDocument" => { "uri" => editor.uri(template) }, "position" => at(0, 28))
      expect(hover.dig("contents", "value")).to include("Integer")
      expect(hover["range"]).to be_nil.or(eq("start" => at(0, 26), "end" => at(0, 31)))
      # In the template's HTML there is no Ruby to ask about.
      expect(editor.request("textDocument/hover", "textDocument" => { "uri" => editor.uri(template) }, "position" => at(0, 1))).to be_nil

      # Definition of the helper lands in the view context's RBI, a real file, untouched.
      definition = editor.request("textDocument/definition", "textDocument" => { "uri" => editor.uri(template) }, "position" => at(0, 12))
      expect(Array(definition).map { |l| l["uri"] }).to all(end_with("sorbet/erb_check/contexts.rbi"))
      expect(Array(definition)).not_to be_empty

      expect(editor.finish).to eq(0)
    end
  end
end
