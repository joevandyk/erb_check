# frozen_string_literal: true

require "erb_check"
require "tmpdir"
require "open3"

module FixtureApp
  # Writes files into a throwaway app root and yields it.
  def with_app(files)
    Dir.mktmpdir("erb_check") do |root|
      files.each do |path, content|
        full = File.join(root, path)
        FileUtils.mkdir_p(File.dirname(full))
        File.write(full, content)
      end
      yield root
    end
  end

  # A snapshot as `erb_check snapshot` would write it, from short controller descriptions.
  def snapshot(controllers:, components: [], herb_formats: %w[html], routed: nil)
    {
      "version" => 1, "herb_formats" => herb_formats, "view_paths" => ["app/views"],
      "routed_controllers" => routed || controllers.map { |c| c[:path] },
      "controllers" => controllers.map do |c|
        {
          "name" => c.fetch(:name), "kind" => c.fetch(:kind, "controller"), "superclass" => c.fetch(:superclass, "ActionController::Base"),
          "abstract" => c.fetch(:abstract, false), "controller_path" => c.fetch(:path),
          "prefixes" => c.fetch(:prefixes, [c.fetch(:path)]), "layout" => c[:layout], "actions" => c.fetch(:actions, []),
          "helper_modules" => c.fetch(:helper_modules, []),
          "modules" => c.fetch(:modules, []),
          "helper_methods" => c.fetch(:helper_methods, []).map do |name, sig|
            { "name" => name, "owner" => c[:name], "owner_is_module" => false, "in_app" => true,
              "parameters" => [], "signature" => sig && { "params" => {}, "returns" => sig } }
          end,
        }
      end,
      "components" => components,
    }
  end

  def sorbet_binary
    File.join(Gem::Specification.find_by_name("sorbet-static").gem_dir, "libexec", "sorbet")
  end

  # Compiles the fixture app and runs Sorbet over it the way `erb_check check` does, returning the mapped
  # diagnostics as strings and the compiler.
  def check(root, snapshot_data, config: {})
    config = ErbCheck::Config.new(root, { "roots" => %w[app/views app/components], "route_helper_modules" => [],
                                          "sorbet" => [sorbet_binary, "--no-config", "--silence-dev-message", "--dir", "."] }.merge(config))
    FileUtils.mkdir_p(config.output_path)
    File.write(config.output_path("snapshot.json"), JSON.generate(snapshot_data))
    compiler = ErbCheck::Compiler.new(config).compile
    output, = Open3.capture2e(*config.sorbet, chdir: root)
    diagnostics = ErbCheck::Diagnostics.new(config).parse(output).diagnostics
    findings = compiler.findings.map { |f| "#{f.path}:#{f.line}: #{f.message} [#{f.code}]" }
    [diagnostics, findings, compiler, output]
  end
end

RSpec.configure do |config|
  config.include FixtureApp
  # Typed locals need Rails to read `locals:` across lines, as Rails 8.1 does; read them that way on every Rails CI
  # runs, and stub the one-line pattern back where an example is about an older Rails.
  config.before do |example|
    stub_const("ErbCheck::Contracts::STRICT_LOCALS", ErbCheck::Contracts::MULTILINE_LOCALS) unless example.metadata[:installed_rails]
  end
  config.disable_monkey_patching!
  config.order = :random
end
