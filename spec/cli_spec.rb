# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "erb_check/cli"

RSpec.describe ErbCheck::CLI do
  STUB_RBI = <<~RBI
    # typed: true
    module ActionView; class Base; def render(*args, **kwargs, &blk); end; end; end
    module ActionController; class Base; def render(*args, **kwargs, &blk); end; end; end
  RBI

  # A stand-in for Sorbet: reports the canary's revealed type when erb_check named the canary in its arguments
  # file, as Sorbet does, then exits with `exit`.
  def stand_in(exit:, report_canary: true)
    script = <<~RUBY
      list = ARGV.find { |a| a.start_with?("@") }
      canary = list && File.readlines(list.delete_prefix("@"), chomp: true).grep(/erb_check-canary-/).first
      if canary && #{report_canary}
        puts "\#{canary}:3: Revealed type: `Symbol(:erb_check_canary_must_be_reported)` https://srb.help/7014"
        # Another error in the canary, as a stricter sorbet/config could raise; it's erb_check's file, not the app's.
        puts "\#{canary}:1: This function does not have a `sig` https://srb.help/7017"
        puts "Errors: 2"
      end
      exit #{exit}
    RUBY
    ["ruby", "-e", script, "--"]
  end

  def run_cli(args, sorbet:, files: {}, snapshot_data: nil, output: "sorbet/erb_check")
    app = {
      ".erbcheck.yml" => YAML.dump("roots" => %w[app/views], "route_helper_modules" => [], "sorbet" => sorbet,
                                   "output" => output),
      "sorbet/config" => "--dir\n.\n--ignore=sorbet/erb_check/\n",
      "stubs.rbi" => STUB_RBI,
      "app/controllers/widgets_controller.rb" => "# typed: true\nclass WidgetsController < ActionController::Base\n  def show; end\nend\n",
      "app/views/widgets/show.html.erb" => "<p><%= 1 + 1 %></p>\n",
    }.merge(files).compact
    with_app(app) do |root|
      FileUtils.mkdir_p(File.join(root, output))
      data = snapshot_data || snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show] }])
      File.write(File.join(root, output, "snapshot.json"), JSON.generate(data))
      out = StringIO.new
      status = described_class.new([*args, "--app", root], out:).run
      yield root if block_given?
      [status, out.string]
    end
  end

  it "fails when Sorbet exits unsuccessfully without an error it can read, and passes when Sorbet reports only the canary" do
    status, output = run_cli(["check"], sorbet: stand_in(exit: 2, report_canary: false))
    expect(status).to eq(1)
    expect(output).to include("Sorbet failed")

    status, output = run_cli(["check"], sorbet: stand_in(exit: 1))
    expect(status).to eq(0), output
    expect(output).to include("0 template errors")
    expect(output).not_to include("canary")
  end

  it "fails, naming the fix, when Sorbet doesn't report the canary" do
    status, output = run_cli(["check"], sorbet: stand_in(exit: 0, report_canary: false))
    expect(status).to eq(1)
    expect(output).to include("Sorbet didn't check the code erb_check generated")
    expect(output).to include("make sure it passes them on to `srb tc`", "doesn't suppress error 7014")
  end

  describe "with real Sorbet reading the app's sorbet/config" do
    let(:planted) { { "app/views/widgets/show.html.erb" => "<p><%= 1.nope %></p>\n" } }

    it "checks the generated templates when sorbet/config ignores their directory or leaves it out" do
      ["--dir\n.\n--ignore=sorbet/erb_check/\n", "--dir\n.\n--ignore\n/sorbet/erb_check\n", "--dir\napp\nstubs.rbi\n",
       "--dir\n.\n"].each do |config|
        status, output = run_cli(["check"], sorbet: [sorbet_binary, "--silence-dev-message"],
                                            files: planted.merge("sorbet/config" => config))
        expect(status).to eq(1), output
        expect(output).to include("app/views/widgets/show.html.erb:1:10: Method `nope` does not exist on `Integer`")
        expect(output).to include("1 template errors, 0 in the baseline, 1 new; 0 errors in Ruby files")
        expect(output).not_to include("canary")
      end
    end

    it "reads Sorbet's errors whatever sorbet/config sets, and leaves no canary or arguments file behind" do
      [
        "--dir\n.\n--error-url-base=https://example.com/e/\n",     # erb_check's URL base wins
        "--dir\n.\n--typed=strict\n",                              # the canary's own strict errors stay hidden
        "--dir\n.\n--suppress-error-code=5002\n",                  # an unrelated suppressed code
      ].each do |config|
        status, output = run_cli(["check"], sorbet: [sorbet_binary, "--silence-dev-message"],
                                            files: planted.merge("sorbet/config" => config)) do |root|
          expect(Dir.glob("sorbet/erb_check/**/*{canary,.args}*", base: root)).to eq([])
        end
        expect(status).to eq(1), output
        expect(output).to include("app/views/widgets/show.html.erb:1:10: Method `nope` does not exist on `Integer`")
        expect(output).not_to include("canary")
      end
    end

    it "prints Sorbet's errors and erb_check's own findings in one order, by file and line" do
      files = {
        "app/views/widgets/show.html.erb" => "<%= render 'widgets/card' %>\n<p><%= 1.nope %></p>\n",
        "app/views/widgets/_card.html.erb" => "<%# locals: (widget:) -%>\n<%= widget %>\n",
      }
      _, output = run_cli(["check"], sorbet: [sorbet_binary, "--silence-dev-message"], files:)
      # erb_check's finding on line 1 comes before Sorbet's error on line 2, though Sorbet's are read first.
      expect(output.lines.grep(/\Aapp\//).map { |l| l.split(": ").first }).to eq(
        ["app/views/widgets/show.html.erb:1", "app/views/widgets/show.html.erb:2:10"],
      ), output
      expect(output).to include("without required locals widget [ERB1001]")
    end

    it "fails, naming the cause, when sorbet/config suppresses the canary's error" do
      status, output = run_cli(["check"], sorbet: [sorbet_binary, "--silence-dev-message"],
                                          files: planted.merge("sorbet/config" => "--dir\n.\n--suppress-error-code=7014\n"))
      expect(status).to eq(1)
      expect(output).to include("Sorbet didn't check the code erb_check generated", "doesn't suppress error 7014")
    end

    it "takes the Sorbet command as a string, and an output directory with a trailing slash" do
      status, output = run_cli(["check"], sorbet: "#{sorbet_binary} --silence-dev-message", files: planted,
                                          output: "sorbet/ec/")
      expect(status).to eq(1), output
      expect(output).to include("app/views/widgets/show.html.erb:1:10: Method `nope` does not exist on `Integer`")
      expect(output).to include("1 template errors, 0 in the baseline, 1 new; 0 errors in Ruby files")
    end

    it "fails loudly when the Sorbet command drops erb_check's arguments, instead of passing a broken template" do
      dropping = ["ruby", "-e", "exec(#{sorbet_binary.inspect}, '--silence-dev-message')", "--"]
      status, output = run_cli(["check"], sorbet: dropping, files: planted)
      expect(status).to eq(1)
      expect(output).to include("Sorbet didn't check the code erb_check generated")
      expect(output).not_to include("0 template errors")
    end
  end

  it "names the fix when the app has no sorbet/config" do
    status, output = run_cli(["check"], sorbet: stand_in(exit: 1), files: { "sorbet/config" => nil })
    expect(status).to eq(1)
    expect(output).to include("No sorbet/config", "tapioca init")
  end

  it "warns once when controllers, helpers or components changed after the snapshot" do
    data = snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show] }])
    data["sources"] = { "app/controllers/widgets_controller.rb" => "old digest", "app/helpers/gone_helper.rb" => "x" }
    _, output = run_cli(["compile"], sorbet: stand_in(exit: 1), snapshot_data: data)
    expect(output.lines.grep(/snapshot/)).to eq(
      ["app/controllers/widgets_controller.rb and 1 more changed since the snapshot; run `erb_check snapshot` to refresh it.\n"],
    )

    run_cli(["compile"], sorbet: stand_in(exit: 1)) do |root|
      data["sources"] = ErbCheck::Config.load(root).snapshot_sources
      expect(data["sources"].keys).to eq(["app/controllers/widgets_controller.rb"])
      File.write(File.join(root, "sorbet/erb_check/snapshot.json"), JSON.generate(data))
      out = StringIO.new
      described_class.new(["compile", "--app", root], out:).run
      expect(out.string).not_to include("snapshot")
    end
  end

  it "lists each render call `report` couldn't follow" do
    files = { "app/views/widgets/show.html.erb" => "<%= render @widget %>\n<%= render partial: name %>\n",
              "app/views/widgets/_widget.html.erb" => "<%= widget %>\n" }
    _, output = run_cli(["report"], sorbet: stand_in(exit: 1), files:)
    # `_widget` gets its object locals from no caller, so it doesn't count as taking locals from one.
    expect(output).to include("Locals: 0 templates declare strict locals; 0 take locals from their callers")
    expect(output).to include("Render calls erb_check couldn't follow: 2\n" \
                              "  app/views/widgets/show.html.erb:1: render of an object or component\n" \
                              "  app/views/widgets/show.html.erb:2: non-literal render target\n")
  end

  it "prints help and its version, exiting 0" do
    [%w[--help], %w[report --help], %w[-h]].each do |args|
      status, output = run_cli(args, sorbet: stand_in(exit: 1))
      expect([status, output]).to eq([0, described_class::USAGE])
    end
    expect(run_cli(["--version"], sorbet: stand_in(exit: 1))).to eq([0, "erb_check #{ErbCheck::VERSION}\n"])
    expect(run_cli(["nonsense"], sorbet: stand_in(exit: 1)).first).to eq(2)
    # After a command, -v and -h are that command's arguments, not requests for the version or help.
    status, output = run_cli(%w[check -v], sorbet: stand_in(exit: 1))
    expect([status, output]).to match([0, include("0 template errors")])
  end
end
