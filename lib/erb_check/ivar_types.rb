# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "prism"

module ErbCheck
  # Ask Sorbet about assignment values in their original lexical and local-variable scope. The probe
  # run replaces each original file with one temporary copy; it never changes application files or
  # feeds duplicate method definitions to Sorbet. Only ordinary, reusable type expressions escape it.
  class IvarTypes
    def initialize(config, files)
      @config = config
      @files = files
    end

    def types
      return {} if @files.empty?

      dir = @config.output_path("ivar_probes")
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(dir)
      sites = {}
      originals = []
      @files.each do |path|
        source = File.binread(@config.path(path))
        next if source.match?(/^# typed: ignore\b/)

        parsed = Prism.parse(source)
        next unless parsed.success?

        nodes = assignments(parsed.value)
        next if nodes.empty?

        originals << path
        generated = File.join(dir, "#{Digest::SHA256.hexdigest(path)[0, 16]}.rb")
        out = +"# typed: true\n".b
        cursor = 0
        nodes.each do |node|
          value = node.value
          out << source.byteslice(cursor...value.location.start_offset)
          out << "T.reveal_type(\n"
          sites[[generated, out.count("\n")]] = [path, node.location.start_offset]
          out << value.slice.b << "\n)"
          cursor = value.location.end_offset
        end
        out << source.byteslice(cursor..)
        # The first sigil wins; remove the source's old sigil, retaining line counts.
        out = out.sub(/(?<=\n)# typed: (?:ignore|false|true|strict|strong)/, "# original typed sigil")
        File.binwrite(generated, out)
      end
      return {} if sites.empty?

      ignores = originals.map { |path| "--ignore=/#{path}" }
      output, = Open3.capture2e(*@config.sorbet, *ignores, *sites.keys.map(&:first).uniq,
                               "--no-error-count", chdir: @config.app_root)
      found = {}
      output.each_line do |line|
        next unless (match = line.match(/\A(.+\.rb):(\d+): Revealed type: `([^`]+)`/))

        site = sites[[File.expand_path(match[1], @config.app_root), match[2].to_i]]
        type = self.class.type_expression(match[3])
        found[site] = type if site && type
      end
      # A valid display type may still name a private constant or omit generic arguments. Ask Sorbet
      # which expressions are legal outside the controller before putting them in a template header.
      usable = validate(found.values.uniq, dir, ignores, sites.keys.map(&:first).uniq)
      found.select { |_, type| usable.include?(type) }
    ensure
      FileUtils.rm_rf(dir) if dir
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

        "::#{name}"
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

    def validate(types, dir, ignores, probes)
      return [] if types.empty?

      file = File.join(dir, "types.rb")
      File.write(file, "# typed: true\n" + types.map { |type| "T.let(T.unsafe(nil), #{type})\n" }.join)
      output, = Open3.capture2e(*@config.sorbet, *ignores, *probes, file,
                               "--no-error-count", chdir: @config.app_root)
      rejected = output.each_line.filter_map do |line|
        match = line.match(/\A(.+\.rb):(\d+): /)
        match[2].to_i - 2 if match && File.expand_path(match[1], @config.app_root) == file
      end
      types.each_with_index.filter_map { |type, index| type unless rejected.include?(index) }
    end

    def assignments(node)
      if node.is_a?(Prism::InstanceVariableWriteNode)
        # No nested probes; ivar/local receivers may depend on state that Sorbet doesn't know at the
        # actual action/callback invocation. Leave those for a future flow-sensitive probe adapter.
        return safe_value?(node.value) ? [node] : []
      end

      node.compact_child_nodes.flat_map { |child| assignments(child) }
    end

    def safe_value?(node)
      return false if node.is_a?(Prism::InstanceVariableReadNode) || node.is_a?(Prism::LocalVariableReadNode) ||
                      node.is_a?(Prism::InstanceVariableWriteNode) || node.is_a?(Prism::BlockNode) ||
                      node.is_a?(Prism::IfNode) || node.is_a?(Prism::UnlessNode) || node.is_a?(Prism::CaseNode) ||
                      node.is_a?(Prism::BeginNode) || node.is_a?(Prism::AndNode) || node.is_a?(Prism::OrNode) ||
                      node.is_a?(Prism::ReturnNode)
      # Projected ActiveRecord rows can expose columns absent from the model's nominal RBI type.
      return false if node.is_a?(Prism::CallNode) && %i[select reselect find_by_sql].include?(node.name)

      node.compact_child_nodes.all? { |child| safe_value?(child) }
    end
  end
end
