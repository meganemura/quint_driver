require_relative "test_helper"
require "tmpdir"

class QuintTest < Minitest::Test
  MISSING = File.expand_path("missing.qnt", __dir__)
  RECORDED = File.expand_path("recorded.qnt", __dir__)
  OPERATORS = File.expand_path("operators.qnt", __dir__)
  KINDS = File.expand_path("kinds.qnt", __dir__)
  UNLIMITED = File.expand_path("unlimited.qnt", __dir__)

  def test_simulating_runs_the_module_it_names
    states = []
    QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 3, max_steps: 2, seed: "1") do |path|
      states << QuintDriver::Trace.steps(path).map(&:expected)
    end

    assert_equal [ [ { "n" => 2 }, { "n" => 1 }, { "n" => 0 } ] ] * 3, states
  end

  def test_a_spec_reads_its_module_from_a_file_named_after_none_of_them
    Dir.mktmpdir do |dir|
      several = File.join(dir, "several.qnt")
      File.write(several, File.read(OPERATORS))

      assert_equal %w[tick], QuintDriver::Spec.new(several, main: "countdown").rules("step").map(&:action)
    end
  end

  def test_the_rust_evaluator_writes_the_states_quint_run_writes
    through_quint_run = with_env("QUINT_EVALUATOR" => "") { simulated_states }
    evaluator = QuintDriver::Quint.evaluator
    skip "quint has not downloaded its Rust evaluator #{QuintDriver::Quint::EVALUATOR_VERSION}" unless evaluator

    Dir.mktmpdir do |dir|
      # The evaluator through a wrapper that counts its calls, so the states
      # are known to come from it and not from `quint run`.
      counting = File.join(dir, "counting-evaluator")
      File.write(counting, "#!/bin/sh\necho \"$1\" >> #{dir}/ran\nexec #{evaluator} \"$@\"\n")
      File.chmod(0o755, counting)

      assert_equal through_quint_run, with_env("QUINT_EVALUATOR" => counting) { simulated_states }
      assert_equal "simulate-from-stdin\n" * 4, File.read(File.join(dir, "ran"))
    end
  end

  def test_an_evaluator_that_answers_in_another_format_raises
    Dir.mktmpdir do |dir|
      other = File.join(dir, "other-evaluator")
      [ '{"traces": []}', "[]", "no JSON at all", '{"bestTraces": {}}', '{"bestTraces": [{"states": []}]}' ].each do |answer|
        File.write(other, "#!/bin/sh\ncat > /dev/null\necho '#{answer}'\n")
        File.chmod(0o755, other)

        error = with_env("QUINT_EVALUATOR" => other) do
          assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 1, max_steps: 1, seed: "1") { flunk } }
        end
        assert_equal "quint: the Rust evaluator #{other} answered in a format quint_driver does not read; it reads the v0.7.0 evaluator " \
                     "quint 0.33.0 runs. Set QUINT_EVALUATOR to that evaluator, or to an empty string to simulate through `quint run`", error.message, answer
      end
    end
  end

  # The evaluator can print other lines around its answer; the answer is
  # its last line that is a JSON object.
  def test_the_answer_of_an_evaluator_is_its_last_json_line
    evaluator = QuintDriver::Quint.evaluator
    skip "quint has not downloaded its Rust evaluator #{QuintDriver::Quint::EVALUATOR_VERSION}" unless evaluator
    expected = []
    QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 2, max_steps: 2, seed: "1") { expected << QuintDriver::Trace.steps(_1).map(&:to_a) }
    Dir.mktmpdir do |dir|
      chatty = File.join(dir, "chatty-evaluator")
      File.write(chatty, "#!/bin/sh\necho '{\"progress\": 0}'\n#{evaluator} \"$@\"\nprintf '\\ndone\\n'\n")
      File.chmod(0o755, chatty)
      written = []
      with_env("QUINT_EVALUATOR" => chatty) do
        QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 2, max_steps: 2, seed: "1") { written << QuintDriver::Trace.steps(_1).map(&:to_a) }
      end

      assert_equal expected, written
    end
  end

  def test_an_evaluator_that_fails_or_reports_an_error_raises_with_its_reason
    Dir.mktmpdir do |dir|
      evaluator = File.join(dir, "evaluator")
      errors = '[{"code": "QNT503", "message": "division by zero"}, {"code": "QNT504", "message": "out of range"}]'
      { "echo 'evaluator crashed' >&2; exit 1" => /\Aquint: the Rust evaluator #{evaluator} failed:\nevaluator crashed/,
        %(echo '{"status": "error", "errors": #{errors}, "bestTraces": []}') =>
          /\Aquint run failed:\nError \[QNT503\]: division by zero\nError \[QNT504\]: out of range\z/ }
        .each do |script, reason|
          File.write(evaluator, "#!/bin/sh\ncat > /dev/null\n#{script}\n")
          File.chmod(0o755, evaluator)

          error = with_env("QUINT_EVALUATOR" => evaluator) do
            assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 1, max_steps: 1, seed: "1") { flunk } }
          end
          assert_match(reason, error.message)
        end
    end
  end

  def test_a_seed_that_is_not_an_integer_raises
    error = assert_raises(QuintDriver::QuintFailed) do
      QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 1, max_steps: 1, seed: "one") { flunk }
    end
    assert_equal 'quint: the seed "one" is not an integer', error.message
  end

  def test_a_simulation_that_reaches_a_definition_ends_each_trace_at_the_first_state_where_it_holds
    [ {}, { "QUINT_EVALUATOR" => "" } ].each do |env|
      lent = []
      simulate = ->(&block) { QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 5, max_steps: 10, seed: "1", reach: "two_on_loan", &block) }
      error = with_env(env) do
        simulate.() do |path|
          lent << QuintDriver::Trace.steps(path).map { |step| step.expected["holder"].values.count { _1 != "" } }
          QuintDriver::Trace.replay(path, LoansDriver.new)
        end
        assert_raises(QuintDriver::Mismatch) { simulate.() { raise QuintDriver::Mismatch, "quint: checked" } }
      end

      refute_empty lent, env.inspect
      lent.each { |counts| assert_equal counts.size - 1, counts.index(2), "each trace ends where two books are first lent: #{counts}" }
      assert_match(/, reach: "two_on_loan"\)\z/, error.written_by)
    end
  end

  def test_a_simulation_where_no_trace_reaches_the_definition_raises
    [ {}, { "QUINT_EVALUATOR" => "" } ].each do |env|
      error = with_env(env) do
        assert_raises(QuintDriver::QuintFailed) do
          QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 3, max_steps: 1, seed: "1", reach: "two_on_loan") { flunk }
        end
      end
      assert_equal "quint: no trace of 3 reached two_on_loan within 1 steps; raise max_steps or traces", error.message, env.inspect
    end
  end

  # unlimited.qnt models BrokenLoans as written, so the system agrees with
  # each trace, and the expectation breaks where the trace ends.
  def test_a_simulation_that_violates_an_expectation_yields_each_trace_that_breaks_it_ending_where_it_first_breaks
    unlimited = QuintDriver::Spec.new(UNLIMITED, main: "unlimited")
    yielded = [ {}, { "QUINT_EVALUATOR" => "" } ].to_h do |env|
      lengths, broken_at = [], []
      simulation = with_env(env) do
        QuintDriver::Quint.simulate(UNLIMITED, traces: 30, max_steps: 10, seed: "1", violate: "one_book_each") do |path|
          lengths << QuintDriver::Trace.steps(path).size
          QuintDriver::Trace.replay(path, LoansDriver.new(BrokenLoans), spec: unlimited, invariants: %w[one_book_each])
          flunk "the replay of a trace that breaks one_book_each raises Violated"
        rescue QuintDriver::Violated => error
          broken_at << error.message[/\Aquint: .* does not hold after step (\d+) /, 1].to_i
          assert_match(/, violate: "one_book_each"\)\z/, error.written_by)
        end
      end

      assert_operator lengths.size, :>, 1, env.inspect
      assert_equal({ traces: 30, violated: lengths.size }, simulation.to_h.slice(:traces, :violated), env.inspect)
      assert_equal lengths.map { _1 - 1 }, broken_at, "each trace ends at the first state that breaks the expectation"
      [ env, lengths ]
    end
    assert_equal yielded.fetch({}), yielded.fetch({ "QUINT_EVALUATOR" => "" }), "the evaluator yields the traces quint run yields"
  end

  def test_a_simulation_where_every_trace_keeps_the_expectation_yields_none_and_says_how_many_quint_ran
    [ {}, { "QUINT_EVALUATOR" => "" } ].each do |env|
      simulation = with_env(env) do
        QuintDriver::Quint.simulate(UNLIMITED, traces: 30, max_steps: 10, seed: "1", violate: "lent_to_members") { flunk "no trace breaks lent_to_members" }
      end

      assert_equal({ traces: 30, violated: 0 }, simulation.to_h.slice(:traces, :violated), env.inspect)
    end
  end

  def test_a_simulation_without_violate_says_how_many_traces_quint_ran
    yielded = 0
    plain = QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 3, max_steps: 2, seed: "1") { yielded += 1 }
    reach = QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 5, max_steps: 10, seed: "1", reach: "two_on_loan") { }

    assert_equal [ { traces: 3, violated: nil }, 3 ], [ plain.to_h.slice(:traces, :violated), yielded ]
    assert_equal({ traces: 5, violated: nil }, reach.to_h.slice(:traces, :violated))
  end

  def test_an_imported_step_and_predicate_fall_back_to_quint_run
    # The unflattened module has no local action to send to the evaluator.
    # Only quint run can resolve the imported names here.
    actions = []
    with_env("QUINT_EVALUATOR" => "/nonexistent/quint_evaluator") do
      QuintDriver::Quint.simulate(KINDS, main: "uses_base", step: "base_step", reach: "started",
                                  traces: 1, max_steps: 2, seed: "1") do |path|
        actions = QuintDriver::Trace.steps(path).map(&:action)
      end
    end
    assert_equal %w[init base_step], actions
  end

  # A run too short to try every action says which ones it never took.
  def test_a_simulation_counts_the_steps_of_each_action_and_names_the_actions_no_trace_took
    taken = Hash.new(0)
    short = QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 3, max_steps: 1, seed: "1") do |path|
      QuintDriver::Trace.steps(path).drop(1).each { taken[_1.action] += 1 }
    end
    long = QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 30, max_steps: 10, seed: "1") { }
    actions = LoansDriver.spec.rules("step").map(&:action).uniq.sort

    assert_equal taken.sort.to_h, short.actions
    assert_equal actions - taken.keys, short.never
    refute_empty short.never, "one step of three traces cannot take all four actions"
    assert_equal actions, long.actions.keys
    assert_empty long.never
  end

  def test_a_simulation_that_reaches_and_violates_at_once_raises_before_quint_runs
    ran = quint_subcommands do
      error = assert_raises(ArgumentError) do
        QuintDriver::Quint.simulate(UNLIMITED, traces: 5, max_steps: 5, seed: "1", reach: "one_on_the_shelf", violate: "one_book_each") { flunk }
      end
      assert_equal "quint: simulate takes reach or violate, not both; each ends a trace where quint's one invariant breaks, " \
                   "so a trace it yielded could have met either", error.message
      assert error.backtrace.first.start_with?("#{__FILE__}:"), error.backtrace.first
    end
    assert_empty ran
  end

  def test_a_simulation_toward_a_definition_runs_on_the_evaluator
    skip "quint has not downloaded its Rust evaluator #{QuintDriver::Quint::EVALUATOR_VERSION}" unless QuintDriver::Quint.evaluator
    Dir.mktmpdir do |dir|
      counting = File.join(dir, "counting-quint")
      File.write(counting, "#!/bin/sh\necho \"$1\" >> #{dir}/ran\nexec #{QuintDriver::Quint.command} \"$@\"\n")
      File.chmod(0o755, counting)
      reached = 0
      with_env("QUINT" => counting) do
        QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 5, max_steps: 10, seed: "1", reach: "two_on_loan") { reached += 1 }
      end

      assert_operator reached, :>, 0
      refute_includes File.exist?(File.join(dir, "ran")) ? File.readlines(File.join(dir, "ran")) : [], "run\n"
    end
  end

  # On quint 0.33.0's typescript backend, two_on_loan with these arguments
  # gave 17 traces marked as violations, and 13 of them never had two books
  # on loan.
  def test_a_simulation_toward_a_definition_on_the_typescript_backend_raises_before_quint_runs
    { reach: "two_on_loan", violate: "one_book_each" }.each do |argument, name|
      ran = quint_subcommands do
        error = assert_raises(ArgumentError) do
          QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 20, max_steps: 3, seed: "1", backend: "typescript", argument => name) { flunk }
        end
        assert_equal "quint: #{argument} needs backend: \"rust\"; quint 0.33.0's typescript backend runs a trace on past the state " \
                     "where the invariant breaks, and marks every trace after the first violation as a violation too", error.message
        assert error.backtrace.first.start_with?("#{__FILE__}:"), error.backtrace.first
      end
      assert_empty ran, argument
    end
  end

  def test_a_named_run_writes_the_states_it_ran
    books = []
    QuintDriver::Quint.test(RECORDED, "lendTest", seed: "1") do |path|
      books << JSON.parse(File.read(path))["states"].map { QuintDriver::Trace.decode(_1)["s"]["books"] }
    end

    assert_equal [ [ { "b1" => "", "b2" => "" }, { "b1" => "m1", "b2" => "" }, { "b1" => "m1", "b2" => "m2" }, { "b1" => "", "b2" => "m2" } ] ], books
  end

  def test_a_named_run_that_fails_in_quint_raises_with_quints_report
    error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.test(RECORDED, "unlentTest", seed: "1") { flunk } }

    assert_match(/\Aquint test failed:\n.*1\) unlentTest failed after 1 test/m, error.message)
  end

  def test_a_named_run_in_a_module_not_named_after_its_file_runs_with_main
    Dir.mktmpdir do |dir|
      shelf = File.join(dir, "shelf.qnt")
      File.write(shelf, "module shelf {\n  pure val BOOKS = Set(\"b1\")\n}\n" + File.read(RECORDED))
      written = []
      QuintDriver::Quint.test(shelf, "lendTest", seed: "1", main: "recorded") { written << JSON.parse(File.read(_1))["states"].size }

      assert_equal [ 4 ], written
    end
  end

  def test_a_run_the_module_does_not_have_lists_the_runs_it_has
    error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.test(RECORDED, "lend", seed: "1") { flunk } }

    assert_equal "quint: no run is named lend in recorded; it has lendTest, unlentTest", error.message
  end

  def test_the_typescript_backend_runs_quint_not_the_evaluator
    states = with_env("QUINT_EVALUATOR" => "/nonexistent/quint_evaluator") do
      list = []
      QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 1, max_steps: 2, seed: "1", backend: "typescript") do |path|
        list << QuintDriver::Trace.steps(path).map(&:expected)
      end
      list
    end
    assert_equal [ [ { "n" => 2 }, { "n" => 1 }, { "n" => 0 } ] ], states
  end

  # The two evaluators report a step, a reach, or a violate of the wrong
  # kind each in its own words, so simulate checks the kind before either
  # runs.
  def test_a_step_that_is_no_action_without_parameters_or_a_reach_or_violate_that_is_no_predicate_raises_before_quint_runs
    actions = "such as step"
    predicates = "such as nothing_on_loan, one_book_each, two_on_loan"
    { { step: "one_book_each" } => "step names one_book_each, a predicate of loans; step takes an action without parameters, #{actions}",
      { step: "holder" } => "step names holder, a variable of loans; step takes an action without parameters, #{actions}",
      { step: "borrow" } => "step names borrow, an action with parameters of loans; step takes an action without parameters, #{actions}",
      { reach: "borrow" } => "reach names borrow, an action with parameters of loans; reach takes a predicate, a boolean val or def without parameters, #{predicates}",
      { reach: "step" } => "reach names step, an action of loans; reach takes a predicate, a boolean val or def without parameters, #{predicates}",
      { reach: "holder" } => "reach names holder, a variable of loans; reach takes a predicate, a boolean val or def without parameters, #{predicates}",
      { reach: "onLoan" } => "reach names onLoan, a def with parameters of loans; reach takes a predicate, a boolean val or def without parameters, #{predicates}",
      { reach: "BOOKS" } => "reach names BOOKS, a set value of loans; reach takes a predicate, a boolean val or def without parameters, #{predicates}",
      { reach: "Done" } => "reach names Done, a case of a sum type of loans; reach takes a predicate, a boolean val or def without parameters, #{predicates}",
      { violate: "borrow" } => "violate names borrow, an action with parameters of loans; violate takes a predicate, a boolean val or def without parameters, #{predicates}",
      { violate: "BOOKS" } => "violate names BOOKS, a set value of loans; violate takes a predicate, a boolean val or def without parameters, #{predicates}" }.each do |names, message|
      [ {}, { "QUINT_EVALUATOR" => "" } ].each do |env|
        ran = quint_subcommands do
          error = with_env(env) { assert_raises(ArgumentError) { QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 3, max_steps: 3, seed: "1", **names) { flunk } } }
          assert_equal "quint: #{message}", error.message, [ names, env ].inspect
        end
        refute_includes ran, "run", names.inspect
      end
    end
  end

  def test_a_step_or_a_reach_of_each_kind_of_declaration_raises_with_that_kind
    actions = "step takes an action without parameters, such as step"
    predicates = "reach takes a predicate, a boolean val or def without parameters, such as at_limit, done"
    { { step: "Status" } => "step names Status, a type of kinds; #{actions}",
      { step: "LIMIT" } => "step names LIMIT, a constant of kinds; #{actions}",
      { step: "Lent" } => "step names Lent, a case of a sum type of kinds; #{actions}",
      { step: "add" } => "step names add, an action with parameters of kinds; #{actions}",
      { step: "walk" } => "step names walk, a run of kinds; #{actions}",
      { reach: "always_small" } => "reach names always_small, a temporal formula of kinds; #{predicates}",
      { reach: "double" } => "reach names double, a def with parameters of kinds; #{predicates}",
      { reach: "MAX" } => "reach names MAX, an int value of kinds; #{predicates}",
      { reach: "BOOKS" } => "reach names BOOKS, a set value of kinds; #{predicates}" }.each do |names, message|
      error = assert_raises(ArgumentError) { QuintDriver::Quint.simulate(KINDS, main: "kinds", traces: 1, max_steps: 1, seed: "1", **names) { flunk } }
      assert_equal "quint: #{message}", error.message, names.inspect
    end
  end

  def test_a_step_a_reach_or_a_violate_that_names_nothing_raises_with_the_names_that_fit
    { { step: "borow" } => "step names borow, which loans neither declares nor imports; step takes an action without parameters, such as step",
      { reach: "two_lent" } => "reach names two_lent, which loans neither declares nor imports; " \
                               "reach takes a predicate, a boolean val or def without parameters, such as nothing_on_loan, one_book_each, two_on_loan",
      { violate: "one_book_eahc" } => "violate names one_book_eahc, which loans neither declares nor imports; " \
                                      "violate takes a predicate, a boolean val or def without parameters, such as nothing_on_loan, one_book_each, two_on_loan" }.each do |names, message|
      [ {}, { "QUINT_EVALUATOR" => "" } ].each do |env|
        error = with_env(env) { assert_raises(ArgumentError) { QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 1, max_steps: 1, seed: "1", **names) { flunk } } }
        assert_equal "quint: #{message}", error.message, [ names, env ].inspect
      end
    end
  end

  def test_a_module_without_an_action_named_init_raises_with_the_name_it_needs
    message = "quint: begins neither declares nor imports an action named init; quint_driver starts every trace " \
              "and every model at init, so declare `action init = ...` with what starts begins"
    [ {}, { "QUINT_EVALUATOR" => "" } ].each do |env|
      error = with_env(env) { assert_raises(ArgumentError) { QuintDriver::Quint.simulate(KINDS, main: "begins", traces: 1, max_steps: 1, seed: "1") { flunk } } }
      assert_equal message, error.message, env.inspect
    end
    error = assert_raises(ArgumentError) { QuintDriver::Spec.new(KINDS, main: "begins").model }
    assert_equal message, error.message
  end

  def test_an_argument_error_names_the_callers_line_first
    begins = QuintDriver::Spec.new(KINDS, main: "begins")
    loans = QuintDriver::Spec.new(LoansDriver::SPEC, main: "loans")
    { "a step of another kind" => -> { QuintDriver::Quint.simulate(KINDS, main: "kinds", traces: 1, max_steps: 1, seed: "1", step: "add") { flunk } },
      "a step quint did not find" => -> { QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 1, max_steps: 1, seed: "1", step: "borow") { flunk } },
      "no init on simulate" => -> { QuintDriver::Quint.simulate(KINDS, main: "begins", traces: 1, max_steps: 1, seed: "1") { flunk } },
      "no init on the model" => -> { begins.model },
      "no such step on the model" => -> { loans.model("steps") },
      "no such observed name" => -> { loans.observable!(%w[borrow]) } }.each do |what, call|
      error = assert_raises(ArgumentError, what, &call)
      assert error.backtrace.first.start_with?("#{__FILE__}:"), "#{what}: #{error.backtrace.first}"
    end
  end

  def test_a_quint_failure_names_the_callers_line_first
    { "a missing spec" => -> { QuintDriver::Quint.compile(MISSING) },
      "no such module" => -> { QuintDriver::Spec.new(OPERATORS, main: "nope") },
      "a failed run" => -> { with_env("QUINT_EVALUATOR" => "") { QuintDriver::Quint.simulate(MISSING, traces: 1, max_steps: 1, seed: "1") { flunk } } },
      "a seed that is no integer" => -> { QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 1, max_steps: 1, seed: "one") { flunk } },
      "a failed test" => -> { QuintDriver::Quint.test(RECORDED, "unlentTest", seed: "1") { flunk } },
      "no such run" => -> { QuintDriver::Quint.test(RECORDED, "lend", seed: "1") { flunk } },
      "quint not found" => -> { with_env("QUINT" => "/nonexistent/quint") { QuintDriver::Quint.compile(OPERATORS) } } }.each do |what, call|
      error = assert_raises(QuintDriver::QuintFailed, what, &call)
      assert error.backtrace.first.start_with?("#{__FILE__}:"), "#{what}: #{error.backtrace.first}"
    end
  end

  def test_a_name_the_spec_lacks_raises_with_the_names_it_has_in_order
    spec = QuintDriver::Spec.new(KINDS, main: "uses_base")

    error = assert_raises(ArgumentError) { spec.model("steps") }
    assert_equal "quint: no action is named steps; the module has base_step, init, moves", error.message
    error = assert_raises(ArgumentError) { spec.observable!(%w[moves]) }
    assert_equal "quint: observe names moves, which is no definition without parameters of uses_base; it has doubled, started", error.message
  end

  # uses_base declares no action of its own, not even one named step.
  def test_a_step_the_module_imports_runs
    actions = []
    QuintDriver::Quint.simulate(KINDS, main: "uses_base", traces: 1, max_steps: 2, seed: "1", step: "base_step") do |path|
      actions = QuintDriver::Trace.steps(path).map(&:action)
    end
    assert_equal %w[init base_step base_step], actions
  end

  # Nothing uses_base declares reaches what it imports, and quint keeps an
  # imported definition only where one of the module reaches it.
  def test_a_module_without_a_step_keeps_every_definition_it_imports_on_the_model
    model = QuintDriver::Spec.new(KINDS, main: "uses_base").model("moves")
    model.step("init", {})
    assert_equal({ "started" => false }, model.observe(%w[started]))
    model.step("base_step", {})
    assert_equal({ "shared" => 1 }, model.state)
    assert_equal({ "started" => true, "doubled" => 2 }, model.observe(%w[started doubled]))

    names = ->(main) { QuintDriver::Spec.new(KINDS, main:).declarations.map { _1["name"] }.sort }
    every = %w[base_step doubled init moves shared started stays_small twice twice_then]
    assert_equal every, names.("uses_base")
    assert_equal every.map { "B::#{_1}" }, names.("names_base")
    assert_equal every, names.("via_export"), "a module that imports what another exports"
    assert_equal %w[base_step init shared], names.("one_name"), "a module that imports names one by one"
    assert_equal every, names.("via_alias_export"), "a module that imports what another exports of an alias"
    assert_equal every, names.("instances"), "an instance nothing reaches adds no name"
  end

  def test_an_instance_nothing_reaches_adds_no_variable_to_the_model
    trace_vars = nil
    QuintDriver::Quint.simulate(KINDS, main: "instances", traces: 1, max_steps: 1, seed: "1", step: "moves") do |path|
      trace_vars = QuintDriver::Trace.steps(path).first.expected.keys
    end
    model = QuintDriver::Spec.new(KINDS, main: "instances").model("moves")
    model.step("init", {})

    assert_equal %w[shared], trace_vars
    assert_equal trace_vars, model.state.keys
  end

  # quint 0.33.0 flattens every module of the file, and one it cannot
  # flatten fails the others; it then prints the module text, not JSON.
  def test_a_flat_compile_quint_cannot_flatten_raises_with_quints_reason
    Dir.mktmpdir do |dir|
      path = File.join(dir, "aliased.qnt")
      File.write(path, "module base {\n  var shared: int\n  action init = shared' = 0\n}\n\n" \
                       "module aliased {\n  import base.*\n  export base as C\n}\n\n" \
                       "module other {\n  import base.*\n}\n")

      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Spec.new(path, main: "other") }
      assert_equal "quint compile failed for #{path} at the flattening stage\n" \
                   "Error: Internal error while flattening [QNT404] Name 'shared' not found\n" \
                   "quint flattens every module of the file, so the module that lacks the name may be another one", error.message,
                   "quint's line without node's stack of quint's own code"
    end
  end

  def test_a_flat_compile_without_main_flattens_the_module_named_after_the_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, "outer.qnt")
      File.write(path, "module base {\n  var shared: int\n  action init = shared' = 0\n}\n\n" \
                       "module outer {\n  import base.*\n  action step = shared' = shared + 1\n}\n")

      flat = QuintDriver::Quint.compile(path, flat: true)
      names = flat.fetch("modules").find { _1["name"] == "outer" }.fetch("declarations").map { _1["name"] }
      assert_includes names, "shared", "a flat module holds what it imports"
      assert_equal QuintDriver::Quint.compile(path, main: "outer", flat: true), flat

      # After a compile that is not flat, the flat one is not that compile again.
      again = File.join(dir, "again", "outer.qnt")
      FileUtils.mkdir_p(File.dirname(again))
      FileUtils.cp(path, again)
      QuintDriver::Quint.compile(again)
      assert_equal flat, QuintDriver::Quint.compile(again, flat: true)
    end
  end

  def test_traces_through_quint_run_come_in_the_order_quint_numbers_them
    names = with_env("QUINT_EVALUATOR" => "") do
      [].tap { |list| QuintDriver::Quint.simulate(LoansDriver::SPEC, traces: 12, max_steps: 2, seed: "1") { list << File.basename(_1) } }
    end

    assert_equal 12.times.map { "trace_#{_1}.itf.json" }, names
  end

  def test_the_evaluator_quint_downloaded_is_the_executable_one_named_for_the_platform
    Dir.mktmpdir do |home|
      folder = File.join(home, "rust-evaluator-#{QuintDriver::Quint::EVALUATOR_VERSION}")
      Dir.mkdir(folder)
      with_env("QUINT_HOME" => home, "QUINT_EVALUATOR" => nil) do
        File.write(File.join(folder, "quint_evaluator"), "")
        assert_nil QuintDriver::Quint.evaluator, "a file quint did not make executable"
        File.chmod(0o755, File.join(folder, "quint_evaluator"))
        assert_equal File.join(folder, "quint_evaluator"), QuintDriver::Quint.evaluator

        File.write(File.join(folder, "quint_evaluator.exe"), "")
        File.chmod(0o755, File.join(folder, "quint_evaluator.exe"))
        on_windows = Gem.method(:win_platform?)
        Gem.define_singleton_method(:win_platform?) { true }
        begin
          assert_equal File.join(folder, "quint_evaluator.exe"), QuintDriver::Quint.evaluator
        ensure
          Gem.define_singleton_method(:win_platform?, on_windows)
        end
      end
    end
  end

  def test_an_evaluator_that_is_not_installed_raises
    error = with_env("QUINT_EVALUATOR" => "/nonexistent/quint_evaluator") do
      assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.simulate(OPERATORS, main: "countdown", traces: 1, max_steps: 1, seed: "1") { flunk } }
    end
    assert_equal "quint: cannot run the Rust evaluator /nonexistent/quint_evaluator; set QUINT_EVALUATOR to it, or to an empty string " \
                 "to simulate through `quint run` (No such file or directory - /nonexistent/quint_evaluator)", error.message
  end

  def test_a_spec_compiles_once_until_its_text_changes
    Dir.mktmpdir do |dir|
      counting = File.join(dir, "counting-quint")
      File.write(counting, "#!/bin/sh\necho \"$1\" >> #{dir}/ran\nexec #{QuintDriver::Quint.command} \"$@\"\n")
      File.chmod(0o755, counting)
      spec = File.join(dir, "countdown.qnt")
      File.write(spec, "module countdown {\n  var n: int\n  action init = n' = 2\n  action tick = n' = n - 1\n  action step = any { tick }\n}\n")
      previous, ENV["QUINT"] = ENV["QUINT"], counting

      2.times { assert_equal %w[tick], QuintDriver::Spec.new(spec, main: "countdown").rules("step").map(&:action) }
      assert_equal "compile\n", File.read(File.join(dir, "ran"))

      File.write(spec, File.read(spec).gsub("tick", "tock"))
      assert_equal %w[tock], QuintDriver::Spec.new(spec, main: "countdown").rules("step").map(&:action)
      assert_equal "compile\ncompile\n", File.read(File.join(dir, "ran"))
      assert_raises(FrozenError) { QuintDriver::Quint.compile(spec, main: "countdown")["modules"] << {} }
    ensure
      ENV["QUINT"] = previous
    end
  end

  # An app's checkout can sit in a folder such as "Work Projects", and quint
  # runs through a shell.
  def test_a_spec_in_a_folder_whose_name_a_shell_splits_compiles_simulates_and_runs
    Dir.mktmpdir do |dir|
      folder = File.join(dir, "it's a $folder")
      Dir.mkdir(folder)
      spec = File.join(folder, "recorded.qnt")
      File.write(spec, File.read(RECORDED).sub(/\n}\s*\z/, "\n  val lent = s.books.get(\"b1\") != \"\"\n}\n"))
      File.write(File.join(folder, "lending.qnt"), "module lending {\n  import recorded.* from \"./recorded\"\n  action step2 = step\n}\n")

      assert_equal %w[borrow give_back], QuintDriver::Spec.new(spec, main: "recorded").rules("step").map(&:action)
      assert_equal %w[borrow give_back], QuintDriver::Spec.new(File.join(folder, "lending.qnt"), main: "lending").rules("step").map(&:action)
      [ {}, { "QUINT_EVALUATOR" => "" } ].each do |env|
        traces = 0
        with_env(env) { QuintDriver::Quint.simulate(spec, traces: 2, max_steps: 2, seed: "1", reach: "lent") { traces += 1 } }
        assert_operator traces, :>, 0, env.inspect
      end
      written = []
      QuintDriver::Quint.test(spec, "lendTest", seed: "1") { written << JSON.parse(File.read(_1))["states"].size }
      assert_equal [ 4 ], written
    end
  end

  def test_a_module_that_imports_its_definitions_and_actions_runs_on_the_model
    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, "lib"))
      File.write(File.join(dir, "lib", "start.qnt"), "module start {\n  pure val START = 2\n}\n")
      File.write(File.join(dir, "lib", "shelf.qnt"), "module shelf {\n  import start.* from \"start\"\n  pure val FROM = START\n}\n")
      spec = File.join(dir, "countdown.qnt")
      File.write(spec, "module ticks {\n  import shelf.* from \"./lib/shelf\"\n  var n: int\n  action init = n' = FROM\n" \
                       "  action tick = all { n > 0, n' = n - 1 }\n}\n\nmodule countdown {\n  import ticks.* from \"./countdown\"\n" \
                       "  action step = any { tick }\n}\n")
      model = QuintDriver::Spec.new(spec, main: "countdown").model

      model.step("init", {})
      model.step("tick", {})
      assert_equal({ "n" => 1 }, model.state)
      assert_equal %w[tick], QuintDriver::Spec.new(spec, main: "countdown").rules("step").map(&:action)
    end
  end

  def test_threads_that_ask_for_one_spec_at_once_compile_it_once
    Dir.mktmpdir do |dir|
      counting = File.join(dir, "counting-quint")
      File.write(counting, "#!/bin/sh\necho \"$1\" >> #{dir}/ran\nexec #{QuintDriver::Quint.command} \"$@\"\n")
      File.chmod(0o755, counting)
      spec = File.join(dir, "countdown.qnt")
      File.write(spec, "module countdown {\n  var n: int\n  action init = n' = 2\n  action tick = n' = n - 1\n  action step = any { tick }\n}\n")
      previous, ENV["QUINT"] = ENV["QUINT"], counting

      rules = 3.times.map { Thread.new { QuintDriver::Spec.new(spec, main: "countdown").rules("step").map(&:action) } }.map(&:value)
      assert_equal [ %w[tick] ] * 3, rules
      assert_equal "compile\n", File.read(File.join(dir, "ran"))
    ensure
      ENV["QUINT"] = previous
    end
  end

  def test_a_spec_compiles_again_when_a_file_it_imports_changes
    Dir.mktmpdir do |dir|
      counting = File.join(dir, "counting-quint")
      File.write(counting, "#!/bin/sh\necho \"$1\" >> #{dir}/ran\nexec #{QuintDriver::Quint.command} \"$@\"\n")
      File.chmod(0o755, counting)
      Dir.mkdir(File.join(dir, "lib"))
      constants = File.join(dir, "lib", "start.qnt")
      File.write(constants, "module start {\n  pure val START = 2\n}\n")
      File.write(File.join(dir, "lib", "shelf.qnt"), "module shelf {\n  import start.* from \"start\"\n  pure val FROM = START\n}\n")
      spec = File.join(dir, "countdown.qnt")
      File.write(spec, "module countdown {\n  import shelf.* from \"./lib/shelf\"\n  var n: int\n  action init = n' = FROM\n  action tick = n' = n - 1\n  action step = any { tick }\n}\n")
      previous, ENV["QUINT"] = ENV["QUINT"], counting
      start = lambda do
        QuintDriver::Quint.compile(spec, main: "countdown")["modules"].find { _1["name"] == "start" }["declarations"].first["expr"]["value"]
      end

      2.times { assert_equal 2, start.() }
      File.write(constants, "module start {\n  pure val START = 3\n}\n")
      assert_equal 3, start.(), "a file the spec imports through another one changed"
      assert_equal "compile\ncompile\n", File.read(File.join(dir, "ran"))
    ensure
      ENV["QUINT"] = previous
    end
  end

  # quint adds .qnt to every name an import gives, one that ends in .qnt too.
  def test_a_spec_compiles_again_when_the_file_an_import_ending_in_qnt_names_changes
    Dir.mktmpdir do |dir|
      imported = File.join(dir, "start.qnt.qnt")
      File.write(imported, "module start {\n  pure val START = 2\n}\n")
      File.write(File.join(dir, "start.qnt"), "module start {\n  pure val START = 9\n}\n")
      spec = File.join(dir, "countdown.qnt")
      File.write(spec, "module countdown {\n  import start.* from \"./start.qnt\"\n  var n: int\n  action init = n' = START\n  action step = n' = n - 1\n}\n")
      start = -> { QuintDriver::Quint.compile(spec, main: "countdown")["modules"].find { _1["name"] == "start" }["declarations"].first["expr"]["value"] }

      assert_equal 2, start.()
      File.write(imported, "module start {\n  pure val START = 3\n}\n")
      assert_equal 3, start.()
    end
  end

  def test_a_file_compiles_once_for_every_module_it_has
    Dir.mktmpdir do |dir|
      counting = File.join(dir, "counting-quint")
      File.write(counting, "#!/bin/sh\necho \"$1\" >> #{dir}/ran\nexec #{QuintDriver::Quint.command} \"$@\"\n")
      File.chmod(0o755, counting)
      spec = File.join(dir, "operators.qnt")
      File.write(spec, File.read(OPERATORS))
      previous, ENV["QUINT"] = ENV["QUINT"], counting

      first = QuintDriver::Spec.new(spec, main: "countdown")
      assert_equal %w[tick], first.rules("step").map(&:action)
      assert_equal %w[paint], QuintDriver::Spec.new(spec, main: "painting").rules("step").map(&:action)
      assert_equal %w[n init tick step], first.declarations.map { _1["name"] }, "a module compiled first reads like the others"
      assert_equal %w[painting operators], [ QuintDriver::Quint.compile(spec, main: "painting"), QuintDriver::Quint.compile(spec) ].map { _1["main"] }
      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(spec, main: "nope") }
      assert_match(/no module is named nope/, error.message)
      assert_equal "compile\ncompile\n", File.read(File.join(dir, "ran")), "only the module the file lacks compiles again"
    ensure
      ENV["QUINT"] = previous
    end
  end

  def test_the_quint_command_is_the_one_quint_names_when_it_runs
    Dir.mktmpdir do |dir|
      fake = File.join(dir, "fake-quint")
      File.write(fake, "#!/bin/sh\necho \"$1\" > #{dir}/ran\nexit 1\n")
      File.chmod(0o755, fake)
      previous, ENV["QUINT"] = ENV["QUINT"], fake

      assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(OPERATORS) }
      assert_equal "compile\n", File.read(File.join(dir, "ran"))
    ensure
      ENV["QUINT"] = previous
    end
  end

  def test_a_quint_command_that_is_not_installed_raises
    previous, ENV["QUINT"] = ENV["QUINT"], "quint-is-not-installed-here"

    error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(OPERATORS) }
    assert_equal "quint: cannot run `quint-is-not-installed-here`; set QUINT to the quint command " \
                 "(No such file or directory - quint-is-not-installed-here)", error.message
  ensure
    ENV["QUINT"] = previous
  end

  def test_compiling_a_spec_quint_rejects_raises_with_quints_reason
    error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(MISSING) }
    assert_match(/at the loading stage/, error.message)

    Dir.mktmpdir do |dir|
      invalid = File.join(dir, "invalid.qnt")
      File.write(invalid, "module invalid {\n  var n: int\n  action init = n = 1\n}\n")

      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(invalid) }
      assert_equal "quint compile failed for #{invalid} at the parsing stage\n[QNT006] unexpected '=', did you mean '=='?", error.message

      twice = File.join(dir, "twice.qnt")
      File.write(twice, "module twice {\n  var n: int\n  action init = n' = m\n  action step = n' = k\n}\n")
      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(twice) }
      assert_equal "quint compile failed for #{twice} at the parsing stage\n[QNT404] Name 'm' not found\n[QNT404] Name 'k' not found", error.message

      mistyped = File.join(dir, "mistyped.qnt")
      File.write(mistyped, "module mistyped {\n  var n: int\n  action init = n' = \"one\"\n}\n")

      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(mistyped) }
      assert_match(/at the typechecking stage/, error.message)
      refute_match(/no module is named/, error.message)

      # A flat compile compiles the modules as the file has them first, so it fails with the same reasons.
      { invalid => /unexpected '='/, mistyped => /at the typechecking stage\n\[QNT000\] Couldn.t unify int and str/ }.each do |path, reason|
        error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(path, main: File.basename(path, ".qnt"), flat: true) }
        assert_match(reason, error.message)
      end
    end
  end

  def test_with_quint_set_its_failure_is_reported_as_it_printed
    Dir.mktmpdir do |dir|
      fake = File.join(dir, "fake-quint")
      File.write(fake, "#!/bin/sh\necho 'npm error code E404'\nexit 1\n")
      File.chmod(0o755, fake)
      previous, ENV["QUINT"] = ENV["QUINT"], fake

      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(OPERATORS) }
      assert_match(/\Aquint compile failed for .* at the start stage\nnpm error code E404\z/, error.message)
    ensure
      ENV["QUINT"] = previous
    end
  end

  def test_simulating_a_spec_quint_rejects_raises
    assert_raises(QuintDriver::QuintFailed) do
      QuintDriver::Quint.simulate(MISSING, traces: 1, max_steps: 1, seed: "1") { flunk "no trace for a missing spec" }
    end
  end

  def test_a_spec_that_fails_while_quint_runs_it_raises_with_quints_report
    Dir.mktmpdir do |dir|
      path = File.join(dir, "divides.qnt")
      File.write(path, "module divides {\n  var n: int\n  action init = n' = 1 / 0\n  action step = n' = n\n}\n")

      error = with_env("QUINT_EVALUATOR" => "") do
        assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.simulate(path, traces: 1, max_steps: 1, seed: "1") { flunk } }
      end
      assert_match(/\Aquint run failed:\n.*Error \[QNT503\]: Division by zero.*^error: Runtime error$/m, error.message)
    end
  end

  def test_a_spec_that_names_no_module_of_its_file_lists_the_modules_it_has
    error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Spec.new(OPERATORS, main: "nope") }

    assert_match(/no module is named nope; .*operators\.qnt has operators, unsupported, countdown, painting, unassigned, pairing, approval, switch\z/, error.message, "the modules in the order of the file")
  end

  def test_compiling_a_file_with_no_module_named_after_it_lists_the_modules_it_has
    Dir.mktmpdir do |dir|
      several = File.join(dir, "several.qnt")
      File.write(several, File.read(OPERATORS))

      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(several) }
      assert_match(/no module is named several; .*several\.qnt has operators, unsupported, countdown, painting/, error.message)
    end
  end

  def test_without_quint_set_a_failed_fetch_says_npx_could_not_fetch_quint
    Dir.mktmpdir do |dir|
      previous = ENV.to_h.slice("QUINT", "npm_config_registry", "npm_config_cache", "npm_config_fetch_retries")
      ENV.delete("QUINT")
      ENV.update("npm_config_registry" => "http://127.0.0.1:9/", "npm_config_cache" => dir, "npm_config_fetch_retries" => "0")

      # A copy at a path of its own, because a test that ran earlier with
      # QUINT unset leaves OPERATORS compiled under this very command.
      copy = File.join(dir, "operators.qnt")
      File.write(copy, File.read(OPERATORS))

      error = assert_raises(QuintDriver::QuintFailed) { QuintDriver::Quint.compile(copy) }
      assert_match(/\Aquint: QUINT is unset, and `npx --yes @informalsystems\/quint@0\.33\.0` could not fetch quint/, error.message)
      assert_match(/set QUINT/, error.message)
      refute_match(/^npm error/, error.message)
    ensure
      %w[QUINT npm_config_registry npm_config_cache npm_config_fetch_retries].each { ENV[_1] = previous[_1] }
    end
  end

  # loans keeps one_book_each, so the search reaches every state: 13 maps
  # lend each member one book at most, Done and Refused("not_on_loan")
  # follow each of them, and Refused("on_loan") and Refused("limit_reached")
  # each of the 12 that lend a book, 50 in all within three steps. One step
  # from init reaches 6 loans and the refused give_back.
  def test_the_ruby_backend_counts_the_states_within_max_steps_and_finds_no_path_that_breaks_a_kept_expectation
    verifications = [ 1, 3, 6 ].map do |max_steps|
      QuintDriver::Quint.verify(LoansDriver::SPEC, invariant: "one_book_each", max_steps:, backend: "ruby") { flunk "loans keeps one_book_each" }
    end

    assert_equal [ [ 1, false, 8 ], [ 3, false, 50 ], [ 6, false, 50 ] ], verifications.map { [ _1.max_steps, _1.violated, _1.states ] }
    assert_equal({ invariant: "one_book_each", backend: "ruby" }, verifications.first.to_h.slice(:invariant, :backend))
  end

  # Every book on loan breaks one_on_the_shelf, and no path shorter than
  # three borrows lends them all.
  def test_the_ruby_backend_yields_a_shortest_path_that_breaks_an_expectation_for_a_replay
    unlimited = QuintDriver::Spec.new(UNLIMITED)
    replays = []
    verification = QuintDriver::Quint.verify(UNLIMITED, invariant: "one_on_the_shelf", max_steps: 5, backend: "ruby") do |path|
      # The model and the system the spec models each follow the path.
      errors = [ unlimited.model, LoansDriver.new(BrokenLoans) ].map do |driver|
        assert_raises(QuintDriver::Violated) { QuintDriver::Trace.replay(path, driver, spec: unlimited, invariants: %w[one_on_the_shelf]) }
      end
      replays << errors
    end

    assert_equal 1, replays.size
    replays.first.each do |error|
      assert_equal %w[init borrow borrow borrow], error.steps.map(&:first)
      assert_match(/\AQuint\.verify\(".*unlimited\.qnt", invariant: "one_on_the_shelf", max_steps: 5, step: "step", backend: "ruby"\)\z/, error.written_by)
      assert_match(/^trace: counterexample\.itf\.json of Quint\.verify\(/, error.message)
    end
    assert verification.violated
    assert_operator verification.states, :>=, 4, "the search reached at least the states of the path"
  end

  # Apalache writes a folder into the directory it starts in, and the
  # caller's directory keeps none of it.
  def test_apalache_finds_no_path_that_breaks_a_kept_expectation_and_leaves_the_directory_as_it_was
    apalache!
    before = Dir.children(Dir.pwd)
    verification = QuintDriver::Quint.verify(LoansDriver::SPEC, invariant: "one_book_each", max_steps: 3) { flunk "loans keeps one_book_each" }

    assert_equal QuintDriver::Quint::Verification.new(invariant: "one_book_each", max_steps: 3, backend: "apalache", violated: false, states: nil), verification
    assert_equal before, Dir.children(Dir.pwd)
  end

  # unlimited.qnt models BrokenLoans, which lends a member a second book,
  # so BrokenLoans follows Apalache's counterexample and breaks the
  # expectation, and Loans, which keeps the limit, departs from it.
  def test_a_counterexample_of_apalache_replays_on_the_system_and_says_whether_the_code_or_the_spec_is_wrong
    apalache!
    unlimited = QuintDriver::Spec.new(UNLIMITED)
    yielded = []
    verification = QuintDriver::Quint.verify(UNLIMITED, invariant: "one_book_each", max_steps: 4) do |path|
      replay = ->(system) { QuintDriver::Trace.replay(path, LoansDriver.new(system), spec: unlimited, invariants: %w[one_book_each]) }
      yielded << [ assert_raises(QuintDriver::Violated) { replay.(BrokenLoans) }, assert_raises(QuintDriver::Mismatch) { replay.(Loans) } ]
    end

    assert_equal 1, yielded.size
    violated, mismatch = yielded.first
    assert_equal %w[init borrow borrow], violated.steps.map(&:first)
    assert_match(/\Aquint: after step 2 `borrow` .*, the driver differs from the trace$/, mismatch.message)
    assert_match(/\AQuint\.verify\(".*unlimited\.qnt", invariant: "one_book_each", max_steps: 4, step: "step", backend: "apalache"\)\z/, violated.written_by)
    assert verification.violated
  end

  # Both search every path, so they agree on whether one breaks the
  # expectation, and on how many steps the shortest takes.
  def test_both_backends_agree_on_a_violation_and_the_length_of_the_shortest_path
    apalache!
    [ [ "one_book_each", 1, nil ], [ "one_on_the_shelf", 4, 3 ] ].each do |invariant, max_steps, steps|
      found = %w[apalache ruby].to_h do |backend|
        lengths = []
        verification = QuintDriver::Quint.verify(UNLIMITED, invariant:, max_steps:, backend:) { lengths << QuintDriver::Trace.steps(_1).size - 1 }
        [ backend, [ verification.violated, lengths ] ]
      end

      assert_equal({ "apalache" => [ !steps.nil?, [ steps ].compact ], "ruby" => [ !steps.nil?, [ steps ].compact ] }, found, invariant)
    end
  end

  def test_a_check_of_every_path_with_a_wrong_name_or_backend_raises_before_it_runs
    predicates = "such as nothing_on_loan, one_book_each, two_on_loan"
    { { invariant: "borrow" } => "invariant names borrow, an action with parameters of loans; " \
                                 "invariant takes a predicate, a boolean val or def without parameters, #{predicates}",
      { invariant: "one_book_eahc" } => "invariant names one_book_eahc, which loans neither declares nor imports; " \
                                        "invariant takes a predicate, a boolean val or def without parameters, #{predicates}",
      { step: "borrow" } => "step names borrow, an action with parameters of loans; step takes an action without parameters, such as step",
      { backend: "tlc" } => "verify takes backend: \"apalache\" or \"ruby\", not \"tlc\"" }.each do |names, message|
      %w[apalache ruby].each do |backend|
        arguments = { invariant: "one_book_each", max_steps: 3, backend: }.merge(names)
        ran = quint_subcommands do
          error = assert_raises(ArgumentError) { QuintDriver::Quint.verify(LoansDriver::SPEC, **arguments) { flunk } }
          assert_equal "quint: #{message}", error.message, arguments.inspect
        end
        refute_includes ran, "verify", arguments.inspect
      end
    end
  end

  private
    # quint verify runs Apalache, a Java program.
    def apalache!
      java = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? { File.executable?(File.join(_1, "java")) }
      skip "quint verify runs Apalache, which needs java on the PATH" unless java
    end

    # Each step of every trace, from specs that cover each kind of value.
    def simulated_states
      [ [ LoansDriver::SPEC, nil, 200, 30, "7" ], [ OPERATORS, nil, 100, 20, "3" ],
        [ OPERATORS, "countdown", 3, 2, "1" ], [ OPERATORS, "painting", 20, 10, "5" ] ].map do |path, main, traces, max_steps, seed|
        states = []
        QuintDriver::Quint.simulate(path, main:, traces:, max_steps:, seed:) do |trace|
          states << QuintDriver::Trace.steps(trace).map(&:to_a)
        end
        states
      end
    end

    # The quint subcommands the block ran, such as "compile" and "run".
    def quint_subcommands
      Dir.mktmpdir do |dir|
        counting = File.join(dir, "counting-quint")
        File.write(counting, "#!/bin/sh\necho \"$1\" >> #{dir}/ran\nexec #{QuintDriver::Quint.command} \"$@\"\n")
        File.chmod(0o755, counting)
        with_env("QUINT" => counting) { yield }
        File.exist?(File.join(dir, "ran")) ? File.readlines(File.join(dir, "ran"), chomp: true) : []
      end
    end

    def with_env(values)
      previous = ENV.to_h.slice(*values.keys)
      ENV.update(values)
      yield
    ensure
      values.each_key { ENV[_1] = previous[_1] }
    end
end
