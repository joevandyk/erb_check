# frozen_string_literal: true

require "prism"

module ErbCheck
  # The controller assignments whose values Sorbet can type where they're written, and their types.
  class IvarTypes
    # The assignments asked about, as [path, assignment offset]: those `types` leaves out, Sorbet couldn't type.
    attr_reader :probed

    def initialize(config, files)
      @config = config
      @files = files
      @probed = Set.new
    end

    # { [path, assignment offset] => type expression } for the assignments Sorbet types usably.
    def types
      sites = @files.each_with_object({}) do |path, found|
        parsed = Prism.parse(File.binread(@config.path(path)))
        next unless parsed.success?

        # A `T.let` is asked about as the whole assignment, which Sorbet still reads as the ivar's declaration.
        found[path] = assignments(parsed.value).map do |node|
          [[path, node.location.start_offset], declared?(node.value) ? node : node.value]
        end
        @probed.merge(found[path].map(&:first))
      end
      TypeProbe.new(@config, "ivar_probes").types(sites)
    end

    private

    def assignments(node)
      if node.is_a?(Prism::InstanceVariableWriteNode)
        # No nested probes; ivar/local receivers may depend on state that Sorbet doesn't know at the
        # actual action/callback invocation. Leave those for a future flow-sensitive probe adapter.
        return declared?(node.value) || safe_value?(node.value) ? [node] : []
      end

      node.compact_child_nodes.flat_map { |child| assignments(child) }
    end

    # `T.let(value, Type)`: Sorbet's own declaration, whose type holds whatever the value is.
    def declared?(node)
      node.is_a?(Prism::CallNode) && node.name == :let && node.receiver&.slice == "T" && node.arguments&.arguments&.size == 2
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
