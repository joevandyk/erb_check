# frozen_string_literal: true

require "json"

module ErbCheck
  # Byte-for-byte correspondence between a generated program and its template. Only copied Ruby is mapped;
  # every other byte is synthetic, and a position there has no template location.
  class SourceMap
    Segment = Data.define(:generated, :template, :length)
    Position = Data.define(:line, :column) # 1-based line, 0-based byte column

    attr_reader :template_path, :generated_path, :segments

    def initialize(template_path:, generated_path:, segments:, template_source:, generated_source:)
      @template_path = template_path
      @generated_path = generated_path
      @segments = segments.sort_by(&:generated)
      @template_lines = LineIndex.new(template_source)
      @generated_lines = LineIndex.new(generated_source)
    end

    # The template position of a generated position, or nil when it falls in synthetic code. `end_of_range`
    # lets a position just past a copied span map to the end of that span.
    def to_template(position, end_of_range: false)
      offset = @generated_lines.offset(position)
      segment = @segments.bsearch { |s| s.generated + s.length > offset || (end_of_range && s.generated + s.length >= offset) }
      return unless segment && segment.generated <= offset

      @template_lines.position(segment.template + (offset - segment.generated))
    end

    # The template start of the copied code that ends exactly at a generated position: Sorbet marks a missing
    # argument at the closing paren just after it.
    def start_of_code_ending_at(position)
      offset = @generated_lines.offset(position)
      segment = @segments.find { |s| s.generated + s.length == offset }
      @template_lines.position(segment.template) if segment
    end

    # Where an error Sorbet reports at bytes `from`..`to` of a generated line belongs: the first copied byte in
    # that range, or, when the range is all synthetic, the start of the copied code it follows (Sorbet marks a
    # missing argument at the closing paren).
    def locate(line, from, to)
      (from..[to, from].max).each do |column|
        position = to_template(Position.new(line:, column:))
        return position if position
      end
      start_of_code_ending_at(Position.new(line:, column: from))
    end

    # The first copied code at or after a generated line, looking `lines` further. Sorbet marks the first
    # unreachable statement, which can be the engine's own output; the template code it skips comes next.
    def next_code(line, lines: 50)
      (line..line + lines).each do |l|
        start = @generated_lines.line_start(l) or break
        finish = @generated_lines.line_start(l + 1) || Float::INFINITY
        segment = @segments.find { |s| s.generated + s.length > start && s.generated < finish }
        return @template_lines.position([segment.generated, start].max - segment.generated + segment.template) if segment
      end
      nil
    end

    def to_generated(position)
      offset = @template_lines.offset(position)
      segment = @segments.find { |s| s.template <= offset && offset < s.template + s.length }
      return unless segment

      @generated_lines.position(segment.generated + (offset - segment.template))
    end

    def to_h
      { template: template_path, generated: generated_path,
        segments: segments.map { |s| [s.generated, s.template, s.length] } }
    end

    def self.from_h(hash, template_source:, generated_source:)
      new(template_path: hash["template"], generated_path: hash["generated"],
          segments: hash["segments"].map { |g, t, l| Segment.new(generated: g, template: t, length: l) },
          template_source:, generated_source:)
    end

    # Byte offsets of line starts, for converting between offsets and positions.
    class LineIndex
      def initialize(source)
        @starts = [0]
        source.b.each_line { |line| @starts << (@starts.last + line.bytesize) }
      end

      def offset(position)
        (@starts[position.line - 1] || @starts.last) + position.column
      end

      def position(offset)
        line = @starts.bsearch_index { |start| start > offset } || @starts.length
        Position.new(line:, column: offset - @starts[line - 1])
      end

      def line_start(line)
        @starts[line - 1]
      end
    end
  end
end
