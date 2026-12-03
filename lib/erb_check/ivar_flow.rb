# frozen_string_literal: true

require "prism"
require "digest"

module ErbCheck
  # A deliberately small interpreter for controller writes, not a Ruby type inferencer. A missing
  # value means unknown, including on a branch that never assigns it. Only Sorbet supplies types.
  # States are recorded at render calls, not at the end of methods that may already have rendered.
  class IvarFlow
    # `written`: the ivars the path may have written, or ALL when that's unbounded.
    State = Data.define(:values, :rendered, :returned, :written)
    ALL = :all

    # Library calls that write or remove ivars, or run code chosen at runtime (by name, on self, or
    # Devise's helpers setting @current_<scope>). Every other method outside the app is assumed to
    # leave the controller's ivars alone.
    DYNAMIC = %i[
      send public_send __send__ method public_method instance_variable_set remove_instance_variable
      instance_exec instance_eval class_eval module_eval eval tap then yield_self try try!
      sign_in sign_out sign_out_all_scopes bypass_sign_in
    ].to_set.freeze

    # Assignments the flow ran whose value Sorbet was asked about and couldn't type:
    # { [controller, ivar] => Set of [file, line, value] }.
    attr_reader :untyped_writes

    # Sorbet runs that type values reading other ivars (`@shop = @organization.shop`), each from the types the
    # previous pass found; a chain longer than this stays untyped past its end.
    PASSES = 3

    # The layout ivars read as nil on the render paths that never assign them: { controller => [ivar] }.
    attr_reader :assumed_nil

    # `view_writes` are the ivars a template or view helper may write, which a partial can't take from the
    # template that renders it; nil when a view may write any. A layout follows the page it's rendered with:
    # `page_writes` is each template's own writes ({ ivar => literal's type, or nil when it can't be typed }), and
    # `nested_writes` the ivars a helper or a template rendered by a template may write.
    def initialize(config, snapshot, graph, view_writes: Set.new, page_writes: {}, nested_writes: Set.new)
      @config, @graph = config, graph
      @view_writes = view_writes
      @page_writes = page_writes
      @nested_writes = nested_writes
      @controllers = snapshot.fetch("controllers").to_h { |c| [c["name"], c] }
      @trees = {}
      @digests = {}
      @assumed_nil = {}
      @valid = @graph.rendering_controllers.filter_map { |name| @controllers[name] }.select { |c| fresh?(c["ivar_flow"]) }
      files = @valid.flat_map { |c| c["ivar_flow"]["sources"].keys }.uniq
      @probe = IvarTypes.new(config, files)
      # Sorbet checks each pass's types in the next pass's run. A pass may then use a type Sorbet later rejects, so
      # when one is rejected the flow runs again, checking every type before using it.
      infer(check_later: true) || infer(check_later: false)
    end

    # A graph edge without a modeled execution is unknown, even if another action sets the ivar. A template
    # rendered by a template has what its renderer has, and a layout what every render of its controller has in
    # common, less the ivars a view or helper may write.
    def types_for(path, controller, seen = [])
      usages = @graph.usages(path).select { |u| u.controller == controller && !u.guessed }
      return {} if usages.empty? || seen.include?(path)

      incoming = usages.flat_map do |usage|
        key = [controller, usage.caller]
        if @records.key?(key)
          @records[key]
        elsif (renderer = usage.caller[/\A(.+\.h?erb):\d+\z/, 1])
          [viewed(types_for(renderer, controller, seen + [path]))]
        elsif usage.caller == "#{controller} layout"
          [layout_values(controller)]
        else
          return {}
        end
      end
      join_values(incoming)
    end

    private

    # Returns whether every type the flow used was usable.
    def infer(check_later:)
      @types = @probe.types(check_later:)
      # Every key below is [controller, ...]; `@owned` lists each controller's, so analyzing it again drops them.
      @owned = Hash.new { |h, k| h[k] = Set.new }
      @records = Hash.new { |h, k| @owned[k.first] << k; h[k] = [] }
      @written = Hash.new { |h, k| @owned[k.first] << k; h[k] = [] } # beside each record, what its state may have written
      @untyped_writes = Hash.new { |h, k| @owned[k.first] << k; h[k] = Set.new }
      # controller name => { [file, offset, env] its analysis looked up and didn't find => the assignment }
      @requests = {}
      @asked = Set.new
      @valid.each { |controller| analyze(controller) }
      # A controller's analysis reads only its own code and the types, so after a pass only the controllers that
      # looked up a newly typed value can change. The others only learn which of their lookups Sorbet couldn't type.
      PASSES.times do
        pending = @requests.values.flat_map(&:keys).to_set - @asked
        break if pending.empty?

        @asked.merge(pending)
        found = @probe.types_with(pending.to_a, check_later:)
        @types.merge!(found)
        @valid.each do |controller|
          answered = @requests[controller["name"]].slice(*pending)
          if answered.keys.any? { |key| found.key?(key) }
            analyze(controller)
          else
            answered.each_value { |ivar, write| @untyped_writes[[controller["name"], ivar]] << write }
          end
        end
      end
      @probe.deferred_usable?
    end

    def viewed(values)
      @view_writes ? values.except(*@view_writes) : {}
    end

    # What every page the controller renders in a layout leaves when the layout runs, when the flow ran every
    # render in its code: the ivars the controller set, and those the page itself assigns a literal.
    def layout_values(name)
      (@layout_values ||= {})[name] ||= begin
        sites = layout_sites(name) if @view_writes
        sites ? layout_join(name, layout_renders(name, sites)) : {}
      end
    end

    # [values, written] for each page render in a layout: implicit renders of actions with a template, and
    # render calls that can use one.
    def layout_renders(name, sites)
      @records.flat_map do |key, list|
        controller, caller = key
        next [] unless controller == name && (sites.include?(caller) || @graph.implicitly_rendered?(caller))

        pages = @graph.pages(name, caller)
        list.each_with_index.flat_map do |values, i|
          written = @written[key][i]
          # A render whose page erb_check can't see may have run any view's writes.
          next [[values.except(*@view_writes), ALL]] if pages.empty?

          pages.map do |page|
            writes = @page_writes.fetch(page, {})
            unknown = writes.select { |_, type| type.nil? }.keys + @nested_writes.to_a
            [values.merge(writes.compact).except(*unknown), wrote(written, writes.keys + @nested_writes.to_a)]
          end
        end
      end
    end

    # An ivar a render path never wrote reads as nil there: Ruby's unassigned ivar. Only for a controller whose every
    # layout render the flow reached (`layout_sites`), and only for an ivar some path assigns a typed value.
    def layout_join(name, renders)
      names = renders.flat_map { |values, _| values.keys }.uniq
      filled = renders.map do |values, written|
        next values if written == ALL

        values.merge(names.reject { |n| values.key?(n) || written.include?(n) }.to_h { |n| [n, "::NilClass"] })
      end
      joined = join_values(filled)
      plain = join_values(renders.map(&:first))
      nils = joined.keys.reject { |n| plain[n] == joined[n] }
      (@assumed_nil[name] = nils) if nils.any?
      joined
    end

    # The render calls in the controller's code that can render a layout, or nil when the flow didn't run one.
    def layout_sites(name)
      metadata = @controllers[name]["ivar_flow"] or return
      sites = Set.new
      metadata["sources"].each_key do |file|
        walk(Prism.parse_file(@config.path(file)).value) do |n|
          next unless n.is_a?(Prism::CallNode) && %i[render render_to_string].include?(n.name) &&
                      (n.receiver.nil? || n.receiver.is_a?(Prism::SelfNode)) && layout?(n)

          site = "#{@config.path(file)}:#{n.location.start_line}"
          return unless @records.key?([name, site])

          sites << site
        end
      end
      sites
    end

    # Whether a controller's render can render a layout: not a partial, data or text, nor `layout: false`.
    def layout?(call)
      options = (call.arguments&.arguments || []).select { |arg| arg.is_a?(Prism::KeywordHashNode) }.flat_map(&:elements)
      options.none? do |el|
        next false unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

        key = el.key.unescaped
        %w[partial json xml plain body html js].include?(key) || (key == "layout" && el.value.is_a?(Prism::FalseNode))
      end
    end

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
      @effects = Hash.new { |h, k| h[k] = {}.compare_by_identity }
      @assignments = {}
      name = controller["name"]
      @owned.delete(name)&.each { |key| [@records, @written, @untyped_writes].each { |found| found.delete(key) } }
      @requests[name] = {}
      controller["actions"].each do |action|
        @stack = []
        implicit = [controller["name"], "#{controller['name']}##{action}"]
        @records[implicit] # An empty list is a proven unreachable implicit render.
        callbacks = @metadata["callbacks"]
        # An app initializer can set ivars before any callback runs.
        states = [state({}, false, false, @metadata["methods"].key?("initialize") ? ALL : Set.new)]
        callbacks.reject { |c| c["kind"] == "after" }.each do |callback|
          applies = applicability(callback, action)
          next if applies == false

          if callback["kind"] == "around"
            # Nothing before an unknown around callback survives its pre-yield code. If it yields,
            # subsequent callbacks/actions execute from unknown state; Rails performs even implicit
            # rendering inside that yield, before the wrapper resumes. The wrapper's own renders are
            # unmodeled edges, so they cannot borrow these action facts.
            states = states.map { |s| state({}, s.rendered, s.returned, ALL) }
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
          states = states.reject(&:rendered).map { |s| state(s.values, false, false, s.written) }
        end
        invoke(action, states).each do |s|
          next if s.rendered

          @records[implicit] << s.values
          @written[implicit] << s.written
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
      node = definitions(file)[[name, line]]
      [file, node] if node
    end

    def definitions(file)
      @trees[file] ||= begin
        found = {}
        walk(Prism.parse_file(@config.path(file)).value) do |node|
          next unless node.is_a?(Prism::DefNode) && node.receiver.nil?

          key = [node.name.to_s, node.location.start_line]
          found[key] = found.key?(key) ? nil : node
        end
        found
      end
    end

    # What `super` in `name` can reach: every other app definition of it, or none for a library method.
    def supers(name)
      current = definition(name)&.last
      @metadata["sources"].keys.flat_map do |file|
        definitions(file).filter_map { |(found, _), node| node if found == name && node && !node.equal?(current) }
      end
    end

    def invoke(name, states)
      key = [name, states]
      return @memo[key] if @memo.key?(key)

      return states if library?(name)

      found = name && definition(name)
      return states.map { |s| state({}, s.rendered, s.returned, ALL) } unless found && !@stack.include?(name)

      file, node = found
      @stack << name
      previous = @file
      @file = file
      result = execute(node.body, states.map { |s| state(s.values, s.rendered, false, s.written) })
      @file = previous
      @stack.pop
      @memo[key] = result.map { |s| state(s.values, s.rendered, false, s.written) }
    end

    def execute(node, states)
      return states unless node

      stopped, active = states.partition(&:returned)
      return states if active.empty?

      result = case node
      when Prism::StatementsNode
        node.body.reduce(active) { |list, child| execute(child, list) }
      when Prism::InstanceVariableWriteNode
        reads = @probe.reads(@file, node.location.start_offset)
        # A value that can write an ivar it reads may read it before or after the write.
        reads = nil if reads&.any? && !((found = effects(node.value)) && (found.last & reads).empty?)
        execute(node.value, active).map do |s|
          next s if s.returned

          value = assigned(node, reads, s.values)
          state(s.values.merge(node.name.to_s => value), s.rendered, s.returned, wrote(s.written, [node.name.to_s]))
        end
      when Prism::IfNode, Prism::UnlessNode
        other = node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause
        truthy, falsey = test(node.predicate, active)
        truthy, falsey = falsey, truthy if node.is_a?(Prism::UnlessNode)
        merge(execute(node.statements, truthy) + execute(other, falsey))
      when Prism::ElseNode
        execute(node.statements, active)
      when Prism::AndNode
        truthy, falsey = test(node.left, active)
        merge(falsey + execute(node.right, truthy))
      when Prism::OrNode
        truthy, falsey = test(node.left, active)
        merge(truthy + execute(node.right, falsey))
      when Prism::ReturnNode
        execute(node.arguments, active).map { |s| state(s.values, s.rendered, true, s.written) }
      when Prism::CallNode
        call(node, active)
      when Prism::BeginNode
        node.ensure_clause || contains?(node, Prism::RetryNode) ? unknown(node, active) : rescued(node, active)
      when Prism::WhileNode, Prism::UntilNode, Prism::ForNode, Prism::CaseNode,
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

    # `begin ... rescue ... else ... end`. A rescue can start anywhere in the body, so it runs from the state the
    # body began with, less every ivar the body may write.
    def rescued(node, states)
      body = execute(node.else_clause, execute(node.statements, states))
      return body unless node.rescue_clause

      writes = effects(node.statements)&.last
      start = states.map { |s| state(writes ? s.values.except(*writes) : {}, s.rendered, s.returned, wrote(s.written, writes)) }
      clause = node.rescue_clause
      rescues = []
      while clause
        # `rescue => @error` writes the ivar.
        reference = clause.reference
        entered = reference && !reference.is_a?(Prism::LocalVariableTargetNode) ? unknown(reference, start) : start
        rescues.concat(execute(clause.statements, entered))
        clause = clause.subsequent
      end
      merge(body + rescues)
    end

    # The type Sorbet gave the assigned value, where the ivars it reads have the types `values` gives them. A value
    # Sorbet was asked about and couldn't type is recorded for `report`.
    def assigned(node, reads, values)
      return if reads.nil?

      if reads.empty?
        key = [@file, node.location.start_offset]
      else
        env = reads.map { |name| [name, values[name]] }
        return if env.any? { |_, type| type.nil? }

        key = [@file, node.location.start_offset, env]
      end
      write = [@file, node.location.start_line, node.value.slice]
      unless @types.key?(key) || @asked.include?(key) || reads.empty?
        @requests[@controller["name"]][key] ||= [node.name.to_s, write]
      end
      type = @types[key]
      @untyped_writes[[@controller["name"], node.name.to_s]] << write if type.nil? && (reads.empty? || @asked.include?(key))
      type
    end

    def call(node, states)
      return respond(node, states) if respond?(node)
      return unknown(node, states) if node.block

      states = execute(node.receiver, states)
      states = execute(node.arguments, states)
      stopped, states = states.partition(&:returned)
      merge(stopped + dispatch(node, states))
    end

    # `respond_to do |format| format.html { ... }; format.json; end` evaluates every format's arguments,
    # then runs the matching format's block, or none and falls through. No match raises.
    def respond?(node)
      block = node.block
      return false unless node.name == :respond_to && node.receiver.nil? && !node.arguments &&
                          block.is_a?(Prism::BlockNode) && block.body.is_a?(Prism::StatementsNode)

      params = block.parameters&.parameters
      return false unless params && params.requireds.size == 1 && params.requireds.first.is_a?(Prism::RequiredParameterNode) &&
                          params.optionals.empty? && params.rest.nil? && params.posts.empty?

      collector = params.requireds.first.name
      block.body.body.all? do |format|
        format.is_a?(Prism::CallNode) && format.receiver.is_a?(Prism::LocalVariableReadNode) &&
          format.receiver.name == collector && (format.block.nil? || format.block.is_a?(Prism::BlockNode)) &&
          !contains?(format.block, Prism::NextNode) && !contains?(format.block, Prism::BreakNode)
      end
    end

    def respond(node, states)
      formats = node.block.body.body
      states = formats.reduce(states) { |list, format| execute(format.arguments, list) }
      merge(formats.flat_map { |format| format.block ? execute(format.block.body, states) : states })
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
        @written[key].concat(states.map(&:written))
        states.map { |s| state(s.values, s.rendered || node.name == :render, s.returned, s.written) }
      when :redirect_to, :redirect_back, :redirect_back_or_to, :head, :send_data, :send_file, :send_stream
        states.map { |s| state(s.values, true, s.returned, s.written) }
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

        key = [@controller["name"], "#{@config.path(@file)}:#{child.location.start_line}"]
        @records[key] << {}
        @written[key] << ALL
      end
      found = effects(node)
      result = states.map { |s| state(forget(s.values, found), s.rendered, s.returned, wrote(s.written, found&.last)) }
      result += result.map { |s| state(s.values, s.rendered, true, s.written) } if contains?(node, Prism::ReturnNode)
      result
    end

    # Split states on a condition. Narrow only where Ruby guarantees it: @x isn't nil on the side where
    # `@x`, `@x.present?`, `@x&.m`, `!@x.nil?` or `!@x.blank?` held.
    def test(node, states)
      case node
      when Prism::TrueNode then [states, []]
      when Prism::FalseNode, Prism::NilNode then [[], states]
      when Prism::ParenthesesNode
        body = node.body
        return guess(node, states) unless body.is_a?(Prism::StatementsNode) && body.body.size == 1

        test(body.body.first, states)
      when Prism::AndNode
        truthy, falsey = test(node.left, states)
        right_truthy, right_falsey = test(node.right, truthy)
        [right_truthy, merge(falsey + right_falsey)]
      when Prism::OrNode
        truthy, falsey = test(node.left, states)
        right_truthy, right_falsey = test(node.right, falsey)
        [merge(truthy + right_truthy), right_falsey]
      when Prism::InstanceVariableReadNode
        [non_nil(states, node.name.to_s), states]
      when Prism::CallNode
        return test(node.receiver, states).reverse if node.name == :! && node.receiver && !node.arguments
        return guess(node, states) unless node.receiver.is_a?(Prism::InstanceVariableReadNode) && !node.block

        name = node.receiver.name.to_s
        if node.safe_navigation? || (node.name == :present? && !node.arguments)
          tested = forget_reads(execute(node, states), node.arguments)
          [non_nil(tested, name), tested]
        elsif %i[nil? blank?].include?(node.name) && !node.arguments
          tested = execute(node, states)
          [tested, non_nil(tested, name)]
        else
          guess(node, states)
        end
      else
        guess(node, states)
      end
    end

    # A condition we can't read may still guard an ivar it reads (`return if order_missing?`), so a
    # nilable or union type it reads doesn't survive it on either side.
    def guess(node, states)
      tested = forget_reads(execute(node, states), node)
      [tested, tested]
    end

    def forget_reads(states, node)
      return states unless node

      found = effects(node)
      found &&= [found.first, Set.new]
      states.map { |s| state(forget(s.values, found), s.rendered, s.returned, s.written) }
    end

    def forget(values, found)
      return {} unless found

      reads, writes = found
      values.reject { |name, type| writes.include?(name) || (reads.include?(name) && union(type).size > 1) }
    end

    def non_nil(states, name)
      states.map do |s|
        next s if s.returned || !s.values.key?(name)

        members = union(s.values[name]) - ["::NilClass"]
        values = s.values.except(name)
        values[name] = type(members) unless members.empty?
        state(values, s.rendered, s.returned, s.written)
      end
    end

    def type(members)
      members = members.uniq.sort
      others = members - ["::NilClass"]
      inner = others.size == 1 ? others.first : "T.any(#{others.join(', ')})"
      others.size == members.size ? inner : "T.nilable(#{inner})"
    end

    def union(type)
      (@unions ||= {})[type] ||= begin
        members = lambda do |node|
          if node.is_a?(Prism::CallNode) && node.receiver&.slice == "T" && %i[any nilable].include?(node.name)
            node.arguments.arguments.flat_map { |arg| members.(arg) } + (node.name == :nilable ? ["::NilClass"] : [])
          else
            [node.slice]
          end
        end
        members.(Prism.parse(type).value.statements.body.first).uniq.sort
      end
    end

    # Ivars a node may read and write, itself or through app methods it calls; nil when unbounded.
    def effects(node, seen = nil, method = @stack.last)
      # The same for every call within one controller, which re-reads the same values and conditions on every path.
      return (@effects[method][node] ||= [effects(node, Set.new, method)]).first if seen.nil?

      reads, writes = Set.new, Set.new
      harmless_self = {}.compare_by_identity
      walk(node) do |n|
        case n
        when Prism::InstanceVariableReadNode
          reads << n.name.to_s
        when Prism::LocalVariableReadNode
          # `user = @user = User.find_by(...)` makes a test of `user` a test of @user.
          next unless method && !seen.include?("local #{method} #{n.name}")

          seen << "local #{method} #{n.name}"
          assignments(method, n.name).each do |value|
            found_reads, found_writes = effects(value, seen, method)
            return nil unless found_reads

            reads.merge(found_reads).merge(found_writes)
          end
        when Prism::InstanceVariableWriteNode, Prism::InstanceVariableTargetNode
          writes << n.name.to_s
        when Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode,
             Prism::InstanceVariableOperatorWriteNode
          reads << n.name.to_s
          writes << n.name.to_s
        when Prism::DefNode
          return nil unless n.equal?(node)
        when Prism::SuperNode, Prism::ForwardingSuperNode
          return nil unless method

          next if seen.include?("super #{method}")

          seen << "super #{method}"
          supers(method).each do |found|
            found_reads, found_writes = effects(found, seen, method)
            return nil unless found_writes

            reads.merge(found_reads)
            writes.merge(found_writes)
          end
        when Prism::SelfNode
          # self handed to another object can be written through.
          return nil unless harmless_self.key?(n)
        when Prism::BlockArgumentNode
          # `&handler` may be a closure created elsewhere that writes ivars.
          return nil unless n.expression.nil? || n.expression.is_a?(Prism::SymbolNode)
        when Prism::CallNode
          receiver = n.receiver
          if receiver.is_a?(Prism::ConstantReadNode) && receiver.name == :T
            # T.bind(self, ...) and T.cast are no-ops at runtime.
            n.arguments&.arguments&.each { |arg| harmless_self[arg] = true }
            next
          end
          harmless_self[receiver] = true if receiver.is_a?(Prism::SelfNode)
          # A local can hold a closure that writes ivars, or self (when its assignment reads self, the
          # local's read is already unbounded; an app method's name is checked as a call on self).
          local = receiver.is_a?(Prism::LocalVariableReadNode)
          return nil if local && n.name == :call
          next unless receiver.nil? || receiver.is_a?(Prism::SelfNode) || (local && @metadata["methods"].key?(n.name.to_s))

          name = n.name.to_s
          next if library?(name) || seen.include?(name)

          seen << name
          found = definition(name) or return nil
          found_reads, found_writes = effects(found.last, seen, name)
          return nil unless found_writes

          reads.merge(found_reads)
          writes.merge(found_writes)
        end
      end
      [reads, writes]
    end

    # The values a method assigns to a local; a multiple assignment's whole right-hand side.
    def assignments(method, name)
      @assignments[[method, name]] ||= local_values(method, name)
    end

    def local_values(method, name)
      found = definition(method)&.last
      return [] unless found

      values = []
      walk(found) do |n|
        values << n.value if n.is_a?(Prism::LocalVariableWriteNode) && n.name == name
        values << n.value if n.is_a?(Prism::MultiWriteNode) && contains_local?(n, name)
      end
      values
    end

    def contains_local?(node, name)
      (node.is_a?(Prism::LocalVariableTargetNode) && node.name == name) ||
        node.compact_child_nodes.any? { |child| contains_local?(child, name) }
    end

    # A method defined outside the app (Rails, a gem) that isn't an action, a dynamic call, or one an
    # app-defined method_missing could answer.
    def library?(name)
      methods = @metadata["methods"]
      name && !methods.key?(name) && !methods.key?("method_missing") && !DYNAMIC.include?(name.to_sym) &&
        !@controller["actions"].include?(name)
    end

    def contains?(node, klass)
      node && (node.is_a?(klass) || node.compact_child_nodes.any? { |child| contains?(child, klass) })
    end

    def state(values = {}, rendered = false, returned = false, written = Set.new)
      State.new(values:, rendered:, returned:, written:)
    end

    # `written` plus `names`; ALL when either is unbounded (nil names).
    def wrote(written, names)
      written == ALL || names.nil? ? ALL : written | names
    end

    def merge(states)
      # One state merges to itself unless it holds an unknown value, which joining drops.
      return states if states.size < 2 && states.none? { |s| s.values.value?(nil) }

      states.group_by { |s| [s.rendered, s.returned] }.map do |(rendered, returned), group|
        written = group.map(&:written).reduce { |a, b| a == ALL || b == ALL ? ALL : a | b }
        state(join_values(group.map(&:values)), rendered, returned, written)
      end
    end

    def join_values(values)
      return {} if values.empty?

      values.first.keys.each_with_object({}) do |name, result|
        types = values.map { |v| v[name] }
        next if types.any?(&:nil?)

        types = types.uniq
        result[name] = types.size == 1 ? types.first : type(types.flat_map { |type| union(type) })
      end
    end

    def walk(node, &block)
      yield node
      node.compact_child_nodes.each { |child| walk(child, &block) }
    end
  end
end
