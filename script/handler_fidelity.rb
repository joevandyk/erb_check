# frozen_string_literal: true

# Run with `bin/rails runner`: compiles every template with the app's real ERB handler and with erb_check's
# backends, and reports any whose generated Ruby differs.
require_relative "../lib/erb_check/template_id"
require_relative "../lib/erb_check/backends"
require_relative "../lib/erb_check/config"

herb_formats = ARGV.fetch(0, "html,turbo_stream").split(",")
handler = ActionView::Template::Handlers::ERB.new
diffs = []
count = 0
ErbCheck::Config.load.roots.each do |root|
  Dir.glob("#{root}/**/*.erb").sort.each do |path|
    count += 1
    id = ErbCheck::TemplateId.parse(path, root:)
    source = File.read(path)
    format = id.format&.to_sym
    template = ActionView::Template.new(source, path, handler, locals: [], format:, virtual_path: id.name)
    theirs = handler.call(template, source)
    ours = ErbCheck::Backends.compile(source, format: id.format, herb_formats:, filename: path).src
    diffs << path unless theirs == ours
  end
end
puts "templates: #{count}, differing: #{diffs.size}"
diffs.first(10).each { |d| puts "  #{d}" }
