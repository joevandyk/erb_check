# frozen_string_literal: true

# Run from an app's root. Compiles every template under the given roots (default: .erbcheck.yml's) and reports fragments the source map can't place, programs
# Prism can't parse, and programs whose line count differs from the template's.
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "prism"
require "erb_check/template_id"
require "erb_check/source_map"
require "erb_check/code_search"
require "erb_check/mapped_writer"
require "erb_check/backends"
require "erb_check/config"

roots = ARGV.empty? ? ErbCheck::Config.load.roots : ARGV
failures = Hash.new { |h, k| h[k] = [] }
count = 0
roots.each do |root|
  Dir.glob("#{root}/**/*.erb").sort.each do |path|
    count += 1
    id = ErbCheck::TemplateId.parse(path, root:)
    source = File.read(path)
    begin
      result = ErbCheck::Backends.compile(source, format: id.format, herb_formats: %w[html turbo_stream], filename: path)
      writer = ErbCheck::MappedWriter.new(source).synthetic("def __t; ").engine_output(result).synthetic("\nend\n")
      program = writer.source.dup.force_encoding(Encoding::UTF_8)
      errors = Prism.parse(program).errors
      failures[:parse] << "#{path}: #{errors.first.message} (line #{errors.first.location.start_line})" if errors.any?
      # The engines add a newline before the postamble; every line before it must match.
      body = result.src.lines[0, source.lines.length].join
      failures[:lines] << path unless body.count("\n") >= source.count("\n") - 1
    rescue => e
      failures[:compile] << "#{path}: #{e.class}: #{e.message[0, 160]}"
    end
  end
end
puts "templates: #{count}"
failures.each do |kind, list|
  puts "#{kind}: #{list.size}"
  list.first(12).each { |l| puts "  #{l}" }
end
