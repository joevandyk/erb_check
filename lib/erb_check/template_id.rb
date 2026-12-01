# frozen_string_literal: true

require "digest"

module ErbCheck
  # A template's identity: where it lives and what Rails reads from its file name
  # (name.locale.format+variant.handler).
  TemplateId = Data.define(:path, :root, :name, :locale, :format, :variant, :handler) do
    def self.parse(path, root:)
      relative = path.delete_prefix("#{root}/")
      dir = File.dirname(relative)
      parts = File.basename(relative).split(".")
      handler = parts.pop
      format = variant = locale = nil
      if parts.length >= 2
        format, variant = parts.pop.split("+", 2)
        locale = parts.pop if parts.length >= 2
      end
      base = parts.join(".")
      new(path:, root:, name: dir == "." ? base : "#{dir}/#{base}", locale:, format:, variant:, handler:)
    end

    def partial?
      File.basename(name).start_with?("_")
    end

    def layout?
      name.start_with?("layouts/")
    end

    # The name a render call uses: "admin/orders/_card" is rendered as "admin/orders/card".
    def logical_name
      partial? ? File.join(File.dirname(name), File.basename(name).delete_prefix("_")).delete_prefix("./") : name
    end

    def digest
      Digest::SHA256.hexdigest(path)[0, 12]
    end
  end
end
