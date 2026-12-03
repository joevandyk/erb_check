# frozen_string_literal: true

require "spec_helper"
require "action_view"
require "active_record"
require "erb_check/runtime_locals"

class RuntimeLocalsOrder; end
class RuntimeLocalsGiftOrder < RuntimeLocalsOrder; end
class RuntimeLocalsItem < ActiveRecord::Base; end

RSpec.describe ErbCheck::RuntimeLocals do
  PARTIAL = <<~ERB
    <%# locals: (
      #: RuntimeLocalsOrder
      order:,
      #: String?
      note: nil,
      #: RuntimeLocalsItem::PrivateRelation
      items: nil,
      #: RuntimeLocalsItem::PrivateCollectionProxy
      proxy: nil,
      #: Missing::Thing
      gone: nil,
      #: bool
      compact: false
    ) -%>
    ok
  ERB

  around do |example|
    Dir.mktmpdir("erb_check") do |dir|
      FileUtils.mkdir_p("#{dir}/orders")
      File.write("#{dir}/orders/_order.html.erb", PARTIAL)
      @view = ActionView::Base.with_empty_template_cache.with_view_paths([dir])
      described_class.install
      described_class.take_mismatches
      example.run
    end
  end

  def render(**locals)
    expect(@view.render(partial: "orders/order", locals:).strip).to eq("ok")
    described_class.take_mismatches.map { |m| m.sub(%r{\A.*/orders/}, "orders/") }
  end

  it "passes the declared types, nil where the type allows it, and subclasses" do
    proxy = ActiveRecord::Associations::CollectionProxy.allocate
    expect(render(order: RuntimeLocalsOrder.new, note: "hi", items: RuntimeLocalsItem.all, proxy:, compact: true)).to eq([])
    expect(render(order: Class.new(RuntimeLocalsOrder).new, note: nil, items: proxy)).to eq([])
  end

  it "reports each local whose value isn't of its type, at the line that types it" do
    expect(render(order: "CC-1", note: Time.now, compact: "yes")).to eq([
      "orders/_order.html.erb:2: order is declared `RuntimeLocalsOrder`, but the render passed String",
      "orders/_order.html.erb:4: note is declared `String?`, but the render passed Time",
      "orders/_order.html.erb:12: compact is declared `bool`, but the render passed String",
    ])
    expect(render(order: nil)).to eq(["orders/_order.html.erb:2: order is declared `RuntimeLocalsOrder`, but the render passed NilClass"])
  end

  it "checks tapioca's relation classes as the relations Rails builds" do
    expect(render(order: RuntimeLocalsOrder.new, items: [], proxy: RuntimeLocalsItem.all)).to eq([
      "orders/_order.html.erb:6: items is declared `RuntimeLocalsItem::PrivateRelation`, but the render passed Array",
      "orders/_order.html.erb:8: proxy is declared `RuntimeLocalsItem::PrivateCollectionProxy`, but the render passed " \
      "RuntimeLocalsItem::ActiveRecord_Relation",
    ])
  end

  it "passes a verifying double of the declared class, and reports any other double" do
    expect(render(order: instance_double(RuntimeLocalsOrder), note: instance_double(String))).to eq([])
    expect(render(order: instance_double(RuntimeLocalsGiftOrder), compact: instance_double(TrueClass))).to eq([])
    expect(render(order: object_double(RuntimeLocalsOrder.new), note: instance_double("Unloaded::Thing"))).to eq([])
    expect(render(order: instance_double(String), note: double)).to eq([
      "orders/_order.html.erb:2: order is declared `RuntimeLocalsOrder`, but the render passed instance_double(String)",
      "orders/_order.html.erb:4: note is declared `String?`, but the render passed a double",
    ])
    expect(render(order: object_double(1.5))).to eq(
      ["orders/_order.html.erb:2: order is declared `RuntimeLocalsOrder`, but the render passed a double of 1.5"]
    )
  end

  it "warns once about a type that doesn't exist at runtime, and checks the rest" do
    expect { expect(render(order: RuntimeLocalsOrder.new, gone: 1)).to eq([]) }
      .to output(%r{\Aerb_check: not checking gone in .*orders/_order\.html\.erb:10: `Missing::Thing` isn't a type at runtime}).to_stderr
    expect { expect(render(order: 1, gone: 1).size).to eq(1) }.not_to output.to_stderr
  end

  it "reads a template's types once" do
    render(order: RuntimeLocalsOrder.new)
    expect(ErbCheck::Contracts).not_to receive(:new)
    expect(render(order: 1).size).to eq(1)
  end

  it "fails the example that renders a mismatch when erb_check/rspec is loaded", :installed_rails do
    skip "Rails #{ActionView.version} reads `locals:` only on one line" unless ErbCheck::Contracts.multiline?

    Dir.mktmpdir("erb_check") do |dir|
      FileUtils.mkdir_p("#{dir}/orders")
      File.write("#{dir}/orders/_order.html.erb", PARTIAL)
      File.write("#{dir}/order_spec.rb", <<~RUBY)
        require "action_view"
        require "erb_check/rspec"
        class RuntimeLocalsOrder; end
        RSpec.describe "orders/_order" do
          let(:view) { ActionView::Base.with_empty_template_cache.with_view_paths([#{dir.inspect}]) }
          it("renders an order") { view.render(partial: "orders/order", locals: { order: RuntimeLocalsOrder.new }) }
          it("renders a string") { view.render(partial: "orders/order", locals: { order: "CC-1" }) }
        end
      RUBY
      output, = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-S", "rspec", "#{dir}/order_spec.rb")
      expect(output).to include("2 examples, 1 failure"), output
      expect(output).to include("rspec #{dir}/order_spec.rb:7"), output
      expect(output).to include("orders/_order.html.erb:2: order is declared `RuntimeLocalsOrder`, but the render passed String")
    end
  end
end
