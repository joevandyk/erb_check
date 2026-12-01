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
  ("callers' locals ignored", G+"compiler.rb", "          sets.map { |set| [context, controllers, set.grep(LOCAL_NAME) - KEYWORDS] }", "          [[context, controllers, []]]", 1),
  ("editor columns as bytes", G+"lsp.rb", '(@lines[line] || "").byteslice(0, bytes).scrub.each_char.sum { |char| char.ord > 0xFFFF ? 2 : 1 }', "bytes", 1),
  ("editor text ignored", G+"lsp.rb", 'when "textDocument/didOpen" then sync(path, message.dig("params", "textDocument", "text")) if path', 'when "textDocument/didOpen" then nil', 1),
  ("untyped locals checked", G+"compiler.rb", "        next unless typed_locals(callee).include?(name)\n", "", 1),
  ("values not checked", G+"compiler.rb", "wraps = receiver ? [] : value_checks(template, source, controllers)", "wraps = []", 1),
]
only = sys.argv[1:]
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
    print(("CAUGHT " if " 0 failures" not in out else "MISSED ") + f"{name}: {out}")
