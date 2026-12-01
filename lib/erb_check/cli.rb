# frozen_string_literal: true

require "open3"
require_relative "../erb_check"

module ErbCheck
  # erb_check snapshot   boot the app and record its controllers, helpers and components
  # erb_check compile    generate the Ruby Sorbet checks
  # erb_check check      compile, run Sorbet, report template errors not in the baseline (exit 1 if any);
#                      --all prints the baselined ones too
  # erb_check baseline   compile, run Sorbet, write every template error to the baseline
  # erb_check report     what was checked: contexts, locals, callers erb_check couldn't follow
  # erb_check lsp        language server for editors: Sorbet's, with templates mapped in and out
  class CLI
    USAGE = <<~TEXT
      Usage: erb_check <snapshot|compile|check|baseline|report|lsp> [--app PATH] [--all]
        --all   with check, print baselined template errors too
    TEXT

    def initialize(argv, out: $stdout)
      @argv = argv.dup
      @out = out
      app = @argv.index("--app") ? @argv.slice!(@argv.index("--app"), 2).last : Dir.pwd
      @config = Config.load(File.expand_path(app))
    end

    def run
      case @argv.first
      when "snapshot" then snapshot
      when "compile" then compile && 0
      when "check" then check
      when "baseline" then write_baseline
      when "report" then report
      when "lsp" then LSP.new(@config).run
      else
        @out.puts USAGE
        @argv.empty? ? 0 : 2
      end
    end

    private

    def snapshot
      Dir.chdir(@config.app_root) do
        require File.join(@config.app_root, "config/environment")
        require_relative "rails_snapshot"
        data = RailsSnapshot.capture(@config.app_root)
        FileUtils.mkdir_p(@config.output_path)
        File.write(@config.output_path("snapshot.json"), JSON.generate(data))
        @out.puts "Snapshot: #{data['controllers'].size} controllers and mailers, #{data['components'].size} components, " \
                  "Herb compiles #{data['herb_formats'].join(', ')}"
      end
      0
    end

    def compile
      unless File.exist?(@config.output_path("snapshot.json"))
        @out.puts "No snapshot at #{@config.output}/snapshot.json; run `erb_check snapshot` first."
        return false
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @compiler = Compiler.new(@config).compile
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      @out.puts "Compiled #{@compiler.units.map(&:template).uniq.size} templates into #{@compiler.units.size} programs " \
                "in #{@compiler.registry.contexts.size} view contexts (#{elapsed.round(1)}s)"
      @compiler
    end

    def diagnostics
      return unless compile

      output, status = Dir.chdir(@config.app_root) { Open3.capture2e(*@config.sorbet) }
      parsed = Diagnostics.new(@config).parse(output).diagnostics
      # Sorbet exits 1 when it reports errors. Failing with none it could parse means it didn't finish: fail
      # rather than read the silence as a clean app.
      if parsed.empty? && !status.success?
        @out.puts output, "Sorbet failed (#{status}) without reporting an error erb_check could read."
        return
      end
      findings = @compiler.findings.map do |f|
        Diagnostics::Diagnostic.new(path: f.path, line: f.line, column: nil, code: f.code, message: f.message,
                                    detail: "", contexts: [])
      end
      parsed + findings
    end

    def check
      all = diagnostics or return 1
      templates, ruby = all.partition(&:template?)
      fresh, stale = Baseline.new(@config.path(@config.baseline)).compare(templates, method(:line_text))
      shown = @argv.include?("--all") ? templates : fresh
      (ruby + shown).each { |d| @out.puts d, "" }
      @out.puts "#{templates.size} template errors, #{templates.size - fresh.size} in the baseline, #{fresh.size} new; " \
                "#{ruby.size} errors in Ruby files"
      @out.puts "#{stale.size} baseline entries no longer occur; run `erb_check baseline` to prune them." if stale.any?
      ruby.empty? && fresh.empty? ? 0 : 1
    end

    def write_baseline
      all = diagnostics or return 1
      templates = all.select(&:template?)
      failures = templates.count { |d| d.code == Diagnostics::COMPILER_FAILURE }
      count = Baseline.new(@config.path(@config.baseline)).write(templates, method(:line_text))
      @out.puts "Wrote #{count} template errors to #{@config.baseline}."
      @out.puts "#{failures} compiler failures can't be baselined; fix or report them." if failures.positive?
      0
    end

    def report
      compiler = compile or return 1
      units = compiler.units.group_by(&:template)
      strict = units.count { |_, u| u.first.locals.nil? && u.first.context }
      legacy = units.count { |_, u| u.any? { |x| x.locals&.any? } }
      uncalled = units.count { |path, list| !u_component?(list) && compiler.graph.fallback?(path) }
      @out.puts "Templates: #{units.size} checked, #{compiler.skipped.size} skipped"
      compiler.skipped.each { |path, reason| @out.puts "  skipped #{path}: #{reason.empty? ? '(no reason given)' : reason}" }
      @out.puts "View contexts: #{compiler.registry.contexts.size} (from #{compiler.registry.controllers.size} controllers and mailers)"
      @out.puts "Programs: #{compiler.units.size}; per template max #{units.values.map(&:size).max}"
      @out.puts "Locals: #{strict} templates declare strict locals; #{legacy} take locals from their callers"
      reads = compiler.ivar_coverage.values.sum { |v| v["reads"] }
      typed = compiler.ivar_coverage.values.sum { |v| v["typed_reads"] }
      @out.puts "Controller ivar reads: #{typed}/#{reads} typed (#{reads.zero? ? 0 : (100.0 * typed / reads).round(1)}%), counted per program"
      @out.puts "No caller found, checked as their directory's controller: #{uncalled}"
      @out.puts "Render calls erb_check couldn't follow: #{compiler.graph.unresolved.size}"
      compiler.graph.unresolved.group_by(&:reason).transform_values(&:size).sort_by { |_, n| -n }.first(10).each do |reason, n|
        @out.puts "  #{n} #{reason}"
      end
      0
    end

    def u_component?(units)
      units.all? { |u| u.context.nil? }
    end

    def line_text(diagnostic)
      @lines ||= {}
      lines = (@lines[diagnostic.path] ||= File.exist?(@config.path(diagnostic.path)) ? File.readlines(@config.path(diagnostic.path)) : [])
      lines[diagnostic.line - 1]
    end
  end
end
