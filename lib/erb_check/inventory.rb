# frozen_string_literal: true

module ErbCheck
  # Every ERB and Herb template under the configured roots, relative to the app root.
  class Inventory
    def initialize(app_root, roots)
      @app_root = app_root
      @roots = roots
    end

    def templates
      @templates ||= @roots.flat_map do |root|
        Dir.glob("#{root}/**/*.{erb,herb}", base: @app_root).sort.map { |path| TemplateId.parse(path, root:) }
      end
    end

    def source(template)
      File.read(File.join(@app_root, template.path))
    end
  end
end
