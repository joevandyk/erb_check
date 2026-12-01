# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "erb_check/cli"

RSpec.describe ErbCheck::CLI do
  def run_check(sorbet_exit)
    app = {
      ".erbcheck.yml" => YAML.dump("roots" => %w[app/views], "route_helper_modules" => [],
                                   "sorbet" => ["ruby", "-e", "exit #{sorbet_exit}"]),
      "app/views/widgets/show.html.erb" => "<p><%= 1 + 1 %></p>\n",
    }
    with_app(app) do |root|
      FileUtils.mkdir_p(File.join(root, "sorbet/erb_check"))
      File.write(File.join(root, "sorbet/erb_check/snapshot.json"),
                 JSON.generate(snapshot(controllers: [{ name: "WidgetsController", path: "widgets", actions: %w[show] }])))
      out = StringIO.new
      [described_class.new(["check", "--app", root], out:).run, out.string]
    end
  end

  it "fails when Sorbet exits unsuccessfully without an error it can read, and passes when Sorbet succeeds" do
    status, output = run_check(2)
    expect(status).to eq(1)
    expect(output).to include("Sorbet failed")

    status, output = run_check(0)
    expect(status).to eq(0), output
    expect(output).to include("0 template errors")
  end
end
