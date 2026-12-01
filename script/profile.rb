# frozen_string_literal: true

# Times each compile stage on the app in the current directory.
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "erb_check"
require "benchmark"

config = ErbCheck::Config.load
compiler = nil
t = Benchmark.realtime { compiler = ErbCheck::Compiler.new(config) }
puts "load snapshot + inventory: #{t.round(2)}s"
graph_time = 0
ErbCheck::RenderGraph.prepend(Module.new { define_method(:build) { r = nil; graph_time = Benchmark.realtime { r = super() }; r } })
t = Benchmark.realtime { compiler.compile }
puts "compile: #{t.round(2)}s (render graph #{graph_time.round(2)}s)"
