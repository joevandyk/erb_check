# frozen_string_literal: true

require "spec_helper"
require "action_controller"
require "sorbet-runtime"
require "erb_check/rails_snapshot"

RSpec.describe "controller ivars" do
  IVAR_STUBS = <<~RBI
    # typed: true
    module ActionView; class Base; end; end
    module ActionController
      class Base
        def self.before_action(*args, **kwargs, &block); end
        def self.prepend_before_action(*args, **kwargs, &block); end
        def self.skip_before_action(*args, **kwargs, &block); end
        def self.around_action(*args, **kwargs, &block); end
        def render(*args, **kwargs); end
        def render_to_string(*args, **kwargs); end
        def redirect_to(*args); end
        def params; end
        def mystery; end
      end
    end
    class Order
      sig { returns(Integer) }
      def total; end
      def only_order; end
      sig { params(id: T.untyped).returns(Order) }
      def self.find(id); end
      sig { params(id: T.untyped).returns(Order) }
      def self.find_by!(id:); end
      sig { params(id: T.untyped).returns(T.nilable(Order)) }
      def self.find_by(id:); end
      sig { params(sql: String).returns(T::Array[Order]) }
      def self.select(sql); end
    end
    class Other
      sig { returns(Integer) }
      def total; end
    end
  RBI

  # Use the real Rails callback chain, including ActionFilter and skip normalization. No action or
  # predicate is executed, and the same Ruby files are then checked by the real Sorbet binary.
  def flow_app(controllers, views)
    stub_const("Order", Class.new)
    stub_const("Other", Class.new)
    files = { "stubs.rbi" => IVAR_STUBS }
    controllers.each { |name, body| files["app/controllers/#{name}.rb"] = "# typed: true\n#{body}" }
    views.each { |path, body| files["app/views/#{path}.html.erb"] = body }
    with_app(files) do |root|
      controllers.each_key { |name| load File.join(root, "app/controllers/#{name}.rb") }
      data = snapshot(controllers: controllers.keys.map do |name|
        klass = Object.const_get(name)
        { name:, path: klass.controller_path, actions: klass.action_methods.to_a,
          superclass: klass.superclass.name, prefixes: klass._prefixes }
      end)
      data["controllers"].each do |controller|
        controller["ivar_flow"] = ErbCheck::RailsSnapshot.new(root).send(:ivar_metadata, Object.const_get(controller["name"]))
      end
      yield root, data, files
    end
  ensure
    controllers.each_key { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
  end

  def inferred(compiler, template)
    compiler.ivar_coverage.values.select { |v| v["template"] == "app/views/#{template}.html.erb" }.map { |v| v["types"] }
  end

  it "only copies reusable Sorbet types, widening literals and rejecting nested unknowns" do
    expect(ErbCheck::IvarTypes.type_expression('T::Array[T.any(Order, Other)]')).to eq('T::Array[T.any(::Order, ::Other)]')
    expect(ErbCheck::IvarTypes.type_expression('T.nilable(Order)')).to eq('T.nilable(::Order)')
    expect(ErbCheck::IvarTypes.type_expression('String("hello")')).to eq('::String')
    expect(ErbCheck::IvarTypes.type_expression('FalseClass')).to eq('::T::Boolean')
    ['T::Array[T.untyped]', 'T.any(Order, T.untyped)', '[Order, Other]', '{foo: Order}', 'T.attached_class', 'T.class_of(Order)'].each do |type|
      expect(ErbCheck::IvarTypes.type_expression(type)).to be_nil
    end
  end

  it "does not give projected SQL rows a nominal model contract" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show; @orders = Order.select("orders.*, 1 AS computed"); end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<% @orders.each do |order| %><%= order.computed %><% end %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics).to be_empty, output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
    end
  end

  it "asks Sorbet about find, constructors, T.let and signed calls, and maps a typo precisely" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        extend T::Sig
        def show
          # café: probe offsets are bytes, including source before the assignment.
          @order = Order.find(params[:id])
          @other = Other.new
          @explicit = T.let(Order.new, T.nilable(Order))
          @signed = signed_order
        end
        private
        sig { returns(Order) }
        def signed_order; Order.new; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<h1>Order</h1>\n<%= @order.totl %>\n<%= @order.total %>\n<%= @signed.totl %>\n<%= @other.total %>\n<%= @explicit&.total %>\n") do |root, data|
      diagnostics, findings, compiler, output = check(root, data)
      expect(diagnostics.map { |d| [d.line, d.column, d.code] }).to eq([[2, 11, "7003"], [4, 12, "7003"]]), output
      expect(diagnostics.map(&:message)).to all(include("does not exist on `Order`"))
      expect(findings).to be_empty
      expect(inferred(compiler, "ivar_orders/show").first).to include("@order" => "::Order", "@signed" => "::Order")
      expect(inferred(compiler, "ivar_orders/show").first).to include("@other" => "::Other", "@explicit" => "T.nilable(::Order)")
      expect(Dir.glob(File.join(root, "sorbet/erb_check/ivar_probes/*"))).to be_empty
    end
  end

  it "uses inherited actions and Rails' ordered callbacks, only/except and skips" do
    controllers = {
      "IvarParentController" => <<~RUBY,
        class IvarParentController < ActionController::Base
          before_action :set_order, except: :excluded
          before_action :replace_order, only: :replaced
          def show; end
          def replaced; end
          def excluded; end
          private
          def set_order; @order = Order.new; end
          def replace_order; @order = Other.new; end
        end
      RUBY
      "IvarChildController" => <<~RUBY,
        class IvarChildController < IvarParentController
          skip_before_action :set_order, only: :show
          prepend_before_action :prepare_order, only: :replaced
          private
          def prepare_order; @order = Other.new; end
        end
      RUBY
    }
    views = %w[ivar_parent/show ivar_parent/replaced ivar_parent/excluded ivar_child/show ivar_child/replaced].to_h do |path|
      [path, "<%= @order.totl %>\n<%= @order.total %>\n"]
    end
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.map { |d| [d.path, d.line] }).to contain_exactly(
        ["app/views/ivar_parent/show.html.erb", 1], ["app/views/ivar_parent/replaced.html.erb", 1],
        ["app/views/ivar_child/replaced.html.erb", 1],
      ), output
      expect(inferred(compiler, "ivar_child/show")).to eq([{}])
      expect(inferred(compiler, "ivar_parent/excluded")).to eq([{}])
      expect(inferred(compiler, "ivar_parent/replaced")).to eq([{ "@order" => "::Other" }])
      expect(inferred(compiler, "ivar_child/replaced")).to eq([{ "@order" => "::Other" }])
    end
  end

  it "unions actions rendering one template and keeps a controller with no assignment separate" do
    controllers = {
      "IvarOrdersController" => <<~RUBY,
        class IvarOrdersController < ActionController::Base
          def first; @order = Order.new; render :shared; end
          def second; @order = Other.new; render :shared; end
        end
      RUBY
      "IvarEmptyController" => <<~RUBY,
        class IvarEmptyController < ActionController::Base
          def show; render "ivar_orders/shared"; end
        end
      RUBY
    }
    flow_app(controllers, "ivar_orders/shared" => "<%= @order.total %>\n<%= @order.only_order %>\n") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.size).to eq(1), output
      expect(diagnostics.first.line).to eq(2)
      expect(diagnostics.first.contexts).to eq(["IvarOrdersController"])
      expect(diagnostics.first.message).to include("Other", "T.any")
      expect(inferred(compiler, "ivar_orders/shared")).to contain_exactly({ "@order" => "T.any(::Order, ::Other)" }, {})
    end
  end

  it "leaves missing paths unknown and adds nil only for an explicit nil assignment" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @maybe = nil
          if choose
            @maybe = Order.new
            @missing = Order.new
          end
        end
        private
        def choose; Random.rand(2).zero?; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @maybe.total %>\n<%= @maybe&.total %>\n<%= @missing.totl %>\n") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.map { |d| [d.line, d.message] }).to eq([
        [1, "Method `total` does not exist on `NilClass` component of `T.nilable(Order)`"],
      ]), output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{ "@maybe" => "T.any(::NilClass, ::Order)" }])
    end
  end

  it "models conditional callbacks and conditional skips as alternative paths" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        before_action :seed
        before_action :replace, if: :choose
        before_action :optional, unless: :choose
        skip_before_action :replace, if: :choose
        def show; end
        private
        def seed; @order = Order.new; end
        def replace; @order = Other.new; end
        def optional; @optional = Order.new; end
        def choose; Random.rand(2).zero?; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.total %>\n<%= @order.only_order %>\n<%= @optional.totl %>\n") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.map(&:line)).to eq([2]), output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{ "@order" => "T.any(::Order, ::Other)" }])
    end
  end

  it "records early renders before later writes and stops callbacks after a response" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        before_action :gate, only: :blocked
        before_action :replace, only: :blocked
        def blocked; @order = Other.new; end
        def early
          @order = Order.new
          render :shared
          @order = Other.new
        end
        def redirected
          @order = Other.new
          redirect_to "/"
          return
        end
        def returned
          @order = Order.new
          return
          @order = Other.new
        end
        private
        def gate; @order = Order.new; render :shared; end
        def replace; @order = Other.new; end
      end
    RUBY
    views = %w[shared early blocked redirected returned].to_h { |v| ["ivar_orders/#{v}", "<%= @order.only_order %>\n<%= @order.totl %>\n"] }
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      template_errors = diagnostics.select(&:template?)
      expect(template_errors.map { |d| [d.path, d.line] }).to contain_exactly(
        ["app/views/ivar_orders/shared.html.erb", 2], ["app/views/ivar_orders/returned.html.erb", 2],
      ), output
      expect(inferred(compiler, "ivar_orders/shared")).to eq([{ "@order" => "::Order" }])
      expect(inferred(compiler, "ivar_orders/early")).to eq([{}])
      expect(inferred(compiler, "ivar_orders/blocked")).to eq([{}])
    end
  end

  it "forgets facts after an unknown writer and when a template writes the same ivar" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show; @order = Order.new; mystery; end
        def edited; @order = Order.new; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.totl %>",
                          "ivar_orders/edited" => '<% @order = "string" %><%= @order.upcase %>') do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics).to be_empty, output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
      expect(inferred(compiler, "ivar_orders/edited")).to eq([{}])
    end
  end

  it "does not reuse stale callback metadata" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show; @order = Order.new; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.totl %>") do |root, data|
      File.open(File.join(root, "app/controllers/IvarOrdersController.rb"), "a") { |f| f.puts "# changed" }
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics).to be_empty, output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
    end
  end

  it "forgets pre-wrapper facts but knows writes made inside the yielded action" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        before_action :seed
        around_action :wrap
        def show; @fresh = Order.new; end
        private
        def seed; @order = Order.new; end
        def wrap; @order = Other.new; yield; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.only_order %>\n<%= @fresh.totl %>\n<%= @fresh.total %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.map(&:line)).to eq([2]), output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{ "@fresh" => "::Order" }])
    end
  end

  it "does not invent nil errors after guards it cannot refine, or types on unknown render paths" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def guarded
          @order = Order.find_by(id: params[:id])
          return redirect_to("/") unless @order
        end
        def first; @order = Order.new; render :shared; end
        def second; render :shared; end
        def unsupported
          case params[:mode]
          when "early" then return
          end
          @order = Order.new
        end
        def literal
          @order = if false
            nil
          else
            Order.new
          end
        end
      end
    RUBY
    views = %w[guarded shared unsupported].to_h { |v| ["ivar_orders/#{v}", "<%= @order.totl %>"] }
    views["ivar_orders/literal"] = "<%= @order.total %>"
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?)).to be_empty, output
      %w[guarded shared unsupported].each { |v| expect(inferred(compiler, "ivar_orders/#{v}")).to eq([{}]) }
    end
  end

  it "does not turn an ivar-dependent RHS into an inferred contract" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @copy = @order
        end
        def initialize
          order = Order.new
          @order = T.let(order, Order)
        end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @copy.totl %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics).to be_empty, output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
    end
  end

  it "does not execute nested method definitions while analyzing an action" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          def later
            @order = Order.new
          end
        end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.totl %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics).to be_empty, output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
    end
  end

  it "keeps type constants usable outside the controller's lexical scope" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        class Hidden
          def total; 1; end
        end
        private_constant :Hidden
        def show; @order = Hidden.new; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.total %>") do |root, data|
      diagnostics, _, _, output = check(root, data)
      expect(diagnostics).to be_empty, output
    end
  end

  it "distinguishes instance methods from same-line singleton definitions" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show; @order = Order.new; end; def self.show; @order = Other.new; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.only_order %>\n<%= @order.totl %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.map(&:line)).to eq([2]), output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{ "@order" => "::Order" }])
    end
  end
end
