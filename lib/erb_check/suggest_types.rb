# frozen_string_literal: true

module ErbCheck
  # RBS types for the locals of each template that declares strict locals without typing them, from the types
  # Sorbet gives the values its literal callers pass. A local is typed only when every caller passes it a typed
  # value and they agree; it's nilable when a caller can pass nil or its default is nil. Every other local is left
  # out, with the reason.
  class SuggestTypes
    # `line` is the template's `locals:` line; `types` is { name => RBS }, empty when no local is typed.
    Suggestion = Data.define(:path, :line, :types, :notes)

    # The templates to suggest for, limited to `patterns` (paths, directories or globs) when any are given.
    def self.targets(config, patterns)
      inventory = Inventory.new(config.app_root, config.roots)
      inventory.matching(patterns).filter_map do |template|
        path = template.path
        source = inventory.source(template)
        contracts = Contracts.new(source)
        # A template with a locals_sig is convert-locals' to type.
        next if contracts.ignore_reason || source.match?(Contracts::LOCALS_SIG) || contracts.typed?

        path if contracts.strict_locals && contracts.params.any? { |p| p.kind != :rest }
      end
    end

    # `compiler` compiled with `reveal:` the targets; `revealed` are the Revealed type diagnostics from its programs.
    def initialize(config, compiler, revealed)
      @config = config
      @compiler = compiler
      @revealed = revealed.group_by { |d| [d.path, d.line, d.column] }
    end

    # A Suggestion for each target.
    def suggestions(targets)
      sites = caller_types(targets)
      drafts = targets.map { |path| [path, *locals(path, sites)] }
      usable = TypeProbe.new(@config, "suggest_probes").usable(drafts.flat_map { |_, typed, _| typed.values }.uniq)
      drafts.map do |path, typed, notes|
        typed.reject { |_, type| usable.include?(type) }.each_key do |name|
          notes << "#{name} left out: its callers' type #{typed.delete(name)} can't be named outside them"
        end
        rbs = typed.filter_map do |name, type|
          [name, RbsType.from_sorbet(type)]
        rescue RbsType::Unsupported => e
          notes << "#{name} left out: its callers' type #{type} can't be written in RBS: #{e.message}"
          nil
        end
        suggestion(path, rbs.to_h, notes)
      end
    end

    # Writes each suggestion's types into its template's `locals:`. Returns [path, reason] for each it couldn't.
    def self.write(config, suggestions)
      suggestions.reject { |s| s.types.empty? }.filter_map do |s|
        file = config.path(s.path)
        result = TypedBlock.rewrite(File.binread(file), s.types)
        next [s.path, result.reason] unless result.source

        File.binwrite(file, result.source)
        nil
      end
    end

    private

    # { [template, local] => [[caller, type expression or nil], ...] } from the templates and Ruby that render them.
    def caller_types(targets)
      sites = Hash.new { |h, k| h[k] = [] }
      @compiler.reveals.each do |(path, offset), (callee, name, caller)|
        position = SourceMap::LineIndex.new(File.binread(@config.path(path))).position(offset)
        found = @revealed[[path, position.line, position.column]] || []
        sites[[callee, name]] << [caller, nil] if found.empty?
        found.each { |d| sites[[callee, name]] << [caller, TypeProbe.type_expression(d.message[/\ARevealed type: `(.+)`\z/, 1].to_s)] }
      end
      ruby = Hash.new { |h, k| h[k] = [] }
      @compiler.graph.ruby_arguments.each do |callee, name, node, where, kind|
        next unless targets.include?(callee) && kind == :value

        path, = where.delete_prefix("#{@config.app_root}/").split(/:(?=\d+\z)/)
        ruby[path] << [[callee, name, relative(where)], node]
      end
      types = TypeProbe.new(@config, "suggest_probes").types(ruby)
      ruby.each_value do |list|
        list.each { |(callee, name, caller), _| sites[[callee, name]] << [caller, types[[callee, name, caller]]] }
      end
      sites
    end

    # [{ name => type }, notes] for one template.
    def locals(path, sites)
      callers = @compiler.graph.usages(path).filter_map { |u| [relative(u.caller), u.locals] if u.caller.match?(/:\d+\z/) }.uniq
      typed = {}
      notes = []
      Contracts.new(File.read(@config.path(path))).params.reject { |p| p.kind == :rest }.each do |param|
        passing = callers.select { |_, locals| locals.nil? || locals.include?(param.name) }.map(&:first).uniq.sort
        next notes << "#{param.name} left out: no caller passes it" if passing.empty?

        found = passing.to_h { |c| [c, sites[[path, param.name]].select { |caller, _| caller == c }.map(&:last)] }
        untyped = found.select { |_, types| types.empty? || types.include?(nil) }.keys
        next notes << "#{param.name} left out: no type at #{listed(untyped)}" if untyped.any?

        nilable = param.default == "nil"
        by_type = Hash.new { |h, k| h[k] = [] }
        as_passed = Hash.new { |h, k| h[k] = [] }
        found.each do |c, types|
          types.each do |type|
            next nilable = true if type == "::NilClass"

            base = type[/\AT\.nilable\((.*)\)\z/, 1]
            nilable ||= !base.nil?
            by_type[base || type] << c
            as_passed[type] << c
          end
        end
        case by_type.size
        when 0 then notes << "#{param.name} left out: every caller passes nil"
        when 1 then typed[param.name] = nilable ? "T.nilable(#{by_type.keys.first})" : by_type.keys.first
        else notes << "#{param.name} left out: callers disagree: #{as_passed.map { |t, cs| "#{t} at #{listed(cs.uniq)}" }.join(', ')}"
        end
      end
      [typed, notes]
    end

    def suggestion(path, typed, notes)
      source = File.binread(@config.path(path))
      line = source.byteslice(0, source.match(Contracts::STRICT_LOCALS).begin(0)).count("\n") + 1
      Suggestion.new(path:, line:, types: typed, notes:)
    end

    def listed(callers)
      shown = callers.first(3).join(", ")
      callers.size > 3 ? "#{shown} and #{callers.size - 3} more" : shown
    end

    def relative(caller) = caller.delete_prefix("#{@config.app_root}/")
  end
end
