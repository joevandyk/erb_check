# frozen_string_literal: true

require "action_view"
require "action_dispatch/http/mime_type"
require "herb"
require "herb/engine"
require_relative "code_search"

module ErbCheck
  # Rails' two ERB handlers, unchanged except that each records the Ruby it copies from the template, so the
  # generated program can be mapped back to it. Erubi is Rails 8.1's handler; Herb is Rails main's
  # (rails/rails#58552), which Rails 8.2 uses for HTML.
  module Backends
    # A code fragment in the engine's output: `code` as the template wrote it, at byte `offset` of `src`.
    Fragment = Data.define(:code, :offset)

    # `ruby` is the template with everything but the Ruby the engine sees blanked in place, byte for byte, so a
    # fragment is looked for only where this engine reads code.
    Result = Data.define(:src, :fragments, :ruby)

    # Records the outermost emission call that carries template Ruby. The engines call each other
    # (add_expression_block calls add_expression, which may call add_expression_result), so nested calls
    # are the same fragment.
    module Recording
      CODE_ARGUMENT = {
        add_code: 0, add_expression: 1, add_expression_block: 1, add_expression_block_end: 0,
        add_context_aware_expression: 1, add_expression_result: 0, add_expression_result_escaped: 0,
      }.freeze

      attr_reader :fragments

      def initialize(...)
        @fragments = []
        super
      end

      CODE_ARGUMENT.each do |name, index|
        define_method(name) do |*args, **kwargs, &block|
          return super(*args, **kwargs, &block) if @recording

          @recording = true
          before = src.bytesize
          result = super(*args, **kwargs, &block)
          code = args[index].to_s.strip
          unless code.empty?
            offset = CodeSearch.find(src.byteslice(before, src.bytesize - before).to_s.b, code.b)
            raise CompileError, "the engine didn't emit #{code.inspect} as written" unless offset

            fragments << Fragment.new(code:, offset: before + offset)
          end
          result
        ensure
          @recording = false
        end
      end
    end

    class Erubi < ::ActionView::Template::Handlers::ERB::Erubi
      prepend Recording
    end

    # Rails main's ActionView::Template::Handlers::ERB::Herb.
    class Herb < ::Herb::Engine
      prepend Recording

      def initialize(input, properties = {})
        @newline_pending = 0
        properties = properties.dup
        properties[:bufvar] ||= "@output_buffer"
        properties[:preamble] ||= ""
        properties[:postamble] ||= properties[:bufvar].to_s
        properties[:freeze_template_literals] = !::ActionView::Template.frozen_string_literal
        properties[:escapefunc] = ""
        properties[:attrfunc] = nil
        properties[:jsfunc] = nil
        properties[:cssfunc] = nil
        super
      end

      private

      def add_text(text)
        return if text.empty?

        if text == "\n"
          @newline_pending += 1
        else
          with_buffer do
            src << ".safe_append='"
            src << ("\n" * @newline_pending) if @newline_pending.positive?
            src << text.gsub(/['\\]/, '\\\\\&') << @text_end
          end
          @newline_pending = 0
        end
      end

      def add_expression_block(indicator, code)
        add_expression(indicator, code, block: true)
      end

      def add_expression(indicator, code, block: false)
        flush_newline_if_pending(src)

        with_buffer do
          src << ((indicator == "==") || @escape ? ".safe_expr_append=" : ".append=")
          if block
            src << " " << code
          else
            src << "(" << code << trailing_newline(code) << ")"
          end
        end
      end

      def add_code(code)
        flush_newline_if_pending(src)
        super
      end

      def add_postamble(_)
        flush_newline_if_pending(src)
        super
      end

      def flush_newline_if_pending(src)
        return unless @newline_pending.positive?

        with_buffer { src << ".safe_append='#{"\n" * @newline_pending}" << @text_end }
        @newline_pending = 0
      end
    end

    # Compiles as ActionView::Template::Handlers::ERB#call does, with the handler Rails picks for the format.
    def self.compile(source, format:, herb_formats:, filename: nil)
      erb = source.b.gsub(::ActionView::Template::Handlers::ERB::ENCODING_TAG, "")
      erb.force_encoding(source.encoding)
      erb.encode!
      erb.chomp! if ::ActionView::Template::Handlers::ERB.strip_trailing_newlines

      options = {
        escape: ::ActionView::Template::Handlers::ERB.escape_ignore_list.include?(mime_type(format)),
        trim: ::ActionView::Template::Handlers::ERB.erb_trim_mode == "-",
        filename:,
      }
      herb = herb_formats.include?(format.to_s)
      engine = (herb ? Herb : Erubi).new(erb, options)
      Result.new(src: engine.src, fragments: engine.fragments, ruby: herb ? herb_ruby(source) : erubi_ruby(source))
    end

    def self.herb_ruby(source)
      ruby = ::Herb.extract_ruby(source, semicolons: false, comments: true).b
      ruby.bytesize == source.bytesize ? ruby : source.b
    end

    # Erubi finds tags with this pattern; group 2 is the code.
    def self.erubi_ruby(source)
      template = source.b
      ruby = template.gsub(/[^\n]/n, " ")
      template.scan(::Erubi::Engine::DEFAULT_REGEXP) do
        match = Regexp.last_match
        next if ["#", "%"].include?(match[1])

        ruby[match.begin(2), match[2].bytesize] = match[2]
      end
      ruby
    end

    def self.mime_type(format)
      return unless format

      ::Mime[format]&.to_s
    end
  end
end
