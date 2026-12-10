# rbs_inline: enabled

require "etc"
require "json"
require "open3"
require "shellwords"
require "tmpdir"

module QuintDriver
  # The `quint` command line: the one place this library runs another process.
  module Quint
    # Read on every call, so a caller can set QUINT after requiring the gem.
    #
    # @rbs return: String
    def self.command = ENV.fetch("QUINT", "npx --yes @informalsystems/quint@0.33.0")

    # The spec's JSON IR, frozen. +main+ names the module quint checks;
    # without it, quint checks the module named after the file, and fails when
    # none is. A file compiles once per process and quint command, until its
    # text or the text of a file it imports changes: one compile costs a
    # second or two of node, and every Spec.new asks for one. Its other
    # modules reuse that compile: quint typechecks every module of the file
    # whichever is main, and --main only sets "main" and adds q::init and
    # q::step, which nothing here reads. They are `true` here: quint names
    # init and step there by default, and fails a module that lacks either,
    # though a caller can pass step: another action. Threads that ask for one
    # file at once wait for one compile; other files compile beside it.
    #
    # With +flat+, the IR holds only +main+, with each definition it imports
    # among its own declarations, as quint flattens a module before it runs
    # it. That is one compile per module, so only a module that imports asks
    # for it. quint drops each imported definition that neither q::init, nor
    # q::step, nor a declaration of +main+ reaches, so q::step there names
    # every one it can (imported_names): a module needs no action named step
    # to compile, and a definition only the caller reads stays.
    #
    # @rbs path: String
    # @rbs main: String?
    # @rbs flat: bool
    # @rbs return: ir
    def self.compile(path, main: nil, flat: false)
      wanted = main || File.basename(path, ".qnt")
      # A flat compile names its module, so its key never meets the key of the
      # compile it starts from, whose lock it would wait on while it holds it.
      key = [ command, File.expand_path(path), (wanted if flat) ]
      @locking.synchronize { @locks[key] ||= Mutex.new }.synchronize do
        sources = sources(path) if File.file?(path)
        cached_sources, ir = @compiled[key]
        if sources && sources == cached_sources && ir["modules"].any? { _1["name"] == wanted }
          return ir["main"] == wanted ? ir : ir.merge("main" => wanted).freeze
        end

        ir = compile_now(path, flat ? wanted : main, flat)
        @compiled[key] = [ sources, ir ] if sources
        ir
      end
    end
    # @rbs self.@compiled: Hash[Array[String?], [Hash[String, String]?, ir]]
    # @rbs self.@locks: Hash[Array[String?], Thread::Mutex]
    # @rbs self.@locking: Thread::Mutex
    @compiled = {}
    @locks = {}
    @locking = Mutex.new

    # What a simulation ran: +traces+ is how many traces quint ran, and
    # +violated+, when simulate was asked to violate a definition, how many
    # of them broke it, each of which simulate yielded. Without violate it
    # is nil. +actions+ counts the steps each action took across every trace
    # quint ran, init left out, and +never+ lists the actions of the step
    # action that no trace took, so a run that found nothing tells what it
    # never tried. +never+ is nil when the step action has a shape the
    # driver protocol cannot run.
    Simulation = Data.define(
      :traces, #: Integer
      :violated, #: Integer?
      :actions, #: Hash[String, Integer]
      :never #: Array[String]?
    )

    # Writes +traces+ traces of the spec's +step+ action, yields each file,
    # and returns a Simulation. +main+ names the module to run; without it,
    # quint runs the module named after the file. +reach+ names a definition
    # of the module that holds at the state a test is after: each trace then
    # ends at the first state where it holds, and only the traces that get
    # there are yielded. +violate+ names an expectation, a definition that
    # should hold in every state: each trace then ends at the first state
    # where it is false, and only the traces that break it are yielded, none
    # when every trace keeps it.
    #
    # @rbs path: String
    # @rbs traces: Integer
    # @rbs max_steps: Integer
    # @rbs seed: String | Integer
    # @rbs main: String?
    # @rbs step: String
    # @rbs backend: String
    # @rbs reach: String?
    # @rbs violate: String?
    # @rbs &: (String trace) -> void
    # @rbs return: Simulation
    def self.simulate(path, traces:, max_steps:, seed:, main: nil, step: "step", backend: "rust", reach: nil, violate: nil)
      if reach && violate
        Agreement.refuse "quint: simulate takes reach or violate, not both; each ends a trace where quint's one invariant breaks, " \
                         "so a trace it yielded could have met either"
      end
      # quint 0.33.0's typescript simulator counts violations across traces
      # and stops a trace only when it cannot step, so a trace it marks a
      # violation may never reach the definition, or never break it.
      if (reach || violate) && backend == "typescript"
        Agreement.refuse "quint: #{reach ? 'reach' : 'violate'} needs backend: \"rust\"; quint 0.33.0's typescript backend runs a trace on past the state " \
                         "where the invariant breaks, and marks every trace after the first violation as a violation too"
      end
      Dir.mktmpdir("quint") do |dir|
        refuse_unfound = runnable!(path, main:, step:, reach:, violate:)
        evaluator = self.evaluator if backend == "rust"
        input = evaluator_input(path, traces:, max_steps:, seed:, main:, step:, reach:, violate:) if evaluator
        if input
          # There is input only when there is an evaluator.
          evaluator = evaluator #: String
          write_traces(evaluator, input, dir)
        else
          arguments = [ "run", path, "--mbt", "--backend", backend, "--max-steps", max_steps, "--max-samples", traces,
                        "--n-traces", traces, "--seed", seed, "--step", step, "--out-itf", "#{dir}/trace_{seq}.itf.json", "--verbosity", 0 ]
          arguments += [ "--main", main ] if main
          # quint ends a trace where its invariant breaks, and exits 1 then.
          invariant = reach ? "not(#{reach})" : violate
          arguments += [ "--invariant", invariant ] if invariant
          output, status = capture(*arguments)
          refuse_unfound.(output)
          failed "quint run failed:\n#{output}" unless status.success? || (reach || violate) && output.match?(/^error: invariant violated$/i)
        end

        # A trace that broke the invariant is one that reached +reach+, or
        # one that broke +violate+.
        written = Dir["#{dir}/trace_*.itf.json"].sort_by { _1[/(\d+)\.itf/, 1].to_i }
        yielded = (reach || violate) ? written.select { JSON.parse(File.read(_1)).dig("#meta", "status") == "violation" } : written
        if reach && yielded.empty?
          failed "quint: no trace of #{traces} reached #{reach} within #{max_steps} steps; raise max_steps or traces"
        end

        actions = written.each_with_object(Hash.new(0)) do |trace, counts|
          JSON.parse(File.read(trace)).fetch("states").drop(1).each { counts[_1["mbt::actionTaken"]] += 1 }
        end
        never = begin
          Spec.new(path, main: main || File.basename(path, ".qnt")).rules(step).map(&:action).uniq.sort - actions.keys
        rescue Unsupported
          nil
        end
        simulation = Simulation.new(traces: written.size, violated: (yielded.size if violate), actions: actions.sort.to_h, never:)

        written_by = call("simulate", path, traces:, max_steps:, seed:, main:, step:, backend:, reach:, violate:)
        yield_traces(yielded, seed:, written_by:) { yield _1 }
        simulation
      end
    end

    # @rbs!
    #   # A move of the model from init, as Model#moves gives one: the
    #   # action, its picks, and the state it reached.
    #   type move = [String, Hash[String, Model::value], Hash[String, Model::value]]

    # What a check of every path found: +violated+ says whether a path of up
    # to +max_steps+ steps from init broke +invariant+, and +states+ counts
    # the distinct states the ruby backend reached, nil under apalache,
    # which reports none.
    Verification = Data.define(
      :invariant, #: String
      :max_steps, #: Integer
      :backend, #: String
      :violated, #: bool
      :states #: Integer?
    )

    # Checks every path of the +step+ action, up to +max_steps+ steps from
    # init, for a state where +invariant+, a predicate, is false, and
    # returns a Verification. When a path breaks it, writes the shortest
    # one as `quint run --mbt` writes a trace, with the action and picks of
    # each step, and yields its file once, so Trace.replay runs it on the
    # system. A Violated then says the code breaks the expectation, and a
    # Mismatch says the spec does not say what the code does.
    #
    # +backend+ "apalache" runs `quint verify`, which runs Apalache on Java.
    # Apalache writes the states of a path and not the moves, so the model
    # finds the move that takes each state to the next. "ruby" walks the
    # model's states breadth first, with no Java, and counts them.
    #
    # @rbs path: String
    # @rbs invariant: String
    # @rbs max_steps: Integer
    # @rbs main: String?
    # @rbs step: String
    # @rbs backend: String
    # @rbs &: (String trace) -> void
    # @rbs return: Verification
    def self.verify(path, invariant:, max_steps:, main: nil, step: "step", backend: "apalache")
      Agreement.refuse "quint: verify takes backend: \"apalache\" or \"ruby\", not #{backend.inspect}" unless %w[apalache ruby].include?(backend)

      runnable!(path, main:, step:, reach: nil, violate: nil)
      spec = Spec.new(path, main: main || File.basename(path, ".qnt"))
      spec.predicates!([ invariant ], "invariant")
      rules = spec.rules(step)
      model = spec.model(step)
      Dir.mktmpdir("quint") do |dir|
        moves, states = if backend == "ruby"
                          search(model, rules, invariant, max_steps)
                        else
                          [ apalache(path, dir, invariant:, max_steps:, main:, step:)&.then { walk(model, rules, _1) }, nil ]
                        end
        if moves
          trace = File.join(dir, "counterexample.itf.json")
          Trace.send(:write, trace, moves)
          yield_traces([ trace ], seed: nil, written_by: call("verify", path, invariant:, max_steps:, main:, step:, backend:)) { yield _1 }
        end
        Verification.new(invariant:, max_steps:, backend:, violated: !moves.nil?, states:)
      end
    end

    # What an argument that names a declaration of +kind+ takes, in words.
    TAKES = { "an action" => "an action without parameters", "a predicate" => "a predicate, a boolean val or def without parameters" }.freeze #: Hash[String, String]
    private_constant :TAKES

    # Writes the trace of the run named +name+, such as
    # `run lendTest = init.then(...)`, and yields its file. +main+ names the
    # module that holds the run. quint test writes no mbt::actionTaken, so
    # replay it with Trace.replay's +action+: the spec has to record the
    # action each step took, as a Choreo spec does.
    #
    # @rbs path: String
    # @rbs name: String
    # @rbs seed: String | Integer
    # @rbs main: String?
    # @rbs &: (String trace) -> void
    # @rbs return: Array[String]
    def self.test(path, name, seed:, main: nil)
      Dir.mktmpdir("quint") do |dir|
        arguments = [ "test", path, "--match", "^#{name}$", "--seed", seed, "--max-samples", 1, "--out-itf", "#{dir}/test_{seq}.itf.json", "--verbosity", 1 ]
        arguments += [ "--main", main ] if main
        output, status = capture(*arguments)
        failed "quint test failed:\n#{output}" unless status.success?

        written = Dir["#{dir}/test_*.itf.json"]
        if written.empty?
          ir = compile(path, main:)
          runs = ir["modules"].find { _1["name"] == ir["main"] }["declarations"].select { _1["qualifier"] == "run" }.map { _1["name"] }
          failed "quint: no run is named #{name} in #{ir['main']}; it has #{runs.sort.join(', ')}"
        end
        yield_traces(written, seed:, written_by: call("test", path, name, seed:, main:)) { yield _1 }
      end
    end

    # @rbs self.@written: Hash[String, { seed: (String | Integer)?, written_by: String }]
    @written = {}

    # The Rust evaluator quint 0.33.0 runs under `quint run --backend rust`.
    # Its stdin format is not a documented interface, so the gem reads only
    # this version's.
    EVALUATOR_VERSION = "v0.7.0" #: String

    # @rbs!
    #   # An IR node the gem writes for the evaluator, keyed by symbols.
    #   type written_node = Hash[Symbol, Integer | String | bool | Array[written_node]]
    #
    #   # What the evaluator reads on stdin, as this version's quint sends it.
    #   type evaluator_input = {
    #     parsed: {
    #       modules: Array[ir], table: Hash[String, ir], main: String, init: ir, step: ir,
    #       invariants: Array[written_node], witnesses: Array[bot]
    #     },
    #     source: String, nruns: Integer, nsteps: Integer, ntraces: Integer, nthreads: Integer,
    #     seed: Integer, mbt: bool, verbosity: Integer
    #   }

    # The Rust evaluator simulate runs, without node: QUINT_EVALUATOR names
    # it, and an empty QUINT_EVALUATOR means `quint run`. Unset, it is the copy
    # quint downloaded into QUINT_HOME (~/.quint by default), or `quint run`
    # when there is none.
    #
    # @rbs return: String?
    def self.evaluator
      return ENV.fetch("QUINT_EVALUATOR").then { _1.empty? ? nil : _1 } if ENV.key?("QUINT_EVALUATOR")

      home = ENV.fetch("QUINT_HOME") { File.join(Dir.home, ".quint") }
      found = File.join(home, "rust-evaluator-#{EVALUATOR_VERSION}", Gem.win_platform? ? "quint_evaluator.exe" : "quint_evaluator")
      found if File.executable?(found)
    end

    class << self
      private

      # The text of +path+ and of each file it imports, directly or through
      # another, by path. Quint resolves `from "name"` against the directory of
      # the file that writes it, and adds .qnt to the name, also to one that
      # ends in .qnt, so `from "start.qnt"` reads start.qnt.qnt. A name in
      # a comment reads as an import too, which costs only a file read.
      #
      # @rbs path: String
      # @rbs read: Hash[String, String]
      # @rbs return: Hash[String, String]
      def sources(path, read = {})
        path = File.expand_path(path)
        return read if read.key?(path) || !File.file?(path)

        read[path] = File.read(path)
        read[path].scan(/\bfrom\s+"([^"]+)"/) do |(name)|
          sources(File.join(File.dirname(path), "#{name}.qnt"), read)
        end
        read
      end

      # @rbs path: String
      # @rbs main: String?
      # @rbs flat: bool
      # @rbs return: ir
      def compile_now(path, main, flat)
        Dir.mktmpdir("quint") do |dir|
          # Into a file: through a pipe, quint exits before its 64 KB of JSON is
          # out. With --out, quint writes the modules as the file has them; on
          # stdout it prints the main module flattened. The shell makes that file
          # before quint runs, so a flat compile that fails leaves it empty.
          out = File.join(dir, "ir.json")
          words = [ "compile", "--target", "json", path, *([ "--main", main ] if main), "--init", "true" ] #: Array[String]
          output, status = if flat
                             capture(*words, "--step", "and(true, #{imported_names(compile(path, main:), main).join(', ')})", stdout: out)
                           else
                             capture(*words, "--step", "true", "--out", out)
                           end
          ir = begin
            File.size?(out) ? JSON.parse(File.read(out), freeze: true) : {} #: ir
          rescue JSON::ParserError
            # A flat compile that fails to flatten prints the module text
            # instead, and its error with the stack of quint's own code.
            output = "#{output.gsub(/^ +at .*\n?/, '').rstrip}\nquint flattens every module of the file, so the module that lacks the name may be another one"
            { "stage" => "flattening" }
          end
          return ir if status.success? && ir.key?("modules")

          # With --out, quint writes its errors into the file and prints nothing;
          # a missing spec leaves no error at all, only the stage it stopped at,
          # and a missing module only the modules the file has. quint lists them
          # in an order an edit to one module can change; it numbers a module
          # after the text it parses, so its id gives the order of the file.
          modules = ir.fetch("modules", []).sort_by { _1["id"] }.map { _1["name"] }
          wanted = main || File.basename(path, ".qnt")
          missing = "no module is named #{wanted}; #{path} has #{modules.join(', ')}" if modules.any? && !modules.include?(wanted)
          reasons = [ output.strip, *ir.fetch("errors", []).map { _1["explanation"] }, missing.to_s ].reject(&:empty?)
          failed "quint compile failed for #{path} at the #{ir.fetch('stage', 'start')} stage\n#{reasons.join("\n")}"
        end
      end

      # Each name +main+ imports, so a flat compile whose --step is `and` of
      # them keeps every definition +main+ imports, not only the ones its own
      # declarations reach. quint 0.33.0 resolves the names of --step there
      # and checks no type, so a value, a run, or a def with parameters stands
      # in it as an action does. An instance adds no name: its definitions
      # would bring its variables, which a trace of `quint run` lacks when
      # nothing of +main+ reaches them, and init would leave them unassigned.
      # An export can name a module by what an import of it calls it, such as
      # A in `import base as A` and `export A.*`.
      #
      # @rbs ir: ir
      # @rbs main: String?
      # @rbs return: Array[String]
      def imported_names(ir, main)
        modules = ir.fetch("modules").to_h { [ _1["name"], _1["declarations"] ] }
        named = ->(declarations, by) { declarations.select { [ nil, "*", _1["name"] ].include?(by["defName"]) }.map { renamed(_1, by) } }
        shown = lambda do |name|
          none = [] #: Array[ir]
          declarations = modules.fetch(name, none)
          aliases = declarations.select { _1["kind"] == "import" }.to_h { [ _1["qualifiedName"], _1["protoName"] ] }
          declarations.flat_map do |declaration|
            case declaration["kind"]
            when "def" then [ declaration ]
            when "export" then named.(shown.(aliases.fetch(declaration["protoName"], declaration["protoName"])), declaration)
            else [] #: Array[ir]
            end
          end
        end
        modules.fetch(main).select { _1["kind"] == "import" }.flat_map { named.(shown.(_1["protoName"]), _1) }.map { _1["name"] }
      end

      # @rbs declaration: ir
      # @rbs import: ir
      # @rbs return: ir
      def renamed(declaration, import)
        import["qualifiedName"] ? declaration.merge("name" => "#{import['qualifiedName']}::#{declaration['name']}") : declaration
      end

      # Every state the model reaches from init in up to +max_steps+ moves,
      # breadth first and each state once, until one breaks +invariant+. The
      # moves to the first that does are a shortest path that breaks it, nil
      # when none does, and the count is of the states reached.
      #
      # @rbs model: Model
      # @rbs rules: Array[Spec::Rule]
      # @rbs invariant: String
      # @rbs max_steps: Integer
      # @rbs return: [Array[move]?, Integer]
      def search(model, rules, invariant, max_steps)
        start = model.step("init", {})
        # Each state, by the state, action, and picks of the move that first
        # reached it.
        reached = { start => nil } #: Hash[Hash[String, Model::value], [Hash[String, Model::value], String, Hash[String, Model::value]]?]
        broken = lambda do |state|
          model.enter(state)
          !model.value(invariant)
        end #: ^(Hash[String, Model::value]) -> bool
        found = start if broken.(start)
        level = [ start ]
        max_steps.times do
          break if found || level.empty?

          level = level.flat_map do |state|
            model.enter(state)
            rules.flat_map { model.moves(_1) }.filter_map do |action, picks, after|
              next if reached.key?(after)

              reached[after] = [ state, action, picks ]
              after
            end
          end
          found = level.find(&broken)
        end
        return [ nil, reached.size ] unless found

        moves = [] #: Array[move]
        while (from = reached[found])
          before, action, picks = from
          moves.unshift([ action, picks, found ])
          found = before
        end
        no_picks = {} #: Hash[String, Model::value]
        [ [ [ "init", no_picks, start ], *moves ], reached.size ]
      end

      # Runs `quint verify` and returns the states of Apalache's counterexample
      # as plain values, or nil when it found none. Apalache writes a folder of
      # its own, _apalache-out, into the directory it starts in, so quint
      # starts in +dir+, and the folder goes with it.
      #
      # @rbs path: String
      # @rbs dir: String
      # @rbs invariant: String
      # @rbs max_steps: Integer
      # @rbs main: String?
      # @rbs step: String
      # @rbs return: Array[Hash[String, plain]]?
      def apalache(path, dir, invariant:, max_steps:, main:, step:)
        out = File.join(dir, "apalache.itf.json")
        arguments = [ "verify", File.expand_path(path), "--invariant", invariant, "--max-steps", max_steps, "--step", step, "--out-itf", out ]
        arguments += [ "--main", main ] if main
        output, status = capture(*arguments, chdir: dir)
        return if status.success?
        failed "quint verify failed:\n#{output}" unless output.match?(/^error: found a counterexample$/)

        # An ITF state is a record, by the name of each variable.
        JSON.parse(File.read(out)).fetch("states").map { Trace.decode(_1) } #: Array[Hash[String, plain]]
      end

      # The moves of the model through +states+, plain values that start at
      # init. Several moves can reach one state, and the first in the model's
      # fixed order is as true an account of the step as any.
      #
      # @rbs model: Model
      # @rbs rules: Array[Spec::Rule]
      # @rbs states: Array[Hash[String, plain]]
      # @rbs return: Array[move]
      def walk(model, rules, states)
        no_picks = {} #: Hash[String, Model::value]
        states.each_with_index.map do |state, index|
          move = if index.zero?
                   [ "init", no_picks, model.step("init", {}) ] #: move
                 else
                   rules.lazy.flat_map { model.moves(_1) }.find { Model.plain(_1[2]) == state }
                 end
          unless move && Model.plain(move[2]) == state
            raise Unsupported, "quint: the model does not reach state #{index} of Apalache's counterexample, " \
                               "#{Agreement.show(state)}; the model and Apalache read the spec differently"
          end

          model.enter(move[2])
          move
        end
      end

      # Raises ArgumentError when +step+ names no action without parameters, or
      # +reach+ or +violate+ no predicate. quint finds that out only while it
      # runs, and its two evaluators each say "Expected boolean" in words of
      # their own. A name the module does not declare may be one it imports,
      # which this IR does not hold, so the check it returns reads quint's
      # output for a name quint did not find either.
      #
      # @rbs path: String
      # @rbs main: String?
      # @rbs step: String
      # @rbs reach: String?
      # @rbs violate: String?
      # @rbs return: ^(String output) -> void
      def runnable!(path, main:, step:, reach:, violate:)
        ir = compile(path, main:)
        declarations = ir.fetch("modules").find { _1["name"] == ir["main"] }.fetch("declarations")
        kinds = declarations.select { _1["name"] }.to_h { [ _1["name"], kind_of(_1, ir.fetch("types")) ] }
        wanted = { "step" => [ step, "an action" ], "reach" => [ reach, "a predicate" ], "violate" => [ violate, "a predicate" ] } #: Hash[String, [String?, String]]
        wanted.each do |argument, (name, kind)|
          misnamed(argument, name, "#{kinds[name]} of #{ir['main']}", kind, kinds) if kinds.key?(name) && kinds[name] != kind
        end
        lambda do |output|
          unfound = output[/\[QNT404\] Name '(.+)' not found/, 1]
          Agreement.refuse(without_init(ir["main"])) if unfound == "init"
          argument, (name, kind) = wanted.find { |_, (wanted_name)| wanted_name == unfound } if unfound
          misnamed(argument, name, "which #{ir['main']} neither declares nor imports", kind, kinds) if argument
        end
      end

      # Raises ArgumentError: +argument+ names +name+, which is +what+, and
      # takes a declaration of +kind+. +kinds+ holds the kind of each name of
      # the module, so the message lists the names that fit.
      #
      # @rbs argument: String
      # @rbs name: String?
      # @rbs what: String
      # @rbs kind: String
      # @rbs kinds: Hash[String, String]
      # @rbs return: bot
      def misnamed(argument, name, what, kind, kinds)
        such_as = kinds.select { |of_name, of| of == kind && of_name != "init" && !of_name.start_with?("q::") }.keys.sort.join(", ")
        Agreement.refuse "quint: #{argument} names #{name}, #{what}; #{argument} takes #{TAKES.fetch(kind)}, such as #{such_as}"
      end

      # Quint's own --init could name another action, but a trace names its
      # first step after that action, the model and the machine step through
      # init, and a driver reads init: one name keeps the four alike.
      #
      # @rbs main: String
      # @rbs return: String
      def without_init(main)
        "quint: #{main} neither declares nor imports an action named init; quint_driver starts every trace " \
          "and every model at init, so declare `action init = ...` with what starts #{main}"
      end

      # What a declaration is, as a step, a reach, a violate, or an invariant
      # has to tell: a variant quint declares as a val, or as a def when it
      # carries a value. A val and a def without parameters both read as a
      # value: the keyword changes nothing any of them needs.
      #
      # @rbs declaration: ir
      # @rbs types: Hash[String, ir]
      # @rbs return: String
      def kind_of(declaration, types)
        expr = declaration["expr"] || {}
        lambda = expr["kind"] == "lambda"
        type = types.dig(declaration["id"].to_s, "type", "kind")
        case
        when declaration["kind"] == "var" then "a variable"
        when declaration["kind"] == "const" then "a constant"
        when declaration["kind"] != "def" then "a type"
        when (lambda ? expr["expr"] : expr)["opcode"] == "variant" then "a case of a sum type"
        when declaration["qualifier"] == "action" then lambda ? "an action with parameters" : "an action"
        when declaration["qualifier"] == "run" then "a run"
        when declaration["qualifier"] == "temporal" then "a temporal formula"
        when lambda then "a def with parameters"
        when type == "bool" then "a predicate"
        else "#{type.match?(/\A[aeiou]/) ? 'an' : 'a'} #{type} value"
        end
      end

      # The call that writes the same traces again, with the spec named as
      # raised in names a frame.
      #
      # @rbs method: String
      # @rbs path: String
      # @rbs *names: String
      # @rbs **options: (String | Integer)?
      # @rbs return: String
      def call(method, path, *names, **options)
        arguments = [ Agreement.relative(File.expand_path(path)), *names ].map(&:inspect)
        "Quint.#{method}(#{[ *arguments, *options.compact.map { "#{_1}: #{_2.inspect}" } ].join(', ')})"
      end

      # The trace files go with their directory, so a replay's failure names
      # its trace by +seed+ and +written_by+, the call that writes it again,
      # instead of by its path. A check of every path takes no seed.
      #
      # @rbs traces: Array[String]
      # @rbs seed: (String | Integer)?
      # @rbs written_by: String
      # @rbs &: (String trace) -> void
      # @rbs return: Array[String]
      def yield_traces(traces, seed:, written_by:)
        traces.each do |trace|
          @written[trace] = { seed:, written_by: }
          yield trace
        rescue NamedTrace => failure
          named = failure #: named
          name_trace(named, trace)
          raise
        ensure
          @written.delete(trace)
        end
      end

      # Names +trace+ on a +failure+ that names none and, while a simulate or
      # test block is yielding it, the seed and the call that write it again.
      # It keeps its class and cause, and leaves quint_driver's frames out of its
      # backtrace, as Agreement.outside says. Trace.replay calls it too, so
      # a block that rescues a replay's failure reads what the caller of
      # simulate reads.
      #
      # @rbs failure: named
      # @rbs trace: String
      # @rbs return: named
      def name_trace(failure, trace)
        failure.send(:name_trace, trace, **@written[trace].to_h) unless failure.trace
        Agreement.lead_outside(failure)
      end

      # What `quint run --mbt` sends the evaluator for this call, or nil when
      # +step+ is no action of the module or +reach+ or +violate+ no definition
      # of it, so `quint run` reports it.
      #
      # @rbs path: String
      # @rbs traces: Integer
      # @rbs max_steps: Integer
      # @rbs seed: String | Integer
      # @rbs main: String?
      # @rbs step: String
      # @rbs reach: String?
      # @rbs violate: String?
      # @rbs return: evaluator_input?
      def evaluator_input(path, traces:, max_steps:, seed:, main:, step:, reach:, violate:)
        ir = compile(path, main:)
        declarations = ir.fetch("modules").find { _1["name"] == ir["main"] }&.fetch("declarations") || []
        table = ir.fetch("table").dup
        id = table.keys.map(&:to_i).max.to_i
        # quint parses --init and --step into name nodes with fresh ids, and
        # the table resolves each id to the action.
        named = %w[init].push(step).map do |action|
          definition = declarations.find { _1["kind"] == "def" && _1["qualifier"] == "action" && _1["name"] == action } or return
          table[(id += 1).to_s] = definition
          { "id" => id, "kind" => "name", "name" => action }
        end
        invariant = if reach || violate
                      name = reach || violate #: String
                      table[(id += 1).to_s] = declarations.find { _1["kind"] == "def" && _1["name"] == name } || return
                      reach ? { id: id + 1, kind: "app", opcode: "not", args: [ { id:, kind: "name", name: } ] } : { id:, kind: "name", name: }
                    else
                      { id: id + 1, kind: "bool", value: true }
                    end
        number = Integer(seed.to_s, exception: false) or failed "quint: the seed #{seed.inspect} is not an integer"
        { parsed: { modules: ir["modules"], table:, main: ir["main"], init: named[0], step: named[1],
                    invariants: [ invariant ], witnesses: [] },
          source: path, nruns: traces, nsteps: max_steps, ntraces: traces, nthreads: [ traces, Etc.nprocessors ].min,
          seed: number, mbt: true, verbosity: 0 }
      end

      # Writes each trace the evaluator returns as quint would: trace_0.itf.json
      # onwards, in the order it returns them.
      #
      # @rbs evaluator: String
      # @rbs input: evaluator_input
      # @rbs dir: String
      # @rbs return: void
      def write_traces(evaluator, input, dir)
        output, errors, status = begin
          Open3.capture3(evaluator, "simulate-from-stdin", stdin_data: JSON.generate(input))
        rescue SystemCallError => error
          failed "quint: cannot run the Rust evaluator #{evaluator}; set QUINT_EVALUATOR to it, or to an empty string to simulate through `quint run` (#{error.message})"
        end
        failed "quint: the Rust evaluator #{evaluator} failed:\n#{errors}" unless status.success?

        result = begin
          JSON.parse(output.lines.reverse.find { _1.start_with?("{") }.to_s)
        rescue JSON::ParserError
        end
        unless result.is_a?(Hash) && result["bestTraces"].is_a?(Array) && result["bestTraces"].all? { _1["states"].is_a?(Hash) }
          failed "quint: the Rust evaluator #{evaluator} answered in a format quint_driver does not read; " \
                             "it reads the #{EVALUATOR_VERSION} evaluator quint 0.33.0 runs. Set QUINT_EVALUATOR to that " \
                             "evaluator, or to an empty string to simulate through `quint run`"
        end
        # A violation is only possible when simulate asks to reach or to
        # violate a definition.
        unless %w[ok violation].include?(result["status"])
          failed "quint run failed:\n#{result.fetch('errors', []).map { "Error [#{_1['code']}]: #{_1['message']}" }.join("\n")}"
        end

        result["bestTraces"].each_with_index { |trace, index| File.write(File.join(dir, "trace_#{index}.itf.json"), JSON.generate(trace["states"])) }
      end

      # QUINT is a shell command, such as `npx --yes ...`, so the line runs
      # through a shell, and each word after it is quoted: an app's folder can
      # have a space in its name. +stdout+ is a file quint's output goes into,
      # and +chdir+ the directory quint starts in.
      #
      # The words are strings and numbers, such as --max-steps 20. Shellwords
      # turns each into a string itself, which its RBS does not allow for, so
      # they are made strings here first.
      #
      # @rbs *words: String | Integer
      # @rbs stdout: String?
      # @rbs chdir: String
      # @rbs return: [String, Process::Status]
      def capture(*words, stdout: nil, chdir: Dir.pwd)
        line = "#{command} #{Shellwords.join(words.map(&:to_s))}#{" > #{Shellwords.escape(stdout)}" if stdout}"
        output, status = Open3.capture2e(line, chdir:)
        # Only npm prefixes its lines with "npm error", so these mean npx did
        # not get as far as running quint.
        fetch = output[/^npm (?:error|ERR!) code .*/] if !status.success? && !ENV.key?("QUINT")
        failed "quint: QUINT is unset, and `#{command}` could not fetch quint (#{fetch}); install quint and set QUINT to its command" if fetch

        [ output, status ]
      rescue SystemCallError => error
        failed "quint: cannot run `#{command}`; set QUINT to the quint command (#{error.message})"
      end

      # A failure of quint's, raised from the caller's line: the spec is the
      # caller's, so its frame leads, as a refused argument's does.
      #
      # @rbs message: String
      # @rbs return: bot
      def failed(message) = Agreement.refuse(message, QuintFailed)
    end
  end
end
