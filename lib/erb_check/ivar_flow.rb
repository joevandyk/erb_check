# frozen_string_literal: true

require "prism"
require "digest"

module ErbCheck
  # A deliberately small interpreter for controller writes, not a Ruby type inferencer. A missing
  # value means unknown, including on a branch that never assigns it. Only Sorbet supplies types.
  # States are recorded at render calls, not at the end of methods that may already have rendered.
  class IvarFlow
    State = Data.define(:values, :rendered, :returned)

    def initialize(config, snapshot, graph)
      @config, @graph = config, graph
      @controllers = snapshot.fetch("controllers").to_h { |c| [c["name"], c] }
      @trees = {}
      @digests = {}
      @records = Hash.new { |h, k| h[k] = [] }
      @valid = @graph.rendering_controllers.filter_map { |name| @controllers[name] }.select { |c| fresh?(c["ivar_flow"]) }
      files = @valid.flat_map { |c| c["ivar_flow"]["sources"].keys }.uniq
      @types = IvarTypes.new(config, files).types
      @valid.each { |controller| analyze(controller) }
    end

    # A graph edge without a modeled execution is unknown, even if another action sets the ivar.
    # Template-to-template edges and layouts currently stay untyped: a view/helper may mutate state.
    def types_for(path, controller)
      usages = @graph.usages(path).select { |u| u.controller == controller && !u.guessed }
      return {} if usages.empty?

      incoming = usages.flat_map do |usage|
        key = [controller, usage.caller]
        return {} unless @records.key?(key)

        @records[key]
      end
      join_values(incoming)
    end

    private

    def fresh?(metadata)
      metadata && metadata["sources"].all? do |path, digest|
        file = @config.path(path)
        File.file?(file) && (@digests[file] ||= Digest::SHA256.file(file).hexdigest) == digest
      end
    end

    def analyze(controller)
      @controller = controller
      @metadata = controller.fetch("ivar_flow")
      @memo = {}
      controller["actions"].each do |action|
        @stack = []
        implicit = [controller["name"], "#{controller['name']}##{action}"]
        @records[implicit] # An empty list is a proven unreachable implicit render.
        callbacks = @metadata["callbacks"]
        states = [state]
        callbacks.reject { |c| c["kind"] == "after" }.each do |callback|
          applies = applicability(callback, action)
          next if applies == false

          if callback["kind"] == "around"
            # Nothing before an unknown around callback survives its pre-yield code. If it yields,
            # subsequent callbacks/actions execute from unknown state; Rails performs even implicit
            # rendering inside that yield, before the wrapper resumes. The wrapper's own renders are
            # unmodeled edges, so they cannot borrow these action facts.
            states = states.map { |s| state({}, s.rendered, s.returned) }
            next
          end

          # Arbitrary predicate execution can write ivars. Model symbol predicates for their effects;
          # unknown blocks clear facts. Both the skipped and taken paths remain possible.
          %w[if unless].each do |kind|
            callback.fetch(kind).reject { |c| c.key?("actions") }.each do |condition|
              states = invoke(condition["method"], states)
            end
          end
          taken = invoke(callback["method"], states)
          states = merge(applies.nil? ? states + taken : taken)
          states = states.reject(&:rendered).map { |s| state(s.values) }
        end
        invoke(action, states).each do |s|
          @records[implicit] << s.values unless s.rendered
        end
      end
    end

    def applicability(callback, action)
      unknown = false
      %w[if unless].each do |kind|
        callback.fetch(kind).each do |condition|
          if condition.key?("actions")
            matches = condition["actions"].include?(action)
            return false if kind == "if" ? !matches : matches
          else
            unknown = true
          end
        end
      end
      unknown ? nil : true
    end

    def definition(name)
      location = @metadata["methods"][name]
      return unless location

      file, line = location
      definitions = (@trees[file] ||= begin
        found = {}
        walk(Prism.parse_file(@config.path(file)).value) do |node|
          next unless node.is_a?(Prism::DefNode) && node.receiver.nil?

          key = [node.name.to_s, node.location.start_line]
          found[key] = found.key?(key) ? nil : node
        end
        found
      end)
      node = definitions[[name, line]]
      [file, node] if node
    end

    def invoke(name, states)
      key = [name, states]
      return @memo[key] if @memo.key?(key)

      found = name && definition(name)
      return states.map { |s| state({}, s.rendered, s.returned) } unless found && !@stack.include?(name)

      file, node = found
      @stack << name
      previous = @file
      @file = file
      result = execute(node.body, states.map { |s| state(s.values, s.rendered) })
      @file = previous
      @stack.pop
      @memo[key] = result.map { |s| state(s.values, s.rendered) }
    end

    def execute(node, states)
      return states unless node

      stopped, active = states.partition(&:returned)
      return states if active.empty?

      result = case node
      when Prism::StatementsNode
        node.body.reduce(active) { |list, child| execute(child, list) }
      when Prism::InstanceVariableWriteNode
        execute(node.value, active).map do |s|
          next s if s.returned

          value = @types[[@file, node.location.start_offset]]
          state(s.values.merge(node.name.to_s => value), s.rendered, s.returned)
        end
      when Prism::IfNode, Prism::UnlessNode
        tested = execute(node.predicate, active)
        other = node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause
        truthy, falsey = branches(node.predicate, tested)
        truthy, falsey = falsey, truthy if node.is_a?(Prism::UnlessNode)
        merge(execute(node.statements, truthy) + execute(other, falsey))
      when Prism::ElseNode
        execute(node.statements, active)
      when Prism::AndNode, Prism::OrNode
        left = execute(node.left, active)
        merge(left + execute(node.right, left))
      when Prism::ReturnNode
        execute(node.arguments, active).map { |s| state(s.values, s.rendered, true) }
      when Prism::CallNode
        call(node, active)
      when Prism::BeginNode, Prism::WhileNode, Prism::UntilNode, Prism::ForNode, Prism::CaseNode,
           Prism::CaseMatchNode, Prism::MultiWriteNode, Prism::InstanceVariableOrWriteNode,
           Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableOperatorWriteNode,
           Prism::YieldNode, Prism::SuperNode, Prism::ForwardingSuperNode,
           Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::LambdaNode, Prism::DefinedNode
        unknown(node, active)
      else
        node.compact_child_nodes.reduce(active) { |list, child| execute(child, list) }
      end
      merge(stopped + result)
    end

    def call(node, states)
      return unknown(node, states) if node.block

      states = execute(node.receiver, states)
      states = execute(node.arguments, states)
      stopped, states = states.partition(&:returned)
      merge(stopped + dispatch(node, states))
    end

    def dispatch(node, states)
      return unknown(node, states) if node.receiver.is_a?(Prism::LocalVariableReadNode) ||
                                      contains?(node.arguments, Prism::SelfNode)
      return states unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)

      case node.name
      when :render, :render_to_string
        states = states.reject(&:rendered) if node.name == :render
        key = [@controller["name"], "#{@config.path(@file)}:#{node.location.start_line}"]
        @records[key].concat(states.map(&:values))
        states.map { |s| state(s.values, s.rendered || node.name == :render, s.returned) }
      when :redirect_to, :redirect_back, :head
        states.map { |s| state(s.values, true, s.returned) }
      when :raise, :fail
        []
      else
        invoke(node.name.to_s, states)
      end
    end

    def unknown(node, states)
      # A render inside unsupported control flow contributes an unknown path. Preserve that fact even
      # when a later supported assignment recovers useful facts for the action's implicit render.
      walk(node) do |child|
        next unless child.is_a?(Prism::CallNode) && %i[render render_to_string].include?(child.name)

        @records[[@controller["name"], "#{@config.path(@file)}:#{child.location.start_line}"]] << {}
      end
      result = states.map { |s| state({}, s.rendered, s.returned) }
      result += states.map { |s| state({}, s.rendered, true) } if contains?(node, Prism::ReturnNode)
      result
    end

    def branches(predicate, states)
      return [states, []] if predicate.is_a?(Prism::TrueNode)
      return [[], states] if predicate.is_a?(Prism::FalseNode) || predicate.is_a?(Prism::NilNode)

      # Don't carry a nullable type past a guard we haven't proved. In particular, missing guard
      # analysis must not create a nil error after `return unless @order` or `@order.present?`.
      reads = []
      walk(predicate) { |n| reads << n.name.to_s if n.is_a?(Prism::InstanceVariableReadNode) }
      widened = states.map { |s| state(s.values.reject { |name, _| reads.include?(name) }, s.rendered, s.returned) }
      [widened, widened]
    end

    def contains?(node, klass)
      node && (node.is_a?(klass) || node.compact_child_nodes.any? { |child| contains?(child, klass) })
    end

    def state(values = {}, rendered = false, returned = false)
      State.new(values:, rendered:, returned:)
    end

    def merge(states)
      states.group_by { |s| [s.rendered, s.returned] }.map do |(rendered, returned), group|
        state(join_values(group.map(&:values)), rendered, returned)
      end
    end

    def join_values(values)
      return {} if values.empty?

      values.first.keys.each_with_object({}) do |name, result|
        types = values.map { |v| v[name] }
        next if types.any?(&:nil?)

        types = types.uniq.sort
        result[name] = types.size == 1 ? types.first : "T.any(#{types.join(', ')})"
      end
    end

    def walk(node, &block)
      yield node
      node.compact_child_nodes.each { |child| walk(child, &block) }
    end
  end
end
