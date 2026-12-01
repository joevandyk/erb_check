# frozen_string_literal: true

# Classifies `erb_check check` output (ARGV[0]) using the compiled units, for reviewing what's left.
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "erb_check"

config = ErbCheck::Config.load
compiler = ErbCheck::Compiler.new(config).compile
counts = Hash.new(0)
examples = Hash.new { |h, k| h[k] = [] }
File.foreach(ARGV.fetch(0)) do |line|
  next unless (m = line.match(%r{\A(\S+?):(\d+)(?::\d+)?: (.*) https://srb\.help/(\S+)}))

  path, _, message, code = m.captures
  usages = compiler.graph.usages(path)
  strict = ErbCheck::Contracts.new(File.read(path), external: config.contract(path)).strict_locals
  kind =
    if message.include?("component of `T.nilable")
      "nil call on a nilable value"
    elsif code == "7003" && message.include?("on `the template`")
      if compiler.graph.fallback?(path) then "missing on view: nobody renders it that erb_check can follow"
      elsif strict then "missing on view: strict-locals template"
      elsif usages.none?(&:locals) then "missing on view: undeclared partial, callers' locals not literal"
      else "missing on view: undeclared partial with literal callers"
      end
    else
      "#{code} #{message.gsub(/`[^`]*`/, 'X')[0, 50]}"
    end
  counts[kind] += 1
  examples[kind] << line.strip[0, 170] if examples[kind].size < 3
end
counts.sort_by { |_, n| -n }.each do |kind, n|
  puts "#{n}  #{kind}"
  examples[kind].each { |e| puts "      #{e}" }
end
