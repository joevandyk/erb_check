# frozen_string_literal: true

require "sorbet-runtime"
require_relative "rbs_type"
require_relative "contracts"

module ErbCheck
  # Checks the locals each render passes against the template's `#:` types, the way Sorbet's runtime checks a sig:
  # the value's class, not the elements of a collection or the rows of a relation. `erb_check/rspec` turns it on.
  module RuntimeLocals
    class Mismatch < StandardError; end

    Local = Data.define(:name, :rbs, :line, :type)

    # Classes tapioca's RBIs name that don't exist at runtime, and the runtime classes their values are.
    SORBET_ONLY = /(?:::)?(?:[A-Z]\w*::)+(PrivateRelation|PrivateAssociationRelation|PrivateCollectionProxy)\b/
    RUNTIME = {
      "PrivateRelation" => "::ActiveRecord::Relation", "PrivateAssociationRelation" => "::ActiveRecord::Relation",
      "PrivateCollectionProxy" => "::ActiveRecord::Associations::CollectionProxy"
    }.freeze

    @locals = {}.compare_by_identity
    @mismatches = []
    @lock = Mutex.new

    module Hook
      def render(view, locals, *args, **kwargs, &block)
        RuntimeLocals.check(self, locals) if locals.is_a?(Hash)
        super
      end
    end

    def self.install
      ::ActionView::Template.prepend(Hook) unless ::ActionView::Template <= Hook
    end

    def self.check(template, values)
      locals(template).each do |local|
        next unless values.key?(local.name)

        value = values[local.name]
        next if valid?(local.type, value)

        record("#{template.short_identifier}:#{local.line}: #{local.name} is declared `#{local.rbs}`, but the render " \
               "passed #{described(value)}")
      end
    end

    # The mismatches since the last call, and forgets them. A render on another thread (a system spec's server)
    # lands here too.
    def self.take_mismatches
      @lock.synchronize do
        list = @mismatches
        @mismatches = []
        list
      end
    end

    # The template's typed locals, read once per template.
    def self.locals(template)
      @lock.synchronize { @locals[template] } || begin
        found = typed_locals(template)
        @lock.synchronize { @locals[template] = found }
      end
    end

    def self.typed_locals(template)
      contracts = Contracts.new(template.source)
      source = contracts.source
      contracts.typed_params.filter_map do |name, typed|
        sorbet = typed.pieces.map { |piece| piece.is_a?(Array) ? source.byteslice(*piece) : piece }.join
        sorbet = sorbet.gsub(SORBET_ONLY) { RUNTIME.fetch(Regexp.last_match(1)) }
        line = source.byteslice(0, typed.rbs.offset).count("\n") + 1
        begin
          type = T::Utils.coerce(Object.class_eval(sorbet)) # rubocop:disable Security/Eval
        rescue StandardError, ScriptError => e
          warn "erb_check: not checking #{name} in #{template.short_identifier}:#{line}: `#{typed.rbs.text}` " \
               "isn't a type at runtime (#{e.message.lines.first.strip})"
          next
        end
        Local.new(name: name.to_sym, rbs: typed.rbs.text, line:, type:)
      end
    end

    def self.valid?(type, value)
      if defined?(::RSpec::Mocks::InstanceVerifyingDouble) && ::RSpec::Mocks::InstanceVerifyingDouble === value
        doubled = value.instance_variable_get(:@doubled_module).target
        # A double of a constant that isn't loaded has no class to compare.
        return !doubled.is_a?(Module) || doubles?(type, doubled)
      end
      if defined?(::RSpec::Mocks::ObjectVerifyingDoubleMethods) && ::RSpec::Mocks::ObjectVerifyingDoubleMethods === value
        doubled = value.instance_variable_get(:@doubled_module)
        return !doubled.defined? || type.valid?(doubled.target)
      end
      type.valid?(value)
    end

    # Whether an instance of `klass` would be a valid value of `type`.
    def self.doubles?(type, klass)
      type = type.aliased_type while type.respond_to?(:aliased_type)
      case type
      when T::Types::Simple then (klass <= type.raw_type) == true
      when T::Types::Union then type.types.any? { |t| doubles?(t, klass) }
      when T::Types::Intersection then type.types.all? { |t| doubles?(t, klass) }
      when T::Types::Untyped then true
      else defined?(T::Types::Anything) && type.is_a?(T::Types::Anything)
      end
    end

    def self.described(value)
      return value.class.to_s unless defined?(::RSpec::Mocks::TestDouble) && ::RSpec::Mocks::TestDouble === value

      doubled = value.instance_variable_get(:@doubled_module)
      if ::RSpec::Mocks::InstanceVerifyingDouble === value then "instance_double(#{doubled.description})"
      elsif doubled then "a double of #{doubled.description}"
      else "a double"
      end
    end

    def self.record(message)
      @lock.synchronize { @mismatches << message }
    end
  end
end
