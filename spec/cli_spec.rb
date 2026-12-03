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

  describe "a missing or stale snapshot" do
    controller = "app/controllers/widgets_controller.rb"
    concern = "app/models/concerns/loads_widget.rb"
    # Stands in for `erb_check snapshot`: counts its runs and installs next_snapshot.json, failing when there is none.
    stand_in_snapshot = [RbConfig.ruby, "-e", "File.write('runs.log', 'run', mode: 'a'); " \
                                              "File.write('sorbet/erb_check/snapshot.json', File.read('next_snapshot.json'))"]

    # The snapshot `erb_check snapshot` would take of the app as it is now; `helpers` become WidgetsController's.
    def next_snapshot(root, helpers: [])
      data = snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show], helper_methods: helpers }])
      file = "app/models/concerns/loads_widget.rb"
      data["controllers"][0]["ivar_flow"] = { "methods" => {}, "callbacks" => [],
                                              "sources" => { file => Digest::SHA256.file(File.join(root, file)).hexdigest } }
      File.write(File.join(root, "next_snapshot.json"), JSON.generate(data.merge("sources" => ErbCheck::Config.load(root).snapshot_sources)))
    end

    def run_in(root, command, args)
      out = StringIO.new
      status = described_class.new([*args, "--app", root], out:, snapshot_command: command).run
      [status, out.string, File.exist?(File.join(root, "runs.log")) ? File.read(File.join(root, "runs.log")).scan("run").size : 0]
    end

    it "takes one when there is none, retakes it when a file it read changed, and leaves a current one alone" do
      run_cli([], sorbet: stand_in(exit: 1), files: { concern => "module LoadsWidget; end\n" }) do |root|
        FileUtils.rm(File.join(root, "sorbet/erb_check/snapshot.json"))
        next_snapshot(root)
        status, output, runs = run_in(root, stand_in_snapshot, ["check"])
        expect([status, runs]).to eq([0, 1]), output
        expect(output).to include("Taking a snapshot of the app: there is no sorbet/erb_check/snapshot.json.\n")

        # Current: no Rails boot, nothing said about it.
        %w[check compile report baseline].each do |command|
          status, output, runs = run_in(root, stand_in_snapshot, [command])
          expect([status, runs]).to eq([0, 1]), output
          expect(output).not_to include("snapshot")
        end

        # A controller changed: the new snapshot's helper reaches the view context.
        File.write(File.join(root, controller), File.read(File.join(root, controller)).sub("def show; end", "def show; end\n  def x; end"))
        next_snapshot(root, helpers: [%w[greeting String]])
        status, output, runs = run_in(root, stand_in_snapshot, ["compile"])
        expect([status, runs]).to eq([0, 2]), output
        expect(output).to include("Taking a snapshot of the app: #{controller} changed since it was taken.\n")
        expect(File.read(File.join(root, "sorbet/erb_check/contexts.rbi"))).to include("greeting")

        # A file a controller's ivar flow came from changed, outside the files the snapshot itself reads.
        File.write(File.join(root, concern), "module LoadsWidget; def self.x; end; end\n")
        expect(ErbCheck::Config.load(root).snapshot_sources.keys).not_to include(concern)
        next_snapshot(root)
        status, output, runs = run_in(root, stand_in_snapshot, ["report"])
        expect([status, runs]).to eq([0, 3]), output
        expect(output).to include("Taking a snapshot of the app: #{concern} changed since it was taken.\n")

        # Another erb_check took it, so it may lack what this one reads.
        path = File.join(root, "sorbet/erb_check/snapshot.json")
        File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("erb_check" => "0.0.1")))
        next_snapshot(root)
        status, output, runs = run_in(root, stand_in_snapshot, ["check"])
        expect([status, runs]).to eq([0, 4]), output
        expect(output).to include("Taking a snapshot of the app: erb_check 0.0.1 took it.\n")
      end
    end

    it "fails with the snapshot's output when it can't take one" do
      run_cli([], sorbet: stand_in(exit: 1)) do |root|
        FileUtils.rm(File.join(root, "sorbet/erb_check/snapshot.json"))
        status, output, runs = run_in(root, stand_in_snapshot, ["check"])
        expect([status, runs]).to eq([1, 1])
        expect(output).to include("`erb_check snapshot` failed: ", "next_snapshot.json")
        expect(output).not_to include("template errors")
      end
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
