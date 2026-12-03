# frozen_string_literal: true

require "open3"
require "tmpdir"
require_relative "../erb_check"

module ErbCheck
  # erb_check snapshot   boot the app and record its controllers, helpers and components
  # erb_check compile    generate the Ruby Sorbet checks
  # erb_check check      compile, run Sorbet, report template errors not in the baseline (exit 1 if any);
#                      --all prints the baselined ones too
  # erb_check baseline   compile, run Sorbet, write every template error to the baseline
  # erb_check report     what was checked: contexts, locals, callers erb_check couldn't follow
  # erb_check lsp        language server for editors: Sorbet's, with templates mapped in and out
  # erb_check suggest-types [--write] [paths]  types for each template's locals, from the types its callers pass
  # erb_check convert-locals [--write] [paths] moves each locals_sig's types into `#:` comments in `locals:`
  class CLI
    USAGE = <<~TEXT
      Usage: erb_check <snapshot|compile|check|baseline|report|lsp> [--app PATH] [--all]
             erb_check suggest-types [--write] [PATH|DIR|GLOB ...] [--app PATH]
             erb_check convert-locals [--write] [PATH|DIR|GLOB ...] [--app PATH]
        --all       with check, print baselined template errors too
        --top N     with report, list N untyped assignments (20)
        --write     with suggest-types, write the types into each template's locals declaration;
                    with convert-locals, rewrite the templates (otherwise it prints the diff)
        --version   print erb_check's version
    TEXT

    # A file erb_check adds beside the generated programs for each Sorbet run, with a revealed type Sorbet must
    # report. If it doesn't, Sorbet didn't check what erb_check generated, and a clean result would mean nothing.
    CANARY = "erb_check_canary_must_be_reported"
    CANARY_SOURCE = <<~RUBY
      # typed: true
      # Written by erb_check for one Sorbet run; Sorbet must report the revealed type below.
      T.reveal_type(:#{CANARY})
    RUBY

    def initialize(argv, out: $stdout, snapshot_command: SnapshotRunner::COMMAND)
      @argv = argv.dup
      @out = out
      app = @argv.index("--app") ? @argv.slice!(@argv.index("--app"), 2).last : Dir.pwd
      @config = Config.load(File.expand_path(app))
      @snapshot_command = snapshot_command
    end

    def run
      if @argv.include?("--help") || %w[-h help].include?(@argv.first)
        @out.puts USAGE
        return 0
      end
      if @argv.include?("--version") || @argv.first == "-v"
        @out.puts "erb_check #{VERSION}"
        return 0
      end

      case @argv.first
      when "snapshot" then snapshot
      when "compile" then compile && 0
      when "check" then check
      when "baseline" then write_baseline
      when "report" then report
      when "suggest-types" then suggest_types
      when "convert-locals" then convert_locals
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
        data = RailsSnapshot.capture(@config.app_root).merge("sources" => @config.snapshot_sources)
        FileUtils.mkdir_p(@config.output_path)
        File.write(@config.output_path("snapshot.json"), JSON.generate(data))
        herb = data["herb_formats"].empty? ? "" : "; Herb compiles #{data['herb_formats'].join(', ')}"
        @out.puts "Snapshot: #{count(data['controllers'].size, 'controller or mailer', 'controllers and mailers')}, " \
                  "#{count(data['components'].size, 'component')}#{herb}"
      end
      0
    end

    def compile(config = @config, **options)
      return false unless current_snapshot

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @compiler = Compiler.new(config, **options).compile
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      @out.puts "Compiled #{count(@compiler.units.map(&:template).uniq.size, 'template')} into " \
                "#{count(@compiler.units.size, 'program')} in #{count(@compiler.registry.contexts.size, 'view context')} " \
                "(#{elapsed.round(1)}s)"
      @compiler
    end

    # Takes the snapshot first when it's missing or stale, so the templates are checked against the app as it
    # is now. A current one costs no Rails boot.
    def current_snapshot
      runner = SnapshotRunner.new(@config, command: @snapshot_command)
      reason = runner.reason or return true

      @out.puts "Taking a snapshot of the app: #{reason}."
      runner.run
      true
    rescue SnapshotRunner::Error => e
      @out.puts e.message
      false
    end

    def diagnostics(config = @config, **options)
      unless config.sorbet.include?("--no-config") || File.exist?(config.path("sorbet/config"))
        @out.puts "No sorbet/config in #{config.app_root}; run `bundle exec tapioca init` to set up Sorbet."
        return
      end
      return unless compile(config, **options)

      output, status = sorbet(config)
      parsed = Diagnostics.new(config).parse(output).diagnostics
      canary, parsed = parsed.partition { |d| Diagnostics.canary?(d.path) }
      # Sorbet exits 1 when it reports errors. Failing with none it could parse means it didn't finish: fail
      # rather than read the silence as a clean app.
      if parsed.empty? && canary.empty? && !status.success?
        @out.puts output, "Sorbet failed (#{status}) without reporting an error erb_check could read."
        return
      end
      if canary.none? { |d| d.message.include?(CANARY) }
        @out.puts output, "Sorbet didn't check the code erb_check generated: it never reported the type revealed in " \
                          "erb_check's canary file. erb_check passes the generated files as arguments to the `sorbet` " \
                          "command (#{@config.sorbet.join(' ')}); make sure it passes them on to `srb tc`, and that " \
                          "sorbet/config doesn't suppress error 7014 or lower the strictness of #{config.output}/generated/."
        return
      end
      findings = @compiler.findings.map do |f|
        Diagnostics::Diagnostic.new(path: f.path, line: f.line, column: nil, code: f.code, message: f.message,
                                    detail: "", contexts: [], template: !@compiler.template(f.path).nil?)
      end
      Diagnostics.sort(parsed + findings)
    end

    # Sorbet over the app with the generated files named explicitly, so sorbet/config can ignore their directory
    # (keeping them out of plain `srb tc` and the editor) without hiding them here. Naming them bypasses Sorbet's
    # --ignore; ignoring the directory keeps a sorbet/config that includes it from checking each file twice.
    # The error URL base is Sorbet's default, which Diagnostics reads codes from, whatever sorbet/config sets.
    # `config` may write to a directory inside the app's output, which is ignored all the same.
    def sorbet(config = @config)
      canary = config.output_path("generated", "erb_check-canary-#{Process.pid}.rb")
      args = config.output_path("sorbet-#{Process.pid}.args")
      File.write(canary, CANARY_SOURCE)
      files = Dir.glob("**/*.{rb,rbi}", base: config.output_path).sort.map { |f| File.join(config.output, f) }
      File.write(args, files.join("\n") + "\n")
      Open3.capture2e(*config.sorbet, "--ignore=/#{@config.output}/", "--error-url-base=https://srb.help/",
                      "@#{config.output}/#{File.basename(args)}", chdir: config.app_root)
    ensure
      FileUtils.rm_f([canary, args].compact)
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
      legacy = units.count { |path, u| u.first.locals && compiler.graph.usages(path).any? { |x| x.locals&.any? } }
      uncalled = units.count { |path, list| !u_component?(list) && compiler.graph.fallback?(path) }
      @out.puts "Templates: #{units.size} checked, #{compiler.skipped.size} skipped"
      compiler.skipped.each { |path, reason| @out.puts "  skipped #{path}: #{reason.empty? ? '(no reason given)' : reason}" }
      @out.puts "View contexts: #{compiler.registry.contexts.size} (from #{compiler.registry.controllers.size} controllers and mailers)"
      @out.puts "Programs: #{compiler.units.size}; per template max #{units.values.map(&:size).max}"
      @out.puts "Locals: #{strict} templates declare strict locals; #{legacy} take locals from their callers"
      reads = compiler.ivar_coverage.values.sum { |v| v["reads"] }
      typed = compiler.ivar_coverage.values.sum { |v| v["typed_reads"] }
      @out.puts "Controller ivar reads: #{typed}/#{reads} typed (#{reads.zero? ? 0 : (100.0 * typed / reads).round(1)}%), counted per program"
      untyped = compiler.untyped_assignments
      top = @argv.index("--top") ? @argv[@argv.index("--top") + 1].to_i : 20
      @out.puts "Untyped assignments behind ivar reads, by the reads they leave untyped (#{[top, untyped.size].min} of #{untyped.size}):"
      untyped.first(top).each do |(file, lines, value), n|
        more = lines.size > 1 ? " (and #{count(lines.size - 1, 'more line')})" : ""
        @out.puts "  #{n.to_s.rjust(5)}  #{file}:#{lines.first}#{more}  #{value.lines.first.strip[0, 80]}"
      end
      nils = compiler.assumed_nil
      @out.puts "Layout ivars read as nil where a render path never assigns them: #{nils.values.sum(&:size)} " \
                "in #{count(nils.size, 'controller')}"
      nils.sort.first(top).each { |controller, names| @out.puts "  #{controller}: #{names.join(', ')}" }
      @out.puts "No caller found, checked as their directory's controller: #{uncalled}"
      unresolved = compiler.graph.unresolved.map { |u| [u.caller.delete_prefix("#{@config.app_root}/"), u.reason] }.uniq
      unresolved = unresolved.sort_by { |caller, reason| [caller[/\A(.*):\d+\z/, 1].to_s, caller[/\d+\z/].to_i, reason] }
      @out.puts "Render calls erb_check couldn't follow: #{unresolved.size}"
      unresolved.each { |caller, reason| @out.puts "  #{caller}: #{reason}" }
      0
    end

    # Compiles in a directory of its own, with each value passed to a target wrapped in T.reveal_type, so the
    # programs `check` and the editor read are left alone.
    def suggest_types
      write = @argv.delete("--write")
      targets = SuggestTypes.targets(@config, @argv.drop(1))
      return 1 unless current_snapshot

      suggest = @config.with("output" => File.join(@config.output, "suggest"))
      FileUtils.mkdir_p(suggest.output_path)
      FileUtils.cp(@config.output_path("snapshot.json"), suggest.output_path)
      all = diagnostics(suggest, reveal: targets) or return 1
      suggestions = SuggestTypes.new(@config, @compiler, all.select { |d| d.code == "7014" }).suggestions(targets)
      suggestions.each do |s|
        @out.puts "#{s.path}:#{s.line}: #{s.types.empty? ? 'no types' : s.types.map { |name, type| "#{name}: #{type}" }.join(', ')}"
        s.notes.each { |note| @out.puts "  #{note}" }
      end
      typed = suggestions.count { |s| s.types.any? }
      @out.puts "#{count(typed, 'template gets', 'templates get')} types; " \
                "#{targets.size - typed} with strict locals and no types get none"
      if write
        unwritten = SuggestTypes.write(@config, suggestions)
        unwritten.each { |path, reason| @out.puts "Not written to #{path}: #{reason}" }
        @out.puts "Wrote types into #{count(typed - unwritten.size, 'template')}."
      end
      0
    ensure
      FileUtils.rm_rf(suggest.output_path) if suggest
    end

    # Prints the diff that moves each locals_sig into its template's `locals:` declaration, or with --write makes it.
    def convert_locals
      write = @argv.delete("--write")
      inventory = Inventory.new(@config.app_root, @config.roots)
      sources = inventory.matching(@argv.drop(1)).to_h { |t| [t.path, File.binread(@config.path(t.path))] }
      results = TypedBlock.convert(sources)
      converted = results.select { |_, r| r.source }
      converted.each do |path, result|
        write ? File.binwrite(@config.path(path), result.source) : @out.print(diff(path, sources[path], result.source))
      end
      refused = results.reject { |_, r| r.source }
      refused.each { |path, result| @out.puts "Can't convert #{path}: #{result.reason}" }
      @out.puts "#{count(converted.size, 'template')} #{write ? 'converted' : 'to convert'}; #{refused.size} can't be"
      0
    end

    def diff(path, before, after)
      Dir.mktmpdir("erb_check") do |dir|
        File.binwrite(File.join(dir, "before"), before)
        File.binwrite(File.join(dir, "after"), after)
        out, = Open3.capture2("diff", "-u", "--label", "a/#{path}", "--label", "b/#{path}", "before", "after", chdir: dir)
        out
      end
    end

    def count(number, one, many = "#{one}s")
      "#{number} #{number == 1 ? one : many}"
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
