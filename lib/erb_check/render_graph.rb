# frozen_string_literal: true

require "prism"
require "set"

module ErbCheck
  # Which controllers render each template, and with which locals, from the literal render calls in the
  # app's Ruby and templates, resolved the way Rails resolves them: a name without a slash through the
  # rendering controller's lookup prefixes, an action's template implicitly, a layout for every controller
  # that uses it. A call whose target isn't a literal is recorded as unresolved.
  class RenderGraph
    # A template reached from `caller` (a template path or Ruby file:line), rendered for `controller`, given
    # `locals` (nil when the call's locals aren't literal). `guessed` when it comes from a template nobody
    # renders, checked as its directory's controller.
    Usage = Data.define(:controller, :locals, :caller, :guessed) do
      def initialize(controller:, locals:, caller:, guessed: false) = super
    end
    Unresolved = Data.define(:caller, :reason)
    # A followable render call: the name it renders, the templates that name resolves to, the local names it
    # passes (nil when not literal) and the hash node holding them.
    Resolution = Data.define(:name, :targets, :locals, :values)

    attr_reader :unresolved

    def initialize(templates:, snapshot:, ruby_files:, sources:, render_wrappers: [], default_controller: "ApplicationController",
                   pinned: {})
      @templates = templates # TemplateIds
      @sources = sources # path => template source
      @controllers = snapshot.fetch("controllers").to_h { |c| [c["name"], c] }
      # A controller no route reaches never renders. Mailers aren't routed.
      routed = snapshot["routed_controllers"]&.to_set
      @live = @controllers.values.select do |c|
        !c["abstract"] && (routed.nil? || c["kind"] == "mailer" || routed.include?(c["controller_path"]))
      end.to_set { |c| c["name"] }
      @children = Hash.new { |h, k| h[k] = [] }
      @controllers.each_value { |c| @children[c["superclass"]] << c["name"] }
      @ruby_files = ruby_files
      @render_wrappers = render_wrappers
      @default_controller = default_controller
      @view_roots = snapshot.fetch("view_paths", ["app/views"])
      @pinned = pinned # template path => controller name, from the app's config
      @by_name = templates.group_by(&:name)
      @by_path = templates.to_h { |t| [t.path, t] }
      @usages = Hash.new { |h, k| h[k] = Set.new }
      @unresolved = []
    end

    def usages(path)
      @usages[path].to_a
    end

    # The pages (not partials or layouts) `controller` renders from `caller`.
    def pages(controller, caller)
      @pages ||= @usages.each_with_object(Hash.new { |h, k| h[k] = [] }) do |(path, list), found|
        template = @by_path[path]
        next if template.nil? || template.partial? || template.layout?

        list.each { |u| found[[u.controller, u.caller]] << path unless u.guessed }
      end
      @pages.fetch([controller, caller], []).uniq
    end

    # Whether "Controller#action" renders a template implicitly.
    def implicitly_rendered?(caller)
      @implicit_callers ||= @usages.values.flat_map { |list| list.map(&:caller) }.to_set
      @implicit_callers.include?(caller)
    end

    def rendering_controllers
      @usages.values.flat_map(&:to_a).reject(&:guessed).map(&:controller).uniq
    end

    def build
      @renders_pages = Set.new
      implicit_renders
      @ruby_files.each { |file| ruby_renders(file) }
      layouts
      @pinned.each { |path, name| add(@by_path.fetch(path), name, nil, "pinned in .erbcheck.yml") if @by_path[path] }
      propagate
      # A template no followable render reaches is checked as its directory's controller, and the partials it
      # renders are followed from there.
      unreached = @templates.reject { |t| @usages.key?(t.path) || !@view_roots.include?(t.root) }
      @guessing = true
      unreached.each { |t| add(t, directory_controller(t), nil, "no caller found") }
      propagate
      self
    end

    # Each value a template's render calls pass to a local when `controller` renders it: [callee path, local name,
    # value node, the call's line, kind], read from `source` (the file, or an editor's unsaved text), offsets in its
    # bytes. `kind` is :each for a collection, whose items are the local, and :value otherwise. A call that resolves
    # to more than one template is left out.
    def arguments(template, source, controller)
      dir = File.dirname(template.name)
      template_calls(template, source).flat_map do |call|
        resolved = resolve(call, controller, in_view: true, caller_dir: dir)
        next [] unless resolved.is_a?(Resolution) && resolved.targets.size == 1

        passed(call, resolved).map { |name, node, kind| [resolved.targets.first.path, name, node, call.location.start_line, kind] }
      end
    end

    # Each value the app's controllers and helpers pass to a local in a render call: [callee path, local name, value
    # node, caller, kind], the caller as `usages` names it. A call that renders different templates for different
    # controllers is left out.
    def ruby_arguments
      @ruby_files.flat_map do |file|
        found = []
        ruby_calls(file) do |call, namespace, controllers, in_view, where|
          next if controllers.nil? || controllers.empty? || wrapper_for(call, namespace)

          resolved = controllers.map { |name| resolve(call, name, in_view:, caller_dir: nil) }
          next unless resolved.all?(Resolution)

          targets = resolved.flat_map(&:targets).uniq
          next unless targets.size == 1

          passed(call, resolved.first).each { |name, node, kind| found << [targets.first.path, name, node, where, kind] }
        end
        found
      end
    end

    # Whether a template is only reached through the directory fallback.
    def fallback?(path)
      @usages[path].all?(&:guessed)
    end

    def directory_controller(template)
      @by_controller_path ||= @controllers.values.to_h { |c| [c["controller_path"], c["name"]] }
      dir = File.dirname(template.name)
      until dir == "."
        return @by_controller_path[dir] if @by_controller_path[dir]

        dir = File.dirname(dir)
      end
      @default_controller
    end

    private

    # Each action renders its own template, and each controller its layout.
    def implicit_renders
      @controllers.each_value do |c|
        next unless @live.include?(c["name"])

        c["actions"].each do |action|
          lookup(action, c, partial: false).each { |t| add(t, c["name"], [], "#{c['name']}##{action}") }
        end
      end
    end

    # A controller that renders a page renders it in its layout.
    def layouts
      @renders_pages.each do |name|
        layout_templates(@controllers.fetch(name)).each { |t| add(t, name, [], "#{name} layout") }
      end
    end

    def layout_templates(controller)
      names = controller["layout"] ? [controller["layout"]] : ancestors(controller).map { |c| c["controller_path"] }
      names.each do |name|
        found = @by_name["layouts/#{name}"]
        return found if found
      end
      []
    end

    def ancestors(controller)
      chain = []
      while controller
        chain << controller
        controller = @controllers[controller["superclass"]]
      end
      chain
    end

    # The concrete controllers a render in `name`'s code runs for: the controller itself and its subclasses.
    def concrete(name)
      queue = [name]
      found = []
      until queue.empty?
        current = queue.shift
        c = @controllers[current]
        next unless c

        found << current if @live.include?(current)
        queue.concat(@children[current])
      end
      found
    end

    def ruby_renders(file)
      ruby_calls(file) do |call, namespace, controllers, in_view, where|
        if (wrapper = wrapper_for(call, namespace))
          wrapper_render(call, wrapper, where)
        elsif controllers
          controllers.each { |name| render_call(call, name, where, in_view:, caller_dir: nil) }
        else
          @unresolved << Unresolved.new(caller: where, reason: "render outside a controller, concern or helper")
        end
      end
    end

    # Each render call in a Ruby file, with its namespace, the concrete controllers it runs for (nil outside a
    # controller, concern or helper), whether it renders as a view does (in a helper) and where it is. A concern's
    # render runs for every controller that includes the concern, and a helper's for every controller whose views
    # include that helper.
    def ruby_calls(file)
      source = File.read(file)
      # Only a file that names a render method can call one; most of app/ doesn't.
      return unless source.include?("render") || @render_wrappers.any? { |w| source.include?(w["method"]) }

      walk(Prism.parse(source, filepath: file).value, []) do |call, namespace|
        controller = enclosing_controller(namespace)
        receiver_controller = call.receiver && constant_name(call.receiver)
        controller = receiver_controller if receiver_controller && @controllers[receiver_controller]
        where = "#{file}:#{call.location.start_line}"
        if controller
          yield call, namespace, concrete(controller), false, where
        elsif (includers = module_users(namespace, "modules")).any?
          yield call, namespace, includers, false, where
        else
          users = module_users(namespace, "helper_modules")
          yield call, namespace, users.empty? ? nil : users, true, where
        end
      end
    end

    # The live controllers that list the module a namespace names under `key`: "modules" for the ones they
    # include, "helper_modules" for the ones their views include.
    def module_users(namespace, key)
      return [] if namespace.empty?

      @module_users ||= Hash.new do |cache, field|
        cache[field] = Hash.new { |h, k| h[k] = [] }.tap do |users|
          @controllers.each_value { |c| (c[field] || []).each { |m| users[m] << c["name"] if @live.include?(c["name"]) } }
        end
      end
      @module_users[key].fetch(namespace.join("::"), [])
    end

    # Templates reached from templates, until nothing new arrives.
    def propagate
      calls = @templates.to_h { |t| [t.path, template_calls(t)] }
      queue = @usages.keys
      @seen ||= Set.new
      seen = @seen
      until queue.empty?
        path = queue.shift
        controllers = @usages[path].map(&:controller).uniq
        controllers.each do |name|
          next if seen.include?([path, name])

          seen << [path, name]
          (calls[path] || []).each do |call|
            dir = File.dirname(@by_path.fetch(path).name)
            render_call(call, name, "#{path}:#{call.location.start_line}", in_view: true, caller_dir: dir) do |target|
              queue << target.path
            end
          end
        end
      end
    end

    def template_calls(template, source = @sources[template.path])
      return [] unless source.include?("render")

      calls = []
      walk(Prism.parse(::Herb.extract_ruby(source)).value, []) { |call, _| calls << call }
      calls
    end

    def walk(node, namespace, &block)
      case node
      when Prism::ClassNode, Prism::ModuleNode
        inner = namespace + [node.constant_path.full_name]
        node.compact_child_nodes.each { |child| walk(child, inner, &block) }
        return
      when Prism::CallNode
        yield node, namespace if render?(node)
      end
      node.compact_child_nodes.each { |child| walk(child, namespace, &block) }
    end

    def render?(call)
      call.arguments && (%i[render render_to_string].include?(call.name) ||
                         @render_wrappers.any? { |w| w["method"] == call.name.to_s })
    end

    def enclosing_controller(namespace)
      namespace.length.downto(1) do |n|
        name = namespace.first(n).join("::")
        candidates = [name] + (1...n).map { |k| namespace.first(k).join("::") + "::" + namespace[k..n - 1].join("::") }
        found = candidates.find { |c| @controllers[c] }
        return found if found
      end
      nil
    end

    def constant_name(node)
      node.full_name if node.respond_to?(:full_name)
    rescue Prism::ConstantPathNode::DynamicPartsInConstantPathError
      nil
    end

    # A configured render wrapper: a method like `Labels::Printer#render(path:, variables:)` that renders a template
    # under `root` with the locals in one keyword argument, for `controller`.
    def wrapper_for(call, namespace)
      @render_wrappers.find do |w|
        w["method"] == call.name.to_s && namespace.join("::").end_with?(w["class"]) && keyword_node(call, w["path"])
      end
    end

    def wrapper_render(call, wrapper, where)
      path = keyword(call, wrapper["path"])
      locals = hash_keys(keyword_node(call, wrapper["locals"]))
      return @unresolved << Unresolved.new(caller: where, reason: "non-literal wrapper path") unless path

      target = @by_path[File.join(wrapper["root"], path)]
      return @unresolved << Unresolved.new(caller: where, reason: "no template #{path}") unless target

      add(target, wrapper["controller"], locals, where)
    end

    # Resolves one render call for one rendering controller; yields each newly reached template.
    def render_call(call, controller, where, in_view:, caller_dir:, &block)
      resolved = resolve(call, controller, in_view:, caller_dir:)
      return unless resolved
      return @unresolved << Unresolved.new(caller: where, reason: resolved) if resolved.is_a?(String)

      @unresolved << Unresolved.new(caller: where, reason: "no template for #{resolved.name.inspect}") if resolved.targets.empty?
      resolved.targets.each do |target|
        added = add(target, controller, resolved.locals, where)
        yield target if added && block
      end
    end

    # What a render call renders for a controller: a Resolution, the reason it can't be followed, or nil when
    # it renders no template.
    def resolve(call, controller, in_view:, caller_dir:)
      args = call.arguments&.arguments || []
      first = args.first
      options = args.find { |a| a.is_a?(Prism::KeywordHashNode) || a.is_a?(Prism::HashNode) }

      if first.is_a?(Prism::StringNode) || first.is_a?(Prism::SymbolNode)
        name = first.unescaped
        partial = in_view && first.is_a?(Prism::StringNode)
        # In a view, `render "name", {...}` passes the whole hash as locals, `body:` and `status:` included.
        values = in_view ? options : keyword_node(call, "locals")
      elsif options
        kinds = in_view ? %w[partial template layout] : %w[partial template action]
        name, partial = kinds.filter_map do |kind|
          value = keyword(call, kind)
          [value, kind == "partial" || (kind == "layout" && in_view)] if value
        end.first
        return if name.nil? && !keyword_node(call, "partial") && !keyword_node(call, "template")
        return "non-literal render target" unless name

        values = keyword_node(call, "locals")
      else
        return "render of an object or component"
      end

      locals = hash_keys(values)
      locals = collection_locals(call, name, locals) if partial
      Resolution.new(name:, targets: lookup(name, @controllers[controller], partial:, caller_dir:), locals:, values:)
    end

    # [local name, value node, kind] for each value a followable call passes: its literal locals, and the object or
    # collection a partial render passes as its `as` local.
    def passed(call, resolved)
      found = []
      if resolved.values && hash_keys(resolved.values)
        resolved.values.elements.each do |el|
          next if el.value.is_a?(Prism::ImplicitNode)

          found << [el.key.unescaped, el.value, :value]
        end
      end
      first = call.arguments.arguments.first
      return found if first.is_a?(Prism::StringNode) || first.is_a?(Prism::SymbolNode)

      as = keyword_node(call, "as") ? keyword(call, "as") : File.basename(resolved.name)
      if as && (collection = keyword_node(call, "collection"))
        found << [as, collection, :each]
      elsif as && (object = keyword_node(call, "object"))
        found << [as, object, :value]
      end
      found
    end

    def collection_locals(call, name, locals)
      return locals unless locals && (keyword_node(call, "collection") || keyword_node(call, "object"))

      as = keyword(call, "as") || File.basename(name)
      extra = [as]
      extra += ["#{as}_counter", "#{as}_iteration"] if keyword_node(call, "collection")
      locals + extra
    end

    # Templates a name resolves to for a controller: with a slash, from the view root; without, through the
    # controller's prefixes (or the calling template's directory when the controller is unknown).
    def lookup(name, controller, partial:, caller_dir: nil)
      name = name.to_s.delete_prefix("/")
      dirs = if name.include?("/")
        [File.dirname(name)]
      else
        (controller ? controller["prefixes"] : []) + [caller_dir].compact
      end
      base = File.basename(name)
      dirs.each do |dir|
        candidates = [partial ? "#{dir}/_#{base}" : "#{dir}/#{base}"]
        candidates << "#{dir}/_#{base}" << "#{dir}/#{base}" if partial.nil?
        candidates.each do |candidate|
          found = @by_name[candidate.delete_prefix("./")]
          return found if found
        end
      end
      []
    end

    def add(template, controller, locals, caller)
      @renders_pages << controller if !template.partial? && !template.layout? && @controllers.key?(controller) &&
                                      !caller.match?(/\.h?erb:/)
      @usages[template.path].add?(Usage.new(controller:, locals: locals&.uniq&.sort, caller:, guessed: !!@guessing))
    end

    def keyword_node(call, key)
      (call.arguments&.arguments || []).each do |arg|
        next unless arg.is_a?(Prism::KeywordHashNode) || arg.is_a?(Prism::HashNode)

        arg.elements.each do |el|
          next unless el.is_a?(Prism::AssocNode)
          return el.value if el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == key
        end
      end
      nil
    end

    def keyword(call, key)
      node = keyword_node(call, key)
      node.unescaped if node.is_a?(Prism::StringNode) || node.is_a?(Prism::SymbolNode)
    end

    # The keys of a literal hash; nil when any key isn't a literal symbol or there's a splat.
    def hash_keys(node)
      return [] if node.nil?
      return nil unless node.is_a?(Prism::KeywordHashNode) || node.is_a?(Prism::HashNode)

      keys = node.elements.map do |el|
        return nil unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)

        el.key.unescaped
      end
      keys
    end
  end
end
