# frozen_string_literal: true

# Asks Sorbet's LSP which text sync it wants and whether its columns count bytes or UTF-16 units.
#   ruby script/lsp_probe.rb
require "json"
require "open3"
require "tmpdir"

sorbet = File.join(Gem::Specification.find_by_name("sorbet-static").gem_dir, "libexec", "sorbet")
Dir.mktmpdir do |root|
  # "é" is 2 bytes and 1 UTF-16 unit; "😀" is 4 bytes and 2 units. `foo` starts at UTF-16 column 13, byte 16.
  # Sorbet 0.6 answers 16 (bytes) and sync kind 1 (full text).
  File.write(File.join(root, "a.rb"), "# typed: true\nx = \"é😀\"; 1.foo\n")
  stdin, stdout, = Open3.popen2(sorbet, "--lsp", "--disable-watchman", "--no-config", "--dir", ".", chdir: root)
  send = lambda do |msg|
    json = JSON.generate(msg.merge(jsonrpc: "2.0"))
    stdin.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}")
    stdin.flush
  end
  read = lambda do
    length = nil
    while (line = stdout.gets("\r\n")) && line != "\r\n"
      length = line[/\d+/].to_i if line.start_with?("Content-Length")
    end
    JSON.parse(stdout.read(length))
  end
  send.call(id: 1, method: "initialize", params: { processId: nil, rootUri: "file://#{root}", capabilities: {} })
  init = read.call
  puts "textDocumentSync: #{init.dig('result', 'capabilities', 'textDocumentSync').inspect}"
  send.call(method: "initialized", params: {})
  loop do
    msg = read.call
    next unless msg["method"] == "textDocument/publishDiagnostics"

    msg["params"]["diagnostics"].each { |d| puts "#{d['range'].inspect} #{d['message']}" }
    break
  end
  send.call(id: 2, method: "shutdown", params: nil)
  read.call
  send.call(method: "exit", params: nil)
end
