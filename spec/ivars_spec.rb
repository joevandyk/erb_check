# frozen_string_literal: true

require "spec_helper"
require "action_controller"
require "sorbet-runtime"
require "erb_check/rails_snapshot"
require "erb_check/cli"
require "stringio"

RSpec.describe "controller ivars" do
  IVAR_STUBS = <<~RBI
    # typed: true
    module ActionView; class Base; def render(*args, **kwargs); end; end; end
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
  def flow_app(controllers, views, extra = {})
    stub_const("Order", Class.new)
    stub_const("Other", Class.new)
    files = { "stubs.rbi" => IVAR_STUBS }
    controllers.each { |name, body| files["app/controllers/#{name}.rb"] = "# typed: true\n#{body}" }
    views.each { |path, body| files["app/views/#{path}.html.erb"] = body }
    files.merge!(extra)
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
    expect(ErbCheck::TypeProbe.type_expression('T::Array[T.any(Order, Other)]')).to eq('T::Array[T.any(::Order, ::Other)]')
    expect(ErbCheck::TypeProbe.type_expression('T.nilable(Order)')).to eq('T.nilable(::Order)')
    expect(ErbCheck::TypeProbe.type_expression('String("hello")')).to eq('::String')
    expect(ErbCheck::TypeProbe.type_expression('String("Admin (Crowd Cow)")')).to eq('::String')
    expect(ErbCheck::TypeProbe.type_expression('T.any(String("a) \\" b"), Symbol(:"x(y)"))')).to eq('T.any(::String, ::Symbol)')
    expect(ErbCheck::TypeProbe.type_expression('FalseClass')).to eq("T::Boolean")
    ['T::Array[T.untyped]', 'T.any(Order, T.untyped)', '[Order, Other]', '{foo: Order}', 'T.attached_class', 'T.class_of(Order)'].each do |type|
      expect(ErbCheck::TypeProbe.type_expression(type)).to be_nil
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

  it "types values built from locals, conditionals, blocks and rescues, which Sorbet types in their own method" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          order = Order.find(params[:id])
          @from_local = order
          @either = params[:x] ? Order.new : Other.new
          @totals = [Order.new].map { |o| o.total }
          @rescued = begin; Order.find(1); rescue StandardError; nil; end
          @fallback = Order.find_by(id: 1) || Order.new
        end
      end
    RUBY
    view = "<%= @from_local.totl %>\n<%= @fallback.total %>\n<%= [@either, @totals, @rescued] %>\n"
    flow_app(controllers, "ivar_orders/show" => view) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.map { |d| [d.line, d.code] }).to eq([[1, "7003"]]), output
      expect(inferred(compiler, "ivar_orders/show").first).to eq(
        "@from_local" => "::Order", "@either" => "T.any(::Order, ::Other)", "@totals" => "T::Array[::Integer]",
        "@rescued" => "T.nilable(::Order)", "@fallback" => "::Order",
      )
    end
  end

  it "types a value that reads another ivar from that ivar's type on the path, over several passes" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @order = Order.find(params[:id])
          @total = @order.total
          @chain = @total.succ
          @maybe = Order.find_by(id: 1)
          @safe_total = @maybe&.total
          @unknown = mystery
          @from_unknown = @unknown.total
          @in_block = [1].map { @order.total }
          @rewritten = [@order.total, replace_order].first
        end
        private
        def replace_order; @order = Other.new; 1; end
      end
    RUBY
    view = "<%= [@total, @chain, @safe_total, @from_unknown, @in_block, @rewritten] %>\n<%= @chain.nope %>\n"
    flow_app(controllers, "ivar_orders/show" => view) do |root, data|
      probes = 0
      allow(Open3).to receive(:capture2e).and_wrap_original do |original, *args, **options|
        probes += 1 if args.any? { |arg| arg.to_s.include?("/ivar_probes/") }
        original.call(*args, **options)
      end
      diagnostics, _, compiler, output = check(root, data)
      # One Sorbet run per pass, each checking the types the pass before found; `::Integer`, checked by the second
      # run, needs no run of its own after the last.
      expect(probes).to eq(3)
      expect(diagnostics.map { |d| [d.line, d.message] }).to eq([[2, "Method `nope` does not exist on `Integer`"]]), output
      types = inferred(compiler, "ivar_orders/show").first
      expect(types).to include("@total" => "::Integer", "@chain" => "::Integer", "@safe_total" => "T.nilable(::Integer)")
      expect(types.keys).not_to include("@from_unknown", "@in_block", "@rewritten")
    end
  end

  it "keeps an unknown value unknown through a guard on it" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @order = mystery
          return redirect_to("/") unless @order
          @other = Other.new
        end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.totl %>\n<%= @other.totl %>\n") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.map { |d| [d.line, d.message] }).to eq([[2, "Method `totl` does not exist on `Other`"]]), output
      expect(inferred(compiler, "ivar_orders/show").first).to eq("@other" => "::Other")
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
      expect(inferred(compiler, "ivar_orders/show")).to eq([{ "@maybe" => "T.nilable(::Order)" }])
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

  it "forgets facts after a dynamic writer and when a template writes the same ivar" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show; @order = Order.new; send(:mystery); end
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

  it "keeps facts across library calls and across blocks that can't write them" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        before_action :verify_authenticity_token
        def show
          @order = Order.new
          @other = Other.new
          mystery
          params[:id]
          [1].each { |n| @count = n }
          @memo ||= 1
          case params[:mode] when "a" then @mode = 1 end
          begin
            @parsed = Integer(params[:n])
          rescue ArgumentError
            @parsed = 0
          end
          [1].each { replace_other }
          T.bind(self, IvarOrdersController)
        end
        private
        def replace_other; @other = Order.new; end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.totl %>\n<%= @other.total %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?).map(&:line)).to eq([1]), output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{ "@order" => "::Order" }])
    end
  end

  it "forgets facts across calls that can write any ivar" do
    writers = {
      "sent" => "send(:mystery)", "set" => "instance_variable_set(:@order, 1)",
      "removed" => "remove_instance_variable(:@order)", "tapped" => "tap { |c| c.mystery }",
      "tried" => "try(:mystery)", "handed" => "[1].each { Array(self) }",
      "closure" => "handler = -> { 1 }; [1].each { handler.call }", "aliased" => "me = self; [1].each { me.write }",
      "aliased_send" => "me = self; [1].each { me.send(:write) }",
      "passed" => "[1].each(&handler)",
    }
    actions = writers.map { |name, code| "def #{name}; @order = Order.new; handler = nil; #{code}; end" }
    controllers = {
      "IvarParentController" => <<~RUBY,
        class IvarParentController < ActionController::Base
          def show; @order = Other.new; end
        end
      RUBY
      "IvarChildController" => <<~RUBY,
        class IvarChildController < IvarParentController
          #{actions.join("\n  ")}
          def show; @order = Order.new; [1].each { super }; end
          private
          def write; @order = Other.new; end
        end
      RUBY
    }
    names = writers.keys + ["show"]
    views = names.to_h { |name| ["ivar_child/#{name}", "<%= @order.totl %>"] }
    flow_app(controllers, views.merge("ivar_parent/show" => "")) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?)).to be_empty, output
      expect(names.to_h { |name| [name, inferred(compiler, "ivar_child/#{name}")] }).to eq(names.to_h { |name| [name, [{}]] })
    end
  end

  it "treats a library action and a call an app method_missing answers as writers" do
    library = Class.new(ActionController::Base) { def create; @order = Other.new; end }
    stub_const("IvarLibraryController", library)
    controllers = {
      "IvarActionsController" => <<~RUBY,
        class IvarActionsController < IvarLibraryController
          def show; @order = Order.new; create; end
        end
      RUBY
      "IvarMissingController" => <<~RUBY,
        class IvarMissingController < ActionController::Base
          def show; @order = Order.new; mystery; end
          private
          def method_missing(name, *args); @order = Other.new; end
        end
      RUBY
    }
    flow_app(controllers, "ivar_actions/show" => "<%= @order.totl %>", "ivar_missing/show" => "<%= @order.totl %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?)).to be_empty, output
      expect(inferred(compiler, "ivar_actions/show")).to eq([{}])
      expect(inferred(compiler, "ivar_missing/show")).to eq([{}])
    end
  end

  it "follows respond_to's format blocks" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @order = Order.find_by(id: params[:id])
          return not_found unless @order
          respond_to do |format|
            format.html { @mode = Order.new }
            format.json { render json: {} }
          end
        end
        private
        def not_found
          respond_to do |format|
            format.html { render plain: "missing", status: :not_found }
            format.any { head :not_found }
          end
        end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.totl %>\n<%= @mode.total %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?).map(&:line)).to eq([1]), output
      expect(inferred(compiler, "ivar_orders/show")).to eq([{ "@order" => "::Order", "@mode" => "::Order" }])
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

  it "narrows nil away where Ruby guarantees the guard held" do
    guards = {
      "truthy" => "return redirect_to('/') unless @order",
      "present" => "redirect_to('/') and return unless @order.present?",
      "not_nil" => "head(:not_found) unless !@order.nil?",
      "blank" => "raise 'missing' if @order.blank?",
      "either" => "return if @order.nil? || @other.nil?",
      "safe" => "return unless @order&.total",
      "assigned" => "@order = Order.new unless @order",
      "or" => "@order || (redirect_to('/') and return)",
    }
    actions = guards.map do |name, guard|
      "def #{name}; @order = Order.find_by(id: 1); @other = Other.new; #{guard}; render :shared; end"
    end
    controllers = { "IvarOrdersController" => "class IvarOrdersController < ActionController::Base\n#{actions.join("\n")}\nend\n" }
    flow_app(controllers, "ivar_orders/shared" => "<%= @order.total %>\n<%= @other.total %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?)).to be_empty, output
      expect(inferred(compiler, "ivar_orders/shared")).to eq([{ "@order" => "::Order", "@other" => "::Other" }])
    end
  end

  it "keeps nil where a guard doesn't prove it gone, and forgets types a guard it can't read may refine" do
    kept = {
      "nil_side" => "return unless @order.nil?", "falsey" => "return if @order", "not_present" => "return if @order.present?",
      "reassigned" => "return unless @order && reload_order", "inside" => "@order = Order.find_by(id: 2) if @order",
      "bare_return" => "return unless missing?",
    }
    forgotten = {
      "unreadable" => "return if order_missing?", "aliased" => "order = @order; return unless order",
      "cased" => "case @order when nil then return end",
    }
    actions = kept.merge(forgotten).map { |name, guard| "def #{name}; @order = Order.find_by(id: 1); #{guard}; end" }
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        #{actions.join("\n  ")}
        def library; @order = Order.find_by(id: 1); return mystery unless @order; end
        private
        def reload_order; @order = Order.find_by(id: 3); end
        def order_missing?; @order.nil?; end
        def missing?; Random.rand(2).zero?; end
      end
    RUBY
    names = kept.keys + forgotten.keys + ["library"]
    views = names.to_h { |name| ["ivar_orders/#{name}", forgotten.key?(name) ? "<%= @order.totl %>" : "<%= @order&.total %>"] }
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?)).to be_empty, output
      found = names.to_h { |name| [name, inferred(compiler, "ivar_orders/#{name}")] }
      expected = kept.keys.to_h { |name| [name, [{ "@order" => "T.nilable(::Order)" }]] }
      expected.merge!(forgotten.keys.to_h { |name| [name, [{}]] })
      # `mystery` may not render, so returning it can still render the action's template with nil.
      expected["library"] = [{ "@order" => "T.nilable(::Order)" }]
      expect(found).to eq(expected)
    end
  end

  it "does not invent nil errors after guards it cannot refine, or types on unknown render paths" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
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
    views = %w[shared unsupported].to_h { |v| ["ivar_orders/#{v}", "<%= @order.totl %>"] }
    views["ivar_orders/literal"] = "<%= @order.total %>"
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics.select(&:template?)).to be_empty, output
      %w[shared unsupported].each { |v| expect(inferred(compiler, "ivar_orders/#{v}")).to eq([{}]) }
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
        def show
          @order = Hidden.new
          @total = @order.total
        end
      end
    RUBY
    flow_app(controllers, "ivar_orders/show" => "<%= @order.total %>\n<%= @total.nope %>") do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      expect(diagnostics).to be_empty, output
      # Nor does a value typed from it on a later pass keep that type.
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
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

  it "gives a partial the types every template rendering it has, less what a view or helper writes" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @order = Order.new
          @maybe = Order.find_by(id: 1)
          @mixed = Order.new
          @helped = Order.new
          @only_show = Order.new
        end
        def edit
          @order = Order.new
          @maybe = Order.new
          @mixed = Other.new
          @helped = Order.new
        end
      end
    RUBY
    views = {
      "ivar_orders/show" => "<%= render 'ivar_orders/summary' %>\n",
      "ivar_orders/edit" => "<% @noted = Order.new %><%= render 'ivar_orders/summary' %>\n",
      "ivar_orders/_summary" => "<%= @order.totl %>\n<%= @maybe.total %>\n<%= @mixed.total %>\n<%= @helped.totl %>\n" \
                                "<%= @noted.totl %>\n<%= @only_show.totl %>\n<%= render 'ivar_orders/line' %>\n",
      "ivar_orders/_line" => "<%= @order.totl %>\n",
    }
    helper = { "app/helpers/orders_helper.rb" => "module OrdersHelper\n  def remember = @helped ||= nil\nend\n" }
    flow_app(controllers, views, helper) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      summary = diagnostics.select { |d| d.path.end_with?("_summary.html.erb") }
      # @order is typed in both callers, @maybe nilable in one; a view writes @noted, a helper @helped, and only
      # show sets @only_show.
      expect(summary.map { |d| [d.line, d.code] }).to eq([[1, "7003"], [2, "7003"]]), output
      expect(summary.last.message).to include("NilClass")
      expect(inferred(compiler, "ivar_orders/_summary")).to eq(
        [{ "@order" => "::Order", "@maybe" => "T.nilable(::Order)", "@mixed" => "T.any(::Order, ::Other)" }],
      )
      # A partial rendered by a partial takes what that partial has.
      expect(diagnostics.select { |d| d.path.end_with?("_line.html.erb") }.map(&:line)).to eq([1]), output
    end
  end

  it "gives a partial nothing from its renderer when a view helper writes ivars by name" do
    controllers = { "IvarOrdersController" => "class IvarOrdersController < ActionController::Base\n  def show; @order = Order.new; end\nend\n" }
    views = { "ivar_orders/show" => "<%= render 'ivar_orders/line' %>\n", "ivar_orders/_line" => "<%= @order.totl %>\n" }
    helper = { "app/helpers/orders_helper.rb" => "module OrdersHelper\n  def set(name) = instance_variable_set(name, nil)\nend\n" }
    flow_app(controllers, views, helper) do |root, data|
      _, _, compiler, = check(root, data)
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
      expect(inferred(compiler, "ivar_orders/_line")).to eq([{}])
    end
  end

  it "gives a layout what every render of its controller has in common, only when the flow ran them all" do
    controllers = {
      "IvarOrdersController" => <<~RUBY,
        class IvarOrdersController < ActionController::Base
          def show; @order = Order.new; @title = Order.new; end
          def edit; @order = Order.new; end
          # A public method with no template never renders the layout.
          def helperish; end
          private
          # Renders that can't render the layout don't hold it back.
          def oops; render json: {}, status: 422; render "ivar_orders/show", layout: false; render partial: "ivar_orders/other"; end
        end
      RUBY
      "IvarPlainController" => <<~RUBY,
        class IvarPlainController < ActionController::Base
          def show; @order = Order.new; end
          private
          # Rails may run this (a rescue_from handler, say) where the flow can't see it.
          def fallback; render "ivar_plain/show"; end
        end
      RUBY
    }
    views = {
      "ivar_orders/show" => "<p>show</p>\n", "ivar_orders/edit" => "<p>edit</p>\n", "ivar_plain/show" => "<p>show</p>\n",
      "layouts/ivar_orders" => "<%= @order.totl %>\n<%= @title.totl %>\n<%= render 'ivar_orders/nav' %>\n",
      "layouts/ivar_plain" => "<%= @order.totl %>\n",
      "ivar_orders/_nav" => "<%= @order.totl %>\n", "ivar_orders/_other" => "<p>other</p>\n",
    }
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      # edit never assigns @title, so the layout may see nil: both of the union's members lack `totl`.
      expect(diagnostics.map { |d| [d.path.delete_prefix("app/views/"), d.line] }).to contain_exactly(
        ["layouts/ivar_orders.html.erb", 1], ["layouts/ivar_orders.html.erb", 2], ["layouts/ivar_orders.html.erb", 2],
        ["ivar_orders/_nav.html.erb", 1],
      ), output
      expect(inferred(compiler, "layouts/ivar_orders")).to eq([{ "@order" => "::Order", "@title" => "T.nilable(::Order)" }])
      expect(inferred(compiler, "layouts/ivar_plain")).to eq([{}])
    end
  end

  it "ranks the untyped assignments behind template reads in `report`" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @order = mystery
          @count = mystery
          @typed = Order.new
          @other = Order.new
          @other = Order.select("orders.*")
          @read = [1].map { @typed.total }
        end
        def edit
          @order = mystery
        end
      end
    RUBY
    # @other's value isn't asked about (a SQL projection), nor @read's (it reads an ivar in a block).
    views = { "ivar_orders/show" => "<%= @order %> <%= @order %> <%= @count %> <%= @typed %> <%= @other %> <%= @read %>\n",
              "ivar_orders/edit" => "<%= @order %>\n" }
    flow_app(controllers, views) do |root, data|
      _, _, compiler, = check(root, data)
      file = "app/controllers/IvarOrdersController.rb"
      expect(compiler.untyped_assignments).to eq([[[file, [4, 5, 12], "mystery"], 4]])
      File.write(File.join(root, ".erbcheck.yml"), YAML.dump("roots" => %w[app/views], "route_helper_modules" => [],
                                                             "sorbet" => [sorbet_binary, "--no-config", "--silence-dev-message", "--dir", "."]))
      out = StringIO.new
      ErbCheck::CLI.new(["report", "--top", "1", "--app", root], out:).run
      expect(out.string).to include("Untyped assignments behind ivar reads, by the reads they leave untyped (1 of 1):\n" \
                                    "      4  #{file}:4 (and 2 more lines)  mystery\n")
    end
  end

  it "takes an ivar's type from T.let, whatever the value is" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        def show
          @source = Order.new
          # A value the probe skips without T.let: it reads an ivar inside a block.
          @declared = T.let([1].map { @source.only_order }.first, Order)
          @maybe = T.let(params[:id], T.nilable(Order))
          @undeclared = @source.only_order
        end
      end
    RUBY
    views = { "ivar_orders/show" => "<%= @declared.totl %>\n<%= @maybe.total %>\n<%= @undeclared.totl %>\n" }
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      # Sorbet asks for T.nilable outside initialize (5005); that's the app's error, not the template's.
      expect(diagnostics.select(&:template?).map { |d| [d.line, d.code] }).to eq([[1, "7003"], [2, "7003"]]), output
      expect(inferred(compiler, "ivar_orders/show").first).to include("@declared" => "::Order", "@maybe" => "T.nilable(::Order)")
      expect(inferred(compiler, "ivar_orders/show").first).not_to include("@undeclared")
    end
  end

  it "renders from a rescue clause with what held when the method began, less what its body writes" do
    controllers = { "IvarOrdersController" => <<~RUBY }
      class IvarOrdersController < ActionController::Base
        before_action :set_order
        def edit; @note = Order.new; end
        def update
          @note = Order.new
          @kind = Other.new
          mystery
          redirect_to "/"
        rescue ArgumentError => @error
          render :edit
        rescue StandardError
          @order = Order.new
          render :edit
        end
        def show
          begin
            mystery
          ensure
            @order = nil
          end
        end
        def destroy
          mystery
        rescue StandardError
          @order = nil
          retry
        end
        private
        def set_order; @order = Order.new; @error = Order.new; @kind = Order.new; end
      end
    RUBY
    views = { "ivar_orders/edit" => "<%= @order.totl %>\n<%= @note.totl %>\n<%= @error %>\n<%= @kind %>\n",
              "ivar_orders/show" => "<%= @order %>\n", "ivar_orders/destroy" => "<%= @order %>\n" }
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      # Both rescues keep the callback's @order; the body may already have rewritten @note and @kind, and
      # `=> @error` replaces @error.
      expect(inferred(compiler, "ivar_orders/edit")).to eq([{ "@order" => "::Order" }])
      expect(diagnostics.map { |d| [d.path.delete_prefix("app/views/"), d.line] }).to eq([["ivar_orders/edit.html.erb", 1]]), output
      # An ensure or a retry stays unknown.
      expect(inferred(compiler, "ivar_orders/show")).to eq([{}])
      expect(inferred(compiler, "ivar_orders/destroy")).to eq([{}])
    end
  end

  it "gives a layout the literals every page it's rendered with assigns" do
    controllers = {
      "IvarPagesController" => <<~RUBY,
        class IvarPagesController < ActionController::Base
          def show; @order = Order.new; end
          def edit; end
        end
      RUBY
      "IvarOtherController" => <<~RUBY,
        class IvarOtherController < ActionController::Base
          before_action :flag
          def index; end
          def show; render params[:page]; end
          private
          def flag; @flagged = Order.new; end
        end
      RUBY
    }
    views = {
      "ivar_other/index" => "<%= render template: 'ivar_extra/profile' %><%= render 'ivar_other/part' %>\n",
      "layouts/ivar_other" => "<%= @flagged %>\n",
      "ivar_extra/profile" => "<% @tag = 3 %>\n", "ivar_extra/inner" => "<% @inner = 2 %><%= render template: 'ivar_extra/deeper' %>\n",
      "ivar_extra/deeper" => "<% @deep = 2 %>\n", "ivar_extra/via_part" => "<% @via = 2 %>\n",
      "ivar_pages/show" => "<% @page_title = \"Show\" %><% @count = 1 %><% @branch = 1 if true %><% @computed = @order %>" \
                           "<% @shared = 1 %><% @tag = 't' %><% @inner = 'i' %><% @deep = 'd' %><% @via = 'v' %>" \
                           "<%= render 'ivar_pages/part' %>\n",
      "ivar_pages/edit" => "<% @page_title = \"Edit \#{1}\" %><% @count = :two %><% @branch = 1 %><% @computed = 1 %><% @shared = 1 %>" \
                           "<% @flagged = 1 %><% @tag = 't' %><% @inner = 'i' %><% @deep = 'd' %><% @via = 'v' %>" \
                           "<%= render template: 'ivar_extra/inner' %>\n",
      "ivar_pages/_part" => "<% @shared = 2 %>\n", "ivar_other/_part" => "<%= render template: 'ivar_extra/via_part' %>\n",
      "layouts/ivar_pages" => "<%= @page_title.nope %>\n<%= @count %>\n<%= @branch %>\n<%= @computed %>\n<%= @shared %>\n" \
                              "<%= @tag %>\n<%= @inner %>\n<%= @deep %>\n<%= @via %>\n",
    }
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      # A branch, a non-literal, a partial's write, a template the page renders (or one that renders) and a template
      # any partial renders leave their ivars unknown; a template only another controller's page renders doesn't.
      expect(inferred(compiler, "layouts/ivar_pages")).to eq(
        [{ "@page_title" => "::String", "@count" => "T.any(::Integer, ::Symbol)", "@tag" => "::String" }]
      )
      expect(diagnostics.map { |d| [d.path.delete_prefix("app/views/"), d.line] }).to eq([["layouts/ivar_pages.html.erb", 1]]), output
      # A page erb_check can't see may assign anything a view assigns.
      expect(inferred(compiler, "layouts/ivar_other")).to eq([{}])
    end
  end

  it "reads a layout ivar some render paths never assign as nil on those paths" do
    controllers = {
      "IvarNilController" => <<~RUBY,
        class IvarNilController < ActionController::Base
          def index; @hide_nav = Order.new; @title = "Index"; @mixed = Order.new; @paged = Order.new; @own = Order.new; @both = 1; end
          def show; @mixed = helper_value if params[:x]; @both = 2; end
          private
          def helper_value; Other.new; end
        end
      RUBY
      "IvarNilAllController" => <<~RUBY,
        class IvarNilAllController < ActionController::Base
          before_action { self }
          def index; @hide_nav = Order.new; end
          def show; end
        end
      RUBY
      "IvarNilAroundController" => <<~RUBY,
        class IvarNilAroundController < ActionController::Base
          around_action :wrap
          def index; @hide_nav = Order.new; end
          def show; end
          private
          def wrap; yield; end
        end
      RUBY
      "IvarNilInitController" => <<~RUBY,
        class IvarNilInitController < ActionController::Base
          def initialize; super; end
          def index; @hide_nav = Order.new; end
          def show; end
        end
      RUBY
    }
    views = {
      "ivar_nil_around/index" => "<p>index</p>\n", "ivar_nil_around/show" => "<p>show</p>\n",
      "layouts/ivar_nil_around" => "<%= @hide_nav %>\n",
      "ivar_nil_init/index" => "<p>index</p>\n", "ivar_nil_init/show" => "<p>show</p>\n",
      "layouts/ivar_nil_init" => "<%= @hide_nav %>\n",
      "ivar_nil/index" => "<p>index</p>\n", "ivar_nil/show" => "<% @paged = @title %>\n",
      "layouts/ivar_nil" => "<%= @hide_nav.nope %>\n<%= @title %>\n<%= @mixed %>\n<%= @paged %>\n<%= @never %>\n" \
                            "<% @own = 1 %><%= @own %>\n<%= @both %>\n",
      "ivar_nil_all/index" => "<p>index</p>\n", "ivar_nil_all/show" => "<p>show</p>\n",
      "layouts/ivar_nil_all" => "<%= @hide_nav %>\n",
    }
    flow_app(controllers, views) do |root, data|
      diagnostics, _, compiler, output = check(root, data)
      # @mixed is written on show with a value Sorbet can't type, @paged by show's page and @own by the layout itself:
      # none reads as nil. @never, which nothing assigns, stays unknown.
      expect(inferred(compiler, "layouts/ivar_nil")).to eq(
        [{ "@hide_nav" => "T.nilable(::Order)", "@title" => "T.nilable(::String)", "@both" => "::Integer" }]
      )
      expect(diagnostics.select(&:template?).map { |d| [d.path.delete_prefix("app/views/"), d.line] }.uniq).to eq(
        [["layouts/ivar_nil.html.erb", 1]]
      ), output
      # A callback erb_check can't follow, an around callback or an app initializer may assign anything.
      expect(inferred(compiler, "layouts/ivar_nil_all")).to eq([{}])
      expect(inferred(compiler, "layouts/ivar_nil_around")).to eq([{}])
      expect(inferred(compiler, "layouts/ivar_nil_init")).to eq([{}])
      expect(compiler.assumed_nil).to eq({ "IvarNilController" => %w[@hide_nav @title] })
      File.write(File.join(root, ".erbcheck.yml"), YAML.dump("roots" => %w[app/views], "route_helper_modules" => [],
                                                             "sorbet" => [sorbet_binary, "--no-config", "--silence-dev-message", "--dir", "."]))
      out = StringIO.new
      ErbCheck::CLI.new(["report", "--app", root], out:).run
      expect(out.string).to include("Layout ivars read as nil where a render path never assigns them: 2 in 1 controller\n" \
                                    "  IvarNilController: @hide_nav, @title\n")
    end
  end
end
