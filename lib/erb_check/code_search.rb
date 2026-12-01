# frozen_string_literal: true

module ErbCheck
  # Finds a Ruby fragment in a larger text as a whole token: `end` is not the end of `safe_append` or
  # `friend`. Both strings are binary, so offsets are bytes.
  module CodeSearch
    WORD = /[A-Za-z0-9_]/n

    def self.find(text, code, from = 0)
      while (found = text.index(code, from))
        before = found.positive? ? text.byteslice(found - 1, 1) : ""
        after = text.byteslice(found + code.bytesize, 1).to_s
        open_ok = !code.match?(/\A#{WORD}/n) || !before.match?(WORD)
        close_ok = !code.match?(/#{WORD}\z/n) || !after.match?(WORD)
        return found if open_ok && close_ok

        from = found + 1
      end
    end
  end
end
