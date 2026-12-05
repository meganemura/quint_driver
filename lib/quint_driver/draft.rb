# rbs_inline: enabled

require "fileutils"
require "prism"

module QuintDriver
  # Writes a first spec, driver and example for one ActiveRecord model, so
  # an agent starts from a loop that runs instead of a blank spec. The draft
  # claims nothing about the code: each action leaves every variable as it
  # was, behind a guard that is a TODO, so the example's first run fails
  # with a Mismatch that names what the code changed. The agent writes that
  # change into the action and runs it again until the two agree.
  #
  # It reads the model as the loaded app resolved it, through ActiveRecord's
  # reflection, and the bodies of its methods with Prism. Reading db/schema.rb
  # and app/models as text would mean redoing what Rails resolves: table
  # names, enums, the constant an inclusion names, whether a belongs_to may
  # be nil. Only Draft.boot loads the app, so this file needs no Rails.
  module Draft
    # The model's records the driver creates, by name: two, so a Mismatch
    # shows which record an action changed and which it left.
    RECORDS = %w[r1 r2].freeze #: Array[String]

    # Columns Rails writes on every save, which no action of the spec decides.
    TIMESTAMPS = %w[created_at updated_at].freeze #: Array[String]

    # Quint's keywords and built-in operators, which quint refuses as the
    # name of a variable, an action or a pick.
    RESERVED = %w[
      action all and any as assume bool const def else export false from if iff implies import int match module
      nondet not or pure run str temporal true type val var
      Bool Int Nat Set Map List Tup Rec actionAll actionAny allLists allListsUpTo always append applyTo assert
      assign chooseSome concat contains cross difference enabled eq eventually exclude exists expect fail field
      fieldNames fields filter flatten fold foldl foldr forall get getOnlyElement head iadd idiv igt igte ilt ilte
      imod imul in indices intersect ipow isFinite isub item ite iuminus keys leadsTo length map mapBy matchVariant
      mustChange neq next nth of oneOf orKeep powerset put range replaceAt reps select set setBy setOfMaps setToMap
      size slice strongFair subseteq tail then to tuples union variant weakFair with
    ].to_set.freeze #: Set[String]

    # A column of the model's table, its default cast as the model reads it.
    Column = Data.define(
      :name, #: String
      :type, #: String
      :null, #: bool
      :default #: untyped
    )

    # A belongs_to of the model: its name, its column, and the model it names.
    Reference = Data.define(
      :name, #: String
      :foreign_key, #: String
      :class_name #: String
    )

    # A public method of the model that writes, the parameters a caller must
    # pass, as [:req, name] or [:keyreq, name], and the calls it makes
    # outside the app, as [constant, method].
    Writer = Data.define(
      :name, #: String
      :parameters, #: Array[[Symbol, String]]
      :calls #: Array[[String, String]]
    )

    # What the draft reads of a model. +choices+ holds the values an enum or
    # an inclusion validation allows, by column; +required+ and +unique+ name
    # the columns a presence or a uniqueness validation checks, a belongs_to
    # by its column. +outside+ holds each call any method of the model makes
    # on a constant of the app that is no model, such as a service's client,
    # as [constant, method].
    Model = Data.define(
      :name, #: String
      :columns, #: Array[Column]
      :choices, #: Hash[String, Array[plain]]
      :required, #: Array[String]
      :unique, #: Array[String]
      :references, #: Array[Reference]
      :writers, #: Array[Writer]
      :outside #: Array[[String, String]]
    )

    # A variable of the spec: one column, as a map from each record's name
    # to a small value. +values+ are the values a pick of it takes, and
    # +initial+ its value on each record the driver creates. +read+ is the
    # Ruby that reads it from `record`, and +write+ the Ruby argument that
    # sets it, with %s for the value. +required+ says the driver sets it to
    # create a record.
    Variable = Data.define(
      :name, #: String
      :column, #: String
      :type, #: String
      :values, #: Array[plain]
      :initial, #: Array[plain]
      :note, #: String
      :read, #: String
      :write, #: String
      :required, #: bool
      :reference #: Reference?
    )

    # A pick of an action: its name, its Quint type, the set it is drawn
    # from, a TODO when that set is a guess, and the Ruby that passes it on.
    Pick = Data.define(
      :name, #: String
      :type, #: String
      :set, #: String
      :todo, #: String?
      :ruby #: String
    )

    # An action of the spec: its name, the comment above it, what its guard
    # is about, the Ruby it runs on the record the pick r names, and its
    # other picks.
    Action = Data.define(
      :name, #: String
      :comment, #: String
      :runs, #: String
      :call, #: String
      :picks #: Array[Pick]
    )

    # Boots the app at +root+, reads the model +name+, and writes its draft
    # with RSpec when the app has a spec folder and with Minitest when it
    # has none. Returns the paths it wrote.
    #
    # @rbs root: String
    # @rbs name: String
    # @rbs return: Array[String]
    def self.run(root, name)
      boot(root)
      helper = if !File.directory?(File.join(root, "spec")) then "test_helper"
               elsif File.exist?(File.join(root, "spec/rails_helper.rb")) then "rails_helper"
               else "spec_helper"
               end
      write(root, files(read(name, root), helper:, read: ->(other) { read(other, root) }))
    end

    # Loads the Rails app at +root+ in the test environment, and loads the
    # test database's schema as the app's specs do, since a model reads its
    # columns from the database.
    #
    # @rbs root: String
    # @rbs return: void
    def self.boot(root)
      environment = File.expand_path("config/environment.rb", root)
      Agreement.refuse "quint: draft runs in a Rails app's root; #{File.expand_path(root)} has no config/environment.rb" unless File.file?(environment)

      ENV["RAILS_ENV"] ||= "test"
      require environment
      # The constant exists once the app has loaded Rails.
      Object.const_get("ActiveRecord::Migration").maintain_test_schema!
    end

    # The model named +name+, as the loaded app at +root+ defines it.
    #
    # @rbs name: String
    # @rbs root: String
    # @rbs return: Model
    def self.read(name, root)
      model = begin
        Object.const_get(name) #: untyped
      rescue NameError
        Agreement.refuse "quint: the app defines no #{name}; draft takes a model's class name, such as Parcel"
      end
      Agreement.refuse "quint: #{name} is no ActiveRecord model with a table" unless model.respond_to?(:columns) && !model.abstract_class?

      required, unique = [], [] #: [Array[String], Array[String]]
      choices = model.defined_enums.transform_values(&:keys) #: Hash[String, Array[plain]]
      model.validators.each do |validator|
        validator.attributes.each do |attribute|
          association = model.reflect_on_association(attribute)
          column = association&.belongs_to? ? association.foreign_key.to_s : attribute.to_s
          case validator.kind
          when :presence then required << column
          when :uniqueness then unique << column
          when :inclusion
            allowed = validator.options[:in]
            choices[column] ||= allowed.to_a.map { _1.is_a?(Symbol) ? _1.to_s : _1 } if allowed.is_a?(Enumerable)
          end
        end
      end
      references = model.reflect_on_all_associations(:belongs_to).reject(&:polymorphic?).map do |association|
        Reference.new(association.name.to_s, association.foreign_key.to_s, association.class_name)
      end
      columns = model.columns.reject { _1.name == model.primary_key }
                     .map { Column.new(_1.name, _1.type.to_s, _1.null, model.column_defaults[_1.name]) }
      root = File.join(File.realpath(root), "")
      calls = calls(model, root)
      Model.new(name, columns, choices, required.uniq, unique.uniq, references, writers(model, root, calls), calls.values.flatten(1).uniq)
    end

    # The variables of the spec for +model+'s columns, its timestamps left
    # out, each with a value for each of +records+, by name and number. A
    # column maps to a small domain: the values an enum or inclusion allows;
    # true or false for a boolean, and for a time, which is set or not; the
    # name of a record the driver created for a foreign key, "" for none;
    # and for any other string or number, a value per record that presence
    # and uniqueness accept, its picks a TODO.
    #
    # @rbs model: Model
    # @rbs records: Hash[String, Integer]
    # @rbs return: Array[Variable]
    def self.variables(model, records = RECORDS.each_with_index.to_h { [ _1, _2 + 1 ] })
      model.columns.reject { TIMESTAMPS.include?(_1.name) }.map do |column|
        name = column.name
        reference = model.references.find { _1.foreign_key == name }
        allowed = model.choices.fetch(name, nil)
        required = !column.null && column.default.nil? || model.required.include?(name)
        traits = [ column.type, ("present" if required), ("unique" if model.unique.include?(name)) ].compact.join(", ")
        type, values, initial, note, read, write =
          if reference
            others = records.each_with_index.map { "#{reference.name}#{_2 + 1}" }
            [ "str", required ? others : [ "", *others ], required ? others : records.map { "" },
              "the #{reference.name}, by the driver's name#{'; "" for none' unless required}",
              "name_of(record.#{reference.name})", "#{reference.name}: @records[%s]" ]
          elsif allowed
            type = allowed.all?(Integer) ? "int" : "str"
            values = type == "int" ? allowed : allowed.map(&:to_s)
            start = if values.include?(column.default) then column.default
                    elsif required then values.first
                    else type == "int" ? 0 : ""
                    end
            [ type, values, records.map { start }, "one of #{values.join(', ')}",
              "record.#{name}.#{type == 'int' ? 'to_i' : 'to_s'}", "#{name}: %s" ]
          elsif column.type == "boolean"
            [ "bool", [ false, true ], records.map { column.default == true }, "boolean", "record.#{name} == true", "#{name}: %s" ]
          elsif %w[datetime date time timestamp timestamptz].include?(column.type)
            [ "bool", [ false, true ], records.map { required || !column.default.nil? }, "#{column.type}: set or not",
              "!record.#{name}.nil?", "#{name}: (Time.current if %s)" ]
          elsif %w[integer bigint].include?(column.type)
            [ "int", [ 0, 1 ], records.map { |_, number| required ? number : column.default.to_i },
              "#{traits}; TODO: the values that matter", "record.#{name}.to_i", "#{name}: %s" ]
          else
            [ "str", [ "", "TODO" ], records.map { |record, _| required ? record : column.default.to_s },
              "#{traits}; TODO: the values that matter", "record.#{name}.to_s", "#{name}: %s" ]
          end
        Variable.new(quint_name(name), name, type, values, initial, note, read, write, required, reference)
      end
    end

    # The spec, the driver and the example for +model+, by path under the
    # app's root. The example requires +helper+: with test_helper it is a
    # Minitest test under test/quint, and otherwise an RSpec example under
    # spec/quint. +read+ reads a model the driver creates records of, such
    # as the one a belongs_to names.
    #
    # @rbs model: Model
    # @rbs helper: String
    # @rbs read: ^(String) -> Model
    # @rbs return: Hash[String, String]
    def self.files(model, helper:, read:)
      variables = variables(model)
      Agreement.refuse "quint: #{model.name} has no column the draft reads besides its id and timestamps" if variables.empty?

      file = model.name.gsub("::", "_").gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      minitest = helper == "test_helper"
      dir = minitest ? "test/quint" : "spec/quint"
      example = "#{dir}/#{file}#{minitest ? '_test' : '_spec'}.rb"
      actions = actions(model, variables)
      { "#{dir}/#{file}.qnt" => spec(model, file, command(example), variables, actions),
        "#{dir}/#{file}_driver.rb" => driver(model, "#{dir}/#{file}.qnt", variables, actions, read),
        example => minitest ? minitest(model, dir, file) : rspec(model, dir, file, helper) }
    end

    # Writes +files+ under +root+, none over a file that exists, and returns
    # their paths.
    #
    # @rbs root: String
    # @rbs files: Hash[String, String]
    # @rbs return: Array[String]
    def self.write(root, files)
      taken = files.keys.select { File.exist?(File.join(root, _1)) }
      if taken.any?
        Agreement.refuse "quint: #{taken.join(' and ')} #{taken.one? ? 'exists' : 'exist'}; draft writes only new files, " \
                         "so move #{taken.one? ? 'it' : 'them'} away first"
      end

      files.each do |path, text|
        FileUtils.mkdir_p(File.dirname(File.join(root, path)))
        File.write(File.join(root, path), text)
      end
      files.keys
    end

    # The command that runs the example at +path+ from the app's root.
    #
    # @rbs path: String
    # @rbs return: String
    def self.command(path) = path.end_with?("_test.rb") ? "bin/rails test #{path}" : "bundle exec rspec #{path}"

    # One action per method of +model+ that writes, or, for a model with
    # none, one that updates each column, standing for the callers.
    #
    # @rbs model: Model
    # @rbs variables: Array[Variable]
    # @rbs return: Array[Action]
    def self.actions(model, variables)
      variable_names = variables.to_set(&:name) << "r"
      pick_name = ->(name) { variable_names.include?(name) || RESERVED.include?(name) ? "#{name}_" : name }
      taken = variable_names.dup
      action_name = lambda do |name|
        name += "_" while taken.include?(name)
        taken << name
        name
      end
      if model.writers.empty?
        return variables.map do |variable|
          value = pick_name.("value")
          Action.new(action_name.("update_#{variable.column}"),
                     "Stands for a caller's #{model.name}#update(#{variable.column}: ...), as #{model.name} has no method that writes.",
                     "a caller updates #{variable.column}", "update(#{format(variable.write, "picks[#{value.dump}]")})",
                     [ Pick.new(value, variable.type, set(variable), nil, "") ])
        end
      end

      model.writers.map do |writer|
        picks = writer.parameters.map do |kind, parameter|
          name = pick_name.(parameter)
          reference = model.references.find { _1.name == parameter }
          variable = variables.find { _1.column == parameter }
          ruby = reference ? "@records[picks[#{name.dump}]]" : "picks[#{name.dump}]"
          ruby = "#{parameter}: #{ruby}" if kind == :keyreq
          if reference then Pick.new(name, "str", records_of(reference), nil, ruby)
          elsif variable then Pick.new(name, variable.type, set(variable), nil, ruby)
          else Pick.new(name, "int", "Set(0, 1)", "TODO: the values #{parameter} takes", ruby)
          end
        end
        signature = "#{writer.name}#{"(#{writer.parameters.map(&:last).join(', ')})" if writer.parameters.any?}"
        calls = writer.calls.empty? ? "" : " It calls #{writer.calls.map { _1.join('.') }.join(' and ')}."
        Action.new(action_name.(quint_name(writer.name.delete_suffix("!"))), "#{model.name}##{signature}.#{calls}",
                   "the code runs #{writer.name}", "#{writer.name}#{"(#{picks.map(&:ruby).join(', ')})" if picks.any?}", picks)
      end
    end

    # @rbs model: Model
    # @rbs file: String
    # @rbs command: String
    # @rbs variables: Array[Variable]
    # @rbs actions: Array[Action]
    # @rbs return: String
    def self.spec(model, file, command, variables, actions)
      others = variables.filter_map(&:reference).flat_map do |reference|
        names = (1..RECORDS.size).map { "#{reference.name}#{_1}".dump }
        [ "  // The #{reference.class_name} records the driver creates for #{reference.name}.",
          "  pure val #{records_of(reference)} = Set(#{names.join(', ')})" ]
      end
      width = variables.map { "  var #{_1.name}: str -> #{_1.type}".size }.max.to_i
      declared = variables.map { "  var #{_1.name}: str -> #{_1.type}".ljust(width) + "  // #{_1.note}" }
      unchanged = variables.map { "    #{_1.name}' = #{_1.name}," }
      bodies = actions.flat_map do |action|
        parameters = [ "r: str", *action.picks.map { "#{_1.name}: #{_1.type}" } ]
        [ "", "  // #{action.comment}", "  action #{action.name}(#{parameters.join(', ')}): bool = all {",
          "    true, // TODO: the condition under which #{action.runs}", *unchanged, "  }" ]
      end
      arms = actions.flat_map do |action|
        [ "    nondet r = RECORDS.oneOf()", *action.picks.map { "    nondet #{_1.name} = #{_1.set}.oneOf()#{" // #{_1.todo}" if _1.todo}" },
          "    #{action.name}(#{[ 'r', *action.picks.map(&:name) ].join(', ')}),"]
      end
      header = <<~QNT
        // A draft of a spec of #{model.name}, from `quint_driver draft #{model.name}`.
        // It says nothing true yet: each action leaves every variable as it
        // was, behind a guard that is a TODO. Run `#{command}`.
        // A Mismatch names a variable the code changed, with the spec's value
        // and the code's: write that change into the action, then run it
        // again. A step that raised in the app's code asks for a guard. When
        // the example passes, write what you expect as boolean vals; the
        // example checks each one on every path with Quint.verify.
      QNT
      header + [ "module #{file} {", "  // The #{model.name} records the driver creates.", "  pure val RECORDS = Set(#{RECORDS.map(&:dump).join(', ')})",
                 *others, "", *declared, "", "  action init = all {", *variables.map { "    #{_1.name}' = #{initial(_1)}," }, "  }",
                 *bodies, "", "  action step = any {", *arms, "  }", "}", "" ].join("\n")
    end

    # @rbs model: Model
    # @rbs qnt: String
    # @rbs variables: Array[Variable]
    # @rbs actions: Array[Action]
    # @rbs read: ^(String) -> Model
    # @rbs return: String
    def self.driver(model, qnt, variables, actions, read)
      numbers = RECORDS.each_with_index.to_h { [ _1, _2 + 1 ] }
      created = variables.filter_map(&:reference).flat_map do |reference|
        (1..RECORDS.size).flat_map { other(read.(reference.class_name), "#{reference.name}#{_1}", numbers, read) }
      end
      created += RECORDS.each_with_index.map do |record, index|
        set = variables.select(&:required).map { format(_1.write, _1.initial[index].inspect) }
        create(model, record, set)
      end
      stand_in = model.outside.empty? ? "" : <<~RUBY.gsub(/^(?=.)/, "  ")

        # Stands in for what #{model.name} calls outside the app: the example sends
        # #{model.outside.map { _1.join('.') }.join(' and ')} here, so no step leaves the process.
        # TODO: keep what the spec needs to know of these calls, and answer as they would.
        def outside(call, *args) = nil
      RUBY
      <<~RUBY
        # A draft driver for #{qnt}, from `quint_driver draft #{model.name}`.
        # Each action runs the method of #{model.name} it is named after on the
        # record the pick r names, and state reports each column of #{RECORDS.join(' and ')}
        # as the variable of that name.
        class #{model.name.delete(':')}Driver
          def step(action, picks)
            case action
            when "init"
              @records = {}
        #{created.map { "      #{_1}" }.join("\n")}
        #{actions.map { "    when #{_1.name.dump} then @records[picks[\"r\"]].#{_1.call}" }.join("\n")}
            end
          end

          def state
            records = #{RECORDS.inspect}.to_h { [ _1, @records[_1].reload ] }
            {
        #{variables.map { "      #{_1.name.dump} => records.transform_values { |record| #{_1.read} }," }.join("\n")}
            }
          end
        #{stand_in}
          private
            # The name the driver gave +other+, "" for none.
            def name_of(other) = other.nil? ? "" : @records.key(other) || "\#{other.class.name} \#{other.id}"
        end
      RUBY
    end

    # The lines that create +name+, a record of +model+ that the draft's
    # model points to, after one record of its own for each belongs_to it
    # needs, named after it. Each record takes the next number, so a unique
    # integer column stays unique in each table. A chain that comes back to a
    # model it passed, such as a required parent, would never end.
    #
    # @rbs model: Model
    # @rbs name: String
    # @rbs numbers: Hash[String, Integer]
    # @rbs read: ^(String) -> Model
    # @rbs through: Array[String]
    # @rbs return: Array[String]
    def self.other(model, name, numbers, read, through = [])
      if through.include?(model.name)
        Agreement.refuse "quint: to create a #{through.first}, the draft needs a #{[ *through.drop(1), model.name ].join(' that needs a ')}, " \
                         "and so on without end; give the driver such records by hand"
      end
      numbers[name] = numbers.size + 1
      before = [] #: Array[String]
      set = variables(model, { name => numbers.fetch(name) }).select(&:required).map do |variable|
        reference = variable.reference
        next format(variable.write, variable.initial.first.inspect) unless reference

        needed = "#{name}_#{reference.name}"
        before.concat(other(read.(reference.class_name), needed, numbers, read, [ *through, model.name ]))
        format(variable.write, needed.dump)
      end
      [ *before, create(model, name, set) ]
    end

    # @rbs model: Model
    # @rbs name: String
    # @rbs attributes: Array[String]
    # @rbs return: String
    def self.create(model, name, attributes)
      "@records[#{name.dump}] = #{model.name}.create!#{"(#{attributes.join(', ')})" if attributes.any?}"
    end

    # @rbs model: Model
    # @rbs dir: String
    # @rbs file: String
    # @rbs helper: String
    # @rbs return: String
    def self.rspec(model, dir, file, helper)
      stand_ins = model.outside.empty? ? "" : <<~RUBY.gsub(/^(?=.)/, "  ")

        # #{model.name} calls these outside the app; the driver stands in for them.
        before do
        #{model.outside.map { |constant, method| "  allow(#{constant}).to receive(:#{method}) { |*args| driver.outside(#{"#{constant}.#{method}".dump}, *args) }" }.join("\n")}
        end
      RUBY
      <<~RUBY
        # A draft example for #{dir}/#{file}.qnt, from `quint_driver draft #{model.name}`.
        # Its first run fails; #{file}.qnt says how to read the failure.
        require "#{helper}"
        require "quint_driver"
        require_relative "#{file}_driver"

        RSpec.describe "#{model.name}, held to #{file}.qnt" do
          qnt = Rails.root.join("#{dir}/#{file}.qnt").to_s
          let(:driver) { #{model.name.delete(':')}Driver.new }
        #{stand_ins}
          # Each trace starts from an empty database.
          def rolled_back
            ActiveRecord::Base.transaction(requires_new: true, joinable: false) do
              yield
              raise ActiveRecord::Rollback
            end
          end

          # A Mismatch names what the code changed, which is what to write next, so
          # it comes before a step that raised, which asks for a guard.
          it "does what the spec says on every trace Quint writes" do
            failures = []
            QuintDriver::Quint.simulate(qnt, traces: 20, max_steps: 6, seed: "1") do |path|
              rolled_back { QuintDriver::Trace.replay(path, driver) }
            rescue QuintDriver::Mismatch, QuintDriver::StepRaised => failure
              failures << failure
            end
            raise failures.find { _1.is_a?(QuintDriver::Mismatch) } || failures.first if failures.any?
          end

          it "keeps each expectation on every path of up to 4 steps" do
            spec = QuintDriver::Spec.new(qnt)
            skip "write what you expect as a boolean val in #{file}.qnt" if spec.expectations.empty?
            spec.expectations.each do |expectation|
              QuintDriver::Quint.verify(qnt, invariant: expectation, max_steps: 4, backend: "ruby") do |path|
                rolled_back { QuintDriver::Trace.replay(path, driver, spec:, invariants: [ expectation ]) }
              end
            end
          end
        end
      RUBY
    end

    # Minitest has no partial double in Rails' test helper, so the test puts
    # each stand-in in place of the method itself and puts the method back.
    #
    # @rbs model: Model
    # @rbs dir: String
    # @rbs file: String
    # @rbs return: String
    def self.minitest(model, dir, file)
      stand_ins = model.outside.empty? ? "" : <<~RUBY.gsub(/^(?=.)/, "  ")

        # #{model.name} calls these outside the app; the driver stands in for them.
        setup do
          driver = @driver
          @originals = [ #{model.outside.map { |constant, method| "[ #{constant}, :#{method} ]" }.join(', ')} ].map { |constant, name| [ constant, name, constant.method(name) ] }
          @originals.each { |constant, name, _| constant.define_singleton_method(name) { |*args| driver.outside("\#{constant}.\#{name}", *args) } }
        end

        teardown { @originals.each { |constant, name, original| constant.define_singleton_method(name, original) } }
      RUBY
      <<~RUBY
        # A draft test for #{dir}/#{file}.qnt, from `quint_driver draft #{model.name}`.
        # Its first run fails; #{file}.qnt says how to read the failure.
        require "test_helper"
        require "quint_driver"
        require_relative "#{file}_driver"

        class #{model.name.delete(':')}QuintTest < ActiveSupport::TestCase
          QNT = Rails.root.join("#{dir}/#{file}.qnt").to_s

          setup { @driver = #{model.name.delete(':')}Driver.new }
        #{stand_ins}
          # Each trace starts from an empty database.
          def rolled_back
            ActiveRecord::Base.transaction(requires_new: true, joinable: false) do
              yield
              raise ActiveRecord::Rollback
            end
          end

          # A Mismatch names what the code changed, which is what to write next, so
          # it comes before a step that raised, which asks for a guard.
          test "does what the spec says on every trace Quint writes" do
            failures = []
            QuintDriver::Quint.simulate(QNT, traces: 20, max_steps: 6, seed: "1") do |path|
              rolled_back { QuintDriver::Trace.replay(path, @driver) }
            rescue QuintDriver::Mismatch, QuintDriver::StepRaised => failure
              failures << failure
            end
            raise failures.find { _1.is_a?(QuintDriver::Mismatch) } || failures.first if failures.any?
          end

          test "keeps each expectation on every path of up to 4 steps" do
            spec = QuintDriver::Spec.new(QNT)
            skip "write what you expect as a boolean val in #{file}.qnt" if spec.expectations.empty?
            spec.expectations.each do |expectation|
              QuintDriver::Quint.verify(QNT, invariant: expectation, max_steps: 4, backend: "ruby") do |path|
                rolled_back { QuintDriver::Trace.replay(path, @driver, spec:, invariants: [ expectation ]) }
              end
            end
          end
        end
      RUBY
    end

    # The public methods of +model+ written under +root+ whose body has a
    # line Targets counts as a write, with their +calls+, and the bang
    # methods of its enums.
    #
    # @rbs model: untyped
    # @rbs root: String
    # @rbs calls: Hash[String, Array[[String, String]]]
    # @rbs return: Array[Writer]
    def self.writers(model, root, calls)
      written = model.public_instance_methods(false).sort.filter_map do |name|
        method = model.instance_method(name)
        file, line = method.source_location
        next unless file&.start_with?(root)

        _, code, defs = Targets.send(:read, file) #: Targets::source
        found = defs.find { _1.first == line } or next
        next unless (found.first..found.last).any? { code[_1 - 1].to_s.match?(Targets::WRITE) }

        parameters = method.parameters.filter_map { |kind, parameter| [ kind, parameter.to_s ] if %i[req keyreq].include?(kind) } #: Array[[Symbol, String]]
        Writer.new(name.to_s, parameters, calls.fetch(name.to_s, []))
      end
      # Rails defines an enum's methods in a module of the model's own, which
      # only a private method names. A Rails without it costs the enum's
      # actions, not the draft.
      enums = model.respond_to?(:_enum_methods_module, true) ? model.send(:_enum_methods_module).instance_methods(false).grep(/!\z/).sort : [] #: Array[Symbol]
      written + enums.map { Writer.new(_1.to_s, [], []) }
    end

    # The calls each method of +model+ written under +root+ makes on a
    # constant the app defines under +root+ that is no model, such as
    # LockerApi.register, as [constant, method], by the method's name.
    #
    # @rbs model: untyped
    # @rbs root: String
    # @rbs return: Hash[String, Array[[String, String]]]
    def self.calls(model, root)
      names = model.instance_methods(false) + model.private_instance_methods(false) #: Array[Symbol]
      names.to_h do |name|
        file, line = model.instance_method(name).source_location
        found = [] #: Array[[String, String]]
        nodes = file&.start_with?(root) ? [ Prism.parse_file(file).value ] : [] #: Array[Prism::Node]
        # Down to the def that starts on the method's line, then through it.
        while (node = nodes.shift)
          break nodes = node.compact_child_nodes if node.is_a?(Prism::DefNode) && node.location.start_line == line

          nodes.concat(node.compact_child_nodes)
        end
        while (node = nodes.shift)
          nodes.concat(node.compact_child_nodes)
          next unless node.is_a?(Prism::CallNode)

          receiver = node.receiver
          next unless receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)

          constant = begin
            model.const_get(receiver.slice.delete_prefix("::")) #: untyped
          rescue NameError
            next
          end
          next unless constant.is_a?(Module) && constant.name && !constant.respond_to?(:columns)

          source, = Object.const_source_location(constant.name)
          found |= [ [ constant.name, node.name.to_s ] ] if source&.start_with?(root)
        end
        [ name.to_s, found ]
      end
    end

    # @rbs reference: Reference
    # @rbs return: String
    def self.records_of(reference) = "#{reference.name.upcase}_RECORDS"

    # @rbs variable: Variable
    # @rbs return: String
    def self.set(variable)
      reference = variable.reference
      reference ? records_of(reference) : "Set(#{variable.values.map { literal(_1) }.join(', ')})"
    end

    # @rbs variable: Variable
    # @rbs return: String
    def self.initial(variable)
      values = variable.initial
      return "RECORDS.mapBy(_ => #{literal(values.first)})" if values.uniq.size == 1

      "Map(#{RECORDS.zip(values).map { |record, value| "#{record.dump} -> #{literal(value)}" }.join(', ')})"
    end

    # @rbs value: plain
    # @rbs return: String
    def self.literal(value) = value.is_a?(String) ? value.dump : value.to_s

    # @rbs name: String
    # @rbs return: String
    def self.quint_name(name) = RESERVED.include?(name) ? "#{name}_" : name

    private_class_method :actions, :spec, :driver, :other, :create, :rspec, :minitest, :writers, :calls,
                         :records_of, :set, :initial, :literal, :quint_name
  end
end
