# frozen_string_literal: true

require "digest"
require "shellwords"
require "yaml"
require_relative "contracts"

module ErbCheck
  # `.erbcheck.yml` in the app root. Every key is optional.
  #
  #   roots: [app/views, app/components]     where templates live
  #   output: sorbet/erb_check               generated code, RBIs and the snapshot
  #   default_context: ApplicationController the controller a template nobody renders is checked as
  #   contexts:                              templates checked as a named controller, by glob
  #     "app/views/admin/_partner_nav.html.erb": PartnerController
  #   render_wrappers:                       app methods that render a template under `root`
  #     - { class: Labels::Printer, method: render, path: path, locals: variables, root: app/lib/labels,
  #         controller: ApplicationController }
  #   route_helper_modules: [...]            modules declaring route helpers (Tapioca's, when present)
  #   sorbet: [bundle, exec, srb, tc]        how to run Sorbet
  #   baseline: .erbcheck-baseline.json
  #   contracts:                             locals for templates that don't declare them yet, by glob
  #     "app/views/tasks/_detail.html.erb": { locals: "task:, compact: nil", locals_sig: "sig { params(task: ::Task).void }" }
  class Config
    DEFAULTS = {
      "roots" => %w[app/views app/components],
      "output" => "sorbet/erb_check",
      "default_context" => "ApplicationController",
      "contexts" => {},
      "render_wrappers" => [],
      "route_helper_modules" => nil,
      "sorbet" => %w[bundle exec srb tc],
      "baseline" => ".erbcheck-baseline.json",
      "contracts" => {},
    }.freeze

    # The app's Ruby a snapshot reads: when any of it changes, the snapshot is out of date.
    SNAPSHOT_SOURCES = "{app/{controllers,helpers,mailers,components}/**/*.rb,config/routes.rb,config/routes/**/*.rb}"

    attr_reader :app_root

    def self.load(app_root = Dir.pwd)
      path = File.join(app_root, ".erbcheck.yml")
      new(app_root, File.exist?(path) ? (YAML.safe_load_file(path) || {}) : {})
    end

    def initialize(app_root, values)
      @app_root = app_root
      unknown = values.keys - DEFAULTS.keys
      raise ArgumentError, ".erbcheck.yml: unknown keys #{unknown.join(', ')}" if unknown.any?

      @values = DEFAULTS.merge(values)
      @values["sorbet"] = Shellwords.split(@values["sorbet"]) if @values["sorbet"].is_a?(String)
      @values["output"] = @values["output"].chomp("/")
      (@values["contracts"] || {}).each do |glob, contract|
        next if !contract["locals_sig"] || contract["locals_sig"].match?(Contracts::SIG)

        raise ArgumentError, ".erbcheck.yml: write the locals_sig for #{glob} as `sig { params(...).void }`"
      end
    end

    DEFAULTS.each_key { |key| define_method(key) { @values[key] } }

    # This config with some values replaced.
    def with(values)
      self.class.new(app_root, @values.merge(values))
    end

    def path(*parts)
      File.join(app_root, *parts)
    end

    def output_path(*parts)
      path(output, *parts)
    end

    # Each file in SNAPSHOT_SOURCES and its digest.
    def snapshot_sources
      Dir.glob(SNAPSHOT_SOURCES, base: app_root).sort.to_h { |file| [file, Digest::SHA256.file(path(file)).hexdigest] }
    end

    # sorbet/config's arguments without the --ignore patterns that hide the generated programs, as arguments that
    # replace the file, and the patterns dropped. Sorbet's language server takes no file arguments and skips files
    # under an ignored directory, so it must read the generated programs from the directory that sorbet/config
    # keeps away from plain `srb tc`.
    def sorbet_config_seeing_output
      file = path("sorbet/config")
      return [[], []] if sorbet.include?("--no-config") || !File.exist?(file)

      args = File.readlines(file, chomp: true).map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
      kept = []
      dropped = []
      until args.empty?
        arg = args.shift
        value = if arg.start_with?("--ignore=") then arg.delete_prefix("--ignore=")
                elsif arg == "--ignore" && args.first then args.shift
                end
        next kept << arg unless value

        hiding, rest = value.split(",").partition { |pattern| ignores_output?(pattern) }
        dropped.concat(hiding)
        kept << "--ignore=#{rest.join(',')}" if rest.any?
      end
      [["--no-config", *kept], dropped]
    end

    # Whether a Sorbet --ignore pattern hides the generated programs. Sorbet matches whole path components of a
    # path relative to its input directory: anywhere in it, or at its start when the pattern begins with "/".
    def ignores_output?(pattern)
      generated = "/#{output}/generated/"
      name = pattern.chomp("/")
      return false if name.empty? || name == "/"

      pattern.start_with?("/") ? generated.start_with?("#{name}/") : generated.include?("/#{name}/")
    end

    # Tapioca's route helper modules, when the app has their RBI.
    def route_modules
      return route_helper_modules if route_helper_modules

      %w[GeneratedUrlHelpersModule GeneratedPathHelpersModule].select do |mod|
        Dir.glob(path("sorbet/rbi/**/*.rbi")).any? { |f| File.basename(f, ".rbi") == mod.gsub(/(?<!^)([A-Z])/, '_\1').downcase }
      end
    end

    # The `locals` and `locals_sig` the config declares for a template, if any.
    def contract(template_path)
      contracts.find { |glob, _| File.fnmatch?(glob, template_path, File::FNM_PATHNAME | File::FNM_EXTGLOB) }&.last
    end

    # The controller a template is pinned to in `contexts`, if any.
    def context_override(template_path)
      contexts.find { |glob, _| File.fnmatch?(glob, template_path, File::FNM_PATHNAME | File::FNM_EXTGLOB) }&.last
    end
  end
end
