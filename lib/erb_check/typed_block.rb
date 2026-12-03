# frozen_string_literal: true

module ErbCheck
  # Writes types into a template's `locals:` declaration as a typed block, one `#:` comment above each typed local:
  #
  #   <%# locals: (
  #     #: ::Order
  #     order:,
  #     compact: false
  #   ) -%>
  module TypedBlock
    Result = Data.define(:source, :reason) # source when written, reason when not

    # The template with `types` ({ name => type expression }) written into its `locals:` declaration, and its
    # locals_sig removed.
    def self.rewrite(source, types)
      source = source.b
      return refused("Rails #{::ActionView.version} reads `locals:` only on one line") unless Contracts.multiline?
      return refused("it types its locals in `locals:` already") if Contracts.new(source).typed_block.any?

      source = without_locals_sig(source)
      match = source.match(Contracts::STRICT_LOCALS) or return refused("it has no `locals:` declaration")
      open = match.begin(0) - 2
      close = source.index("%>", match.end(0))
      tail = source.byteslice(match.end(0), close - match.end(0))
      line_start = line_start(source, open)
      indent = source.byteslice(line_start, open - line_start)
      return refused("something shares a line with `locals:`") unless source.byteslice(open, 3) == "<%#" && tail.match?(/\A\s*-?\z/) && indent.strip.empty?

      parsed = Prism.parse("def x(#{match[1]}\n); end")
      return refused("its `locals:` has comments") if parsed.comments.any?

      params = parsed.value.statements.body.first.parameters&.compact_child_nodes || []
      unknown = types.keys - params.filter_map { |p| p.name.to_s if p.respond_to?(:name) && p.name }
      return refused("it types #{unknown.join(', ')}, which `locals:` doesn't declare") if unknown.any?

      lines = params.flat_map do |param|
        type = types[param.name.to_s] if param.respond_to?(:name) && param.name
        [*("#{indent}  #: #{type.gsub(/\s*\n\s*/, ' ')}" if type), "#{indent}  #{param.slice},"]
      end
      # Rails appends `, &_` to the declaration, so a trailing comma wouldn't compile.
      lines[-1] = lines[-1].delete_suffix(",")
      block = "<%# locals: (\n#{lines.join("\n")}\n#{indent}) #{'-' if tail.include?('-')}%>"
      written = source.byteslice(0, open) + block + source.byteslice(close + 2..)
      check(written, types)
    end

    def self.line_start(source, offset)
      offset.zero? ? 0 : (source.rindex("\n", offset - 1) || -1) + 1
    end

    def self.refused(reason) = Result.new(source: nil, reason:)

    # Refuses a rewrite Rails or erb_check would read other than as intended.
    def self.check(written, types)
      contracts = Contracts.new(written)
      if contracts.uncompilable_locals_line
        ending = types.select { |_, type| type.end_with?(")") }
        return refused("Rails 8.1 stops reading `locals:` at a `)` ending a line, as the type of #{ending.keys.join(', ')} would") if ending.any?

        return refused("Rails couldn't compile the typed `locals:`")
      end
      return refused("erb_check wouldn't read the types back") unless contracts.typed_block.transform_values(&:text) == types.transform_values { |t| t.gsub(/\s*\n\s*/, " ") }

      Result.new(source: written, reason: nil)
    end

    # The source without its locals_sig tag, and without its line when the tag is alone on it.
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

    # { path => Result } for each of `sources` ({ path => source }) with a locals_sig, its types moved into `locals:`.
    def self.convert(sources)
      sources.filter_map do |path, source|
        contracts = Contracts.new(source)
        next unless source.match?(Contracts::LOCALS_SIG)

        result = if contracts.malformed_locals_sig_line
          refused("its locals_sig isn't `sig { params(...).void }`")
        elsif !contracts.strict_locals
          refused("it has no `locals:` declaration")
        else
          rewrite(source, contracts.sig_params.transform_values(&:text))
        end
        [path, result]
      end.to_h
    end
  end
end
