# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "prism"

module ErbCheck
  # Asks Sorbet the type of Ruby values in their original lexical and local-variable scope. The run replaces each
  # file holding a value with one temporary copy that wraps the value in T.reveal_type; it never changes application
  # files or feeds duplicate method definitions to Sorbet. Only ordinary, reusable type expressions come out.
  class TypeProbe
    def initialize(config, dir_name)
      @config = config
      @dir = config.output_path(dir_name)
    end

    # `sites` is { app-relative path => [[key, value node], ...] }, the nodes parsed from the file as it is on disk.
    # Returns { key => type expression } for the values Sorbet types with an expression usable anywhere.
    def types(sites)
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
        file_sites.sort_by { |_, node| node.location.start_offset }.each do |key, node|
          next if node.location.start_offset < cursor

          out << source.byteslice(cursor...node.location.start_offset)
          out << "T.reveal_type(\n"
          lines[[generated, out.count("\n")]] = key
          out << node.slice.b << "\n)"
          cursor = node.location.end_offset
        end
        out << source.byteslice(cursor..)
        # The first sigil wins; remove the source's old sigil, retaining line counts.
        out = out.sub(/(?<=\n)# typed: (?:ignore|false|true|strict|strong)/, "# original typed sigil")
        File.binwrite(generated, out)
      end
      return {} if lines.empty?

      ignores = originals.map { |path| "--ignore=/#{path}" }
      output, = Open3.capture2e(*@config.sorbet, *ignores, *lines.keys.map(&:first).uniq,
                               "--no-error-count", chdir: @config.app_root)
      found = {}
      output.each_line do |line|
        next unless (match = line.match(/\A(.+\.rb):(\d+): Revealed type: `([^`]+)`/))

        key = lines[[File.expand_path(match[1], @config.app_root), match[2].to_i]]
        type = self.class.type_expression(match[3])
        found[key] = type if key && type
      end
      usable = self.usable(found.values.uniq)
      found.select { |_, type| usable.include?(type) }
    ensure
      FileUtils.rm_rf(@dir)
    end

    # The types Sorbet accepts outside the scope they came from. A valid display type may still name a private
    # constant or omit generic arguments.
    def usable(types)
      return [] if types.empty?

      FileUtils.mkdir_p(@dir)
      file = File.join(@dir, "types.rb")
      File.write(file, "# typed: true\n" + types.map { |type| "T.let(T.unsafe(nil), #{type})\n" }.join)
      output, = Open3.capture2e(*@config.sorbet, file, "--no-error-count", chdir: @config.app_root)
      rejected = output.each_line.filter_map do |line|
        match = line.match(/\A(.+\.rb):(\d+): /)
        match[2].to_i - 2 if match && File.expand_path(match[1], @config.app_root) == file
      end
      types.each_with_index.filter_map { |type, index| type unless rejected.include?(index) }
    ensure
      FileUtils.rm_f(file) if file
    end

    # Widen literal types, and reject Sorbet's display-only syntax (shapes, tuples, attached classes,
    # type members, etc.). Unknowns, even inside a container or union, stay unknown.
    def self.type_expression(text)
      text = text.gsub(/\b(?:String|Integer|Float|Symbol)\([^()]*\)/) { |s| s.split("(").first }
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
  end
end
