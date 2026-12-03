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

    # The templates matching any of `patterns` (paths, directories or globs), or all of them when none are given.
    def matching(patterns)
      templates.select do |template|
        patterns.empty? || patterns.any? do |p|
          File.fnmatch?(p, template.path, File::FNM_PATHNAME | File::FNM_EXTGLOB) || template.path.start_with?("#{p.chomp('/')}/")
        end
      end
    end

    def source(template)
      File.read(File.join(@app_root, template.path))
    end
  end
end
