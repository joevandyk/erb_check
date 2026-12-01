# frozen_string_literal: true

require "yaml"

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
  #     "app/views/tasks/_detail.html.erb": { locals: "task:, compact: nil", locals_sig: "task: ::Task" }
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
    end

    DEFAULTS.each_key { |key| define_method(key) { @values[key] } }

    def path(*parts)
      File.join(app_root, *parts)
    end

    def output_path(*parts)
      path(output, *parts)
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
