"""Applies one mutation at a time to erb_check's library, runs its specs, and reverts. Each row must fail.

    python3 script/mutate.py [row name ...]
RSPEC overrides the spec command (default: bundle exec rspec). Commit first: each revert restores the file
as it was before the mutation, and a stopped run can leave one applied."""
import os, shlex, subprocess, sys
os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
G = "lib/erb_check/"
RSPEC = shlex.split(os.environ.get("RSPEC", "bundle exec rspec"))
ROWS = [
  ("unrouted controllers render", G+"render_graph.rb", '!c["abstract"] && (routed.nil? || c["kind"] == "mailer" || routed.include?(c["controller_path"]))', '!c["abstract"]', 1),
  ("every controller gets its layout", G+"render_graph.rb", "      @renders_pages.each do |name|", "      @controllers.each_key do |name|", 1),
  ("no collection counters", G+"render_graph.rb", '      extra += ["#{as}_counter", "#{as}_iteration"] if keyword_node(call, "collection")\n', "", 1),
  ("one context for everything", G+"compiler.rb", "      (@registry.for_controller(controller) || @registry.for_controller(@config.default_context)).id", "      @registry.for_controller(@config.default_context).id", 1),
  ("no token boundaries", G+"code_search.rb", "        return found if open_ok && close_ok", "        return found", 1),
  ("no missing-argument fallback", G+"source_map.rb", "      start_of_code_ending_at(Position.new(line:, column: from))", "      nil", 1),
  ("nested emissions recorded", G+"backends.rb", "          return super(*args, **kwargs, &block) if @recording\n", "", 1),
  ("Herb mask for Erubi", G+"backends.rb", "ruby: herb ? herb_ruby(source) : erubi_ruby(source)", "ruby: herb_ruby(source)", 1),
  ("strict locals dropped", G+"compiler.rb", "      if span\n        unless span.text.strip.empty?", "      if false\n        unless span.text.strip.empty?", 1),
  ("callers' locals ignored", G+"compiler.rb", "          sets = context_usages.map(&:locals).compact.uniq\n", "          sets = []\n", 1),
  ("editor columns as bytes", G+"lsp.rb", '(@lines[line] || "").byteslice(0, bytes).scrub.each_char.sum { |char| char.ord > 0xFFFF ? 2 : 1 }', "bytes", 1),
  ("editor text ignored", G+"lsp.rb", 'when "textDocument/didOpen" then sync(path, message.dig("params", "textDocument", "text")) if path', 'when "textDocument/didOpen" then nil', 1),
  ("untyped locals checked", G+"compiler.rb", "        next unless typed_locals(callee).include?(name)\n", "", 1),
  ("values not checked", G+"compiler.rb", "wraps = receiver ? [] : value_checks(template, source, controllers)", "wraps = []", 1),
  ("no controller ivar types", G+"ivar_flow.rb", "      @types = @probe.types\n", "      @types = {}\n", 1),
  ("ivar intersection instead of union", G+"ivar_flow.rb", 'others.size == 1 ? others.first : "T.any(#{others.join(\', \')})"', 'others.size == 1 ? others.first : "T.all(#{others.join(\', \')})"', 1),
  ("unknown branch discarded", G+"ivar_flow.rb", "        next if types.any?(&:nil?)", "        types = types.compact\n        next if types.empty?", 1),
  ("callback order reversed", G+"ivar_flow.rb", 'callbacks.reject { |c| c["kind"] == "after" }.each', 'callbacks.reject { |c| c["kind"] == "after" }.reverse.each', 1),
  ("callback action filters ignored", G+"ivar_flow.rb", '            return false if kind == "if" ? !matches : matches', '            nil', 1),
  ("conditional callback always taken", G+"ivar_flow.rb", "merge(applies.nil? ? states + taken : taken)", "merge(taken)", 1),
  ("callbacks continue after rendering", G+"ivar_flow.rb", "states.reject(&:rendered).map", "states.map", 1),
  ("unknown method preserves ivars", G+"ivar_flow.rb", "return states.map { |s| state({}, s.rendered, s.returned, ALL) } unless found", "return states unless found", 1),
  ("ivar contexts merged", G+"compiler.rb", "[context_for(u.controller), template_ivars(template.path, source, u.controller)]", "[context_for(u.controller), nil]", 1),
  ("view writes retain controller contract", G+"compiler.rb", " && !writes.include?(name)", "", 1),
  ("stale snapshot types reused", G+"ivar_flow.rb", 'fresh?(c["ivar_flow"])', '!!c["ivar_flow"]', 1),
  ("around callback preserves earlier facts", G+"ivar_flow.rb", "            states = states.map { |s| state({}, s.rendered, s.returned, ALL) }\n", "", 1),
  ("guard keeps unrefined nilability", G+"ivar_flow.rb", " || (reads.include?(name) && union(type).size > 1)", "", 1),
  ("library calls forget ivars", G+"ivar_flow.rb", "      return states if library?(name)\n", "", 1),
  ("unknown statements forget everything", G+"ivar_flow.rb", "state(forget(s.values, found), s.rendered, s.returned, wrote(s.written, found&.last)) }\n      result +=", "state({}, s.rendered, s.returned, wrote(s.written, found&.last)) }\n      result +=", 1),
  ("dynamic calls trusted as library", G+"ivar_flow.rb", "!DYNAMIC.include?(name.to_sym) &&", "", 1),
  ("closures trusted", G+"ivar_flow.rb", "          return nil if local && n.name == :call\n", "", 1),
  ("self handed out trusted", G+"ivar_flow.rb", "return nil unless harmless_self.key?(n)", "nil", 1),
  ("block arguments trusted", G+"ivar_flow.rb", "return nil unless n.expression.nil? || n.expression.is_a?(Prism::SymbolNode)", "nil", 1),
  ("super trusted", G+"ivar_flow.rb", "supers(method).each do |found|", "[].each do |found|", 1),
  ("local aliases ignored", G+"ivar_flow.rb", "assignments(method, n.name).each do |value|", "[].each do |value|", 1),
  ("ivar truthiness not narrowed", G+"ivar_flow.rb", "[non_nil(states, node.name.to_s), states]", "[states, states]", 1),
  ("nil? narrows both sides", G+"ivar_flow.rb", "[tested, non_nil(tested, name)]", "[non_nil(tested, name), non_nil(tested, name)]", 1),
  ("falsey side narrowed", G+"ivar_flow.rb", "[non_nil(tested, name), tested]", "[non_nil(tested, name), non_nil(tested, name)]", 1),
  ("or ignores the left side", G+"ivar_flow.rb", "right_truthy, right_falsey = test(node.right, falsey)", "right_truthy, right_falsey = test(node.right, states)", 1),
  ("library actions trusted", G+"ivar_flow.rb", " &&\n        !@controller[\"actions\"].include?(name)", "", 1),
  ("method_missing ignored", G+"ivar_flow.rb", " && !methods.key?(\"method_missing\")", "", 1),
  ("respond_to not followed", G+"ivar_flow.rb", "      return respond(node, states) if respond?(node)\n", "", 1),
  ("concern renders unfollowed", G+"render_graph.rb", '        elsif (includers = module_users(namespace, "modules")).any?\n          yield call, namespace, includers, false, where\n', "", 1),
  ("concern renders run as views", G+"render_graph.rb", "          yield call, namespace, includers, false, where", "          yield call, namespace, includers, true, where", 1),
  ("gem modules count as the app's", G+"rails_snapshot.rb", "        mod.name if file && in_app?(file)", "        mod.name if file", 1),
  ("another version's snapshot reused", G+"snapshot_runner.rb", '      return "erb_check #{taken_by} took it" if taken_by && taken_by != VERSION\n', "", 1),
  ("projected rows get nominal type", G+"ivar_types.rb", "      return false if node.is_a?(Prism::CallNode) && %i[select reselect find_by_sql].include?(node.name)\n", "", 1),
  ("ivar dependency becomes a contract", G+"ivar_types.rb", "[node.value, ivar_reads(node.value).map { |n| n.name.to_s }.uniq.sort]", "[node.value, []]", 1),
  ("editor retains stale ivar types", G+"compiler.rb", "      @ivar_flow = nil\n", "", 1),
  ("private inferred type escapes", G+"type_probe.rb", "      usable = self.usable(found.values.uniq)", "      usable = found.values.uniq", 1),
  ("nested definitions executed", G+"ivar_flow.rb", "           Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::LambdaNode, Prism::DefinedNode", "           Prism::ClassNode, Prism::ModuleNode, Prism::LambdaNode, Prism::DefinedNode", 1),
  ("singleton mistaken for instance method", G+"ivar_flow.rb", "node.is_a?(Prism::DefNode) && node.receiver.nil?", "node.is_a?(Prism::DefNode)", 1),
  ("inline indentation ignored", G+"inline_template.rb", "file: content.start_offset + written.bytesize - text.bytesize", "file: content.start_offset", 1),
  ("inline lines not split", G+"inline_template.rb", "length: to - from)", "length: segment.length)", 1),
  ("inline errors not baselined", G+"diagnostics.rb", "contexts: unit ? unit[\"controllers\"] : [], template: true)", "contexts: unit ? unit[\"controllers\"] : [], template: false)", 1),
  ("detail keeps Sorbet's blank line", G+"diagnostics.rb", '      detail = detail.sub(/\\n+\\z/, "")\n', "", 1),
  ("editor exit code from Sorbet", G+"lsp.rb", "      @shut_down ? 0 : 1\n", "      @exiting && wait.value.success? ? 0 : 1\n", 1),
  ("editor exits 0 without shutdown", G+"lsp.rb", "      @shut_down ? 0 : 1\n", "      0\n", 1),
  ("ivar values from locals untyped", G+"ivar_types.rb", "      return false if node.is_a?(Prism::InstanceVariableWriteNode) || node.is_a?(Prism::ReturnNode)\n", "      return false if node.is_a?(Prism::InstanceVariableWriteNode) || node.is_a?(Prism::ReturnNode) || node.is_a?(Prism::LocalVariableReadNode) || node.is_a?(Prism::IfNode)\n", 1),
  ("ivar read in a block typed", G+"ivar_types.rb", "      return false if in_block && node.is_a?(Prism::InstanceVariableReadNode)\n", "", 1),
  ("ivar rewritten by its value typed", G+"ivar_flow.rb", "        reads = nil if reads&.any? && !((found = effects(node.value)) && (found.last & reads).empty?)\n", "", 1),
  ("one ivar probe pass", G+"ivar_flow.rb", "    PASSES = 3\n", "    PASSES = 1\n", 1),
  ("new ivar types not re-analyzed", G+"ivar_flow.rb", "          if answered.keys.any? { |key| found.key?(key) }\n", "          if false\n", 1),
  ("single state keeps unknown values", G+"ivar_flow.rb", "      return states if states.size < 2 && states.none? { |s| s.values.value?(nil) }\n", "      return states if states.size < 2\n", 1),
  ("dead code reported per context", G+"diagnostics.rb", "      return false unless NEEDLESS.include?(diagnostic.code)\n", "      return false\n", 1),
  ("code dead everywhere dropped", G+"diagnostics.rb", "      programs.positive? && programs < @programs[diagnostic.path]\n", "      true\n", 1),
  ("editor shows dead code per context", G+"lsp.rb", '        Diagnostics::NEEDLESS.include?(d["code"].to_s) &&\n', "        false &&\n", 1),
  ("diagnostics in Sorbet's order", G+"diagnostics.rb", "      self.class.sort(merged)\n", "      merged\n", 1),
  ("contexts in Sorbet's order", G+"diagnostics.rb", "same.flat_map(&:contexts).uniq.sort", "same.flat_map(&:contexts).uniq", 1),
  ("findings after Sorbet's errors", G+"cli.rb", "      Diagnostics.sort(parsed + findings)", "      parsed + findings", 1),
  ("clean contexts not named", G+"diagnostics.rb", "unaffected = contexts.empty? ? [] : @controllers[same.first.path].sort - contexts", "unaffected = []", 1),
  ("inline template in the editor", G+"lsp.rb", "compiler.programs_by_template.partition { |path, _| compiler.inline?(path) }", "compiler.programs_by_template.partition { |path, _| false }", 1),
  ("stale snapshot kept", G+"snapshot_runner.rb", "changed since it was taken\" if changed.any?", "changed since it was taken\" if false", 1),
  ("ivar flow sources not watched", G+"snapshot_runner.rb", '.filter_map { |c| c.dig("ivar_flow", "sources") }', ".filter_map { nil }", 1),
  ("snapshot retaken every run", G+"cli.rb", "      reason = runner.reason or return true\n", "      reason = runner.reason || \"forced\"\n", 1),
  ("editor refuses without a snapshot", G+"lsp.rb", "          @snapshot.run\n", "          return 1\n", 1),
  ("failed snapshot ignored", G+"snapshot_runner.rb", '      raise Error, "`erb_check snapshot` failed: #{output}" unless status.success?\n', "", 1),
  ("suggested private type escapes", G+"suggest_sigs.rb", 'usable = TypeProbe.new(@config, "suggest_probes").usable(drafts.flat_map { |_, typed, _| typed.values }.uniq)', "usable = drafts.flat_map { |_, typed, _| typed.values }", 1),
  ("nil caller not nilable", G+"suggest_sigs.rb", 'next nilable = true if type == "::NilClass"', 'next if type == "::NilClass"', 1),
  ("nil default not nilable", G+"suggest_sigs.rb", 'nilable = param.default == "nil"', "nilable = false", 1),
  ("disagreeing callers typed", G+"suggest_sigs.rb", "case by_type.size", "case [by_type.size, 1].min", 1),
  ("untyped caller ignored", G+"suggest_sigs.rb", 'next notes << "#{param.name} left out: no type at #{listed(untyped)}" if untyped.any?', "found = found.transform_values(&:compact).reject { |_, t| t.empty? } if untyped.any?", 1),
  ("callers' values not revealed", G+"compiler.rb", '          next [offset, length, "T.reveal_type("]', "          next", 1),
  ("Ruby callers ignored", G+"suggest_sigs.rb", "@compiler.graph.ruby_arguments.each", "[].each", 1),
  ("trim style ignored", G+"suggest_sigs.rb", 'trim = source[close - 1] == "-" ? "-" : ""', 'trim = ""', 1),
  ("typed locals first in the sig", G+"compiler.rb", "(names | types.keys).each do |name|", "(types.keys | names).each do |name|", 1),
  ("Ruby callers' values not checked", G+"compiler.rb", "      @findings.concat(ruby_value_findings)\n", "", 1),
  ("helper renders not followed", G+"render_graph.rb", "          yield call, namespace, users.empty? ? nil : users, true, where", "          yield call, namespace, nil, true, where", 1),
  ("helper followed for every controller", G+"render_graph.rb", "(c[field] || []).each { |m| users[m] << c[\"name\"] if @live.include?(c[\"name\"]) }", "(c[field] || []).each { |m| @controllers.each_key { |n| users[m] << n if @live.include?(n) } }", 1),
  ("collection items not checked", G+"render_graph.rb", "        found << [as, collection, :each]\n", "", 1),
  ("collection checked as one item", G+"compiler.rb", "check_#{'each_' if kind == :each}#{name}(", "check_#{name}(", 1),
  ("object not checked", G+"render_graph.rb", "        found << [as, object, :value]\n", "", 1),
  ("check errors outside the check kept", G+"type_probe.rb", "next unless key && detail.any? { |text| text.include?(\"ErbCheck::Generated::L\") }", "next unless key", 1),
  ("renderer's ivars not inherited", G+"ivar_flow.rb", "          [viewed(types_for(renderer, controller, seen + [path]))]", "          return {}", 1),
  ("layout ivars not inherited", G+"ivar_flow.rb", "          [layout_values(controller)]", "          return {}", 1),
  ("view writes inherited", G+"ivar_flow.rb", "@view_writes ? values.except(*@view_writes) : {}", "values", 1),
  ("helper writes ignored", G+"compiler.rb", "      helpers.each { |source| names.concat(ivar_accesses(Prism.parse(source).value).last) }\n", "", 1),
  ("ivars set by name ignored", G+"compiler.rb", '      return if (@sources.values + helpers).any? { |source| source.include?("instance_variable_set") }\n', "", 1),
  ("layout typed past an unrun render", G+"ivar_flow.rb", "          return unless @records.key?([name, site])\n", "", 1),
  ("untyped assignments not ranked", G+"ivar_flow.rb", '      @untyped_writes[[@controller["name"], node.name.to_s]] << write if type.nil? && (reads.empty? || @asked.include?(key))\n', "", 1),
  ("layoutless renders hold back the layout", G+"ivar_flow.rb", "(n.receiver.nil? || n.receiver.is_a?(Prism::SelfNode)) && layout?(n)", "(n.receiver.nil? || n.receiver.is_a?(Prism::SelfNode))", 1),
  ("unprobed values ranked", G+"ivar_flow.rb", "      return if reads.nil?\n", '      return @untyped_writes[[@controller["name"], node.name.to_s]] << [@file, node.location.start_line, node.value.slice] && nil if reads.nil?\n', 1),
  ("same value on several lines counted apart", G+"compiler.rb", "sites.map { |file, _, value| [file, value] }.uniq.each { |key| counts[key] += 1 }", "sites.map { |file, line, value| [file, value, line] }.uniq.each { |file, value, _| counts[[file, value]] += 1 }", 1),
  ("quoted literal with parentheses left unwidened", G+"type_probe.rb", '      text = text.gsub(/\\b(String|Integer|Float|Symbol)\\((?:"(?:[^"\\\\]|\\\\.)*"|:"(?:[^"\\\\]|\\\\.)*"|[^()"]*)\\)/) { Regexp.last_match(1) }', '      text = text.gsub(/\\b(?:String|Integer|Float|Symbol)\\([^()]*\\)/) { |s| s.split("(").first }', 1),
  ("templateless actions join the layout", G+"ivar_flow.rb", "controller == name && (sites.include?(caller) || @graph.implicitly_rendered?(caller))", "controller == name && (sites.include?(caller) || caller.include?(\"#\"))", 1),
  ("T.let ignored", G+"ivar_types.rb", "return declared?(node.value) || safe_value?(node.value) ? [node] : []", "return safe_value?(node.value) ? [node] : []", 1),
  ("rescue starts after the body", G+"ivar_flow.rb", "      start = states.map { |s| state(writes ? s.values.except(*writes) : {}, s.rendered, s.returned, wrote(s.written, writes)) }", "      start = body", 1),
  ("rescue keeps the body's writes", G+"ivar_flow.rb", "state(writes ? s.values.except(*writes) : {}, s.rendered, s.returned, wrote(s.written, writes))", "state(s.values, s.rendered, s.returned, wrote(s.written, writes))", 1),
  ("ensure modeled", G+"ivar_flow.rb", "node.ensure_clause || contains?(node, Prism::RetryNode) ? unknown", "contains?(node, Prism::RetryNode) ? unknown", 1),
  ("rescue into an ivar ignored", G+"ivar_flow.rb", "reference && !reference.is_a?(Prism::LocalVariableTargetNode) ? unknown(reference, start) : start", "start", 1),
  ("rescue unknown", G+"ivar_flow.rb", ": rescued(node, active)", ": unknown(node, active)", 1),
  ("retry modeled", G+"ivar_flow.rb", "node.ensure_clause || contains?(node, Prism::RetryNode) ? unknown", "node.ensure_clause ? unknown", 1),
  ("page writes ignored", G+"ivar_flow.rb", "[values.merge(writes.compact).except(*unknown), wrote(", "[values.except(*writes.keys, *unknown), wrote(", 1),
  ("branch writes typed", G+"compiler.rb", "top.include?(n) && literal_type(n.value)", "literal_type(n.value)", 1),
  ("non-literal page writes typed", G+"compiler.rb", "top.include?(n) && literal_type(n.value) }", "top.include?(n) && (literal_type(n.value) || \"::Integer\") }", 1),
  ("nested writes trusted", G+"ivar_flow.rb", "unknown = writes.select { |_, type| type.nil? }.keys + @nested_writes.to_a", "unknown = writes.select { |_, type| type.nil? }.keys", 1),
  ("unseen page trusted", G+"ivar_flow.rb", "next [[values.except(*@view_writes), ALL]] if pages.empty?", "next [[values, ALL]] if pages.empty?", 1),
  ("rendered pages' writes ignored", G+"compiler.rb", "page_writes: with_rendered_pages(page_writes)", "page_writes: page_writes", 1),
  ("rendered pages not followed", G+"compiler.rb", "          queue.concat(inside[template.path])\n", "", 1),
  ("pages rendered from partials trusted", G+"compiler.rb", "rendered_pages.select { |_, callers| callers.any?(&:partial?) }.keys", "[]", 1),
  ("unknown method writes nothing", G+"ivar_flow.rb", "return states.map { |s| state({}, s.rendered, s.returned, ALL) } unless found", "return states.map { |s| state({}, s.rendered, s.returned, s.written) } unless found", 1),
  ("around callback writes nothing", G+"ivar_flow.rb", "            states = states.map { |s| state({}, s.rendered, s.returned, ALL) }\n", "            states = states.map { |s| state({}, s.rendered, s.returned, s.written) }\n", 1),
  ("app initializer writes nothing", G+"ivar_flow.rb", "@metadata[\"methods\"].key?(\"initialize\") ? ALL : Set.new", "Set.new", 1),
  ("unassigned not nil", G+"ivar_flow.rb", "        next values if written == ALL\n", "        next values\n", 1),
  ("unbounded paths read as nil", G+"ivar_flow.rb", "        next values if written == ALL\n\n", "", 1),
  ("written paths read as nil", G+"ivar_flow.rb", "values.key?(n) || written.include?(n)", "values.key?(n)", 1),
  ("nil log counts unread ivars", G+"compiler.rb", "@ivar_flow.assumed_nil.fetch(c, []) & program[\"types\"].keys", "@ivar_flow.assumed_nil.fetch(c, [])", 1),
  ("nil log counts every ivar", G+"ivar_flow.rb", "nils = joined.keys.reject { |n| plain[n] == joined[n] }", "nils = joined.keys", 1),
]
only = sys.argv[1:]
missed = []
for name, path, old, new, sites in ROWS:
    if only and name not in only:
        continue
    src = open(path).read()
    n = src.count(old)
    if n != sites:
        sys.exit(f"ABORT {name}: expected {sites} site(s), tree has {n}")
    open(path, "w").write(src.replace(old, new))
    try:
        r = subprocess.run(RSPEC + ["--seed", "7", "spec"], capture_output=True, text=True)
    finally:
        open(path, "w").write(src)
    out = next((l for l in r.stdout.splitlines() if " example" in l and "failure" in l), r.stdout.strip()[-200:])
    caught = r.returncode != 0 and " example" in out and " 0 failures" not in out
    print(("CAUGHT " if caught else "MISSED ") + f"{name}: {out}", flush=True)
    if not caught:
        missed.append(name)
sys.exit(bool(missed))
