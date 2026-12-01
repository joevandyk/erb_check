# frozen_string_literal: true

# Drives `erb_check lsp` on a real app like an editor would and times it: start-up, an unsaved edit's
# diagnostics, and a hover.
#   ruby script/lsp_timing.rb APP_ROOT TEMPLATE FROM TO [HOVER_ON]
# replaces the first FROM with TO in TEMPLATE's text (unsaved) and prints the template's diagnostics.
require "open3"
require_relative "../lib/erb_check"

root, template, from, to, hover_on = ARGV
hover_on ||= to
clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
started = clock.call
stdin, stdout, wait = Open3.popen2("bundle", "exec", "erb_check", "lsp", chdir: root)
lsp = ErbCheck::LSP::Transport.new(stdout, stdin)
uri = "file://#{File.join(root, template)}"
await = lambda do |&blk|
  loop do
    message = lsp.read or abort("server closed")
    warn "#{message['method'] || "response #{message['id']}"} #{message['params'].to_json[0, 160]}" if ENV["DEBUG"]
    return message if blk.call(message)
  end
end
diagnostics = lambda do |&blk|
  await.call { |m| m["method"] == "textDocument/publishDiagnostics" && m.dig("params", "uri") == uri && blk.call(m.dig("params", "diagnostics")) }
    .dig("params", "diagnostics")
end

lsp.write("id" => 1, "method" => "initialize", "params" => { "processId" => nil, "rootUri" => "file://#{root}", "capabilities" => {},
                                                           "initializationOptions" => { "supportsOperationNotifications" => true } })
await.call { |m| m["id"] == 1 }
lsp.write("method" => "initialized", "params" => {})
await.call { |m| m["method"] == "sorbet/showOperation" && m.dig("params", "status") == "end" && m.dig("params", "operationName") == "SlowPathBlocking" }
puts "ready after #{(clock.call - started).round(1)}s"

text = File.read(File.join(root, template))
edited = text.sub(from, to)
abort "#{from} not found" if edited == text
t = clock.call
lsp.write("method" => "textDocument/didOpen", "params" => { "textDocument" => { "uri" => uri, "languageId" => "erb", "version" => 1, "text" => edited } })
name = to[/\w+/]
found = diagnostics.call { |list| list.any? { |d| d["message"].include?(name) } }
puts "edit checked in #{((clock.call - t) * 1000).round}ms:"
found.each { |d| puts "  #{d['range']['start']['line'] + 1}:#{d['range']['start']['character'] + 1} #{d['message']}" }

line = edited.lines.index { |l| l.include?(hover_on) }
t = clock.call
lsp.write("id" => 2, "method" => "textDocument/hover",
          "params" => { "textDocument" => { "uri" => uri }, "position" => { "line" => line, "character" => edited.lines[line].index(hover_on) + 1 } })
hover = await.call { |m| m["id"] == 2 }
puts "hover in #{((clock.call - t) * 1000).round}ms: #{hover.dig('result', 'contents', 'value').to_s.lines.first(2).join.strip}"

lsp.write("id" => 3, "method" => "shutdown", "params" => nil)
await.call { |m| m["id"] == 3 }
lsp.write("method" => "exit", "params" => nil)
puts "exit #{wait.value.exitstatus}"
