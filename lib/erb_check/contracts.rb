# frozen_string_literal: true

require "action_view"
require "prism"

module ErbCheck
  # What a template says about its inputs and checking, read from its comments:
  #
  #   <%# locals: (order:, compact: nil) -%>                      Rails strict locals
  #   <%# locals: (                                               strict locals typed by the `#:` comment
  #     #: ::Order                                                directly above each local (Rails 8.1)
  #     order:,
  #     compact: nil
  #   ) -%>
  #   <%# locals_sig: sig { params(order: ::Order, compact: T::Boolean).void } %>   their types, the older form
  #   <%# typed: false %>                                         this template's Sorbet strictness
  #   <%# erb_check: ignore -- why %>                             skip it, with a reason
  #
  # A declaration in the template wins over one in `.erbcheck.yml`'s `contracts`; one from config has no
  # offset, since no template bytes hold it.
  class Contracts
    # Rails' own pattern, so a declaration counts here exactly when it counts at runtime. Rails 8.1 reads a
    # declaration across lines; earlier versions read one line.
    STRICT_LOCALS = ::ActionView::Template::STRICT_LOCALS_REGEX
    # Rails 8.1's pattern, whatever Rails is installed, to notice a declaration across lines an older Rails ignores.
    MULTILINE_LOCALS = /\#\s+locals:\s+\((.*?)\)(?=\s*-?%>|\s*$)/m
    TYPE_COMMENT = /\A#:[ \t]*(\S.*?)[ \t]*\z/
    LOCALS_SIG = /<%#\s+locals_sig:\s+(.*?)\s*-?%>/m
    # The form sorbet_erb and sorbet_view read too.
    SIG = /\Asig\s*\{\s*params\((.*)\)\.void\s*\}\z/m
    TYPED = /<%#\s+typed:\s+(ignore|false|true|strict)\s*-?%>/
    IGNORE = /<%#\s+erb_check:\s+ignore\b(?:\s*--\s*(.*?))?\s*-?%>/m

    Span = Data.define(:offset, :text)
    Param = Data.define(:kind, :name, :default) # kind: :required, :optional, :rest

    Problem = Data.define(:line, :code, :message)

    attr_reader :source

    # Whether the installed Rails reads a `locals:` declaration across lines, as a typed block needs.
    def self.multiline?
      STRICT_LOCALS.source == MULTILINE_LOCALS.source
    end

    def initialize(source, external: nil)
      @source = source.b
      @external = external || {}
    end

    # The strict-locals parameter list, with its byte offset in the template; nil when undeclared.
    def strict_locals
      match = @source.match(STRICT_LOCALS)
      return Span.new(offset: match.begin(1), text: match[1]) if match

      Span.new(offset: nil, text: @external["locals"].b) if @external["locals"]
    end

    def params
      span = strict_locals
      return [] unless span

      node = Prism.parse("def x(#{span.text}); end").value.statements.body.first
      node.parameters ? param_list(node.parameters) : []
    end

    # The locals_sig parameter types, inside `sig { params(...).void }`, with their offset.
    def locals_sig
      span = locals_sig_declaration
      inner = span&.text&.match(SIG)
      return unless inner

      Span.new(offset: span.offset && (span.offset + inner.begin(1)), text: inner[1])
    end

    # The line of a locals_sig in the template written other than as `sig { params(...).void }`.
    def malformed_locals_sig_line
      span = locals_sig_declaration
      return unless span&.offset && !span.text.match?(SIG)

      line_of(span.offset)
    end

    # The names the template types.
    def typed_names
      typed_params.keys
    end

    def typed?
      !locals_sig.nil? || typed_block.any?
    end

    # Each typed local's type, as a Span in the template (no offset when it came from config): from the typed
    # block, or else from locals_sig.
    def typed_params
      block = typed_block
      block.empty? ? sig_params : block
    end

    # The types the `#:` comments in the `locals:` declaration give, each from the comment on the line directly
    # above its local.
    def typed_block
      @typed_block ||= block_comments.each_with_object({}) do |(comment, param), types|
        types[param.name.to_s] = comment if param
      end
    end

    # The locals_sig parameter types.
    def sig_params
      span = locals_sig
      return {} unless span

      prefix = "params("
      call = Prism.parse("#{prefix}#{span.text})").value.statements.body.first
      hash = call.arguments&.arguments&.first
      return {} unless hash.is_a?(Prism::KeywordHashNode)

      hash.elements.each_with_object({}) do |el, types|
        next unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

        offset = span.offset && (span.offset + el.value.location.start_offset - prefix.bytesize)
        types[el.key.unescaped] = Span.new(offset:, text: el.value.slice)
      end
    end

    # What's wrong with the template's declarations, as Rails or erb_check would read them.
    def problems
      list = []
      if (line = malformed_locals_sig_line)
        list << Problem.new(line:, code: "ERB1003", message: "Write locals_sig as `sig { params(name: Type, ...).void }`")
      end
      if typed_block.any? && (declaration = locals_sig_declaration)&.offset
        list << Problem.new(line: line_of(declaration.offset), code: "ERB1005",
                            message: "Type the locals in the `#:` comments of `locals:` or in locals_sig, not both; " \
                                     "this locals_sig is ignored")
      end
      if (line = unread_locals_line)
        list << Problem.new(line:, code: "ERB1006",
                            message: "Rails #{::ActionView.version} reads `locals:` only on one line, so it doesn't enforce " \
                                     "these locals; Rails 8.1 reads them across lines")
      end
      if (line = uncompilable_locals_line)
        list << Problem.new(line:, code: "ERB1007",
                            message: "Rails reads this `locals:` declaration only up to the `)` ending line #{line} and can't " \
                                     "compile it, so the template raises when rendered; don't end a line inside it with `)`, " \
                                     "and put each `#:` comment above its local")
      else
        block_comments.each do |comment, param|
          next if param

          list << Problem.new(line: line_of(comment.offset), code: "ERB1008",
                              message: "This `#:` comment types no local; put it on the line directly above the local it types")
        end
      end
      list
    end

    # The line where Rails stops reading a `locals:` declaration whose method signature Rails then can't compile.
    # Rails strips the declaration's trailing space and appends `, &_` (unless it takes a block) on the same line.
    def uncompilable_locals_line
      match = @source.match(STRICT_LOCALS) or return
      text = match[1].rstrip
      text = "**nil" if text.empty?
      return if Prism.parse("def x(#{text.include?('&') ? text : "#{text}, &_"}); end").success?

      line_of(match.begin(1) + text.bytesize)
    end

    def typed
      @source[TYPED, 1] || "true"
    end

    # The reason the template asks to be skipped, "" when none was given, nil when it isn't skipped.
    def ignore_reason
      match = @source.match(IGNORE)
      match && (match[1] || "")
    end

    private

    # The line of a multi-line `locals:` declaration the installed Rails doesn't read.
    def unread_locals_line
      return if @source.match?(STRICT_LOCALS)

      match = @source.match(MULTILINE_LOCALS)
      line_of(match.begin(0)) if match && match[1].include?("\n")
    end

    # Each `#:` comment in the template's `locals:` declaration, as a Span of its type, with the parameter on the
    # line directly below it, or nil when none is.
    def block_comments
      @block_comments ||= begin
        span = strict_locals
        if span&.offset
          prefix = "def x("
          wrapped = "#{prefix}#{span.text}\n); end"
          result = Prism.parse(wrapped)
          node = result.value.statements.body.first
          params = node.is_a?(Prism::DefNode) && node.parameters ? node.parameters.compact_child_nodes : []
          result.comments.filter_map do |comment|
            text = comment.location.slice
            next unless (type = text.match(TYPE_COMMENT))

            start = comment.location.start_offset
            finish = comment.location.end_offset
            line_start = (wrapped.rindex("\n", start - 1) || -1) + 1
            own_line = wrapped.byteslice(line_start, start - line_start).strip.empty?
            following = params.select { |p| p.location.start_offset > start }.min_by { |p| p.location.start_offset }
            gap = following && wrapped.byteslice(finish, following.location.start_offset - finish)
            param = following if own_line && gap&.strip&.empty? && gap.count("\n") <= 1 && following.respond_to?(:name) && following.name
            [Span.new(offset: span.offset - prefix.bytesize + start + type.begin(1), text: type[1]), param]
          end
        else
          []
        end
      end
    end

    def line_of(offset)
      @source.byteslice(0, offset).count("\n") + 1
    end

    def locals_sig_declaration
      match = @source.match(LOCALS_SIG)
      return Span.new(offset: match.begin(1), text: match[1]) if match

      Span.new(offset: nil, text: @external["locals_sig"].b) if @external["locals_sig"]
    end

    def param_list(node)
      list = []
      node.requireds.each { |p| list << Param.new(kind: :required, name: p.name.to_s, default: nil) }
      node.optionals.each { |p| list << Param.new(kind: :optional, name: p.name.to_s, default: p.value.slice) }
      node.keywords.each do |p|
        list << if p.is_a?(Prism::RequiredKeywordParameterNode)
          Param.new(kind: :required, name: p.name.to_s, default: nil)
        else
          Param.new(kind: :optional, name: p.name.to_s, default: p.value.slice)
        end
      end
      list << Param.new(kind: :rest, name: node.keyword_rest.name.to_s, default: nil) if node.keyword_rest.respond_to?(:name) && node.keyword_rest.name
      list
    end
  end
end
