# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "prism"

module ErbCheck
  # Asks Sorbet about Ruby values in their original lexical and local-variable scope: their types, or whether a
  # check accepts them. The run replaces each file holding a value with one temporary copy that wraps the value; it
  # never changes application files or feeds duplicate method definitions to Sorbet. Only ordinary, reusable type
  # expressions come out.
  class TypeProbe
    def initialize(config, dir_name)
      @config = config
      @dir = config.output_path(dir_name)
      @usable = {} # type expression => whether Sorbet accepted it, for every expression this probe has checked
      @deferred = Set.new # types `types(check_later: true)` returned before Sorbet checked them
    end

    # `sites` is { app-relative path => [[key, value node, text], ...] }, the nodes parsed from the file as it is on
    # disk. `text`, when given, is asked about in the node's place; one node can be asked about in several texts.
    # Returns { key => type expression } for the values Sorbet types with an expression usable anywhere. With
    # `check_later`, it also returns the types it hasn't checked yet and checks them in the next run, which saves
    # Sorbet a run of its own; `deferred_usable?` says whether every one held.
    def types(sites, check_later: false)
      check = @deferred.reject { |type| @usable.key?(type) }
      output, lines = run(sites.transform_values { |list| list.map { |key, node, text| [key, node, "T.reveal_type(", text] } },
                          check:)
      record(check, output)
      found = {}
      output.each_line do |line|
        next unless (match = line.match(/\A(.+\.rb):(\d+): Revealed type: `([^`]+)`/))

        key = lines[[File.expand_path(match[1], @config.app_root), match[2].to_i]]
        type = self.class.type_expression(match[3])
        found[key] = type if key && type
      end
      if check_later
        @deferred.merge(found.values)
        found
      else
        usable = self.usable(found.values.uniq)
        found.select { |_, type| usable.include?(type) }
      end
    ensure
      FileUtils.rm_rf(@dir)
    end

    # Sorbet's errors where a value is passed to a check: `sites` is { path => [[key, value node, call prefix], ...] },
    # each value written as `prefix<value>)`, and `files` define the checks. Returns { key => [message, ...] }.
    def errors(sites, files)
      output, lines = run(sites, files)
      found = Hash.new { |h, k| h[k] = [] }
      blocks(output).each do |header, detail|
        # Sorbet reports a rejected argument on the value's first line, the line after its prefix.
        key = lines[[File.expand_path(header[:path], @config.app_root), header[:line].to_i - 1]]
        next unless key && detail.any? { |text| text.include?("ErbCheck::Generated::L") }

        found[key] << Diagnostics.normalize(header[:message])
      end
      found
    ensure
      FileUtils.rm_rf(@dir)
    end

    # The types Sorbet accepts outside the scope they came from. A valid display type may still name a private
    # constant or omit generic arguments.
    def usable(types)
      fresh = types.uniq.reject { |type| @usable.key?(type) }
      if fresh.any?
        FileUtils.mkdir_p(@dir)
        output, = Open3.capture2e(*@config.sorbet, check_file(fresh), "--no-error-count", chdir: @config.app_root)
        record(fresh, output)
      end
      types.select { |type| @usable[type] }
    ensure
      FileUtils.rm_rf(@dir)
    end

    # Whether Sorbet accepted every type `types(check_later: true)` returned.
    def deferred_usable?
      usable(@deferred.to_a).size == @deferred.size
    end

    # Widen literal types, and reject Sorbet's display-only syntax (shapes, tuples, attached classes,
    # type members, etc.). Unknowns, even inside a container or union, stay unknown.
    def self.type_expression(text)
      # A literal's value can hold parentheses and quotes: skip over a quoted one whole.
      text = text.gsub(/\b(String|Integer|Float|Symbol)\((?:"(?:[^"\\]|\\.)*"|:"(?:[^"\\]|\\.)*"|[^()"]*)\)/) { Regexp.last_match(1) }
      text = text.gsub(/\b(?:TrueClass|FalseClass)\b/, "T::Boolean")
      return if text.include?("T.untyped")

      parsed = Prism.parse(text)
      return unless parsed.success?

      qualify(parsed.value.statements.body.first)
    end

    def self.qualify(node)
      case node
      when Prism::ConstantReadNode, Prism::ConstantPathNode
        name = node.full_name.delete_prefix("::")
        return if %w[T.attached_class T.self_type].include?(name)

        name == "T::Boolean" ? name : "::#{name}"
      when Prism::CallNode
        args = node.arguments&.arguments || []
        if node.receiver&.slice == "T" && %i[any nilable].include?(node.name)
          types = args.map { |arg| qualify(arg) }
          "T.#{node.name}(#{types.join(', ')})" if types.all?
        elsif node.name == :[] && node.receiver&.slice&.match?(/\AT::(?:Array|Hash|Set|Enumerable|Enumerator|Range|Class)\z/)
          types = args.map { |arg| qualify(arg) }
          "#{node.receiver.slice}[#{types.join(', ')}]" if types.all?
        end
      end
    end

    private

    def check_file(types)
      File.join(@dir, "types.rb").tap do |file|
        File.write(file, "# typed: true\n" + types.map { |type| "T.let(T.unsafe(nil), #{type})\n" }.join)
      end
    end

    # Records which of `types`, written by `check_file`, Sorbet's output rejects.
    def record(types, output)
      file = File.join(@dir, "types.rb")
      rejected = output.each_line.filter_map do |line|
        match = line.match(/\A(.+\.rb):(\d+): /)
        match[2].to_i - 2 if match && File.expand_path(match[1], @config.app_root) == file
      end
      types.each_with_index { |type, index| @usable[type] = !rejected.include?(index) }
    end

    # Writes the copies and runs Sorbet over them; returns its output and { [copy, prefix line] => key }.
    def run(sites, files = [], check: [])
      FileUtils.rm_rf(@dir)
      FileUtils.mkdir_p(@dir)
      lines = {}
      originals = []
      sites.each do |path, file_sites|
        source = File.binread(@config.path(path))
        next if file_sites.empty? || source.match?(/^# typed: ignore\b/)

        originals << path
        generated = File.join(@dir, "#{Digest::SHA256.hexdigest(path)[0, 16]}.rb")
        out = +"# typed: true\n".b
        cursor = 0
        file_sites.group_by { |_, node| node.location.start_offset }.sort_by(&:first).each do |start, group|
          next if start < cursor

          node = group.first[1]
          out << source.byteslice(cursor...start)
          out << "(" if group.size > 1
          group.each_with_index do |(key, _, prefix, text), index|
            out << "; " if index.positive?
            out << prefix.b << "\n"
            lines[[generated, out.count("\n")]] = key
            out << (text || node.slice).b << "\n)"
          end
          out << ")" if group.size > 1
          cursor = node.location.end_offset
        end
        out << source.byteslice(cursor..)
        # The first sigil wins; remove the source's old sigil, retaining line counts.
        out = out.sub(/(?<=\n)# typed: (?:ignore|false|true|strict|strong)/, "# original typed sigil")
        File.binwrite(generated, out)
      end
      return ["", {}] if lines.empty? && check.empty?

      checks = check.any? ? [check_file(check)] : []
      ignores = originals.map { |path| "--ignore=/#{path}" }
      output, = Open3.capture2e(*@config.sorbet, *ignores, "--ignore=/#{@config.output}/", *lines.keys.map(&:first).uniq,
                               *checks, *files, "--no-error-count", chdir: @config.app_root)
      [output, lines]
    end

    # Sorbet's errors, each its header match and the lines under it.
    def blocks(output)
      output.each_line(chomp: true).each_with_object([]) do |line, list|
        if (match = Diagnostics::HEADER.match(line)) && match[:code]
          list << [match, []]
        elsif list.any?
          list.last[1] << line
        end
      end
    end
  end
end
