# frozen_string_literal: true

require_relative "erb_check/version"
require_relative "erb_check/config"
require_relative "erb_check/template_id"
require_relative "erb_check/inventory"
require_relative "erb_check/code_search"
require_relative "erb_check/source_map"
require_relative "erb_check/mapped_writer"
require_relative "erb_check/inline_template"
require_relative "erb_check/backends"
require_relative "erb_check/rbs_type"
require_relative "erb_check/contracts"
require_relative "erb_check/typed_block"
require_relative "erb_check/context_registry"
require_relative "erb_check/render_graph"
require_relative "erb_check/type_probe"
require_relative "erb_check/ivar_types"
require_relative "erb_check/ivar_flow"
require_relative "erb_check/snapshot_runner"
require_relative "erb_check/compiler"
require_relative "erb_check/diagnostics"
require_relative "erb_check/baseline"
require_relative "erb_check/suggest_types"
require_relative "erb_check/lsp"

# Type-checks the Ruby in Rails ERB templates with Sorbet. See README.md.
module ErbCheck
end
