# frozen_string_literal: true

require "json"
require "monitor"
require "open3"
require "rbconfig"
require "set"
require "uri"

module ErbCheck
  # `erb_check lsp`: a language server for templates. It runs Sorbet's own (`srb tc --lsp`) and stands between
  # it and the editor. Ruby files pass through untouched. When the editor opens or edits a template, the proxy
  # compiles the unsaved text into the template's programs and hands those to Sorbet as open documents; Sorbet's
  # diagnostics, hovers, definitions and completions on them come back at the template's own positions.
  #
  # Editors count columns in UTF-16 units and Sorbet counts bytes (`script/lsp_probe.rb`), so positions convert
  # on the template side; generated positions stay in bytes, Sorbet's unit.
  #
  # Saving a file the snapshot reads (a controller, helper, component, the routes, or a file a controller's ivar
  # flow came from) re-runs `erb_check snapshot` in a child process, since it boots Rails, and re-checks the
  # templates against the new snapshot when it's done.
  class LSP
    POSITION_REQUESTS = %w[textDocument/hover textDocument/definition textDocument/typeDefinition textDocument/implementation
                           textDocument/references textDocument/documentHighlight textDocument/completion
                           textDocument/signatureHelp].freeze
    DROP = Object.new.freeze
    REFRESH_ON = %w[initialized textDocument/didSave workspace/didChangeWatchedFiles].freeze

    # Content-Length framed JSON-RPC over a pair of IOs.
    class Transport
      def initialize(input, output)
        @input = input.binmode
        @output = output.binmode
        @lock = Mutex.new
      end

      def read
        length = nil
        while (line = @input.gets("\r\n"))
          break if line == "\r\n"

          length = line[/\AContent-Length:\s*(\d+)/i, 1]&.to_i || length
        end
        return unless length

        JSON.parse(@input.read(length).force_encoding(Encoding::UTF_8))
      end

      def write(message)
        json = JSON.generate(message.merge("jsonrpc" => "2.0"))
        @lock.synchronize do
          @output.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}")
          @output.flush
        end
      rescue IOError, Errno::EPIPE
        nil
      end
    end

    # A template's editor text, for converting between UTF-16 and byte columns.
    class Text
      attr_reader :source

      def initialize(source)
        @source = source.dup.force_encoding(Encoding::UTF_8)
        @lines = @source.lines
      end

      def to_bytes(line, units)
        count = bytes = 0
        (@lines[line] || "").each_char do |char|
          break if count >= units

          count += char.ord > 0xFFFF ? 2 : 1
          bytes += char.bytesize
        end
        bytes
      end

      def to_units(line, bytes)
        (@lines[line] || "").byteslice(0, bytes).scrub.each_char.sum { |char| char.ord > 0xFFFF ? 2 : 1 }
      end

      def line_bytes(line)
        (@lines[line] || "").chomp.bytesize
      end
    end

    class ServerExited < StandardError; end

    def initialize(config, input: $stdin, output: $stdout, log: $stderr,
                   snapshot_command: SnapshotRunner::COMMAND)
      @config = config
      @snapshot = SnapshotRunner.new(config, command: snapshot_command)
      @client = Transport.new(input, output)
      @log = log
      @lock = Monitor.new
      @texts = {}        # template path => Text the programs were compiled from
      @current = {}      # template path => generated paths of its programs
      @programs = {}     # generated path => Program
      @sent = {}         # generated path => version sent to Sorbet
      @found = Hash.new { |h, k| h[k] = {} } # template path => { generated path => diagnostics }
      @own = Hash.new { |h, k| h[k] = [] }   # template path => erb_check's own diagnostics
      @pending = {}      # request id => Program the request was moved into
    end

    def run
      unless File.exist?(@config.output_path("snapshot.json"))
        @log.puts "erb_check lsp: no snapshot at #{@config.output}/snapshot.json; taking one, which boots the app."
        begin
          @snapshot.run
        rescue SnapshotRunner::Error => e
          @log.puts "erb_check lsp: #{e.message}"
          return 1
        end
      end

      @compiler = Compiler.new(@config).compile
      compiled = checked_programs(@compiler)
      @templates = compiled.keys.to_set
      compiled.each do |path, programs|
        @texts[path] = Text.new(File.binread(@config.path(path)))
        @current[path] = programs.map { |p| p.unit.generated }
        programs.each { |p| @programs[p.unit.generated] = p }
      end
      # A value checked against another template's locals_sig points at that template.
      @compiler.local_type_programs.each { |p| @programs[p.unit.generated] = p }
      @compiler.findings.clear
      @log.puts "erb_check lsp: #{@programs.size} programs from #{@templates.size} templates"
      if (changed = @compiler.changed_since_snapshot).any?
        @log.puts "erb_check lsp: #{changed.first}#{' and others' if changed.size > 1} changed since the snapshot; refreshing it."
      end

      config_args, dropped = @config.sorbet_config_seeing_output
      if dropped.any?
        @log.puts "erb_check lsp: Sorbet runs without sorbet/config's --ignore=#{dropped.join(',')} so it sees #{@config.output}/."
      end
      args = [*@config.sorbet, *config_args]
      if (hiding = ignore_patterns(args).select { |p| @config.ignores_output?(p) }).any?
        @log.puts "erb_check lsp: --ignore=#{hiding.join(',')} hides #{@config.output}/ from Sorbet, so templates won't be checked."
      end
      stdin, stdout, stderr, wait = Open3.popen3(*args, "--lsp", "--disable-watchman", chdir: @config.app_root)
      Thread.new { stderr.each_line { |line| @log.write(line) } }
      @server = Transport.new(stdout, stdin)
      main = Thread.current
      reader = Thread.new do
        while (message = @server.read)
          @lock.synchronize { from_server(message) }
        end
        main.raise(ServerExited) unless @exiting
      end

      while (message = @client.read)
        @shut_down = true if message["method"] == "shutdown"
        @exiting = true if message["method"] == "exit"
        @lock.synchronize { from_client(message) }
        break if @exiting
      end
      stdin.close
      wait.join(10) || Process.kill("TERM", wait.pid)
      reader.kill
      # The LSP spec's exit code: 0 when the editor shut down before exiting. Sorbet's own says something else;
      # after `exit` it reports like `srb tc`, 100 when the workspace still has type errors.
      @shut_down ? 0 : 1
    rescue ServerExited
      @log.puts "erb_check lsp: Sorbet exited"
      1
    end

    private

    def ignore_patterns(args)
      args.each_with_index.flat_map do |arg, i|
        value = arg.start_with?("--ignore=") ? arg.delete_prefix("--ignore=") : (args[i + 1] if arg == "--ignore")
        value.to_s.split(",")
      end
    end

    # -- editor to Sorbet

    def from_client(message)
      @initialize_id = message["id"] if message["method"] == "initialize"
      refresh_snapshot if REFRESH_ON.include?(message["method"])
      # Sorbet doesn't ask for saves; the proxy does, for the snapshot.
      return if message["method"] == "textDocument/didSave"

      uri = message.dig("params", "textDocument", "uri")
      path = uri && template_path(uri)
      if ruby_changed?(message, uri) && @compiler.forget_ivar_types
        @texts.each { |template, text| sync(template, text.source) }
      end
      return @server.write(message) unless path || uri&.match?(/\.h?erb\z/)

      case message["method"]
      when "textDocument/didOpen" then sync(path, message.dig("params", "textDocument", "text")) if path
      when "textDocument/didChange"
        sync(path, apply(@texts[path], message.dig("params", "contentChanges"))) if path
      when "textDocument/didClose" then sync(path, File.binread(@config.path(path))) if path
      when *POSITION_REQUESTS then forward_position(path, message)
      else @client.write("id" => message["id"], "result" => nil) if message.key?("id")
      end
    end

    def ruby_changed?(message, uri)
      if message["method"] == "workspace/didChangeWatchedFiles"
        return message.dig("params", "changes").to_a.any? { |change| change["uri"].match?(/\.(?:rb|rbi)\z/) }
      end
      return false unless uri&.match?(/\.(?:rb|rbi)\z/)
      return true if message["method"] == "textDocument/didChange"
      return false unless message["method"] == "textDocument/didOpen"

      file = relative(uri)
      file.nil? || !File.file?(@config.path(file)) ||
        File.binread(@config.path(file)) != message.dig("params", "textDocument", "text").to_s.b
    end

    # Re-runs the snapshot in the background when a file it reads differs from the one it was taken from. Saves
    # while it runs wait for it: when it finishes, the check runs again against the new snapshot.
    def refresh_snapshot
      return if @refreshing || @compiler.changed_since_snapshot.empty?

      @refreshing = true
      Thread.new do
        compiler = fresh_compiler
        @lock.synchronize do
          @refreshing = false
          reload(compiler)
          refresh_snapshot
        end
      rescue StandardError => e
        @lock.synchronize { @refreshing = false }
        @log.puts "erb_check lsp: #{e.message}"
        @client.write("method" => "window/showMessage",
                      "params" => { "type" => 1, "message" => "erb_check couldn't refresh its snapshot, so templates are " \
                                                              "still checked against the old one: #{e.message.lines.first&.strip}" })
      end
    end

    def fresh_compiler
      @snapshot.run
      @log.puts "erb_check lsp: refreshed the snapshot"
      Compiler.new(@config).compile
    end

    # Puts a new compiler's view contexts and programs in front of Sorbet. Sorbet runs without a file watcher,
    # so the RBI files the compiler rewrote go to it as open documents too.
    def reload(compiler)
      @compiler = compiler
      @compiler.findings.clear
      @templates = checked_programs(@compiler).keys.to_set
      @templates.each { |path| @texts[path] ||= Text.new(File.binread(@config.path(path))) }
      %w[contexts.rbi slots.rbi].each { |rbi| send_document(File.join(@config.output, rbi), File.binread(@config.output_path(rbi))) }
      @compiler.local_type_programs.each do |program|
        @programs[program.unit.generated] = program
        send_document(program.unit.generated, program.source)
      end
      @texts.each { |path, text| sync(path, text.source) if @templates.include?(path) }
    end

    # The programs of each template checked as you type. A component's .rb file is Sorbet's to check, so its inline
    # template isn't; its programs leave the directory Sorbet reads, or Sorbet would report their errors against
    # generated files.
    def checked_programs(compiler)
      inline, compiled = compiler.programs_by_template.partition { |path, _| compiler.inline?(path) }
      inline.each { |_, programs| programs.each { |p| FileUtils.rm_f(@config.path(p.unit.generated)) } }
      compiled.to_h
    end

    # Recompiles a template from `text` and puts its programs in front of Sorbet. A program that no longer exists
    # (the template now opts out) is replaced by an empty file.
    def sync(path, text)
      text = Text.new(text)
      @texts[path] = text
      before = @compiler.findings.size
      programs = @compiler.programs(@compiler.template(path), text.source)
      failures = @compiler.findings.slice!(before..).select { |f| f.code == "ERB0001" && f.path == path }
      generated = programs.map { |p| p.unit.generated }

      removed = @current.fetch(path, []) - generated
      removed.each do |gone|
        send_document(gone, "# typed: ignore\n")
        @found[path].delete(gone)
      end
      programs.each do |program|
        @programs[program.unit.generated] = program
        send_document(program.unit.generated, program.source)
      end
      @current[path] = generated
      publish(path) unless removed.empty?

      own = failures.map { |f| own_diagnostic(f.message, f.code) }
      return if own == @own[path]

      @own[path] = own
      publish(path)
    end

    def send_document(generated, source)
      text = source.dup.force_encoding(Encoding::UTF_8).scrub
      uri = uri_for(generated)
      if (version = @sent[generated])
        @sent[generated] = version + 1
        @server.write("method" => "textDocument/didChange",
                      "params" => { "textDocument" => { "uri" => uri, "version" => version + 1 }, "contentChanges" => [{ "text" => text }] })
      else
        @sent[generated] = 1
        @server.write("method" => "textDocument/didOpen",
                      "params" => { "textDocument" => { "uri" => uri, "languageId" => "ruby", "version" => 1, "text" => text } })
      end
    end

    # Applies the editor's changes: whole-text (what Sorbet asks for) or ranged.
    def apply(text, changes)
      changes.reduce(text.source) do |source, change|
        next change["text"] unless change["range"]

        current = Text.new(source)
        start, finish = change["range"].values_at("start", "end").map do |pos|
          offset = source.lines.first(pos["line"]).sum(&:bytesize)
          offset + current.to_bytes(pos["line"], pos["character"])
        end
        source.byteslice(0, start) + change["text"] + source.byteslice(finish..)
      end
    end

    # Moves a request at a template position into the first program whose copied code covers it. A position
    # in the template's HTML has no Ruby to ask about.
    def forward_position(path, message)
      position = message.dig("params", "position")
      text = @texts.fetch(path)
      target = SourceMap::Position.new(line: position["line"] + 1, column: text.to_bytes(position["line"], position["character"]))
      program, generated = @current.fetch(path, []).lazy.filter_map do |g|
        (at = @programs[g].map.to_generated(target)) && [@programs[g], at]
      end.first
      return @client.write("id" => message["id"], "result" => nil) unless program

      params = message["params"].merge("textDocument" => { "uri" => uri_for(program.unit.generated) },
                                       "position" => { "line" => generated.line - 1, "character" => generated.column })
      @pending[message["id"]] = program
      @server.write(message.merge("params" => params))
    end

    # -- Sorbet to editor

    def from_server(message)
      if message["method"] == "textDocument/publishDiagnostics" && (program = program_for(message.dig("params", "uri")))
        found(program, message.dig("params", "diagnostics"))
      elsif message.key?("result") && !message.key?("method")
        advertise_saves(message["result"]) if message["id"] == @initialize_id
        result = map_value(message["result"], @pending.delete(message["id"]))
        @client.write(message.merge("result" => result.equal?(DROP) ? nil : result))
      else
        @client.write(message)
      end
    end

    # Sorbet's `textDocumentSync` is a bare sync kind, which doesn't promise didSave to every client.
    def advertise_saves(result)
      capabilities = result&.dig("capabilities") or return
      sync = capabilities["textDocumentSync"]
      capabilities["textDocumentSync"] = (sync.is_a?(Hash) ? sync : { "openClose" => true, "change" => sync }).merge("save" => true)
    end

    def found(program, diagnostics)
      path = program.unit.template
      return unless @current.fetch(path, []).include?(program.unit.generated)

      @found[path][program.unit.generated] = diagnostics.map { |d| map_diagnostic(program, d) }
      publish(path)
    end

    def publish(path)
      reports = @found[path].values
      # As in `check`: code a program finds needless counts only if every program reported so far does.
      found = reports.flatten.reject do |d|
        Diagnostics::NEEDLESS.include?(d["code"].to_s) &&
          reports.any? { |list| list.none? { |x| x["range"] == d["range"] && x["message"] == d["message"] } }
      end
      diagnostics = (@own[path] + found).uniq { |d| [d["range"], d["message"]] }
      @client.write("method" => "textDocument/publishDiagnostics",
                    "params" => { "uri" => uri_for(path), "diagnostics" => diagnostics })
    end

    def map_diagnostic(program, diagnostic)
      from, to = diagnostic["range"].values_at("start", "end")
      line = from["line"] + 1
      last = to["line"] == from["line"] ? [to["character"] - 1, from["character"]].max : from["character"]
      start = program.map.locate(line, from["character"], last)
      start ||= program.map.next_code(line) if diagnostic["code"].to_s == Diagnostics::UNREACHABLE
      # Sorbet's quick fixes edit generated code, so the proxy doesn't offer them.
      message = Diagnostics.normalize(diagnostic["message"]).delete_suffix(" (fix available)")
      unless start
        return own_diagnostic("erb_check generated code Sorbet rejected (#{program.unit.generated}:#{line}): #{message}",
                          Diagnostics::COMPILER_FAILURE)
      end

      finish = to["line"] == from["line"] && program.map.to_template(SourceMap::Position.new(line:, column: to["character"]), end_of_range: true)
      text = @texts.fetch(program.unit.template)
      unless finish && finish.line == start.line && finish.column > start.column
        width = [last - from["character"] + 1, 1].max
        finish = SourceMap::Position.new(line: start.line, column: [start.column + width, text.line_bytes(start.line - 1)].min)
      end
      related = diagnostic["relatedInformation"] && map_value(diagnostic["relatedInformation"], nil)
      diagnostic.merge("range" => lsp_range(text, start, finish), "message" => message,
                       "relatedInformation" => related.equal?(DROP) ? nil : related).compact
    end

    # Moves every location in a response that points into a generated program to its template. `doc` is the
    # program a bare range belongs to (the request's document). A location that lands in synthetic code is
    # dropped; an optional range (a hover's) is left out.
    def map_value(value, doc)
      case value
      when Array then value.map { |v| map_value(v, doc) }.reject { |v| v.equal?(DROP) }
      when Hash
        uri_key = %w[uri targetUri].find { |k| value[k].is_a?(String) }
        here = uri_key ? program_for(value[uri_key]) : doc
        value.each_with_object({}) do |(key, v), out|
          scope = key == "originSelectionRange" ? doc : here
          if range?(v) && scope
            mapped = template_range(scope, v)
            return DROP if mapped.nil? && %w[range targetRange].include?(key) && !value.key?("contents")

            out[key] = mapped if mapped
          elsif key == uri_key && here
            out[key] = uri_for(here.unit.template)
          else
            mapped = map_value(v, here)
            out[key] = mapped unless mapped.equal?(DROP)
          end
        end
      else value
      end
    end

    def template_range(program, range)
      from, to = range.values_at("start", "end")
      start = program.map.to_template(SourceMap::Position.new(line: from["line"] + 1, column: from["character"]))
      return unless start

      finish = program.map.to_template(SourceMap::Position.new(line: to["line"] + 1, column: to["character"]), end_of_range: true)
      finish = start unless finish && (finish.line > start.line || finish.column >= start.column)
      lsp_range(@texts.fetch(program.unit.template), start, finish)
    end

    def lsp_range(text, start, finish)
      { "start" => { "line" => start.line - 1, "character" => text.to_units(start.line - 1, start.column) },
        "end" => { "line" => finish.line - 1, "character" => text.to_units(finish.line - 1, finish.column) } }
    end

    # erb_check's own error, on the template's first line.
    def own_diagnostic(message, code)
      { "range" => { "start" => { "line" => 0, "character" => 0 }, "end" => { "line" => 0, "character" => 0 } },
        "severity" => 1, "source" => "erb_check", "code" => code.to_s, "message" => message }
    end

    def range?(value)
      value.is_a?(Hash) && value["start"].is_a?(Hash) && value["end"].is_a?(Hash) && value.size == 2
    end

    # -- paths

    def relative(uri)
      return unless uri.start_with?("file://")

      path = URI.decode_uri_component(uri.delete_prefix("file://"))
      path.delete_prefix("#{@config.app_root}/") if path.start_with?("#{@config.app_root}/")
    end

    def template_path(uri)
      (path = relative(uri)) && @templates.include?(path) ? path : nil
    end

    def program_for(uri)
      (path = relative(uri)) && @programs[path]
    end

    def uri_for(path)
      "file://" + @config.path(path).split("/").map { |part| URI.encode_uri_component(part) }.join("/")
    end
  end
end
