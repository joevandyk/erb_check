# frozen_string_literal: true

require "digest"
require "json"
require "open3"
require "rbconfig"

module ErbCheck
  # Takes the snapshot when it's missing or stale. `erb_check snapshot` boots Rails, so it runs in a child
  # process: the command that runs erb_check itself boots nothing.
  class SnapshotRunner
    COMMAND = [RbConfig.ruby, File.expand_path("../../exe/erb_check", __dir__), "snapshot"].freeze

    # The snapshot's source files that changed, appeared or went away since it was taken: the controllers,
    # helpers, components and routes it read, and the files each controller's ivar flow came from, which
    # can be anywhere in the app (a concern, a base class).
    def self.changed(config, snapshot)
      changed = []
      if (recorded = snapshot["sources"])
        current = config.snapshot_sources
        changed += (recorded.keys | current.keys).reject { |file| recorded[file] == current[file] }
      end
      flow = snapshot.fetch("controllers", []).filter_map { |c| c.dig("ivar_flow", "sources") }.reduce({}, :merge)
      changed += flow.reject do |file, digest|
        path = config.path(file)
        File.file?(path) && Digest::SHA256.file(path).hexdigest == digest
      end.keys
      changed.uniq.sort
    end

    def initialize(config, command: COMMAND)
      @config = config
      @command = command
    end

    # Why the snapshot needs taking, or nil when it's current.
    def reason
      file = @config.output_path("snapshot.json")
      return "there is no #{@config.output}/snapshot.json" unless File.exist?(file)

      snapshot = JSON.parse(File.read(file))
      # Another version may record less than this one reads.
      taken_by = snapshot["erb_check"]
      return "erb_check #{taken_by} took it" if taken_by && taken_by != VERSION

      changed = self.class.changed(@config, snapshot)
      "#{changed.first}#{" and #{changed.size - 1} more" if changed.size > 1} changed since it was taken" if changed.any?
    end

    # Runs `erb_check snapshot`, raising with its output when it fails.
    def run
      output, status = Open3.capture2e(*@command, chdir: @config.app_root)
      raise Error, "`erb_check snapshot` failed: #{output}" unless status.success?
    end

    class Error < StandardError; end
  end
end
