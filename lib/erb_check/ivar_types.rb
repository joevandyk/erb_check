# frozen_string_literal: true

require "prism"

module ErbCheck
  # The controller assignments whose values Sorbet can type where they're written, and their types.
  class IvarTypes
    def initialize(config, files)
      @config = config
      @type_probe = TypeProbe.new(config, "ivar_probes")
      @sites = {} # [path, assignment offset] => [node asked about, ivars its value reads]
      files.each do |path|
        parsed = Prism.parse(File.binread(@config.path(path)))
        next unless parsed.success?

        assignments(parsed.value).each do |node|
          # A `T.let` is asked about as the whole assignment, which Sorbet still reads as the ivar's declaration;
          # its declared type holds whatever the value reads.
          @sites[[path, node.location.start_offset]] =
            declared?(node.value) ? [node, []] : [node.value, ivar_reads(node.value).map { |n| n.name.to_s }.uniq.sort]
        end
      end
    end

    # The ivars the value of an assignment the probe asks about reads; nil for one it doesn't ask about.
    def reads(path, offset) = @sites[[path, offset]]&.last

    # { [path, assignment offset] => type expression } for the values that read no ivar and Sorbet types usably.
    def types(check_later: false)
      probe(@sites.filter_map { |key, (node, reads)| [key, node, nil] if reads.empty? }, check_later:)
    end

    # The same for values that read ivars, each read standing for the type `env` gives it on one path: `requests`
    # are [path, offset, env] with env [[ivar, type], ...], and so are the keys returned.
    def types_with(requests, check_later: false)
      probe(requests.map do |path, offset, env|
        value = @sites.fetch([path, offset]).first
        [[path, offset, env], value, substitute(value, env.to_h)]
      end, check_later:)
    end

    # Whether Sorbet accepted every type returned with `check_later`.
    def deferred_usable? = @type_probe.deferred_usable?

    private

    def probe(entries, check_later:)
      @type_probe.types(entries.group_by { |key, _, _| key.first }, check_later:)
    end

    # The value's source with each ivar read replaced by a value of its type.
    def substitute(value, env)
      text = value.slice.b
      base = value.location.start_offset
      ivar_reads(value).sort_by { |n| -n.location.start_offset }.each do |read|
        from = read.location.start_offset - base
        text[from, read.location.length] = "T.let(T.unsafe(nil), #{env.fetch(read.name.to_s)})".b
      end
      text
    end

    def ivar_reads(node)
      return [node] if node.is_a?(Prism::InstanceVariableReadNode)

      node.compact_child_nodes.flat_map { |child| ivar_reads(child) }
    end

    def assignments(node)
      if node.is_a?(Prism::InstanceVariableWriteNode)
        # No nested probes: a value that writes an ivar changes what later reads see.
        return declared?(node.value) || safe_value?(node.value) ? [node] : []
      end

      node.compact_child_nodes.flat_map { |child| assignments(child) }
    end

    # `T.let(value, Type)`: Sorbet's own declaration, whose type holds whatever the value is.
    def declared?(node)
      node.is_a?(Prism::CallNode) && node.name == :let && node.receiver&.slice == "T" && node.arguments&.arguments&.size == 2
    end

    # Sorbet types locals, conditionals and blocks in their own method, so their values are as sound as any. An ivar
    # read is typed later from the flow that reaches it, except inside a block, which may run after the ivar changes.
    def safe_value?(node, in_block: false)
      return false if node.is_a?(Prism::InstanceVariableWriteNode) || node.is_a?(Prism::ReturnNode)
      return false if in_block && node.is_a?(Prism::InstanceVariableReadNode)
      # Projected ActiveRecord rows can expose columns absent from the model's nominal RBI type.
      return false if node.is_a?(Prism::CallNode) && %i[select reselect find_by_sql].include?(node.name)

      in_block ||= node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
      node.compact_child_nodes.all? { |child| safe_value?(child, in_block:) }
    end
  end
end
