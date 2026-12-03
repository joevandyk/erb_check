# frozen_string_literal: true

require "json"
require "digest"

module ErbCheck
  # What a booted app knows that its source doesn't say plainly: which formats Herb compiles, each controller's
  # and mailer's lookup prefixes, layout, helper chain and helper_methods, and each component's sidecar
  # templates and slot methods. Taken once with `erb_check snapshot`; compiling templates never boots Rails.
  class RailsSnapshot
    class Error < StandardError; end

    FORMATS = %w[html turbo_stream text js json xml css].freeze

    def self.capture(root = ::Rails.root.to_s)
      ::Rails.application.eager_load!
      new(root).to_h
    end

    def initialize(root)
      @root = root.to_s
    end

    def to_h
      {
        "version" => 1,
        "erb_check" => VERSION,
        "rails" => ::Rails.version,
        "herb_formats" => herb_formats,
        "view_paths" => view_paths,
        "routed_controllers" => routed_controllers,
        "controllers" => controllers,
        "components" => components,
      }
    end

    private

    # The formats the app compiles with Herb, found by compiling a probe with the ERB handler the app registered
    # (ReActionView's `intercept_erb` swaps it in when ActionView loads). Development wraps the engine's output in
    # filename comments, and ReActionView's debug mode routes each tag through Herb's runtime, so the probe looks
    # for the engine's output inside the handler's.
    def herb_formats
      ::ActionView::Base
      handler = ::ActionView::Template.registered_template_handler(:erb)
      probe = "<p>\n<%= value %>\n</p>\n"
      identifier = File.join(@root, "app/views/erb_check_probe.html.erb")
      FORMATS.select do |format|
        template = ::ActionView::Template.new(probe, identifier, handler, locals: [], format: format.to_sym)
        herb_compiled?(handler.call(template, probe), probe, format, handler)
      end
    end

    def herb_compiled?(compiled, probe, format, handler)
      engine_output = lambda do |herb|
        Backends.compile(probe, format:, herb_formats: herb ? [format] : [], filename: "probe").src
                .delete_suffix("@output_buffer")
      end
      return false if compiled.include?(engine_output.call(false))
      return true if compiled.include?(engine_output.call(true)) || compiled.include?("::Herb::Engine::Runtime")

      raise Error, "erb_check can't tell whether #{handler.inspect} compiles #{format} templates with Erubi or " \
                   "Herb. It compiled\n#{probe}to\n#{compiled}"
    end

    # controller_paths the app's routes (and its engines' routes) send requests to.
    def routed_controllers
      route_sets = [::Rails.application.routes]
      seen = []
      paths = []
      until route_sets.empty?
        set = route_sets.shift
        next if seen.include?(set)

        seen << set
        set.routes.each do |route|
          paths << route.defaults[:controller] if route.defaults[:controller]
          app = route.app.respond_to?(:app) ? route.app.app : route.app
          route_sets << app.routes if app.respond_to?(:routes) && app.routes.is_a?(::ActionDispatch::Routing::RouteSet)
        end
      end
      paths.uniq.sort
    end

    def view_paths
      ::ActionController::Base.view_paths.map(&:to_s).filter_map { |path| relative(path) }
    end

    def controllers
      bases = [::ActionController::Base]
      bases << ::ActionMailer::Base if defined?(::ActionMailer::Base)
      bases.flat_map { |base| [base, *base.descendants] }.uniq.select(&:name).sort_by(&:name).map do |klass|
        {
          "name" => klass.name,
          "kind" => klass <= ::ActionController::Base ? "controller" : "mailer",
          "superclass" => klass.superclass.name,
          "abstract" => klass.abstract?,
          "controller_path" => klass.controller_path,
          "prefixes" => klass._prefixes,
          "layout" => (klass._layout if klass._layout.is_a?(String)),
          "actions" => klass.abstract? ? [] : klass.action_methods.to_a.sort,
          "ivar_flow" => ivar_metadata(klass),
          "helper_modules" => helper_modules(klass),
          "modules" => app_modules(klass),
          "helper_methods" => klass._helper_methods.map(&:to_sym).uniq.sort.map { |name| helper_method(klass, name) },
        }
      end
    end

    # Use Rails' effective chain, after inheritance, prepend and skip rules have been applied. Never
    # execute a callback or predicate. ActionFilter is Rails' normalized only/except condition; every
    # other predicate remains conditional, including a conditional skip's inverted predicate.
    def ivar_metadata(klass)
      methods = (klass.instance_methods + klass.private_instance_methods + klass.protected_instance_methods).uniq
      locations = methods.filter_map do |name|
        method = klass.instance_method(name)
        if defined?(::T::Utils)
          method = ::T::Utils.signature_for_method(method)&.method || method
        end
        file, line = method.source_location
        path = file && relative(file)
        [name.to_s, [path, line]] if path && File.file?(file)
      rescue StandardError
        nil
      end.to_h
      callbacks = klass._process_action_callbacks.map do |callback|
        conditions = %i[if unless].to_h do |kind|
          values = callback.instance_variable_get("@#{kind}").map do |condition|
            if condition.is_a?(::AbstractController::Callbacks::ActionFilter)
              { "actions" => condition.instance_variable_get(:@actions).to_a.sort }
            else
              { "method" => (condition.to_s if condition.is_a?(Symbol)) }
            end
          end
          [kind.to_s, values]
        end
        conditions.merge("kind" => callback.kind.to_s,
                         "method" => (callback.filter.to_s if callback.filter.is_a?(Symbol)))
      end
      @source_digests ||= {}
      owner_files = klass.ancestors.filter_map do |owner|
        file = Object.const_source_location(owner.name)&.first if owner.name
        relative(file) if file
      rescue NameError
        nil
      end
      sources = (locations.values.map(&:first) + owner_files).uniq.to_h do |path|
        [path, @source_digests[path] ||= Digest::SHA256.file(File.join(@root, path)).hexdigest]
      end
      { "methods" => locations, "callbacks" => callbacks, "sources" => sources }
    end

    # Named modules in the controller's helper chain, outermost last. Each controller's own
    # `<Controller>::HelperMethods` module only carries its helper_methods, which are listed separately.
    def helper_modules(klass)
      klass._helpers.ancestors.reverse.filter_map do |mod|
        next if mod.is_a?(Class) || mod.name.nil?
        next if mod.name.end_with?("::HelperMethods") && mod.name != "ActionController::Base::HelperMethods"

        mod.name
      end
    end

    # Named modules the app defines that the controller includes, directly or through its superclasses: a
    # render in one (a concern) runs for this controller.
    def app_modules(klass)
      klass.ancestors.filter_map do |mod|
        next if mod.is_a?(Class) || mod.name.nil?

        file = Object.const_source_location(mod.name)&.first
        mod.name if file && in_app?(file)
      rescue NameError
        nil
      end
    end

    def helper_method(klass, name)
      target = klass.instance_method(name) if klass.method_defined?(name) || klass.private_method_defined?(name)
      return { "name" => name.to_s, "parameters" => nil } unless target

      owner = target.owner
      # sorbet-runtime replaces a method that has a sig with a wrapper defined in sorbet-runtime; its file and
      # parameters are the wrapper's. Read them from the method the sig was declared on.
      original = original_method(target)
      file = original.source_location&.first
      {
        "name" => name.to_s,
        "owner" => owner.name,
        "owner_is_module" => !owner.is_a?(Class),
        "in_app" => !file.nil? && in_app?(file),
        "parameters" => original.parameters.map { |kind, param| [kind.to_s, param&.to_s] },
        "signature" => signature(target),
      }
    end

    def components
      return [] unless defined?(::ViewComponent::Base)

      ::ViewComponent::Base.descendants.select(&:name).sort_by(&:name).filter_map do |klass|
        next unless klass.identifier && in_app?(klass.identifier)

        {
          "name" => klass.name,
          "file" => relative(klass.identifier),
          "templates" => klass.sidecar_files(["erb"]).filter_map { |path| relative(path) }.sort,
          "slot_methods" => slot_methods(klass),
        }
      end
    end

    # The methods ViewComponent defined for the component's slots: readers on GeneratedSlotMethods, setters
    # on the class.
    def slot_methods(klass)
      return [] if klass.registered_slots.empty?

      readers = klass.const_get(:GeneratedSlotMethods, false)
      methods = readers.instance_methods(false).map { |name| readers.instance_method(name) }
      methods += klass.instance_methods(false).map { |name| klass.instance_method(name) }.select do |method|
        method.source_location&.first&.end_with?("view_component/slotable.rb")
      end
      methods.sort_by(&:name).map do |method|
        { "name" => method.name.to_s, "parameters" => method.parameters.map { |kind, param| [kind.to_s, param&.to_s] } }
      end
    end

    def original_method(method)
      return method unless defined?(::T::Utils)

      ::T::Utils.signature_for_method(method)&.method || method
    end

    # A sorbet-runtime signature as type strings, when the method has one.
    def signature(method)
      return unless defined?(::T::Utils)

      sig = ::T::Utils.signature_for_method(method)
      return unless sig

      params = sig.arg_types.to_h { |name, type| [name.to_s, type.to_s] }
      sig.kwarg_types.each { |name, type| params[name.to_s] = type.to_s }
      params[sig.rest_name.to_s] = sig.rest_type.to_s if sig.rest_name
      params[sig.keyrest_name.to_s] = sig.keyrest_type.to_s if sig.keyrest_name
      params[sig.block_name.to_s] = sig.block_type.to_s if sig.block_name
      { "params" => params, "returns" => sig.return_type.to_s }
    rescue StandardError
      nil
    end

    def in_app?(file)
      file.start_with?("#{@root}/") && !file.start_with?("#{@root}/vendor/")
    end

    def relative(path)
      path.delete_prefix("#{@root}/") if in_app?(path.to_s) || path.to_s.start_with?("#{@root}/app/")
    end
  end
end
