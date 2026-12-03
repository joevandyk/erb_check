# frozen_string_literal: true

require "prism"
require "rbs"

module ErbCheck
  # Translates between the RBS a template's `#:` comments are written in and the Sorbet type expressions erb_check
  # generates, following Sorbet's own RBS comment rules (sorbet.org/docs/rbs-support).
  module RbsType
    class Unsupported < StandardError; end

    # Generics Sorbet writes as their T:: form when given type arguments.
    STDLIB_GENERICS = %w[Array Class Module Enumerable Enumerator Enumerator::Lazy Enumerator::Chain Hash Range Set].freeze
    BASES = {
      RBS::Types::Bases::Bool => "T::Boolean", RBS::Types::Bases::Any => "T.untyped", RBS::Types::Bases::Nil => "NilClass",
      RBS::Types::Bases::Top => "T.anything", RBS::Types::Bases::Bottom => "T.noreturn",
      RBS::Types::Bases::Self => "T.self_type", RBS::Types::Bases::Instance => "T.attached_class"
    }.freeze

    # The Sorbet type for the RBS `text`, as pieces: Strings to write, and [offset, length] byte ranges of `text` to
    # copy, so an error in a class name points at the name as written. Raises Unsupported with the reason.
    def self.to_sorbet(text)
      utf8 = text.dup.force_encoding(Encoding::UTF_8)
      type = RBS::Parser.parse_type(utf8, require_eof: true)
      raise Unsupported, "it's empty" unless type

      Translation.new(utf8).pieces(type)
    rescue RBS::ParsingError => e
      raise Unsupported, "it isn't an RBS type (#{e.message[/Syntax error: .*/] || e.message})"
    end

    class Translation
      def initialize(text)
        @text = text
        @out = []
      end

      def pieces(type)
        visit(type)
        @out
      end

      # The rest return self, to chain.
      protected

      def visit(type)
        case type
        when RBS::Types::ClassInstance then class_instance(type)
        when RBS::Types::ClassSingleton
          raise Unsupported, "erb_check doesn't translate `singleton(...)[...]`" if type.respond_to?(:args) && type.args&.any?

          write("T.class_of(").name(type).write(")")
        when RBS::Types::Optional then write("T.nilable(").visit(type.type).write(")")
        when RBS::Types::Union then list("T.any(", type.types, ")")
        when RBS::Types::Intersection then list("T.all(", type.types, ")")
        when RBS::Types::Tuple then list("[", type.types, "]")
        when RBS::Types::Record then record(type)
        when RBS::Types::Proc then proc_type(type)
        when RBS::Types::Literal
          raise Unsupported, "Sorbet reads the literal type `#{type}` as untyped" unless [true, false].include?(type.literal)

          write(type.literal ? "TrueClass" : "FalseClass")
        when *BASES.keys then write(BASES.fetch(type.class))
        else raise Unsupported, "Sorbet doesn't support `#{type}` in a type here"
        end
        self
      end

      def class_instance(type)
        name = type.name.to_s
        if type.args.any? && STDLIB_GENERICS.include?(name.delete_prefix("::"))
          write("T::#{name.delete_prefix('::')}")
        else
          name(type)
        end
        list("[", type.args, "]") if type.args.any?
      end

      def record(type)
        raise Unsupported, "Sorbet doesn't support optional record fields" if type.respond_to?(:optional_fields) && type.optional_fields.any?

        write("{")
        type.fields.each_with_index do |(key, value), i|
          raise Unsupported, "erb_check translates only symbol keys in records" unless key.is_a?(Symbol)

          write("#{', ' if i.positive?}#{key}: ").visit(value)
        end
        write("}")
      end

      def proc_type(type)
        function = type.type
        if type.block || type.self_type || !function.is_a?(RBS::Types::Function) || function.optional_positionals.any? ||
           function.rest_positionals || function.trailing_positionals.any? || function.required_keywords.any? ||
           function.optional_keywords.any? || function.rest_keywords
          raise Unsupported, "erb_check translates only procs with required positional parameters"
        end

        write("T.proc")
        unless function.required_positionals.empty?
          write(".params(")
          function.required_positionals.each_with_index { |param, i| write("#{', ' if i.positive?}arg#{i}: ").visit(param.type) }
          write(")")
        end
        if function.return_type.is_a?(RBS::Types::Bases::Void)
          write(".void")
        else
          write(".returns(").visit(function.return_type).write(")")
        end
      end

      def list(open, types, close)
        write(open)
        types.each_with_index { |t, i| write(", ") if i.positive?; visit(t) }
        write(close)
      end

      def write(text)
        @out << text
        self
      end

      # Copies the type's name from the RBS text.
      def name(type)
        location = type.location[:name]
        start = @text[0, location.start_pos].bytesize
        @out << [start, @text[location.start_pos...location.end_pos].bytesize]
        self
      end
    end

    # The RBS for a Sorbet type expression, as suggest-types and convert-locals write them. Raises
    # Unsupported for one RBS can't express.
    def self.from_sorbet(text)
      node = Prism.parse(text).value.statements&.body
      raise Unsupported, "`#{text}` isn't one type expression" unless node&.size == 1

      rbs(node.first)
    end

    def self.rbs(node)
      case node
      when Prism::ConstantReadNode, Prism::ConstantPathNode
        { "T::Boolean" => "bool", "::T::Boolean" => "bool", "NilClass" => "nil", "::NilClass" => "nil" }.fetch(node.slice, node.slice)
      when Prism::ArrayNode then "[#{node.elements.map { |e| rbs(e) }.join(', ')}]"
      when Prism::HashNode, Prism::KeywordHashNode
        fields = node.elements.map do |el|
          raise Unsupported, "`#{node.slice}` has keys RBS can't name" unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

          "#{el.key.unescaped}: #{rbs(el.value)}"
        end
        "{ #{fields.join(', ')} }"
      when Prism::CallNode then call(node)
      else raise Unsupported, "RBS can't express `#{node.slice}`"
      end
    end

    def self.call(node)
      receiver = node.receiver&.slice
      args = node.arguments&.arguments || []
      if node.name == :[] && receiver
        generic = receiver.delete_prefix("::").delete_prefix("T::")
        base = receiver.match?(/\A(::)?T::/) && STDLIB_GENERICS.include?(generic) ? generic : receiver
        return "#{base}[#{args.map { |a| rbs(a) }.join(', ')}]"
      end
      raise Unsupported, "RBS can't express `#{node.slice}`" unless %w[T ::T].include?(receiver)

      case [node.name, args.size]
      in [:nilable, 1]
        inner = args.first
        return rbs(inner) if inner.is_a?(Prism::CallNode) && inner.name == :nilable

        written = rbs(inner)
        grouped?(inner) ? "(#{written})?" : "#{written}?"
      # `&` binds tighter than `|`, so only a union inside an intersection needs parentheses.
      in [:any, _] then args.map { |a| rbs(a) }.join(" | ")
      in [:all, _] then args.map { |a| grouped?(a, :any) ? "(#{rbs(a)})" : rbs(a) }.join(" & ")
      in [:untyped, 0] then "untyped"
      in [:anything, 0] then "top"
      in [:noreturn, 0] then "bot"
      in [:self_type, 0] then "self"
      in [:attached_class, 0] then "instance"
      in [:class_of, 1] then "singleton(#{rbs(args.first)})"
      else raise Unsupported, "RBS can't express `#{node.slice}`"
      end
    end

    # Whether the type needs parentheses inside `?`, or inside `&`.
    def self.grouped?(node, *names)
      node.is_a?(Prism::CallNode) && %w[T ::T].include?(node.receiver&.slice) && (names.empty? ? %i[any all] : names).include?(node.name)
    end
  end
end
