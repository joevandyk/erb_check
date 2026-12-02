# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Mapping generated Ruby back to the template" do
  def compile(source, format: "html", herb: true)
    result = ErbCheck::Backends.compile(source, format:, herb_formats: herb ? ["html"] : [], filename: "t.html.erb")
    writer = ErbCheck::MappedWriter.new(source).synthetic("def t\n").engine_output(result).synthetic("\nend\n")
    [writer.source.dup.force_encoding(Encoding::UTF_8), writer.source_map(template_path: "t", generated_path: "g")]
  end

  # The generated position of the n-th occurrence of `text` in the generated program.
  def generated_position(program, text, occurrence: 0)
    offset = -1
    (occurrence + 1).times { offset = program.b.index(text.b, offset + 1) }
    raise "#{text} not in program" unless offset

    ErbCheck::SourceMap::LineIndex.new(program).position(offset)
  end

  def template_position(source, text, occurrence: 0)
    offset = -1
    (occurrence + 1).times { offset = source.b.index(text.b, offset + 1) }
    ErbCheck::SourceMap::LineIndex.new(source).position(offset)
  end

  [true, false].each do |herb|
    context(herb ? "with Herb" : "with Erubi") do
      it "maps each fragment to its own bytes, including `end`, not the `end` in `safe_append` or in the HTML" do
        source = "<p>The end of the friend list</p>\n<% if items.any? %>\n  <%= items.first %><% end %>\n<% end_marker %>\n"
        program, map = compile(source, herb:)

        expect(map.to_template(generated_position(program, "items.first"))).to eq(template_position(source, "items.first"))
        mapped = map.segments.map { |s| [source.b.byteslice(s.template, s.length), s.template] }
        expect(mapped.map(&:first)).to eq(["if items.any?", "items.first", "end", "end_marker"])
        expect(mapped[2].last).to eq(source.b.index("<% end %>") + 3)
        expect(map.to_template(generated_position(program, "safe_append"))).to be_nil
      end

      it "doesn't take the `end` in `safe_append` for the template's `end` when a newline is pending" do
        source = "<span>\n  <% if digits %>\n    <%= link %>\n  <% else %>\n    <%= number %>\n  <% end %>\n</span>\n"
        program, map = compile(source, herb:)

        ends = map.segments.select { |s| source.b.byteslice(s.template, s.length) == "end" }
        expect(ends.map { |s| program.b.byteslice(s.generated - 1, 5) }).to eq([" end "])
        expect(ends.map(&:template)).to eq([source.b.index("<% end %>") + 3])
      end

      it "keeps byte columns right after multibyte text" do
        source = "<p>Café – crème brûlée</p><%= dessert.name %>\n"
        program, map = compile(source, herb:)

        position = map.to_template(generated_position(program, "dessert.name"))
        expect(position).to eq(template_position(source, "dessert.name"))
        expect(source.b.byteslice(ErbCheck::SourceMap::LineIndex.new(source).offset(position), 12)).to eq("dessert.name")
      end

      it "maps an inline template's Ruby that spans lines to the .rb file, past each line's stripped indentation" do
        file = "class C\n  erb_template <<~ERB\n    <% [1,\n        2].each do |n| %>\n      <%= n.succ %>\n    <% end %>\n  ERB\nend\n"
        inline = ErbCheck::InlineTemplate.find(file, "C")
        expect(inline.source).to eq("<% [1,\n    2].each do |n| %>\n  <%= n.succ %>\n<% end %>\n")

        result = ErbCheck::Backends.compile(inline.source, format: "html", herb_formats: herb ? ["html"] : [], filename: "c.rb")
        writer = ErbCheck::MappedWriter.new(inline.source).engine_output(result)
        map = writer.source_map(template_path: "c.rb", generated_path: "g", inline:)
        copied = map.segments.map { |s| [file.byteslice(s.template, s.length), writer.source.byteslice(s.generated, s.length)] }
        expect(copied.map(&:first)).to eq(["[1,\n", "    2].each do |n|", "n.succ", "end"])
        expect(copied.map(&:first)).to eq(copied.map(&:last))
      end

      it "round-trips every copied byte" do
        source = "<% rows.each do |row| %>\n  <tr><%= row.name %></tr>\n<% end %>\n<%= render 'x', a: 1 %>\n"
        program, map = compile(source, herb:)

        map.segments.each do |segment|
          expect(program.b.byteslice(segment.generated, segment.length)).to eq(source.b.byteslice(segment.template, segment.length))
          (0...segment.length).each do |i|
            generated = ErbCheck::SourceMap::LineIndex.new(program).position(segment.generated + i)
            template = map.to_template(generated)
            expect(map.to_generated(template)).to eq(generated)
          end
        end
      end
    end
  end

  it "maps a position just past copied code only when asked, and finds the code's start" do
    source = "<%= dom_id %>\n"
    program, map = compile(source)
    after = generated_position(program, "dom_id")
    after = after.with(column: after.column + 6)

    expect(map.to_template(after)).to be_nil
    expect(map.to_template(after, end_of_range: true)).to eq(template_position(source, "dom_id").then { |p| p.with(column: p.column + 6) })
    expect(map.start_of_code_ending_at(after)).to eq(template_position(source, "dom_id"))
  end

  it "refuses a fragment it can't find in the template rather than guessing" do
    source = "<%= value %>\n"
    result = ErbCheck::Backends::Result.new(src: "@output_buffer.append=(other)", ruby: "    value   \n",
                                            fragments: [ErbCheck::Backends::Fragment.new(code: "other", offset: 23)])

    expect { ErbCheck::MappedWriter.new(source).engine_output(result) }.to raise_error(ErbCheck::CompileError, /couldn't find "other"/)
  end

  it "produces what Rails' own Erubi handler produces" do
    source = "<ul>\n<% items.each do |item| -%>\n  <li><%= item %></li>\n<% end -%>\n</ul>\n"
    handler = ActionView::Template::Handlers::ERB.new
    template = ActionView::Template.new(source, "t", handler, locals: [], format: :html)

    expect(ErbCheck::Backends.compile(source, format: "html", herb_formats: [], filename: "t").src).to eq(handler.call(template, source))
  end

  it "records a nested emission once" do
    source = "<%= form_with model: x do |f| %>\n<%= f.text_field :name %>\n<% end %>\n"
    result = ErbCheck::Backends.compile(source, format: "html", herb_formats: ["html"], filename: "t")

    expect(result.fragments.map(&:code)).to eq(["form_with model: x do |f|", "f.text_field :name", "end"])
  end
end
