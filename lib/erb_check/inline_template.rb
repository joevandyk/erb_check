# frozen_string_literal: true

require "prism"

module ErbCheck
  # A ViewComponent template written in its class with `erb_template`, and where each of its bytes sits in the
  # component's .rb file. ViewComponent (3.3 and later) records the string the class body passes to any
  # `<language>_template` method; erb_check reads the ERB ones from the source, as a string literal or heredoc.
  # A squiggly heredoc strips each line's indentation, so the template is a run of the file's bytes per line.
  class InlineTemplate
    Run = Data.define(:template, :file, :length)

    # A template whose heredoc interpolates or has escapes: its text isn't the file's bytes.
    class Unmappable < CompileError
      attr_reader :line

      def initialize(line)
        @line = line
        super("its heredoc interpolates or has escapes, so erb_check can't map it back to the file")
      end
    end

    attr_reader :source, :line, :file_source

    # The template `component`'s class body passes to `erb_template` in `file_source`, or nil when it passes none.
    def self.find(file_source, component)
      call = calls(Prism.parse(file_source).value.statements, []).find { |name, _| name == component }&.last
      call && new(file_source, call)
    end

    # [class name, call] for each `erb_template` call with one argument, directly in a class body.
    def self.calls(statements, namespace)
      statements = statements.statements if statements.is_a?(Prism::BeginNode)
      statements&.body.to_a.flat_map do |node|
        case node
        when Prism::ClassNode, Prism::ModuleNode
          calls(node.body, namespace + [node.constant_path.full_name])
        when Prism::CallNode
          node.name == :erb_template && node.receiver.nil? && node.arguments&.arguments&.size == 1 ? [[namespace.join("::"), node]] : []
        else []
        end
      rescue Prism::ConstantPathNode::DynamicPartsInConstantPathError
        []
      end
    end

    def initialize(file_source, call)
      @file_source = file_source.b
      @line = call.location.start_line
      argument = call.arguments.arguments.first
      parts = argument.is_a?(Prism::InterpolatedStringNode) ? argument.parts : [argument]
      @source = +"".b
      @runs = parts.map do |part|
        text = part.unescaped.b if part.is_a?(Prism::StringNode)
        content = part.content_loc if text
        written = @file_source.byteslice(content.start_offset, content.length) if content
        unless written&.end_with?(text)
          raise Unmappable, @line
        end

        run = Run.new(template: @source.bytesize, file: content.start_offset + written.bytesize - text.bytesize, length: text.bytesize)
        @source << text
        run
      end
      @source.force_encoding(Encoding::UTF_8)
    end

    # A segment of the template, as segments of the file: one per line it crosses.
    def relocate(segment)
      finish = segment.template + segment.length
      @runs.filter_map do |run|
        from = [segment.template, run.template].max
        to = [finish, run.template + run.length].min
        next unless from < to

        SourceMap::Segment.new(generated: segment.generated + from - segment.template,
                               template: run.file + from - run.template, length: to - from)
      end
    end
  end
end
