# frozen_string_literal: true

module ErbCheck
  class CompileError < StandardError; end

  # Builds a generated program from synthetic text and Ruby copied from a template, recording where each
  # copied byte came from.
  class MappedWriter
    attr_reader :source

    def initialize(template_source)
      @template = template_source.b
      @source = +"".b
      @segments = []
    end

    def synthetic(text)
      @source << text.b
      self
    end

    # Writes a contract's text: copied from the template at its offset, or synthetic when it came from config.
    def contract(span)
      span.offset ? copy(span.offset, span.text.bytesize) : synthetic(span.text)
    end

    # Writes a local's Sorbet type, copying the parts the template's RBS spells the same way.
    def type(type)
      type.pieces.each { |piece| piece.is_a?(Array) ? copy(*piece) : synthetic(piece) }
      self
    end

    # Copies the template's bytes at `offset`.
    def copy(offset, length)
      @segments << SourceMap::Segment.new(generated: @source.bytesize, template: offset, length:)
      @source << @template.byteslice(offset, length)
      self
    end

    # Appends an engine's output, mapping each recorded fragment to where it sits in the template. The engines
    # emit fragments in template order, so each is looked for after the previous one, in the template's Ruby.
    # `wraps` are [template offset, length, prefix]: that copied code is written as `prefix<code>)`, still mapped
    # to its own bytes. Wraps that overlap an earlier one, or straddle a fragment's edge, are skipped.
    def engine_output(result, wraps: [])
      src = result.src.b
      emitted = 0
      cursor = 0
      wraps = non_overlapping(wraps)
      result.fragments.each do |fragment|
        code = fragment.code.b
        found = CodeSearch.find(result.ruby, code, cursor)
        raise CompileError, "couldn't find #{fragment.code.inspect} in the template after byte #{cursor}" unless found

        synthetic(src.byteslice(emitted, fragment.offset - emitted))
        finish = found + code.bytesize
        inside = wraps.select { |offset, length, _| offset >= found && offset + length <= finish }
        if inside.empty? || @template.byteslice(found, code.bytesize) != code
          @segments << SourceMap::Segment.new(generated: @source.bytesize, template: found, length: code.bytesize)
          @source << code
        else
          position = found
          inside.each do |offset, length, prefix|
            copy(position, offset - position) if offset > position
            synthetic(prefix).copy(offset, length).synthetic(")")
            position = offset + length
          end
          copy(position, finish - position) if finish > position
        end
        emitted = fragment.offset + code.bytesize
        cursor = finish
      end
      synthetic(src.byteslice(emitted..))
    end

    # With `inline`, the template was copied out of a component's .rb file, and the map points into that file.
    def source_map(template_path:, generated_path:, inline: nil)
      segments = inline ? @segments.flat_map { |segment| inline.relocate(segment) } : @segments
      SourceMap.new(template_path:, generated_path:, segments:,
                    template_source: inline ? inline.file_source : @template, generated_source: @source)
    end

    private

    def non_overlapping(wraps)
      wraps.sort_by(&:first).each_with_object([]) do |wrap, kept|
        kept << wrap if kept.empty? || wrap[0] >= kept.last[0] + kept.last[1]
      end
    end
  end
end
