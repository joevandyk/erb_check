# Changelog

## 0.1.0 (unreleased)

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
