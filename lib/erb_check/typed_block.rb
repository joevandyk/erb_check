# frozen_string_literal: true

module ErbCheck
  # Writes RBS types into a template's `locals:` declaration, one `#:` comment above each typed local:
  #
  #   <%# locals: (
  #     #: Order
  #     order:,
  #     compact: false
  #   ) -%>
  module TypedBlock
    Result = Data.define(:source, :reason) # source when written, reason when not

    # The template with `types` ({ name => RBS }) written into its `locals:` declaration, and any locals_sig
    # line removed. Whatever follows the declaration, a blank line included, is left as it was.
    def self.rewrite(source, types)
      source = source.b
      return refused("Rails #{::ActionView.version} reads `locals:` only on one line") unless Contracts.multiline?
      return refused("its `locals:` has `#:` types already") if Contracts.new(source).typed?

      source = without_locals_sig(source)
      match = source.match(Contracts::STRICT_LOCALS) or return refused("it has no `locals:` declaration")
      open = match.begin(0) - 2
      close = source.index("%>", match.end(0))
      tail = source.byteslice(match.end(0), close - match.end(0))
      line_start = line_start(source, open)
      indent = source.byteslice(line_start, open - line_start)
      unless source.byteslice(open, 3) == "<%#" && tail.match?(/\A\s*-?\z/) && indent.strip.empty?
        return refused("something shares a line with `locals:`")
      end

      parsed = Prism.parse("def x(#{match[1]}\n); end")
      return refused("its `locals:` has comments") if parsed.comments.any?

      params = parsed.value.statements.body.first.parameters&.compact_child_nodes || []
      unknown = types.keys - params.filter_map { |p| p.name.to_s if p.respond_to?(:name) && p.name }
      return refused("it types #{unknown.join(', ')}, which `locals:` doesn't declare") if unknown.any?

      lines = params.flat_map do |param|
        type = types[param.name.to_s] if param.respond_to?(:name) && param.name
        [*("#{indent}  #: #{type}" if type), "#{indent}  #{param.slice},"]
      end
      # Rails continues the signature after the declaration, so a trailing comma wouldn't compile.
      lines[-1] = lines[-1].delete_suffix(",")
      block = "<%# locals: (\n#{lines.join("\n")}\n#{indent}) #{'-' if tail.include?('-')}%>"
      check(source.byteslice(0, open) + block + source.byteslice(close + 2..), types)
    end

    # Refuses a rewrite Rails or erb_check would read other than as intended.
    def self.check(written, types)
      contracts = Contracts.new(written)
      if contracts.uncompilable_locals_line
        ending = types.select { |_, type| type.end_with?(")") }
        return refused("Rails 8.1 stops reading `locals:` at a `)` ending a line, as the type of #{ending.keys.join(', ')} would") if ending.any?

        return refused("Rails couldn't compile the typed `locals:`")
      end
      problem = contracts.problems.first
      return refused("erb_check would report: #{problem.message}") if problem
      return refused("erb_check wouldn't read the types back") unless contracts.typed_params.transform_values { |t| t.rbs.text } == types

      Result.new(source: written, reason: nil)
    end

    def self.refused(reason) = Result.new(source: nil, reason:)

    def self.line_start(source, offset)
      offset.zero? ? 0 : (source.rindex("\n", offset - 1) || -1) + 1
    end

    # The source without its locals_sig, and without the locals_sig's line when it's alone on it.
    def self.without_locals_sig(source)
      match = source.match(Contracts::LOCALS_SIG) or return source
      start = match.begin(0)
      finish = match.end(0)
      line_start = line_start(source, start)
      line_end = source.index("\n", finish) || source.bytesize
      if (source.byteslice(line_start, start - line_start) + source.byteslice(finish, line_end - finish)).strip.empty?
        start = line_start
        finish = [line_end + 1, source.bytesize].min
      end
      source.byteslice(0, start) + source.byteslice(finish..)
    end

    # { path => Result } for each of `sources` ({ path => source }) with a locals_sig: its types written into
    # `locals:` in RBS. Reads both `sig { params(...).void }` and the bare `name: Type, ...` erb_check 0.1 read.
    def self.convert(sources)
      sources.filter_map do |path, source|
        source = source.b
        matches = source.to_enum(:scan, Contracts::LOCALS_SIG).map { Regexp.last_match }
        next if matches.empty?

        [path, convert_one(source, matches)]
      end.to_h
    end

    def self.convert_one(source, matches)
      return refused("it has #{matches.size} locals_sig lines") if matches.size > 1

      types = sig_types(matches.first[1]) or return refused("its locals_sig isn't a list of `name: Type`")
      rbs = {}
      types.each do |name, sorbet|
        rbs[name] = RbsType.from_sorbet(sorbet)
      rescue RbsType::Unsupported => e
        return refused("the type of #{name} can't be written in RBS: #{e.message}")
      end
      rewrite(source, rbs)
    end

    # { name => Sorbet type } from a locals_sig's text, nil when it isn't a list of `name: Type`.
    def self.sig_types(text)
      inner = text[/\Asig\s*\{\s*params\((.*)\)\.void\s*\}\z/m, 1] || text
      call = Prism.parse("params(#{inner})")
      return unless call.success?

      hash = call.value.statements.body.first.arguments&.arguments
      return unless hash&.size == 1 && hash.first.is_a?(Prism::KeywordHashNode)
      return unless hash.first.elements.all? { |el| el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) }

      hash.first.elements.to_h { |el| [el.key.unescaped, el.value.slice] }
    end
  end
end
