# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "set"
require "active_support/core_ext/object/blank"

module ErbCheck
  # Turns every template into Ruby Sorbet can check, under `<output>/generated`, with a source map beside each
  # file, plus the view contexts and slot methods as RBI. A template is checked once for each distinct view
  # context that renders it, and an undeclared partial once for each set of locals its callers pass.
  class Compiler
    # One generated program: a template checked in one context with one set of locals.
    Unit = Data.define(:template, :context, :controllers, :locals, :generated)
    # A finding erb_check makes itself, before Sorbet runs.
    Finding = Data.define(:path, :line, :column, :code, :message)
    # A generated program in memory: its unit, Ruby source (binary) and source map.
    Program = Data.define(:unit, :source, :map)

    # A template rendered from somewhere erb_check can't place is treated as rendered from a partial.
    UNKNOWN_CALLER = Struct.new(:partial?).new(true)
    LOCAL_NAME = /\A[a-z_][A-Za-z0-9_]*\z/
    KEYWORDS = %w[alias and begin break case class def defined? do else elsif end ensure false for if in module next
                  nil not or redo rescue retry return self super then true undef unless until when while yield].freeze

    attr_reader :units, :findings, :graph, :registry, :skipped, :programs_by_template, :local_type_programs, :ivar_coverage,
                :reveals

    # `reveal`: templates whose callers' values are wrapped in T.reveal_type rather than checked, recorded in
    # `reveals` as { [caller path, value offset] => [template, local name, caller] }.
    def initialize(config, reveal: [])
      @config = config
      @reveal = reveal.to_set
      @reveals = {}
      @snapshot = JSON.parse(File.read(config.output_path("snapshot.json")))
      @inventory = Inventory.new(config.app_root, config.roots)
      @templates = @inventory.templates.dup
      @sources = @templates.to_h { |t| [t.path, @inventory.source(t)] }
      @registry = ContextRegistry.new(@snapshot, route_helper_modules: config.route_modules)
      @components = @snapshot.fetch("components").each_with_object({}) do |c, map|
        c["templates"].each { |path| map[path] = c["name"] }
      end
      @herb_formats = @snapshot.fetch("herb_formats")
      @units = []
      @findings = []
      @inline = inline_templates
      @skipped = {}
      @programs_by_template = {}
      @compiled = {}
      @ivar_coverage = {}
    end

    def compile
      build_graph
      writes = view_writes
      @ivar_flow = IvarFlow.new(@config, @snapshot, @graph, view_writes: writes,
                                page_writes: with_rendered_pages(page_writes), nested_writes: writes && nested_writes)
      out = @config.output_path("generated")
      FileUtils.rm_rf(out)
      @templates.each do |template|
        (@programs_by_template[template.path] = programs(template)).each do |program|
          write(program)
          @units << program.unit
        end
      end
      @local_type_programs = @templates.filter_map { |template| local_types(template) }
      @local_type_programs.each { |program| write(program) }
      File.write(@config.output_path("contexts.rbi"), @registry.rbi)
      @findings.concat(ruby_value_findings)
      File.write(@config.output_path("slots.rbi"), slots_rbi)
      File.write(@config.output_path("units.json"), JSON.pretty_generate(@units.map(&:to_h)))
      File.write(@config.output_path("ivars.json"), JSON.pretty_generate(@ivar_coverage))
      self
    end

    def build_graph
      ruby_files = Dir.glob("app/**/*.rb", base: @config.app_root).map { |f| @config.path(f) }
      pinned = @templates.filter_map { |t| (name = @config.context_override(t.path)) && [t.path, name] }.to_h
      @graph = RenderGraph.new(templates: @templates, snapshot: @snapshot, ruby_files:, sources: @sources,
                               render_wrappers: @config.render_wrappers, default_controller: @config.default_context,
                               pinned:).build
      self
    end

    def changed_since_snapshot = SnapshotRunner.changed(@config, @snapshot)

    def template(path)
      @templates.find { |t| t.path == path }
    end

    # Ruby edits can change both callback execution and Sorbet's return types. The editor cannot boot
    # a fresh snapshot of unsaved Ruby, so withdraw these facts until the snapshot is next refreshed.
    # The assignments Sorbet couldn't type that the controllers ran, with how many template ivar reads they leave
    # untyped: [[file, lines, value], reads], most first. The same value assigned on several lines of a file is one
    # entry. A read counts once per program, as `ivar_coverage` counts it.
    def untyped_assignments
      return [] unless @ivar_flow

      counts = Hash.new(0)
      lines = Hash.new { |h, k| h[k] = Set.new }
      @ivar_coverage.each_value do |program|
        program["read_names"].reject { |name| program["types"].key?(name) }.each do |name|
          sites = program["controllers"].flat_map { |c| @ivar_flow.untyped_writes.fetch([c, name], []).to_a }
          sites.each { |file, line, value| lines[[file, value]] << line }
          sites.map { |file, _, value| [file, value] }.uniq.each { |key| counts[key] += 1 }
        end
      end
      counts.map { |(file, value), n| [[file, lines[[file, value]].sort, value], n] }.sort_by { |(file, ls, _), n| [-n, file, ls] }
    end

    # The ivars a program reads as nil on render paths that never assign them: { controller => [ivar] }.
    def assumed_nil
      return {} unless @ivar_flow

      found = Hash.new { |h, k| h[k] = Set.new }
      @ivar_coverage.each_value do |program|
        program["controllers"].each { |c| found[c].merge(@ivar_flow.assumed_nil.fetch(c, []) & program["types"].keys) }
      end
      found.reject { |_, names| names.empty? }.transform_values { |names| names.sort }
    end

    def forget_ivar_types
      had_types = !@ivar_flow.nil?
      @ivar_flow = nil
      had_types
    end

    # The programs for one template, from `source` (an editor's unsaved text, or the file). Who renders it
    # comes from the graph built from the files on disk.
    def programs(template, source = @sources.fetch(template.path))
      contracts = Contracts.new(source, external: @config.contract(template.path))
      if (reason = contracts.ignore_reason)
        @skipped[template.path] = reason
        return []
      end
      contracts.problems.each do |problem|
        @findings << Finding.new(path: template.path, line: problem.line, column: 0, code: problem.code, message: problem.message)
      end
      # Rails can't render it, so there's nothing to check.
      return [] if contracts.uncompilable_locals_line

      if (component = @components[template.path])
        return [program(template, source, contracts, context: nil, controllers: [], locals: nil, receiver: component)].compact
      end

      check_callers(template, contracts)
      plans(template, contracts, source).filter_map do |(context, controllers, locals)|
        program(template, source, contracts, context:, controllers:, locals:, receiver: nil)
      end
    end

    # The class a caller's values are checked against: one identity method per local the template
    # types, with that type copied from the template. Nil when nothing is typed.
    def local_types(template)
      source = @sources.fetch(template.path)
      contracts = Contracts.new(source, external: @config.contract(template.path))
      types = contracts.typed_params
      return if types.empty? || contracts.ignore_reason || !contracts.strict_locals

      generated = File.join(@config.output, "generated", "#{template.path}.locals.rb")
      writer = MappedWriter.new(source)
      writer.synthetic("# typed: true\n# Generated by erb_check from #{template.path}. Do not edit.\n")
      writer.synthetic("class #{local_types_class(template.path)}\n  extend T::Sig\n")
      types.each do |name, type|
        writer.synthetic("  sig { params(#{name}: ").contract(type).synthetic(").returns(T.untyped) }\n")
        writer.synthetic("  def self.check_#{name}(#{name}) = #{name}\n")
        writer.synthetic("  sig { params(#{name}: T::Enumerable[").contract(type).synthetic("]).returns(T.untyped) }\n")
        writer.synthetic("  def self.check_each_#{name}(#{name}) = #{name}\n")
      end
      writer.synthetic("end\n")
      Program.new(unit: Unit.new(template: template.path, context: nil, controllers: [], locals: nil, generated:),
                  source: writer.source, map: writer.source_map(template_path: template.path, generated_path: generated))
    end

    # Whether the template is a component's inline `erb_template`, checked from its .rb file.
    def inline?(path)
      @inline.key?(path)
    end

    private

    # Each component's inline ERB template under a template root, by its .rb file, added to the templates.
    def inline_templates
      @snapshot.fetch("components").each_with_object({}) do |component, found|
        path = component["file"]
        root = @config.roots.find { |r| path.start_with?("#{r}/") }
        next unless root && File.file?(@config.path(path))

        inline = InlineTemplate.find(File.read(@config.path(path)), component["name"]) or next
        template = TemplateId.parse(path, root:)
        @templates << template
        @sources[path] = inline.source
        @components[path] = component["name"]
        found[path] = inline
      rescue InlineTemplate::Unmappable => e
        @findings << Finding.new(path:, line: e.line, column: 0, code: "ERB0001",
                                 message: "erb_check couldn't compile this template: #{e.message}")
      end
    end

    def local_types_class(path)
      "::ErbCheck::Generated::L#{Digest::SHA256.hexdigest(path)[0, 12]}"
    end

    def write(program)
      path = @config.path(program.unit.generated)
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, program.source)
      File.write("#{path}.map.json", JSON.generate(program.map.to_h))
    end

    # Each value this template passes to a partial whose locals_sig types it, wrapped in that partial's check, as
    # MappedWriter wraps. A value is checked only when every controller in the program renders the same partial.
    def value_checks(template, source, controllers)
      by_value = Hash.new { |h, k| h[k] = Set.new }
      controllers.each do |controller|
        @graph.arguments(template, source, controller).each do |callee, name, node, line, kind|
          by_value[[node.location.start_offset, node.location.length, name, line, kind]] << callee
        end
      end
      by_value.filter_map do |(offset, length, name, line, kind), callees|
        next unless callees.size == 1

        callee = callees.first
        # A collection's type isn't its items' type, which is what a suggested locals_sig needs.
        if @reveal.include?(callee)
          next if kind == :each

          @reveals[[template.path, offset]] = [callee, name, "#{template.path}:#{line}"]
          next [offset, length, "T.reveal_type("]
        end
        next unless typed_locals(callee).include?(name)

        [offset, length, check_call(callee, name, kind)]
      end
    end

    # The start of the call that checks a value passed to `callee`'s local `name`.
    def check_call(callee, name, kind)
      "#{local_types_class(callee)}.check_#{'each_' if kind == :each}#{name}("
    end

    # ERB1004 for each value the app's controllers and helpers pass to a local that a template's types don't
    # accept. Sorbet judges each value where it's written, in a copy of its file.
    def ruby_value_findings
      sites = Hash.new { |h, k| h[k] = [] }
      @graph.ruby_arguments.select { |callee, name, *| typed_locals(callee).include?(name) }.each do |callee, name, node, where, kind|
        path = where.delete_prefix("#{@config.app_root}/")[/\A(.*):\d+\z/, 1]
        sites[path] << [[path, node.location.start_line, callee], node, check_call(callee, name, kind)]
      end
      return [] if sites.empty?

      files = [File.join(@config.output, "contexts.rbi"), *@local_type_programs.map { |p| p.unit.generated }]
      TypeProbe.new(@config, "caller_checks").errors(sites, files).flat_map do |(path, line, callee), messages|
        messages.map do |message|
          Finding.new(path:, line:, column: 0, code: "ERB1004", message: "#{message}, which #{callee}'s locals declare")
        end
      end
    end

    def typed_locals(path)
      (@typed_locals ||= {})[path] ||= begin
        contracts = Contracts.new(@sources.fetch(path), external: @config.contract(path))
        contracts.strict_locals && !contracts.ignore_reason ? contracts.typed_names : []
      end
    end

    # [context id, controllers, locals] for each program to generate. `locals` is nil for a template with
    # strict locals, whose own declaration is the parameter list.
    def plans(template, contracts, source)
      usages = @graph.usages(template.path)
      # Contexts guessed from a template nobody renders don't add to a template something real renders.
      usages = usages.reject(&:guessed) if usages.any? { |u| !u.guessed }
      pinned = @config.context_override(template.path)
      usages = usages.select { |u| u.controller == pinned } if pinned
      usages = [RenderGraph::Usage.new(controller: @config.default_context, locals: nil, caller: "none")] if usages.empty?
      by_context = Hash.new { |h, k| h[k] = [] }
      usages.each { |u| by_context[[context_for(u.controller), template_ivars(template.path, source, u.controller)]] << u }
      # Literal callers say which locals a partial gets. Without one, an object or collection render may be what
      # reaches it.
      implicit = usages.none?(&:locals) ? object_locals(template) : []

      by_context.flat_map do |(context, _ivars), context_usages|
        controllers = context_usages.map(&:controller).uniq.sort
        if contracts.strict_locals
          [[context, controllers, nil]]
        else
          sets = context_usages.map(&:locals).compact.uniq
          sets = [[]] if sets.empty?
          sets.map { |set| (set + implicit).uniq.sort.grep(LOCAL_NAME) - KEYWORDS }.uniq
              .map { |set| [context, controllers, set] }
        end
      end
    end

    # `render @post` and `render @posts` give `_post` the local `post`, and a collection its counter and iteration.
    # erb_check can't follow those calls, so a partial no literal call reaches gets them, untyped.
    def object_locals(template)
      return [] unless template.partial?

      name = File.basename(template.name).delete_prefix("_")
      [name, "#{name}_counter", "#{name}_iteration"]
    end

    def context_for(controller)
      (@registry.for_controller(controller) || @registry.for_controller(@config.default_context)).id
    end

    # Literal render calls against a strict-locals declaration: a required local not passed, or a local the
    # template doesn't accept.
    def check_callers(template, contracts)
      return unless contracts.strict_locals

      params = contracts.params
      required = params.select { |p| p.kind == :required }.map(&:name)
      accepted = params.map(&:name)
      open = params.any? { |p| p.kind == :rest }
      @graph.usages(template.path).filter_map { |u| [u.caller, u.locals] if u.locals }.uniq.each do |caller, locals|
        path, line = caller.split(/:(\d+)\z/)
        next unless line

        missing = required - locals
        # Rails passes a collection's `<as>_counter` and `<as>_iteration` only to a partial that declares them.
        unknown = open ? [] : (locals - accepted).reject { |name| name.match?(/_(counter|iteration)\z/) }
        if missing.any?
          @findings << Finding.new(path: path.delete_prefix("#{@config.app_root}/"), line: line.to_i, column: 0, code: "ERB1001",
                                   message: "Renders #{template.path} without required locals #{missing.join(', ')}")
        end
        next if unknown.empty?

        @findings << Finding.new(path: path.delete_prefix("#{@config.app_root}/"), line: line.to_i, column: 0, code: "ERB1002",
                                 message: "Renders #{template.path} with locals it doesn't declare: #{unknown.join(', ')}")
      end
    end

    def program(template, source, contracts, context:, controllers:, locals:, receiver:)
      ivars = receiver ? {} : template_ivars(template.path, source, controllers.first)
      reads, = ivar_nodes(template.path, source)
      digest = Digest::SHA256.hexdigest([template.path, context, locals, ivars].inspect)[0, 12]
      generated = File.join(@config.output, "generated", "#{template.path}.#{digest}.rb")
      # One template's engine output is the same in every context; only the header differs.
      cached_source, result = @compiled[template.path]
      unless cached_source == source
        format = template.format || ("html" if receiver)
        herb_formats = template.handler == "herb" ? [format.to_s] : @herb_formats
        result = Backends.compile(source, format:, herb_formats:, filename: template.path)
        @compiled[template.path] = [source, result]
      end
      writer = MappedWriter.new(source)
      writer.synthetic("# typed: #{contracts.typed}\n# Generated by erb_check from #{template.path}. Do not edit.\n")
      if receiver
        writer.synthetic("class ::#{receiver}\n  def __erbcheck_template_#{digest}(__erbcheck_buffer)\n")
        writer.synthetic("    @output_buffer = __erbcheck_buffer\n")
      else
        header(writer, contracts, digest:, context:, controllers:, locals:, ivars:)
      end
      @ivar_coverage[generated] = { "template" => template.path, "controllers" => controllers, "types" => ivars,
                                  "read_names" => reads, "reads" => reads.size,
                                  "typed_reads" => reads.count { |name| ivars.key?(name) } } unless receiver
      wraps = receiver ? [] : value_checks(template, source, controllers)
      writer.engine_output(result, wraps:).synthetic("\n  end\nend\n")
      Program.new(unit: Unit.new(template: template.path, context:, controllers:, locals:, generated:),
                  source: writer.source, map: writer.source_map(template_path: template.path, generated_path: generated,
                                                                inline: @inline[template.path]))
    rescue CompileError => e
      @findings << Finding.new(path: template.path, line: 1, column: 0, code: "ERB0001",
                               message: "erb_check couldn't compile this template: #{e.message}")
      nil
    end

    def template_ivars(path, source, controller)
      reads, writes = ivar_nodes(path, source)
      (@ivar_flow&.types_for(path, controller) || {}).select do |name, _|
        reads.include?(name) && !writes.include?(name) && name != "@output_buffer"
      end
    end

    def ivar_nodes(path, source)
      @ivar_nodes ||= {}
      cached_source, result = @ivar_nodes[path]
      return result if cached_source == source

      result = ivar_accesses(Prism.parse(::Herb.extract_ruby(source)).value)
      @ivar_nodes[path] = [source, result]
      result
    end

    # [ivars read, ivars written] in a tree.
    def ivar_accesses(tree)
      reads = []
      writes = []
      visit = lambda do |node|
        if node.is_a?(Prism::InstanceVariableReadNode)
          reads << node.name.to_s
        elsif node.class.name.start_with?("Prism::InstanceVariable") && node.respond_to?(:name)
          writes << node.name.to_s
        end
        node.compact_child_nodes.each { |child| visit.call(child) }
      end
      visit.call(tree)
      [reads, writes]
    end

    # The ivars templates and view helpers write, which a template they render can't rely on; nil when one may
    # write any by name.
    def view_writes
      helpers = Dir.glob("app/helpers/**/*.rb", base: @config.app_root).map { |f| File.read(@config.path(f)) }
      return if (@sources.values + helpers).any? { |source| source.include?("instance_variable_set") }

      names = @templates.flat_map { |t| ivar_nodes(t.path, @sources.fetch(t.path)).last }
      helpers.each { |source| names.concat(ivar_accesses(Prism.parse(source).value).last) }
      names.to_set
    end

    # Each template's own ivar writes: { ivar => the type of the literal it's assigned }, nil for an ivar written
    # any other way (in a branch or block, from a non-literal, `||=`) or by more than one statement form.
    def page_writes
      @templates.to_h do |template|
        tree = Prism.parse(::Herb.extract_ruby(@sources.fetch(template.path))).value
        top = tree.statements.body
        writes = Hash.new { |h, k| h[k] = [] }
        visit = lambda do |node|
          writes[node.name.to_s] << node if node.class.name.start_with?("Prism::InstanceVariable") &&
                                            !node.is_a?(Prism::InstanceVariableReadNode) && node.respond_to?(:name)
          node.compact_child_nodes.each { |child| visit.call(child) }
        end
        visit.call(tree)
        [template.path, writes.transform_values do |nodes|
          types = nodes.map { |n| n.is_a?(Prism::InstanceVariableWriteNode) && top.include?(n) && literal_type(n.value) }
          types.all? ? types.last : nil
        end]
      end
    end

    def literal_type(node)
      case node
      when Prism::StringNode, Prism::InterpolatedStringNode then "::String"
      when Prism::SymbolNode, Prism::InterpolatedSymbolNode then "::Symbol"
      when Prism::IntegerNode then "::Integer"
      when Prism::FloatNode then "::Float"
      when Prism::TrueNode, Prism::FalseNode then "T::Boolean"
      when Prism::NilNode then "::NilClass"
      end
    end

    # The ivars no page's layout can rely on the page for: those view helpers write, those partials write, and those
    # of a page rendered from a partial, which could sit inside any page.
    def nested_writes
      helpers = Dir.glob("app/helpers/**/*.rb", base: @config.app_root).flat_map do |f|
        ivar_accesses(Prism.parse(File.read(@config.path(f))).value).last
      end
      global = @templates.select(&:partial?) + rendered_pages.select { |_, callers| callers.any?(&:partial?) }.keys
      (helpers + global.flat_map { |t| written_ivars(t) }).to_set
    end

    # A page's own writes, plus those of the pages it renders (`render template:`), unknown.
    def with_rendered_pages(page_writes)
      inside = Hash.new { |h, k| h[k] = [] }
      rendered_pages.each { |template, callers| callers.reject(&:partial?).each { |c| inside[c.path] << template } }
      page_writes.to_h do |path, writes|
        seen = Set.new
        queue = inside[path].dup
        while (template = queue.shift)
          next unless seen.add?(template)
          queue.concat(inside[template.path])
        end
        [path, seen.flat_map { |t| written_ivars(t) }.to_h { |name| [name, nil] }.merge(writes) { nil }]
      end
    end

    # { page => the templates that render it } for every non-partial template a template renders. A caller that
    # isn't a known template counts as a partial.
    def rendered_pages
      @rendered_pages ||= begin
        by_path = @templates.to_h { |t| [t.path, t] }
        @templates.reject(&:partial?).to_h do |template|
          callers = @graph.usages(template.path).filter_map do |usage|
            next unless usage.caller.match?(/\.h?erb:\d+\z/)

            by_path[usage.caller.sub(/:\d+\z/, "").delete_prefix("#{@config.app_root}/")] || UNKNOWN_CALLER
          end
          [template, callers]
        end.reject { |_, callers| callers.empty? }
      end
    end

    def written_ivars(template)
      ivar_nodes(template.path, @sources.fetch(template.path)).last
    end

    def header(writer, contracts, digest:, context:, controllers:, locals:, ivars:)
      shown = controllers.first(3).join(", ")
      shown += " and #{controllers.size - 3} more" if controllers.size > 3
      writer.synthetic("# Rendered by #{shown.empty? ? 'no known caller' : shown}.\n")
      writer.synthetic("class ErbCheck::Generated::T#{digest} < ::ErbCheck::Contexts::#{context}\n")
      unless ivars.empty?
        writer.synthetic("  def initialize\n")
        ivars.each { |name, type| writer.synthetic("    #{name} = T.let(T.unsafe(nil), #{type})\n") }
        writer.synthetic("  end\n")
      end
      span = contracts.strict_locals
      if contracts.typed? && span
        # Sorbet wants a sig's parameters in the method's order, so each local is written where it's declared.
        names = contracts.params.map(&:name)
        types = contracts.typed_params
        writer.synthetic("  extend T::Sig\n  sig { params(local_assigns: T::Hash[Symbol, T.untyped], output_buffer: T.untyped")
        (names | types.keys).each do |name|
          writer.synthetic(", #{name}: ")
          types[name] ? writer.contract(types[name]) : writer.synthetic("T.untyped")
        end
        writer.synthetic(", __erbcheck_block: T.untyped).returns(T.untyped) }\n")
      end
      writer.synthetic("  def __erbcheck_render(local_assigns, output_buffer")
      if span
        unless span.text.strip.empty?
          # As Rails does, so the block parameter follows the last local on its line.
          writer.synthetic(", ")
          writer.contract(Contracts::Span.new(offset: span.offset, text: span.text.rstrip))
        end
      else
        locals.each { |name| writer.synthetic(", #{name}:") }
      end
      writer.synthetic(", &__erbcheck_block)\n    @output_buffer = output_buffer\n")
    end

    def slots_rbi
      out = +"# typed: true\n# Generated by erb_check from the Rails snapshot. Do not edit.\n\n"
      @snapshot.fetch("components").each do |component|
        next if component["slot_methods"].empty?

        out << "class ::#{component['name']}\n"
        component["slot_methods"].each do |method|
          if method["name"].end_with?("?")
            out << "  sig { returns(T::Boolean) }\n  def #{method['name']}; end\n"
          else
            out << RbiMethod.new(method).lines(indent: "  ").join("\n") << "\n"
          end
        end
        out << "end\n\n"
      end
      out
    end
  end
end
