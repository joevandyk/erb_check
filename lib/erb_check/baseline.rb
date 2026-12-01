# frozen_string_literal: true

require "json"

module ErbCheck
  # Known template errors, so CI fails only on new ones. An entry is a template, an error code, the message and
  # the Ruby on the error's line, never a line number, so unrelated edits don't move it. A count per entry
  # catches a second copy of a known error. Compiler failures are never baselined.
  class Baseline
    def initialize(path)
      @path = path
      @entries = File.exist?(path) ? JSON.parse(File.read(path)).fetch("entries") : []
    end

    def self.key(diagnostic, source_line)
      [diagnostic.path, diagnostic.code, diagnostic.message, source_line.to_s.strip.gsub(/\s+/, " ")]
    end

    # The diagnostics not covered by the baseline, and the baseline entries nothing matched.
    def compare(diagnostics, lines)
      remaining = @entries.to_h { |e| [e.values_at("path", "code", "message", "line_text"), e["count"]] }
      fresh = diagnostics.reject do |d|
        next false if d.code == Diagnostics::COMPILER_FAILURE

        key = self.class.key(d, lines.call(d))
        next false unless remaining[key].to_i.positive?

        remaining[key] -= 1
      end
      stale = remaining.select { |_, count| count.positive? }.keys
      [fresh, stale]
    end

    def write(diagnostics, lines)
      counts = Hash.new(0)
      diagnostics.reject { |d| d.code == Diagnostics::COMPILER_FAILURE }.each { |d| counts[self.class.key(d, lines.call(d))] += 1 }
      entries = counts.sort.map do |(path, code, message, line_text), count|
        { "path" => path, "code" => code, "message" => message, "line_text" => line_text, "count" => count }
      end
      File.write(@path, JSON.pretty_generate("version" => 1, "entries" => entries) + "\n")
      entries.sum { |e| e["count"] }
    end
  end
end
