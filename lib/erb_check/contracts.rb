# frozen_string_literal: true

require "action_view"
require "prism"

module ErbCheck
  # What a template says about its inputs and checking, read from its comments:
  #
  #   <%# locals: (order:, compact: nil) -%>                      Rails strict locals
  #   <%# locals_sig: sig { params(order: ::Order, compact: T::Boolean).void } %>   their types
  #   <%# typed: false %>                                         this template's Sorbet strictness
  #   <%# erb_check: ignore -- why %>                             skip it, with a reason
  #
  # A declaration in the template wins over one in `.erbcheck.yml`'s `contracts`; one from config has no
  # offset, since no template bytes hold it.
  class Contracts
    # Rails' own pattern, so a declaration counts here exactly when it counts at runtime. Rails 8.1 reads a
    # declaration across lines; earlier versions read one line.
    STRICT_LOCALS = ::ActionView::Template::STRICT_LOCALS_REGEX
    LOCALS_SIG = /<%#\s+locals_sig:\s+(.*?)\s*-?%>/m
    # The form sorbet_erb and sorbet_view read too.
    SIG = /\Asig\s*\{\s*params\((.*)\)\.void\s*\}\z/m
    TYPED = /<%#\s+typed:\s+(ignore|false|true|strict)\s*-?%>/
    IGNORE = /<%#\s+(?:erb_check|sorbet_view):\s+ignore\b(?:\s*--\s*(.*?))?\s*-?%>/m

    Span = Data.define(:offset, :text)
    Param = Data.define(:kind, :name, :default) # kind: :required, :optional, :rest

    attr_reader :source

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

      @source.byteslice(0, span.offset).count("\n") + 1
    end

    # The names locals_sig types.
    def typed_names
      typed_params.keys
    end

    # Each typed local's type, as a Span in the template (no offset when the sig came from config).
    def typed_params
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

    def typed
      @source[TYPED, 1] || "true"
    end

    # The reason the template asks to be skipped, "" when none was given, nil when it isn't skipped.
    def ignore_reason
      match = @source.match(IGNORE)
      match && (match[1] || "")
    end

    private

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
