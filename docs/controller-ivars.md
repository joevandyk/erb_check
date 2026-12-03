# Controller instance variables

```ruby
class OrdersController < ApplicationController
  before_action :load_order, only: :show

  def show; end

  private

  def load_order
    @order = Order.find(params[:id])
  end
end
```

If Sorbet knows that `Order.find` returns `Order`, `@order.totl` in `orders/show.html.erb`
reports an error on `totl` at the template's own position. `@order.total` passes when the
method exists. No model-name heuristic is involved: missing RBIs mean missing information.

## Where the types come from

The Rails snapshot records method source locations, source digests, and the effective
`_process_action_callbacks` chain. This includes inherited methods and Rails' normalized
`only`, `except`, prepend, skip, `if` and `unless` rules. It never runs actions or predicates.
Older snapshots remain usable, but provide no controller ivar facts.

Compilation runs Sorbet on temporary controller/source copies containing `T.reveal_type`
around supported assignment values. The original files are excluded from this probe run,
so methods are never defined twice. Copies preserve lexical scope and are removed afterward.
Application files are not edited. Literal types are widened; only reusable nominal types,
unions, nilable types and supported standard containers are copied into generated declarations.
Unknown types, including unknown elements inside containers, remain unknown.
A second run validates distinct type expressions outside the controller's lexical scope, rejecting
private constants and incomplete generic types before they can cause generated-code errors.

Supported values include `T.let`, constructors, model finders and signed method calls when
Sorbet supplies a type. Their expressions must not depend on local variables or ivars, contain
blocks or nested control flow, or use SQL projection calls (`select`, `reselect`, `find_by_sql`).
Projected columns can exist at runtime without appearing in a model's nominal type.

The execution analysis tracks assignments through supported branches, `respond_to` format blocks
and calls to known controller methods. It records state at each literal `render`, and at implicit
rendering after the action returns. A `render` does not return from the Ruby method. A callback that
performed a response halts the remaining callback/action chain. Redirects, `head`, `send_data` and
`send_file` do not cause an implicit template render. Unconditional `return` can still lead to
implicit rendering.

Methods defined outside the app (Rails, gems: `params`, `current_user`, Devise or paper_trail
callbacks) are assumed to leave the controller's ivars alone. The exceptions are calls that write
or remove ivars or run code chosen at runtime (`send`, `public_send`, `instance_variable_set`,
`remove_instance_variable`, `instance_exec`, `tap`, `try` and similar), Devise's `sign_in` and
`sign_out` (they set `@current_<scope>`), an action inherited from a library, and any call when the
app defines `method_missing`. These forget every fact.

A block, loop, `case`, `begin`/`rescue`, `||=` or `super` forgets only the ivars it can write,
itself or through the app methods it calls (for `super`, every other app definition of the method).
It forgets every fact if it hands `self` to another object, calls a closure through a local, or calls
an app method with no `def` (an `attr_writer`, `delegate`).

Guards narrow where Ruby guarantees them: on the side where `@order`, `@order.present?`,
`@order&.paid?`, `!@order.nil?` or `!@order.blank?` held, `@order` isn't nil, through `!`, `&&`,
`||`, `unless` and modifier forms. So `return redirect_to(orders_path) unless @order` leaves
`::Order` for the template, and `return if @order.nil? || @order.user.nil?` narrows `@order`. The
other side keeps its type.

All paths and actions reaching a template in one controller contribute to its type. Two known
types become `T.any(A, B)`, never `T.all`. If any incoming path lacks a fact, that ivar is untyped.
An explicit nil assignment or a nilable Sorbet return type can introduce nil; an absent assignment
or unsupported analysis cannot. A condition or statement the analysis can't read (`return if
order_missing?`, `case @order when nil then return end`, a test of a local assigned from the ivar)
discards the nilable and union types of the ivars it reads, directly or through app methods, instead
of carrying an unrefined type past it. A guard whose failing side returns a call erb_check can't see
render (`return not_found unless @order` with `not_found` from a gem) leaves the action's own
template nilable, since that return may still render it. Authentication helpers keep their
existing signatures; no directory name implies that `current_user` is present.

A partial rendered by a template gets the types that template has, joined over every template and
controller render that reaches it, so a partial rendered by a partial or a layout inherits too. A layout
gets what every render of its controller has in common: each render the flow ran, and each action that
renders a template.

Controllers with the same helpers share a generated program only when the types used by that
template also agree. Controller ivars are declared in a synthetic initializer, separate from
the engine output and source map. ViewComponent initializers and types are untouched.

## Deliberately untyped

- A template with no known rendering action, an unknown incoming render edge, or stale source metadata.
- An ivar a template or an `app/helpers` module writes, in a partial or layout rendered by a template: the
  writer may run first. Nothing carries over when a template or helper calls `instance_variable_set`.
- A layout of a controller with a render the analysis doesn't run (a `rescue_from` handler, say), other
  than a partial, data or text render or `layout: false`.
- An ivar most actions never assign, such as a layout's `@hide_nav` flag: an unassigned ivar is unknown,
  not nil.
- An ivar that the template itself writes, including compound writes.
- Facts an unsupported statement can write, and every fact after a dynamic call, a recursive call or
  one of the other unbounded cases above. Later straightforward assignments can recover facts.
- Facts preceding an around callback. If it yields, later callbacks and the action run from unknown
  state. Both explicit and Rails implicit rendering occur inside that yield; a wrapper's own render
  remains an unmodeled edge.
- Conditional callback writes without a known value on the skipped path. Arbitrary conditions are
  alternatives, not assumed true. Predicate execution can also invalidate facts.
- Display-only Sorbet types such as shapes, tuples, attached classes and unresolved type members.

This is source analysis, not a proof about arbitrary metaprogramming. Runtime method replacement,
reflective writes hidden inside other objects, library methods that write an ivar the app also
assigns (beyond the exceptions above, including a library calling an app override that does), and
template helpers that secretly mutate controller ivars are outside the supported contract. Refresh snapshots after changing callback registrations,
including registrations in initializers. No controller source or type result cache persists between
checks. In the editor, Ruby/RBI changes withdraw inferred types until restart with a fresh snapshot.

## Reading the results

`erb_check report` counts typed reads per generated program, so the same template checked in two
different contexts can contribute twice. `sorbet/erb_check/ivars.json` records the template,
controllers, inferred types, read names (including repeated reads), and counts for each program.
Component ivars are excluded from these controller counts. `report` also lists the assignments behind
untyped reads that Sorbet was asked about and couldn't type, by how many reads each leaves untyped (the
same value on several lines of a file is one entry; `--top N` lists N, 20 by default). A sig on the method
the value calls, or a `T.let`, types them. Values that read another ivar or use a block aren't asked about,
so aren't listed.

Sorbet's ordinary limitations still apply. For example, `if @order.user` does not narrow a
second `@order.user` call, and a generated association RBI can be broader than a database constraint.
Those diagnostics are not suppressed. Improve the application/RBI contract or use a checked local;
erb_check never invents nonnil associations or inserts `T.must` to make them disappear.

The integration specs run real Sorbet against planted mistakes, Rails' real callback chain, and
the editor proxy. `script/mutate.py` independently breaks these rules and must exit successfully
only when every selected mutation causes a spec failure.
