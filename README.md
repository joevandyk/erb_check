# erb_check

**Website, with examples and a migration guide: [joevandyk.github.io/erb_check](https://joevandyk.github.io/erb_check/)**

Sorbet type-checks Ruby files but not the Ruby in your ERB templates, and it won't
([sorbet#8148](https://github.com/sorbet/sorbet/issues/8148)). erb_check compiles each template the way
Rails does, runs Sorbet over the result with the rest of your app, and reports each error at the
template's own line and column:

```
app/views/orders/_summary.html.erb:12:7: Method `totl` does not exist on `Order` https://srb.help/7003
app/views/admin/_nav.html.erb:161:38: Method `has_role?` does not exist on `NilClass` component of `T.nilable(User)` https://srb.help/7003
app/controllers/orders_controller.rb:40: Renders app/views/orders/_card.html.erb without required locals order [ERB1001]
```

## What it checks

- **Each template as the view its controllers really give it.** A snapshot of your booted app records
  every controller's helper modules, route helpers and `helper_method`s, inherited ones included.
  erb_check follows your literal `render` calls the way Rails resolves them, so a partial rendered by
  two controllers is checked against both, and a helper only one of them has is an error in the other.
- **Strict locals as keyword arguments.** `<%# locals: (order:, compact: false) -%>` becomes the
  method's parameters, and their types are Sorbet's ([Typing locals](#typing-locals)). A literal `render` that
  omits a required local, or passes one the template doesn't declare, is reported at the call. Each value it
  passes is checked against the partial's types where the value is written: in a template as a Sorbet error there, in a controller or helper as ERB1004 at its line.
  A collection render's collection is checked as `T::Enumerable` of the local's type. A render in a concern
  is followed for every controller that includes it, and a helper's for every controller whose views include
  the helper.
- **Partials without strict locals** get the locals their literal callers pass. A partial no literal call
  reaches gets the locals an object or collection render would give it (`post`, `post_counter` and
  `post_iteration` in `_post`), untyped.
- **ViewComponent templates** run inside their component class, with its slot methods declared. That includes
  a template written in the class with `erb_template` (ViewComponent 3.3 and later), whose errors are reported
  at their line and column in the `.rb` file. Sorbet doesn't see ViewComponent's `*_template` methods, which
  it defines with `method_missing`, so declare `erb_template` in a shim:

  ```ruby
  # sorbet/rbi/shims/view_component.rbi
  class ViewComponent::Base
    sig { params(source: String).void }
    def self.erb_template(source); end
  end
  ```
- **Controller instance variables** get Sorbet's types when supported assignments and the effective
  callback chain establish them before rendering. Inherited actions, callback order and filters, skips,
  early responses, `respond_to` blocks and literal renders participate, and guards such as
  `return redirect_to(orders_path) unless @order` narrow nil away. A partial gets the types every template
  rendering it has, and a layout what every render of its controller has in common, with the literals each page
  assigns and nil where a path never assigns the ivar. `rescue` clauses and `T.let` declarations count. Different
  types reaching one template form a union; a missing fact stays `T.untyped`. [Supported cases and limits](docs/controller-ivars.md).
- **Output identical to Rails.** Templates compile with Rails' own Erubi handler, or with Herb for the
  formats your app compiles with Herb, byte for byte: Rails main's Herb handler, or ReActionView's with
  `config.intercept_erb = true`. `.html.herb` templates compile with Herb.

Untyped locals and controller instance variables without a proven type are `T.untyped`.
Sorbet checks calls on what it can type: helpers, constants, typed locals and ivars, and chains from typed methods.

## Requirements

Rails 8.1 or later, Sorbet, Tapioca 0.19.1 or later (for
your gems' and models' RBIs), and Herb 0.11.

## Setup

```ruby
# Gemfile
gem "sorbet-runtime"

group :development, :test do
  gem "sorbet", require: false
  gem "tapioca", ">= 0.19.1", require: false
  gem "erb_check", require: false
end
```

```sh
bundle install
bundle exec tapioca init         # sorbet/config, and RBIs for your gems
bundle exec tapioca dsl          # RBIs for your models, routes and helpers
echo "--ignore=sorbet/erb_check/" >> sorbet/config
bundle exec erb_check check
```

erb_check names its generated files to Sorbet itself, so `erb_check check` and `erb_check lsp` still check
them, while plain `srb tc` and Sorbet's own editor server skip them instead of reporting template errors
against generated class names. `check` also adds a file with a deliberate error to every Sorbet run and
fails if Sorbet doesn't report it, so a setup that leaves the templates unchecked can't pass.

```sh
bundle exec erb_check check      # compiles templates, runs Sorbet, reports new template errors (--all: every one)
bundle exec erb_check baseline   # records today's template errors, so `check` fails only on new ones
bundle exec erb_check report     # what was checked, and the render calls erb_check couldn't follow
bundle exec erb_check lsp        # language server for your editor (below)
bundle exec erb_check snapshot   # boots the app and records its controllers, helpers and components
bundle exec erb_check suggest-types [--write] [paths]  # types for each template's locals, from its callers (below)
bundle exec erb_check convert-locals [--write] [paths] # rewrites erb_check 0.4's locals_sig lines (below)
```

`check`, `baseline`, `compile` and `report` take the snapshot first when there is none, another erb_check
version took it, or a file it read has changed since: a controller, helper, mailer, component or routes file,
or any file a controller's callbacks and actions came from. They print a line saying so, since it boots the app, and fail with the
app's output if it doesn't boot. A current snapshot costs nothing.

The generated code, snapshot and RBIs go to `sorbet/erb_check/`; add it to `.gitignore`. Commit
`.erbcheck-baseline.json`. In CI, run `tapioca gem`, `tapioca dsl`, `erb_check snapshot` and then
`erb_check check`, which exits non-zero on new template errors or any Sorbet error elsewhere. Running
`snapshot` as its own step keeps a boot failure apart from template errors; `check` then finds it current
and doesn't boot the app again.

## Typing locals

Write each local's type in RBS, in a `#:` comment on the line directly above it, inside Rails' own `locals:`
declaration:

```erb
<%# locals: (
  #: Order
  order:,
  #: Array[LineItem]
  items:,
  #: User?
  viewer: nil,
  #: bool
  compact: false
) -%>
```

Rails reads and enforces the declaration as it is. erb_check translates each type to Sorbet the way Sorbet's own
RBS comments do (`bool` is `T::Boolean`, `Post?` is `T.nilable(Post)`, `Post | String` is `T.any(Post, String)`,
`Array[Post]` is `T::Array[Post]`, `untyped` is `T.untyped`; [Sorbet's rules](https://sorbet.org/docs/rbs-support)),
and Sorbet checks the types: an error in a type points at it in the comment. A local with no `#:` comment stays
`T.untyped`. erb_check reports a `#:` comment that isn't directly above a local (ERB1006), and a type that isn't
RBS or that Sorbet doesn't support there, such as an interface or a literal like `1` (ERB1007).

Rails reads the declaration across lines and stops at the first `)` that ends a line, so no line inside it can
end with `)`: a grouped type such as `#: (Post | String)` on its own line, or a default such as
`count: Integer("0")` ending one, leaves Rails a declaration it can't compile, and the template raises when
rendered. erb_check reports that (ERB1005) with the
line where Rails stops. Write `(Post | String)?`, or put text after the `)` on the same line, such as a comment.

### Upgrading from `locals_sig`

erb_check 0.4 and earlier read types from a `locals_sig` comment beside the declaration. erb_check no longer reads
it, and reports each `locals_sig` line (ERB1003). `erb_check convert-locals` prints the diff that moves each
`locals_sig`'s types into its template's `locals:` as RBS and deletes the `locals_sig` line; `--write` makes the
change, and leaves whatever follows the declaration as it was. Name files, directories or globs to convert only
those. It lists each template it can't convert and why: a type RBS can't express (such as `T.proc`), a
`locals_sig` that isn't a list of `name: Type`, or a declaration that already has `#:` types.

### From their callers

`erb_check suggest-types` suggests types for the locals of each template that declares strict locals without
typing them, from the types Sorbet gives the values its literal callers pass, in templates and in controllers:

```
app/views/posts/_post.html.erb:1: compact: bool
  post left out: callers disagree: ::Post at app/views/admin/posts/index.html.erb:4, T.nilable(::String) at app/views/posts/index.html.erb:3
```

A local is typed when every caller passes it a value Sorbet types and the callers agree; it's nilable when a
caller can pass nil or its default is `nil`. Every other local is left out, with the reason and the callers,
so you can decide; a caller passing an untyped value, or locals erb_check can't read, leaves it out. Name files,
directories or globs to suggest for only those, and add `--write` to write the types into each template's
`locals:`. Calls erb_check can't follow (helpers, `render partial: name`) aren't consulted, so check the result
with `erb_check check`.

### In your specs

Sorbet can't check a local whose caller passes an untyped value, such as a hash built in a controller. To check
those as your specs render them, add one line to `spec/rails_helper.rb`, after the app loads (it needs
`sorbet-runtime` in your bundle):

```ruby
require "erb_check/rspec"
```

Each render then checks the locals it passes against the template's `#:` types with sorbet-runtime, as a sig
checks its arguments: the value's class, not an array's elements or a relation's rows. A local that doesn't
match fails the example, including one rendered on another thread, such as a system spec's server:

```
app/views/orders/_date_filter.html.erb:3: starts_on is declared `String?`, but the render passed ActiveSupport::TimeWithZone
```

Tapioca's `Post::PrivateRelation` and `Post::PrivateAssociationRelation` check as `ActiveRecord::Relation`, and
`Post::PrivateCollectionProxy` as `ActiveRecord::Associations::CollectionProxy`, since those classes exist only
in RBIs. `instance_double(Post)` passes where a `Post` would; `object_double` and `class_double` check the object
they stand for, and a plain `double` fails. A type naming another constant that doesn't exist at runtime is
skipped, with a warning naming it. Each template's types are read once, and a check costs about a microsecond.

## In your editor

`erb_check lsp` runs Sorbet's language server and stands in front of it, so point your editor's Ruby
*and* ERB files at it in place of `srb tc --lsp`. Ruby files behave exactly as under Sorbet. In a template
you get Sorbet's errors as you type, before you save, plus hover, go to definition, references and
completion on the template's Ruby. Without a snapshot it takes one before it starts, which boots the app
once. When you save a
controller, helper, mailer, component or routes file, or a file a controller's callbacks came from (or one
changed while the server was stopped), it
re-runs `erb_check snapshot` in the background and re-checks your templates against it, so a new helper or
`helper_method` is known without a restart; saves made while that runs are picked up when it finishes. If
the app fails to boot, the server keeps the last snapshot and shows the error. Neovim:

```lua
vim.lsp.config("erb_check", {
  cmd = { "bundle", "exec", "erb_check", "lsp" },
  filetypes = { "ruby", "eruby" },
  root_markers = { ".erbcheck.yml", "Gemfile" },
})
vim.lsp.enable("erb_check")
```

Any client that can run a command for `ruby` and `erb` files works the same way. Sorbet's quick fixes
aren't offered in templates. A Ruby/RBI edit withdraws inferred controller ivar types until the server
next refreshes the snapshot.

## Configuration

Everything is optional. `.erbcheck.yml`:

```yaml
roots: [app/views, app/components]        # where templates live
default_context: ApplicationController    # the controller a template nothing renders is checked as
contexts:                                  # templates rendered in ways erb_check can't follow
  "app/views/admin/_partner_nav.html.erb": PartnerController
contracts:                                 # locals for templates that don't declare them yet
  "app/views/tasks/_detail.html.erb": { locals: "task:, compact: nil" }    # untyped
render_wrappers:                           # app methods that render a template from a path and a hash
  - { class: Labels::Printer, method: render, path: path, locals: variables, root: app/lib/labels,
      controller: ApplicationController }
sorbet: [bundle, exec, srb, tc]
baseline: .erbcheck-baseline.json
```

In a template:

```erb
<%# typed: false %>                          check this template less strictly
<%# erb_check: ignore -- reason %>           skip it; the reason shows in `erb_check report`
```

## Development

```sh
bundle install
bundle exec rspec             # the end-to-end specs run the real Sorbet binary from sorbet-static
python3 script/mutate.py      # breaks one rule at a time; every row must make a spec fail
```

## How it works

1. **Snapshot.** Records each controller's and mailer's lookup prefixes, layout, helper chain and
   `helper_method`s, method source locations, effective callbacks and source digests, the routes, and
   each component's templates and slots. Compiling never boots Rails.
2. **Render graph.** Reads every literal `render` in your Ruby and templates. A name without a slash
   resolves through the rendering controller's prefixes, an action renders its own template, and a
   controller that renders a page renders its layout. Unrouted controllers render nothing. A template
   nothing reaches is checked as its directory's controller, marked as a guess.
3. **View contexts.** Controllers with the same helpers share one RBI class, so a big app has a few
   dozen contexts.
4. **Compile.** Each template becomes a method in a class that inherits its context, once per context
   and set of locals and ivar types. Sorbet probes supported controller assignments in temporary
   copies of their original scope, then validates reusable type expressions; execution analysis
   carries those facts to renders.
   The engines record every Ruby fragment they copy, and erb_check finds each in the
   template's Ruby (whole tokens only), so every copied byte maps back exactly.
5. **Diagnostics.** Sorbet's output is mapped through those maps. The same error in several contexts is
   reported once, naming them; one found in only some of a template's contexts also names the controllers
   without it, as in `(checked as PostsController; no error as Admin::PostsController)`. Errors print
   sorted by file, line and column, the same on every run. An error in code erb_check generated is
   reported as erb_check's failure, and the baseline never hides one.

## Limits

- Calls on untyped locals and instance variables aren't checked; [type the locals](#typing-locals).
  `report` shows ivar coverage and ranks the untyped assignments behind ivar reads, so you know which sigs to
  add first; `sorbet/erb_check/ivars.json` records each program's inferred types.
- Typed ivars expose existing Sorbet/RBI limitations too: repeated association guards don't narrow a
  subsequent method call, and an RBI may declare a persisted association nullable. These diagnostics
  remain visible; erb_check doesn't strengthen application contracts or suppress them.
- A render in a module a controller includes (a concern), a model, a component or a `render_wrappers` method isn't
  followed, so the values it passes aren't checked.
- Sorbet doesn't narrow on `respond_to?(:helper)` or `defined?(local)`, so a guard written that way
  still reports the call. Declare the local with a default instead.
- Render targets that aren't literal (`render @post`, `render partial: name`) can't be followed. A partial only
  they reach is checked as its directory's controller, with its object locals untyped; pin its controller in
  `contexts`. A partial that also has a literal caller gets only the locals literal callers pass.
- In the editor, who renders a template comes from the files on disk when the server started or last
  refreshed the snapshot; a render call added since in a template or a non-controller file is picked up then.
- Inline component templates are checked by `check`, not as you type in the editor. Only `erb_template` is
  read, and only a string literal or a heredoc that doesn't interpolate or use escapes: those leave the
  template's bytes as written in the file, so every error maps back to it.
