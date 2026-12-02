# frozen_string_literal: true

require "spec_helper"

RSpec.describe ErbCheck::Contracts do
  it "reads strict locals with Rails' own pattern" do
    expect(described_class::STRICT_LOCALS.source).to eq(ActionView::Template::STRICT_LOCALS_REGEX.source)
  end

  it "reads strict locals, their types and the template's directives" do
    contracts = described_class.new(<<~ERB)
      <%# locals: (order:, compact: nil, **options) -%>
      <%# locals_sig: sig { params(order: ::Order, compact: T.nilable(T::Boolean)).void } %>
      <%# typed: false %>
      <%= order.token %>
    ERB

    expect(contracts.params.map { |p| [p.kind, p.name, p.default] }).to eq([[:required, "order", nil], [:optional, "compact", "nil"], [:rest, "options", nil]])
    expect(contracts.locals_sig.text).to eq("order: ::Order, compact: T.nilable(T::Boolean)")
    expect(contracts.source.byteslice(contracts.locals_sig.offset, 5)).to eq("order")
    expect(contracts.typed_names).to eq(%w[order compact])
    expect(contracts.typed).to eq("false")
    expect(contracts.ignore_reason).to be_nil
  end

  it "reads locals_sig only as `sig { params(...).void }`, and names the line of any other form" do
    standard = described_class.new("<%# locals: (order:) -%>\n<%# locals_sig: sig { params(order: ::Order).void } %>\n")
    expect(standard.typed_names).to eq(%w[order])
    expect(standard.malformed_locals_sig_line).to be_nil

    ["order: ::Order", "sig { params(order: ::Order) }"].each do |written|
      contracts = described_class.new("<%# locals: (order:) -%>\n<%# locals_sig: #{written} %>\n")
      expect(contracts.locals_sig).to be_nil
      expect(contracts.typed_names).to eq([])
      expect(contracts.malformed_locals_sig_line).to eq(2)
    end
  end

  it "refuses a config contract whose locals_sig isn't `sig { params(...).void }`" do
    contract = ->(sig) { { "contracts" => { "app/views/a/_b.html.erb" => { "locals" => "x:", "locals_sig" => sig } } } }
    expect { ErbCheck::Config.new("/app", contract.call("x: Integer")) }.to raise_error(ArgumentError, %r{app/views/a/_b})
    expect { ErbCheck::Config.new("/app", contract.call("sig { params(x: Integer).void }")) }.not_to raise_error
  end

  it "skips a template only with the ignore directive, keeping its reason" do
    expect(described_class.new("<%# erb_check: ignore -- third-party DSL %>\n").ignore_reason).to eq("third-party DSL")
    expect(described_class.new("<%# erb_check: ignore %>\n").ignore_reason).to eq("")
    expect(described_class.new("<%# sorbet_view: ignore %>\n").ignore_reason).to be_nil
    expect(described_class.new("<%# locals: () %>\n").ignore_reason).to be_nil
  end

  it "ignores a locals comment Rails wouldn't read" do
    expect(described_class.new("<%#locals: (order:) %>\n").strict_locals).to be_nil
    expect(described_class.new("<%= x %> <%# locals: (order:) %>\n").strict_locals.text).to eq("order:")
  end
end

RSpec.describe ErbCheck::RenderGraph do
  def graph(files, controllers:, routed: nil, wrappers: [])
    with_app(files) do |root|
      templates = ErbCheck::Inventory.new(root, ["app/views", "app/lib/labels"]).templates
      sources = templates.to_h { |t| [t.path, File.read(File.join(root, t.path))] }
      ruby = Dir.glob("#{root}/app/**/*.rb")
      data = snapshot(controllers:, routed:)
      yield ErbCheck::RenderGraph.new(templates:, snapshot: data, ruby_files: ruby, sources:, render_wrappers: wrappers).build
    end
  end

  let(:controllers) do
    [{ name: "ApplicationController", path: "application", abstract: true },
     { name: "Admin::OrdersController", path: "admin/orders", superclass: "ApplicationController",
       prefixes: %w[admin/orders admin application], actions: %w[index], layout: "admin" },
     { name: "Admin::ReportsController", path: "admin/reports", superclass: "ApplicationController",
       prefixes: %w[admin/reports admin application], actions: %w[ping] },
     { name: "UnroutedController", path: "unrouted", superclass: "ApplicationController", actions: %w[index] }]
  end

  it "follows Rails' lookup: implicit action templates, bare partial names through prefixes, collections" do
    files = {
      "app/views/admin/orders/index.html.erb" => "<%= render 'row', order: x,\n  body: y %>\n<%= render partial: 'admin/line', collection: lines, as: :item %>\n",
      "app/views/admin/_row.html.erb" => "<%= order %>\n",
      "app/views/admin/_line.html.erb" => "<%= item %>\n",
      "app/views/layouts/admin.html.erb" => "<%= yield %>\n",
      "app/views/layouts/application.html.erb" => "<%= yield %>\n",
      "app/views/unrouted/index.html.erb" => "x\n",
    }
    graph(files, controllers:, routed: %w[admin/orders admin/reports]) do |g|
      expect(g.usages("app/views/admin/orders/index.html.erb").map(&:controller)).to eq(["Admin::OrdersController"])
      expect(g.usages("app/views/admin/_row.html.erb").map { |u| [u.controller, u.locals] }).to eq([["Admin::OrdersController", %w[body order]]])
      expect(g.usages("app/views/admin/_line.html.erb").map(&:locals)).to eq([%w[item item_counter item_iteration]])
      # Admin::ReportsController renders no page, so it never reaches a layout; nothing routes to UnroutedController.
      expect(g.usages("app/views/layouts/admin.html.erb").map(&:controller)).to eq(["Admin::OrdersController"])
      # A template nothing renders is checked as its directory's controller, and marked as a guess.
      expect(g.fallback?("app/views/layouts/application.html.erb")).to be(true)
      expect(g.usages("app/views/unrouted/index.html.erb").map { |u| [u.controller, u.guessed] }).to eq([["UnroutedController", true]])
      expect(g.fallback?("app/views/admin/orders/index.html.erb")).to be(false)
    end
  end

  it "follows renders in controllers and configured wrappers, and records what it can't follow" do
    files = {
      "app/controllers/admin/orders_controller.rb" => <<~RUBY,
        class Admin::OrdersController < ApplicationController
          def index
            render_to_string("admin/_row", locals: { order: 1 })
            render partial: name_from_somewhere
          end
        end
      RUBY
      "app/lib/label.rb" => "class Label\n  def print = render(path: 'box.erb', variables: { box: 1, user: 2 })\nend\n",
      "app/views/admin/_row.html.erb" => "<%= order %>\n",
      "app/lib/labels/box.erb" => "<%= box %>\n",
    }
    wrappers = [{ "class" => "Label", "method" => "render", "path" => "path", "locals" => "variables",
                  "root" => "app/lib/labels", "controller" => "ApplicationController" }]
    graph(files, controllers:, wrappers:) do |g|
      expect(g.usages("app/views/admin/_row.html.erb").map(&:locals)).to eq([["order"]])
      expect(g.usages("app/lib/labels/box.erb").map { |u| [u.controller, u.locals] }).to eq([["ApplicationController", %w[box user]]])
      expect(g.unresolved.map(&:reason)).to eq(["non-literal render target"])
    end
  end
end
