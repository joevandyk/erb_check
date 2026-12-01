# frozen_string_literal: true

require "spec_helper"
require "prism"

# Random templates built from the pieces real ones use. For each, with both engines: the generated program
# parses, every copied span holds exactly the template's bytes, and each copied position maps back and forth.
RSpec.describe "Generated programs for random templates" do
  TEXT = ["<p>", "</p>\n", "Café crème ", "the end of the friend list", "\n", "  ", "<div class=\"x\">", "</div>",
          "it's \\ quoted", "\r\n"].freeze
  EXPRESSIONS = ["value", "user.name", "items.first(2)", "\"<%# not a comment\"", "t(\"x.y\", count: 2)",
                 "format('%d', 3)", "a ? b : c", "link_to x, y"].freeze

  def piece(rng, depth)
    case rng.rand(depth > 2 ? 4 : 7)
    when 0 then TEXT.sample(random: rng)
    when 1 then "<%= #{EXPRESSIONS.sample(random: rng)} %>"
    when 2 then "<%# a comment %>"
    when 3 then "<% x = #{EXPRESSIONS.sample(random: rng)} -%>\n"
    when 4 then "<% if #{EXPRESSIONS.sample(random: rng)} %>#{body(rng, depth + 1)}<% else %>#{body(rng, depth + 1)}<% end %>"
    when 5 then "<% items.each do |item| %>#{body(rng, depth + 1)}<% end %>"
    else "<%= capture do %>#{body(rng, depth + 1)}<% end %>"
    end
  end

  def body(rng, depth)
    Array.new(rng.rand(1..4)) { piece(rng, depth) }.join
  end

  # Problems with one template compiled by one engine; nil when the engine itself rejects the template, as
  # Rails would at render time.
  def problems(source, herb_formats)
    result = ErbCheck::Backends.compile(source, format: "html", herb_formats:, filename: "t")
    writer = ErbCheck::MappedWriter.new(source).synthetic("def t\n").engine_output(result).synthetic("\nend\n")
    program = writer.source.dup.force_encoding(Encoding::UTF_8)
    map = writer.source_map(template_path: "t", generated_path: "g")
    lines = ErbCheck::SourceMap::LineIndex.new(program)
    found = []
    found << Prism.parse(program).errors.first.message unless Prism.parse(program).success?
    map.segments.each do |segment|
      position = lines.position(segment.generated)
      same_bytes = writer.source.byteslice(segment.generated, segment.length) == source.b.byteslice(segment.template, segment.length)
      found << "segment #{segment.to_h}" unless same_bytes && map.to_generated(map.to_template(position)) == position
    end
    found
  rescue Herb::Engine::CompilationError
    nil
  rescue ErbCheck::CompileError => e
    [e.message]
  end

  it "parses and round-trips 300 random templates" do
    rng = Random.new(Integer(ENV.fetch("SEED", 1234)))
    failures = []
    accepted = Hash.new(0)
    300.times do
      source = body(rng, 0) + "\n"
      [["html"], []].each do |herb_formats|
        found = problems(source, herb_formats) or next
        accepted[herb_formats] += 1
        found.each { |problem| failures << [source, herb_formats, problem] }
      end
    end

    expect(failures).to be_empty, failures.first(3).map(&:inspect).join("\n")
    # Herb rejects unbalanced HTML; enough templates must still reach the mapping for the test to mean anything.
    expect(accepted[["html"]]).to be >= 100
    expect(accepted[[]]).to eq(300)
  end
end
