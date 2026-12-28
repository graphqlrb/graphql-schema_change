# frozen_string_literal: true

require_relative "../test_helper"
require "graphql/schema_change/rake_task"
require "stringio"
require "tmpdir"
require "open3"

class TestSchemaChangeCLI < Minitest::Test
  SCHEMAS = %w[--old old.graphql --new new.graphql].freeze

  def test_lists_and_explains_changes
    status, output, errors = invoke("changes")
    assert_equal 0, status
    assert_includes output, "FIELD_TYPE_CHANGED"
    assert_empty errors

    assert_includes output, "FIELD_REMOVED\tbreaking\nFIELD_TYPE_CHANGED\tbreaking (conditional)\n"

    assert_equal %w[
      ARGUMENT_REMOVED DEPRECATION_ADDED DEPRECATION_REASON_CHANGED DEPRECATION_REMOVED DESCRIPTION_CHANGED DIRECTIVE_ADDED
      DIRECTIVE_LOCATION_ADDED DIRECTIVE_REPEATABLE_ADDED FIELD_ADDED FIELD_REMOVED IMPLEMENTED_INTERFACE_ADDED
      IMPLEMENTED_INTERFACE_REMOVED INPUT_FIELD_REMOVED INPUT_OBJECT_ONE_OF_ADDED INPUT_OBJECT_ONE_OF_REMOVED ROOT_OPERATION_TYPE_ADDED ROOT_OPERATION_TYPE_CHANGED
      ROOT_OPERATION_TYPE_REMOVED TYPE_ADDED TYPE_KIND_CHANGED TYPE_REMOVED UNION_MEMBER_ADDED UNION_MEMBER_REMOVED
    ], output.lines.reject { |line| line.include?("conditional") }.map { |line| line.split.first }.sort

    status, output, = invoke("explain", "FIELD_TYPE_CHANGED")
    assert_equal 0, status
    assert_includes output, "The return type changed, which can affect selections and the shape of values."
    assert_includes output, "The schema and policy can change the classification."

    assert_equal [0, "FIELD_ADDED\nDefault classification: safe\nAdding a field preserves existing selections.\n", ""],
      invoke("explain", "FIELD_ADDED")
    [[], ["FIELD_ADDED", "FIELD_REMOVED"], ["FIELD"]].each do |ids|
      status, output, errors = invoke("explain", *ids)
      assert_equal [2, ""], [status, output], ids
      assert_includes errors, "Provide a known change ID.", ids
    end
  end

  def test_shows_the_help_and_the_versions
    ["--help", "-h"].each do |option|
      status, output, = invoke(option)
      assert_equal 0, status
      assert_match(/\AUsage: graphql-schema-change \[check\|init\|changes\|explain\|version\] \[options\]\n.*--old SOURCE.*Show versions\n\z/m, output)
    end
    ["version", "--version"].each do |argument|
      status, output, = invoke(argument)
      assert_equal 0, status
      assert_equal [GraphQL::SchemaChange::VERSION, GraphQL::LintCore::VERSION, GraphQL::VERSION, RUBY_VERSION],
        output.lines(chomp: true).map { |line| line.split.last }
    end
  end

  def test_explain_validates_an_explicit_config_path
    Dir.mktmpdir("graphql-change-config") do |directory|
      path = File.join(directory, "missing.yml")
      status, output, errors = invoke("explain", "FIELD_TYPE_CHANGED", "--config", path)

      assert_equal 2, status
      assert_empty output
      assert_includes errors, path
    end
  end

  def test_checks_a_previous_git_revision_and_writes_multiple_formats
    Dir.mktmpdir("graphql-change-cli") do |directory|
      Dir.chdir(directory) do
        git("init", "-q")
        File.write("schema.graphql", "type Query { old: Int current: Int }\n")
        git("add", "schema.graphql")
        git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "Initial schema")
        File.write("schema.graphql", "type Query { current: Int }\n")

        status, output, errors = invoke("check", "--old", "git:HEAD:schema.graphql", "--new", "schema.graphql",
          "--format", "json", "--format", "markdown:reports/change.md", "--format", "github:reports/change.github")
        assert_empty errors
        assert_equal 1, status
        change = JSON.parse(output).fetch("changes").fetch(0)
        assert_equal "Query.old", change.fetch("coordinate")
        assert_equal "schema.graphql@HEAD", change.fetch("old_location").fetch("path")
        assert_includes File.read("reports/change.md"), "Query.old"
        assert_match(/::error file=schema\.graphql.*Original location: schema\.graphql@HEAD/, File.read("reports/change.github"))
      end
    end
  end

  def test_writes_and_respects_a_local_configuration
    Dir.mktmpdir("graphql-change-init") do |directory|
      Dir.chdir(directory) do
        assert_equal [0, ".graphql-schema-change.yml\n", ""], invoke("init")
        assert_equal({"version" => 1, "old" => "git:HEAD:schema.graphql", "new" => "schema.graphql"},
          YAML.safe_load(File.read(".graphql-schema-change.yml")))
        status, _, errors = invoke("init")
        assert_equal 2, status
        assert_match(/already exists/, errors)

        File.write(".graphql-schema-change.yml", "version: 1\nrules: {}\n")
        status, output, = invoke("check", "--format", "json")
        assert_equal 2, status
        assert_match(/rules/, JSON.parse(output).fetch("diagnostics").fetch(0).fetch("message"))
      end
    end
  end

  def test_github_output_escapes_multiline_stderr
    ["github", "github:annotations.txt"].each do |format|
      status, _, errors = invoke("check", "--format", format, "unexpected argument\nsecond line")
      assert_equal 2, status
      assert_equal 1, errors.lines.length
      assert_includes errors, "second line"
    end
    with_schemas("type Query {") do
      File.write("config.yml", "version: 1\nold: old.graphql\nnew: new.graphql\nformat: 'github:annotations.txt'\n")
      assert_match(/\AGraphQL lint: /, invoke("--config", "config.yml").last)
    end
  end

  def test_options_reach_the_check
    with_schemas do
      File.write("used.gql", "query Used { old }")
      File.write("other.gql", "query Other { old }")
      File.write("extension.rb", "puts 'The extension runs.'")
      printed, = capture_io do
        status, output, = invoke(*SCHEMAS, "--documents", "used.gql", "--documents", "other.gql", "--require", "./extension.rb",
          "--no-color", "--format", "json")
        assert_equal 1, status
        assert_equal 2, JSON.parse(output).fetch("documents").fetch("count")
      end
      assert_equal "The extension runs.\n", printed
    end
  end

  def test_quiet_shows_only_what_fails
    with_schemas do
      assert_equal %w[change/FIELD_ADDED change/FIELD_REMOVED], reported(invoke(*SCHEMAS))
      %w[-q --quiet].each { |option| assert_equal %w[change/FIELD_REMOVED], reported(invoke(*SCHEMAS, option)) }
    end
  end

  def test_the_default_format_depends_on_the_terminal
    with_schemas do
      terminal = StringIO.new.tap { |io| def io.tty? = true }
      GraphQL::SchemaChange::CLI.run(SCHEMAS, stdout: terminal)
      assert_includes terminal.string, "Result: fail"

      written = []
      pipe = Object.new.tap { |io| io.define_singleton_method(:write) { |text| written << text } }
      assert_equal 1, GraphQL::SchemaChange::CLI.run(SCHEMAS, stdout: pipe)
      assert_match(/\Anew\.graphql:1:\d+: info \[change\/FIELD_ADDED\]/, written.join)
    end
  end

  def test_an_unknown_format_is_reported_in_the_default_format
    status, output, errors = invoke("--format", "yaml")
    assert_equal 2, status
    assert_match(/\Aerror \[core\/config-error\] .*format must be one of/, output)
    assert_match(/format must be one of/, errors)
  end

  def test_a_report_path_can_contain_a_colon
    with_schemas do |directory|
      path = File.join(directory, Gem.win_platform? ? "report.json" : "report:1.json")
      assert_equal [1, "", ""], invoke(*SCHEMAS, "--format", "json:#{path}")
      assert_equal 1, JSON.parse(File.read(path)).fetch("format_version")
    end
  end

  def test_the_github_format_adds_a_step_summary
    with_schemas do
      with_environment("GITHUB_STEP_SUMMARY" => "summary.md") do
        invoke(*SCHEMAS, "--format", "json")
        refute_path_exists "summary.md"
        invoke(*SCHEMAS, "--format", "github")
      end
      assert_match(/\A## GraphQL schema changes .*Query\.old/m, File.read("summary.md"))
    end
  end

  def test_debug_shows_the_duration_and_the_backtrace_of_an_internal_error
    with_schemas do
      File.write("debug.yml", "version: 1\nold: old.graphql\nnew: new.graphql\ndebug: true\n")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      [[*SCHEMAS, "--debug"], ["--config", "debug.yml"]].each do |arguments|
        status, _, errors = invoke(*arguments)
        assert_equal 1, status
        seconds = errors[/\Agraphql-schema-change completed in (\d+\.\d{3}) seconds\.\n\z/, 1]
        assert_operator Float(seconds), :<=, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started + 0.001
      end

      File.write("old.graphql", "type Query { undecidable: Int current: Int }")
      File.write("broken.rb", <<~RUBY)
        GraphQL::SchemaChange.policy_hook { |change, _| raise "cannot decide" if change.coordinate == "Query.undecidable" }
      RUBY
      status, output, errors = invoke(*SCHEMAS, "-r", "./broken.rb", "--debug")
      assert_equal 3, status
      assert_match(/\Aerror \[core\/internal-error\] Internal error: cannot decide\. Please report .*Ruby #{RUBY_VERSION}\.$/, output)
      assert_match(/broken\.rb:1/, errors)
      refute_match(/broken\.rb:1/, invoke(*SCHEMAS).last)
    end
  end

  def test_the_rake_task_checks_with_the_configuration
    with_schemas do
      File.write(".graphql-schema-change.yml", "version: 1\nold: old.graphql\nnew: new.graphql\n")
      File.write("other.yml", "version: 1\nold: new.graphql\nnew: new.graphql\n")
      application = Rake.application
      record = Rake::TaskManager.record_task_metadata
      Rake.application = Rake::Application.new
      Rake::TaskManager.record_task_metadata = true
      GraphQL::SchemaChange::RakeTask.new
      GraphQL::SchemaChange::RakeTask.new("other") { |task| task.config = "other.yml" }
      assert_equal "Check GraphQL schema compatibility", Rake::Task["graphql:schema_change"].comment

      output, errors = capture_io do
        error = assert_raises(SystemExit) { Rake::Task["graphql:schema_change"].invoke }
        assert_equal 1, error.status
      end
      assert_includes output, "Query.old"
      assert_equal "GraphQL schema change check exited with status 1.\n", errors
      assert_silent { Rake::Task["other"].invoke }
    ensure
      Rake.application = application
      Rake::TaskManager.record_task_metadata = record
    end
  end

  def test_an_error_while_writing_the_report_is_an_internal_error
    with_schemas do
      broken = Object.new.tap { |io| def io.write(*) = raise("cannot write") }
      run = lambda do |*options|
        errors = StringIO.new
        [GraphQL::SchemaChange::CLI.run([*SCHEMAS, *options], stdout: broken, stderr: errors), errors.string]
      end
      message = "Internal error in graphql-schema-change: cannot write. Please report this issue.\n"
      assert_equal [3, message], run.call
      status, errors = run.call("--debug")
      assert_equal 3, status
      assert_match(/\A#{Regexp.escape(message)}.*test_schema_change_cli\.rb/m, errors)
    end
  end

  def test_skipped_schema_checks_are_logged
    with_schemas do
      File.write("config.yml", "version: 1\nold: old.graphql\nnew: { sources: [new.graphql], skip_checks: [TS-05] }\n")
      status, _, errors = invoke("--config", "config.yml", "--format", "json")
      assert_equal [1, "Schema check TS-05 was skipped.\n"], [status, errors]
    end
  end

  def test_reads_a_schema_from_standard_input
    with_schemas do
      output = StringIO.new
      status = GraphQL::SchemaChange::CLI.run(["--old", "-", "--new", "new.graphql"], stdout: output, stdin: StringIO.new(File.read("old.graphql")))
      assert_equal 1, status
      assert_includes output.string, "Query.old"
    end
  end

  def test_saves_the_sdl_of_a_generated_schema
    with_schemas do
      File.write("new.json", GraphQL::Schema.from_definition(File.read("new.graphql")).to_json)
      File.write("string.yml", "version: 1\nold: old.graphql\nnew: new.json\n")
      File.write("mapping.yml", "version: 1\nold: old.graphql\nnew: { sources: new.json, skip_checks: [TS-05] }\n")
      [["--old", "old.graphql", "--new", "new.json"], ["--config", "string.yml"], ["--config", "mapping.yml"]].each_with_index do |arguments, index|
        status, output, errors = invoke(*arguments, "--emit-generated-sdl", "generated#{index}.graphql", "--format", "json")
        assert_equal 1, status, errors
        assert_equal ["generated#{index}.graphql"], JSON.parse(output).dig("new", "sources")
        assert_includes File.read("generated#{index}.graphql"), "current: Int"
        assert_equal index == 2, errors.include?("TS-05")
      end
    end
  end

  def test_github_runner_environment_escapes_multiline_stderr
    with_environment("GITHUB_ACTIONS" => "true") do
      status, _, errors = invoke("check", "unexpected argument\nsecond line")
      assert_equal 2, status
      assert_equal 1, errors.lines.length
    end
  end

  private

  def with_schemas(new = "type Query { current: Int added: Int }")
    Dir.mktmpdir("graphql-change-cli") do |directory|
      Dir.chdir(directory) do
        File.write("old.graphql", "type Query { old: Int current: Int }")
        File.write("new.graphql", new)
        with_environment("GITHUB_ACTIONS" => nil) { yield directory }
      end
    end
  end

  def with_environment(values)
    original = values.to_h { |name, _| [name, ENV[name]] }
    ENV.update(values)
    yield
  ensure
    ENV.update(original)
  end

  def reported((_, output, _))
    output.scan(/\[(change\/\w+)\]/).flatten
  end

  def invoke(*arguments)
    output = StringIO.new
    errors = StringIO.new
    status = GraphQL::SchemaChange::CLI.run(arguments, stdout: output, stderr: errors)
    [status, output.string, errors.string]
  end

  def git(*arguments)
    output, status = Open3.capture2e("git", *arguments)
    assert status.success?, output
  end
end
