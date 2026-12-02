# frozen_string_literal: true

require "json"

module ErbCheck
  # Sorbet's output with every location in a generated program moved to its template. An error whose range
  # touches no copied template code is erb_check's own fault and is reported as a compiler failure. The same
  # error found in several contexts of one template is reported once, naming the contexts, and an error found in
  # only some of them also names the ones where it doesn't occur.
  class Diagnostics
    # `template` is whether the error is in a template, which a baseline can cover, rather than in Ruby. An
    # inline component template's errors are in a .rb file. `unaffected` are the controllers the template is also
    # checked as without this error.
    Diagnostic = Data.define(:path, :line, :column, :code, :message, :detail, :contexts, :template, :unaffected) do
      def initialize(unaffected: [], **) = super

      def template? = template

      def to_s
        location = column ? "#{path}:#{line}:#{column + 1}" : "#{path}:#{line}"
        text = "#{location}: #{message} #{code.match?(/\A\d+\z/) ? "https://srb.help/#{code}" : "[#{code}]"}"
        if unaffected.any?
          text += "\n  (checked as #{names(contexts)}; no error as #{names(unaffected)})"
        elsif contexts.size > 1
          text += "\n  (checked as #{names(contexts)})"
        end
        detail.empty? ? text : "#{text}\n#{detail}"
      end

      private

      def names(list) = "#{list.first(3).join(', ')}#{' and others' if list.size > 3}"
    end

    HEADER = %r{\A(?<path>[^\s:][^:]*):(?<line>\d+): (?<message>.*?)(?: https://srb\.help/(?<code>\d+))?\z}
    SOURCE_LINE = /\A(\s*\d+\s*\|)(.*)\z/
    AUTOCORRECT = /\A\s*(?:Autocorrect: Use `-a` to autocorrect|\S+:\d+: (?:Replace with|Insert|Delete)\b)/
    COMPILER_FAILURE = "ERB0002"
    UNREACHABLE = "7006"
    # Errors that say code is more than this program needs: unreachable, or `&.` on a value that can't be nil.
    # A template checked in several contexts needs that code wherever one of them reaches it, so these count
    # only when every program of the template reports them.
    NEEDLESS = [UNREACHABLE, "7034"].freeze

    attr_reader :diagnostics, :error_count

    def initialize(config)
      @config = config
      @maps = {}
      @units = {}
      @controllers = Hash.new { |h, k| h[k] = [] }
      units_file = config.output_path("units.json")
      JSON.parse(File.read(units_file)).each { |u| @units[u["generated"]] = u } if File.exist?(units_file)
      @units.each_value { |u| @controllers[u["template"]] |= u["controllers"] }
      @programs = @units.values.map { |u| u["template"] }.tally
    end

    # Sorbet's threads print errors in any order; erb_check prints them in the same order every run.
    def self.sort(list)
      list.sort_by { |d| [d.path, d.line, d.column || 0, d.code, d.message] }
    end

    def parse(output)
      blocks = []
      output.each_line(chomp: true) do |line|
        if (match = HEADER.match(line)) && match[:code]
          blocks << { header: match, lines: [] }
        elsif line.start_with?("Errors: ") || line == "No errors! Great job."
          @error_count = line[/\d+/].to_i
        elsif blocks.any?
          blocks.last[:lines] << line
        end
      end
      @diagnostics = merge(blocks.map { |block| [block[:header][:path].delete_prefix("./"), map_block(block)] })
      self
    end

    private

    def map_block(block)
      header = block[:header]
      # Sorbet prefixes "./" to the files it finds under `--dir .` when it's also given other inputs.
      path = header[:path].delete_prefix("./")
      line = header[:line].to_i
      columns = caret_columns(block[:lines])
      message = normalize(header[:message])
      detail = generated?(path) ? normalize(map_detail(block[:lines])) : block[:lines].map { |l| without_dot(l) }.join("\n")
      # Sorbet ends every error but its last with a blank line, so which one has it depends on its thread order.
      detail = detail.sub(/\n+\z/, "")
      return Diagnostic.new(path:, line:, column: nil, code: header[:code], message:, detail:, contexts: [], template: false) unless generated?(path)

      unit = @units[path]
      template = map_for(path)
      position = columns && template.locate(line, *columns)
      position ||= template.next_code(line) if header[:code] == UNREACHABLE
      unless position
        return Diagnostic.new(path: unit ? unit["template"] : template.template_path, line: 1, column: nil, code: COMPILER_FAILURE,
                              message: "erb_check generated code Sorbet rejected (#{path}:#{line}): #{message}",
                              detail: "", contexts: [], template: true)
      end

      Diagnostic.new(path: template.template_path, line: position.line, column: position.column, code: header[:code],
                     message:, detail:, contexts: unit ? unit["controllers"] : [], template: true)
    end

    # The column range of the first caret line, relative to the source line Sorbet printed above it.
    def caret_columns(lines)
      lines.each_cons(2) do |source, carets|
        prefix = source[SOURCE_LINE, 1] or next
        next unless carets.include?("^")

        start = carets.index("^") - prefix.length
        finish = carets.rindex("^") - prefix.length
        return [start, finish] if start >= 0
      end
      nil
    end

    # Related locations ("Got X originating from: path:line:") move to their templates too; source excerpts
    # of generated code are dropped, and so are Sorbet's autocorrect offers, which erb_check can't apply.
    def map_detail(lines)
      lines.filter_map do |text|
        next if text.match?(SOURCE_LINE) || text.match?(/\A\s*\^+\s*\z/) || text.match?(AUTOCORRECT)

        text = without_dot(text.delete_suffix(" Use `-a` to autocorrect"))

        text.gsub(%r{(#{Regexp.escape(@config.output)}/generated/\S+?\.rb):(\d+)}) do
          generated, line = Regexp.last_match(1), Regexp.last_match(2).to_i
          map = map_for(generated)
          position = map&.next_code(line, lines: 0)
          position ? "#{map.template_path}:#{position.line}" : "(erb_check generated code)"
        end
      end.join("\n")
    end

    def without_dot(line) = line.sub(%r{\A(\s*)\./}, '\1')

    # `list` pairs each diagnostic with the file Sorbet reported it in.
    def merge(list)
      groups = list.group_by { |(_, d)| [d.path, d.line, d.column, d.code, d.message] }.values
      merged = groups.reject { |pairs| needed_elsewhere?(pairs) }.map do |pairs|
        same = pairs.map(&:last)
        contexts = same.flat_map(&:contexts).uniq.sort
        unaffected = contexts.empty? ? [] : @controllers[same.first.path].sort - contexts
        same.first.with(contexts:, unaffected:)
      end
      self.class.sort(merged)
    end

    # A needless-code error that some of a template's programs report and others don't: another context runs it.
    def needed_elsewhere?(pairs)
      diagnostic = pairs.first.last
      return false unless NEEDLESS.include?(diagnostic.code)

      programs = pairs.map(&:first).select { |file| @units.key?(file) }.uniq.size
      programs.positive? && programs < @programs[diagnostic.path]
    end

    def normalize(message) = self.class.normalize(message)

    # Generated class names mean nothing to the reader.
    def self.normalize(message)
      message.gsub(/method `(?:::)?ErbCheck::Generated::L\h+\.check_\w+`/, "the rendered template's `locals_sig`")
             .gsub(/ErbCheck::Generated::T\h+/, "the template").gsub(/ErbCheck::Contexts::C\h+/, "the view context")
    end

    # The file `erb_check check` adds to each Sorbet run to prove Sorbet checked the generated programs.
    def self.canary?(path)
      File.basename(path).match?(/\Aerb_check-canary-\d+\.rb\z/)
    end

    def generated?(path)
      path.start_with?("#{@config.output}/generated/") && !self.class.canary?(path)
    end

    def map_for(path)
      @maps[path] ||= begin
        file = @config.path(path)
        data = JSON.parse(File.read("#{file}.map.json"))
        SourceMap.from_h(data, template_source: File.binread(@config.path(data["template"])),
                               generated_source: File.binread(file))
      end
    end
  end
end
