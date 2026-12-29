# Changelog

## 0.6.2 (2026-12-29)

- Works with herb 0.12, the first herb with precompiled builds for Ruby 4.1. CI runs on Ruby 4.1.

## 0.6.1 (2026-12-02)

- Typing controller ivars takes fewer Sorbet runs: each probe pass checks the types the pass before found, instead
  of a run of its own per pass.

## 0.6.0 (2026-12-02)

- `require "erb_check/rspec"` checks the locals each render in a spec passes against the template's `#:` types with
  sorbet-runtime, and fails the example on a mismatch with the template, line, local, type and the class passed.

## 0.5.0 (2026-12-02)

- More controller ivars get types: values built from locals, conditionals, blocks and `begin`/`rescue`, and values
  that read another ivar, typed from that ivar's type on each path that reaches them.
- Controller ivars: a `rescue` clause starts from what held before its body, less the body's writes; `T.let`'s
  declared type wins whatever the value; a layout takes the literals each page it's rendered with assigns, and
  reads an ivar as nil on render paths that never assign it when the flow reached them all (`report` lists where).
- Values a controller or helper passes in a literal `render` are checked against the partial's types
  and reported as ERB1004 at their line, with Sorbet's message. A helper's render is followed for every
  controller whose views include the helper, so its partial is also checked in those controllers' contexts. A
  collection render's collection is checked as `T::Enumerable` of the local's type, an object render's object as
  the local, and the locals passed beside them too.
- A render in a concern (a module the app defines that controllers include) is followed for every controller
  that includes it, for the contexts its partial is checked in and for ERB1004. The snapshot records each
  controller's app modules, so a snapshot another erb_check version took is retaken.
- Partials and layouts get controller ivar types: a partial what every template rendering it has, a layout what
  every render of its controller has in common, less any ivar a template or view helper writes.
- `report` lists the untyped assignments behind template ivar reads, by how many reads each leaves untyped
  (`--top N`, 20 by default), so you know which sigs to add first.
- A string or symbol literal whose value holds parentheses now widens to `String` or `Symbol` instead of
  leaving the ivar untyped.
- Breaking: erb_check supports Rails 8.1 and later only (`actionpack`/`actionview` `>= 8.1, < 9`).
- Breaking: locals are typed in RBS, in a `#:` comment directly above each local inside Rails' own `locals:`
  declaration, and erb_check no longer reads `locals_sig`. A `locals_sig` line is reported (ERB1003); run
  `erb_check convert-locals --write` to move its types into `locals:`. Types translate to Sorbet as Sorbet's RBS
  comments do, and an error in one points at it. New errors: ERB1005 for a declaration Rails reads only up to a
  `)` ending a line and can't compile, ERB1006 for a `#:` comment that types no local, and ERB1007 for a type that
  isn't RBS or that Sorbet doesn't support. `suggest-sigs` is now `suggest-types`, prints and writes RBS.
  `.erbcheck.yml` contracts take `locals` only, and refuse `locals_sig`. erb_check now depends on the rbs gem.

## 0.4.1 (2026-12-02)

- A template checked in several contexts no longer reports code as unreachable (7006), or `&.` as needless (7034),
  when another context runs it; both are still reported when every context agrees.

## 0.4.0 (2026-12-02)

- `erb_check suggest-sigs [--write] [paths]` suggests a `locals_sig` for each template that declares strict
  locals without one, from the types Sorbet gives the values its callers pass, and with `--write` inserts it.
  A `locals_sig` that types only some locals no longer fails with Sorbet's parameter-order error, and a template
  passing a partial `locals: some_hash` no longer crashes the compile.

## 0.3.0 (2026-12-02)

Upgrading: more ivars now have types, so `check` can report errors 0.2.0 couldn't see, mostly nil columns and
associations read on a typed ivar. Fix the real ones and `erb_check baseline` the rest.

- `lsp` exits 0 after the editor shuts it down, instead of passing on Sorbet's 100 when the workspace has type
  errors; `check` no longer prints an extra blank line on some runs.
- `lsp` takes the snapshot before it starts when there is none, instead of refusing to start.
- `check`, `baseline`, `compile` and `report` take the snapshot themselves when it's missing or stale, instead
  of warning. Stale now also covers the files a controller's ivar flow came from, which used to leave that
  controller's ivars untyped without a word.
- `check` prints errors sorted by file, line and column, the same on every run, and an error found in only
  some of a template's contexts names the controllers where it doesn't occur.
- More controller ivars get types: library calls (`params`, `current_user`, Devise and paper_trail callbacks)
  keep facts, a block, `case`, `rescue` or `||=` forgets only the ivars it can write, `respond_to` format
  blocks are followed, and guards like `return redirect_to(orders_path) unless @order`, `@order.present?`
  and `!@order.nil?` narrow nil away.

## 0.2.0 (2026-12-02)

- `locals_sig` is read only as `sig { params(order: ::Order).void }`, the form sorbet_erb and sorbet_view use.
  0.1.0's `order: ::Order` form, or a `sig` without `.void`, is reported as ERB1003 at its line, and refused
  in `.erbcheck.yml` contracts.
- `<%# sorbet_view: ignore %>` no longer skips a template; write `<%# erb_check: ignore -- why %>`.
- `lsp` re-runs `erb_check snapshot` in the background when you save a file the snapshot reads (controllers,
  helpers, mailers, components, routes), then re-checks the templates against it, so a new helper,
  `helper_method` or component is known without restarting the editor's server. If the snapshot fails, the
  server keeps the old one and shows the error.
- A ViewComponent template written in its class with `erb_template` is checked in its component, with each
  error reported at its line and column in the `.rb` file, past the indentation a squiggly heredoc strips.
- `snapshot` asks the ERB handler the app registered which engine it compiles with, so an app on Rails 7.1 to
  8.1 that compiles with Herb through ReActionView's `intercept_erb` is checked with Herb, in development
  (where filename comments and ReActionView's debug mode wrap the output) as well as in test. A handler whose
  output is neither Erubi's nor Herb's fails the snapshot, naming the handler.
- `.html.herb` templates (ReActionView's `herb` handler) are checked, compiled with Herb.

## 0.1.0 (2026-12-01)

- `check` and `baseline` name the generated files to Sorbet, so `sorbet/config` can ignore `sorbet/erb_check/`,
  and fail when Sorbet doesn't report a type erb_check reveals in every run, instead of passing templates
  Sorbet never saw. They read Sorbet's output the same way whatever `--error-url-base` sorbet/config sets.
  `lsp` reads `sorbet/config` without the `--ignore` patterns that would hide the generated programs.
- A partial without strict locals that no literal render reaches gets the local an object or collection
  render gives it (`post`, `post_counter`, `post_iteration` in `_post`), so a scaffold's `render @post`
  partial checks clean. A partial with literal callers gets only the locals they pass.
- `.erbcheck.yml` takes `sorbet:` as a string as well as a list, and `output:` with a trailing slash.
- `check` says when controllers, helpers, mailers, components or routes changed since the snapshot.
- `report` lists each render call it couldn't follow, at its file and line.
- Template errors leave out Sorbet's autocorrect offers; erb_check's own codes print as `[ERB1001]`.
- Strict locals are read with the installed Rails' pattern; CI runs against Rails 7.1, 7.2, 8.0 and 8.1.
- A missing `sorbet/config` gets a message naming `tapioca init`; `--help` and `--version` exit 0.
- The gem supports Rails 7.1 to 8.x (`actionpack`/`actionview` `< 9`).
- `check` and `baseline` fail when Sorbet exits unsuccessfully without an error they can parse, instead of
  reporting a clean app.
- An app `helper_method` with a sorbet-runtime `sig` is read where it was written, not from sorbet-runtime's
  wrapper, so it is declared in the view context instead of including its module (which broke on
  `requires_ancestor`).
- Controller ivar types from Sorbet assignment probes and conservative execution analysis, including
  inherited actions, ordered/conditional callbacks and skips, early responses and explicit renders.
  Render paths union their types; missing facts stay untyped. Snapshot freshness checks, editor
  invalidation on Ruby edits, and per-program coverage in `report` and `ivars.json`.
- `erb_check snapshot`, `compile`, `check`, `baseline` and `report`.
- Templates compiled with Rails' Erubi handler or Herb, mapped back byte for byte.
- View contexts from each controller's real helper chain and inherited `helper_method`s.
- A render graph that resolves literal renders through controller lookup prefixes, actions and layouts.
- Strict locals as keyword arguments, typed by `locals_sig`; render calls checked against them, and the
  values a template passes checked against the partial's types.
- ViewComponent templates in their component class, with slot methods declared.
- `.erbcheck.yml` contexts, contracts and render wrappers; a fingerprinted baseline.
- `erb_check lsp`: Sorbet's language server with templates checked as you type, and hover, definition,
  references and completion at template positions.
