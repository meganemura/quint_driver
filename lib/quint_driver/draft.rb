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
  #
  # With page_cache:, the draft holds the model's cached page and the jobs
  # that refill it instead of its columns: a page each record has or not,
  # fresh or stale, a job that names the record waiting or not, and a page
  # that still renders or not. Reading a page and running a queue is the
  # same for every app, so view and drain say what they do; each request
  # the routes send to the record starts as changing nothing.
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

    # A route of the app: its verb, its path with the optional parts left
    # out, such as (.:format), and the controller action it reaches, as
    # ProductsController#update.
    Route = Data.define(
      :verb, #: String
      :path, #: String
      :handler #: String
    )

    # A request that may change what a cached page shows: the name of its
    # action in the spec, its route, the Ruby string that builds its path
    # for `record`, and the lines its controller action reaches that cache a
    # page or queue a job.
    Request = Data.define(
      :name, #: String
      :route, #: Route
      :path, #: String
      :hits #: Array[Targets::Hit]
    )

    # What the page-cache draft reads of an app: the model, the route of the
    # model's page, the Ruby string that builds the page's path for `record`,
    # and the requests that may change the page.
    Page = Data.define(
      :model, #: Model
      :route, #: Route
      :path, #: String
      :requests #: Array[Request]
    )

    # A line that queues a job, the one kind of deferred work that can write
    # a page again; a mail or a commit hook cannot.
    JOB = /\b(perform_later|perform_all_later|perform_async|perform_in|perform_at)\b/ #: Regexp

    # Boots the app at +root+, reads the model +name+, and writes its draft
    # with RSpec when the app has a spec folder and with Minitest when it
    # has none; with +page_cache+, the draft of its cached page. Returns the
    # paths it wrote.
    #
    # @rbs root: String
    # @rbs name: String
    # @rbs page_cache: bool
    # @rbs return: Array[String]
    def self.run(root, name, page_cache: false)
      boot(root)
      helper = if !File.directory?(File.join(root, "spec")) then "test_helper"
               elsif File.exist?(File.join(root, "spec/rails_helper.rb")) then "rails_helper"
               else "spec_helper"
               end
      other = ->(model) { read(model, root) }
      write(root, page_cache ? page_files(page(name, root), helper:, read: other) : files(read(name, root), helper:, read: other))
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
          # A format, or a length with a floor, refuses nil unless it says
          # so, and an app's own checks of the value then read it as set.
          when :format, :length
            floor = validator.kind == :format || validator.options.values_at(:minimum, :is, :in, :within).any?
            required << column if floor && !validator.options[:allow_nil] && !validator.options[:allow_blank]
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

    # The page of the model +name+ as the loaded app at +root+ routes it, a
    # GET to its controller's show, and each request that may change what
    # the page shows: one whose path names a record of the model, or whose
    # controller action reaches a line Targets marks as a cache, or as
    # deferred work that queues a job. The draft reads the page where
    # caches_page writes it, so an app with no page_cache_directory is
    # refused.
    #
    # @rbs name: String
    # @rbs root: String
    # @rbs return: Page
    def self.page(name, root)
      model = read(name, root)
      unless Object.const_get("ActionController::Base").respond_to?(:page_cache_directory)
        Agreement.refuse "quint: draft --page-cache holds the pages caches_page writes under ActionController::Base.page_cache_directory, " \
                         "and this app has no page_cache_directory"
      end

      naming = Object.const_get(name).model_name #: untyped
      shows = naming.collection.to_s
      inflector = Object.const_get("ActiveSupport::Inflector") #: untyped
      app = Object.const_get("Rails").application #: untyped
      # Each route as [route, its controller's path, its action, its controller's class].
      routes = app.routes.routes.filter_map do |route|
        controller, action = route.defaults.values_at(:controller, :action)
        verb = route.verb.to_s.split("|").first.to_s
        next if controller.nil? || action.nil? || verb.empty?

        path = +route.path.spec.to_s
        nil while path.gsub!(/\([^()]*\)/, "")
        handler = "#{inflector.camelize(controller.to_s)}Controller"
        [ Route.new(verb, path, "#{handler}##{action}"), controller.to_s, action.to_s, inflector.safe_constantize(handler) ]
      end.uniq { |route, *| route.handler } #: Array[[Route, String, String, untyped]]
      shown = routes.find { |route, controller, action| route.verb == "GET" && controller == shows && action == "show" }
      Agreement.refuse "quint: no GET route reaches #{shows}#show, the page of a #{name} that draft --page-cache holds" unless shown

      root = File.join(File.realpath(root), "")
      hits = Targets.scan(root).select { _1.kind == "cache" || _1.kind == "deferred" && _1.code.match?(JOB) }
      ids = [ "#{naming.singular_route_key}_id" ]
      taken = %w[page queued gone changed r view drain init step].to_set
      requests = routes.filter_map do |route, controller, action, klass|
        next if %w[GET HEAD].include?(route.verb)

        names = controller == shows ? [ "id", *ids ] : ids
        reached = reached(klass, action, root, hits)
        next unless reached.any? || route.path.match?(/:(#{names.join('|')})\b/)

        name = quint_name("#{action}_#{inflector.singularize(controller.split('/').last)}")
        name += "_" while taken.include?(name)
        taken << name
        Request.new(name, route, path_code(route.path, names), reached)
      end
      Page.new(model, shown.first, path_code(shown.first.path, [ "id" ]), requests)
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

      file = file_name(model)
      minitest = helper == "test_helper"
      dir = minitest ? "test/quint" : "spec/quint"
      example = "#{dir}/#{file}#{minitest ? '_test' : '_spec'}.rb"
      actions = actions(model, variables)
      from = "quint_driver draft #{model.name}"
      driver = "#{model.name.delete(':')}Driver"
      about = model.name
      { "#{dir}/#{file}.qnt" => spec(model, file, command(example), variables, actions),
        "#{dir}/#{file}_driver.rb" => driver(model, "#{dir}/#{file}.qnt", variables, actions, read),
        example => if minitest then minitest(from:, driver:, dir:, file:, setup: minitest_stand_ins(model))
                   else rspec(from:, about:, driver:, dir:, file:, helper:, setup: rspec_stand_ins(model))
                   end }
    end

    # The spec, the driver and the example for +page+, by path under the
    # app's root, as files writes them for a model: the example and its
    # loop are the same, with page caching turned on around it.
    #
    # @rbs page: Page
    # @rbs helper: String
    # @rbs read: ^(String) -> Model
    # @rbs return: Hash[String, String]
    def self.page_files(page, helper:, read:)
      model = page.model
      file = "#{file_name(model)}_page"
      minitest = helper == "test_helper"
      dir = minitest ? "test/quint" : "spec/quint"
      example = "#{dir}/#{file}#{minitest ? '_test' : '_spec'}.rb"
      from = "quint_driver draft #{model.name} --page-cache"
      driver = "#{model.name.delete(':')}PageDriver"
      about = "The cached page of a #{model.name}"
      setup = if minitest
                <<~RUBY

                  # The test environment caches no page: the test turns page caching on
                  # and puts it back. Rails' ActiveJob::TestHelper keeps each job waiting.
                  setup do
                    @caching = [ ActionController::Base.perform_caching, ActionController::Base.page_cache_directory ]
                    ActionController::Base.perform_caching = true
                  end

                  teardown do
                    ActionController::Base.perform_caching, ActionController::Base.page_cache_directory = @caching
                    @driver.clean
                  end
                RUBY
              else
                <<~RUBY

                  # The test environment caches no page and runs no job: the example turns
                  # page caching on and keeps each job waiting, and puts both back.
                  around do |example|
                    was = [ ActionController::Base.perform_caching, ActionController::Base.page_cache_directory, ActiveJob::Base.queue_adapter ]
                    ActionController::Base.perform_caching = true
                    ActiveJob::Base.queue_adapter = :test
                    example.run
                  ensure
                    ActionController::Base.perform_caching, ActionController::Base.page_cache_directory, ActiveJob::Base.queue_adapter = was
                    driver.clean
                  end
                RUBY
              end.gsub(/^(?=.)/, "  ")
      { "#{dir}/#{file}.qnt" => page_spec(page, file, from, command(example)),
        "#{dir}/#{file}_driver.rb" => page_driver(page, "#{dir}/#{file}.qnt", from, driver, read),
        example => if minitest then minitest(from:, driver:, dir:, file:, setup:)
                   else rspec(from:, about:, driver:, dir:, file:, helper:, setup:)
                   end }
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

    class << self
      private

      # The +hits+ that +action+ of the controller class +klass+ reaches:
      # those in its own body, and those in a method of the app that its body
      # calls by name, one call down, such as a refill a parent controller
      # defines.
      #
      # @rbs klass: untyped
      # @rbs action: String
      # @rbs root: String
      # @rbs hits: Array[Targets::Hit]
      # @rbs return: Array[Targets::Hit]
      def reached(klass, action, root, hits)
        file, line = klass.instance_method(action).source_location if klass&.method_defined?(action)
        return [] unless file.is_a?(String) && file.start_with?(root)

        sources = {} #: Hash[String, Targets::source]
        source = ->(path) { sources[path] ||= Targets.send(:read, File.join(root, path)) } #: ^(String) -> Targets::source
        own = file.delete_prefix(root)
        _, code, defs = source.(own)
        found = defs.find { _1.first == line } or return []
        body = (found.first + 1..found.last).map { code[_1 - 1].to_s }
        hits.select do |hit|
          next true if hit.file == own && found.first <= hit.line && hit.line <= found.last

          holder = Targets.send(:around, source.(hit.file)[2], hit.line) #: Targets::Def?
          holder && !Targets::COMMON.include?(holder.name) && body.any? { _1.match?(/(?<![\w@$])#{Regexp.escape(holder.name)}\b/) }
        end
      end

      # The Ruby string that builds +path+ for `record`: the record's param
      # for each param of +names+, and TODO for any other.
      #
      # @rbs path: String
      # @rbs names: Array[String]
      # @rbs return: String
      def path_code(path, names)
        built = path.gsub(/[:*](\w+)/) { names.include?(Regexp.last_match(1)) ? '#{record.to_param}' : "TODO" }
        %("#{built}")
      end

      # The name of +model+'s files, as Parcel or IntakeRow gives parcel or
      # intake_row.
      #
      # @rbs model: Model
      # @rbs return: String
      def file_name(model) = model.name.gsub("::", "_").gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase

      # One action per method of +model+ that writes, or, for a model with
      # none, one that updates each column, standing for the callers.
      #
      # @rbs model: Model
      # @rbs variables: Array[Variable]
      # @rbs return: Array[Action]
      def actions(model, variables)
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
      def spec(model, file, command, variables, actions)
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
      def driver(model, qnt, variables, actions, read)
        created = creation(model, variables, read)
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

      # The spec of +page+: view and drain say what a page cache and a queue
      # do, each request leaves every variable as it was, and two
      # expectations say what a page cache owes its readers.
      #
      # @rbs page: Page
      # @rbs file: String
      # @rbs from: String
      # @rbs command: String
      # @rbs return: String
      def page_spec(page, file, from, command)
        route = page.route
        header = <<~QNT
          // A draft of a spec of the cached page of a #{page.model.name} and the jobs
          // that refill it, from `#{from}`. The page is
          // #{route.verb} #{route.path}, #{route.handler}. view and drain say what a page
          // cache and a queue do; each request leaves every variable as it was,
          // behind a guard that is a TODO. Run `#{command}`.
          // A Mismatch names a variable the code changed, with the spec's value
          // and the code's: write that change into the action, then run it again.
          // A request that changes what the page shows sets page' = changed(r),
          // and one that queues a job for the record sets queued' = queued.set(r, true).
          // A step that raised asks for a guard, or for the params the driver
          // sends. When the traces agree, the example checks the expectations at
          // the end on every path with Quint.verify.
          module #{file} {
            // The #{page.model.name} records the driver creates.
            pure val RECORDS = Set(#{RECORDS.map(&:dump).join(', ')})

            // The cached page of each record: "none" when the cache holds no page,
            // "fresh" when it holds what a request renders now, "stale" when it
            // holds anything else.
            var page: str -> str
            // Whether a job that names the record waits in the queue.
            var queued: str -> bool
            // Whether a request for the record's page answers anything but 200, as
            // for a record that is deleted.
            var gone: str -> bool

            // The cached pages after a request changes what r's page shows.
            def changed(r: str): str -> str = page.set(r, if (page.get(r) == "fresh") "stale" else page.get(r))

            action init = all {
              page' = RECORDS.mapBy(_ => "none"),
              queued' = RECORDS.mapBy(_ => false),
              gone' = RECORDS.mapBy(_ => false),
            }

            // A reader who is not signed in asks for the page. The web server serves
            // a cached page itself; with none, the app renders the page and caches it.
            action view(r: str): bool = all {
              page' = if (page.get(r) == "none" and not(gone.get(r))) page.set(r, "fresh") else page,
              queued' = queued,
              gone' = gone,
            }
        QNT
        requests = page.requests.flat_map do |request|
          [ "", "  // #{request.route.verb} #{request.route.path}, #{request.route.handler}.",
            *request.hits.map { "  // #{_1.kind} #{_1.file}:#{_1.line}  #{_1.code}" },
            "  action #{request.name}(r: str): bool = all {", "    true, // TODO: the condition under which the request changes the record",
            "    page' = page,", "    queued' = queued,", "    gone' = gone,", "  }" ]
        end
        arms = [ "view", *page.requests.map(&:name) ].flat_map { [ "    nondet r = RECORDS.oneOf()", "    #{_1}(r)," ] }
        header + [ *requests, "",
                   "  // The queue runs every job that waits. A job that refills a page leaves",
                   "  // it fresh, and writes nothing for a record whose page no longer renders.",
                   "  action drain: bool = all {",
                   %(    page' = RECORDS.mapBy(r => if (queued.get(r) and not(gone.get(r))) "fresh" else page.get(r)),),
                   "    queued' = RECORDS.mapBy(_ => false),", "    gone' = gone,", "  }", "",
                   "  action step = any {", *arms, "    drain,", "  }", "",
                   "  // When no job waits for a record, its cached page is not stale.",
                   %(  val idle_page_is_fresh = RECORDS.forall(r => not(queued.get(r)) implies page.get(r) != "stale")),
                   "  // A record whose page no longer renders has no cached page.",
                   %(  val gone_record_has_no_page = RECORDS.forall(r => gone.get(r) implies page.get(r) == "none")),
                   "}", "" ].join("\n")
      end

      # The driver of +page+: requests through integration sessions, the page
      # read where caches_page writes it and compared with a fresh render, and
      # the jobs run from the test adapter's queue.
      #
      # @rbs page: Page
      # @rbs qnt: String
      # @rbs from: String
      # @rbs driver: String
      # @rbs read: ^(String) -> Model
      # @rbs return: String
      def page_driver(page, qnt, from, driver, read)
        model = page.model
        requests = page.requests.map do |request|
          "    when #{request.name.dump} then send_request(:#{request.route.verb.downcase}, #{request.path}) # #{request.route.handler}"
        end
        <<~RUBY
          # A draft driver for #{qnt}, from `#{from}`.
          # view asks for the page of the #{model.name} the pick r names as a reader
          # who is not signed in, each request action sends its request for that
          # record, and drain runs the jobs that wait. state reports, for #{RECORDS.join(' and ')},
          # the cached page, whether a job that names the record waits, and whether
          # its page still renders.
          require "fileutils"
          require "json"
          require "tmpdir"

          class #{driver}
            # Text that differs on every render of one page, left out of both sides
            # before they are compared. A Mismatch that shows a page stale after no
            # change asks for one more, such as a time the page shows.
            NOISE = [ /nonce="[^"]*"/, /<meta name="csrf-token" content="[^"]*"/, /name="authenticity_token" value="[^"]*"/ ].freeze

            def step(action, picks)
              record = @records[picks["r"]] if picks.key?("r")
              case action
              when "init"
                clean
                ActionController::Base.page_cache_directory = @pages = Dir.mktmpdir("pages")
                queue.enqueued_jobs.clear
                @records = {}
          #{creation(model, variables(model), read).map { "      #{_1}" }.join("\n")}
                # TODO: sign @writer in as a user who may send every request below.
                @writer = session
                @reader = session
              # The web server serves a cached page without the app.
              when "view" then @reader.get(page_path(record)) unless File.exist?(cached(record))
              # Each request goes with no params. TODO: give each the params it needs;
              # one that answers 400 or more raises and names itself.
          #{requests.join("\n")}
              when "drain" then drain
              end
            end

            def state
              records = #{RECORDS.inspect}.to_h { [ _1, @records[_1] ] }
              rendered = records.transform_values { render(_1) }
              {
                "page" => records.to_h { |name, record| [ name, page(record, *rendered.fetch(name)) ] },
                "queued" => records.transform_values { |record| queue.enqueued_jobs.any? { names?(_1, record) } },
                "gone" => rendered.transform_values { |status, _| status != 200 },
              }
            end

            # Takes the folder of cached pages away. The example calls it at the end.
            def clean
              FileUtils.rm_rf(@pages) if @pages
            end

            private
              # A reader of its own, with no cookie. TODO: an app that answers only
              # on its own host or over https says so here, with host! and https!.
              def session = ActionDispatch::Integration::Session.new(Rails.application)

              def queue = ActiveJob::Base.queue_adapter

              # The path of the record's page, from #{page.route.verb} #{page.route.path}. TODO: build it as
              # the app links the page when the path holds more than the record's param.
              def page_path(record) = #{page.path}

              # The file caches_page keeps the page in.
              def cached(record) = File.join(@pages, "\#{page_path(record)}.html")

              # A request that answers 400 or more changed nothing: it needs params,
              # or the app refuses it, which is a guard of its action.
              def send_request(verb, path, **options)
                @writer.public_send(verb, path, **options)
                status = @writer.response.status
                raise "\#{verb.upcase} \#{path} answered \#{status}" if status >= 400
              end

              # Runs each job that waits now, as the queue would. A job that raises,
              # as one for a deleted record may, fails there as it would in the
              # queue, and the rest still run; the page it left shows in state. A
              # job that one of them queues waits for the next drain.
              def drain
                jobs = queue.enqueued_jobs.dup
                queue.enqueued_jobs.clear
                jobs.each do |job|
                  ActiveJob::Base.execute(job)
                rescue StandardError
                  nil
                end
              end

              # Whether +job+ names +record+ among its arguments: the record itself,
              # or the path of its page. TODO: read a job that names its record
              # another way, such as by its id.
              def names?(job, record)
                arguments = JSON.generate(job.fetch(:args))
                [ record.to_global_id.to_s, page_path(record) ].any? { arguments.include?(_1.to_json) }
              end

              # What a reader who is not signed in gets now, with caching off so the
              # request caches nothing: its status, and its body without the noise.
              def render(record)
                caching = ActionController::Base.perform_caching
                ActionController::Base.perform_caching = false
                reader = session
                reader.get(page_path(record))
                [ reader.response.status, quiet(reader.response.body) ]
              ensure
                ActionController::Base.perform_caching = caching
              end

              def page(record, status, body)
                return "none" unless File.exist?(cached(record))

                status == 200 && quiet(File.read(cached(record))) == body ? "fresh" : "stale"
              end

              def quiet(text) = NOISE.reduce(text) { |kept, noise| kept.gsub(noise, "") }
          end
        RUBY
      end

      # The lines that create the records of +model+ the driver names r1 and
      # r2, after the records each belongs_to of +variables+ names.
      #
      # @rbs model: Model
      # @rbs variables: Array[Variable]
      # @rbs read: ^(String) -> Model
      # @rbs return: Array[String]
      def creation(model, variables, read)
        numbers = RECORDS.each_with_index.to_h { [ _1, _2 + 1 ] }
        created = variables.filter_map(&:reference).flat_map do |reference|
          (1..RECORDS.size).flat_map { other(read.(reference.class_name), "#{reference.name}#{_1}", numbers, read) }
        end
        own = RECORDS.each_with_index.map do |record, index|
          create(model, record, variables.select(&:required).map { format(_1.write, _1.initial[index].inspect) })
        end
        created + own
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
      def other(model, name, numbers, read, through = [])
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
      def create(model, name, attributes)
        "@records[#{name.dump}] = #{model.name}.create!#{"(#{attributes.join(', ')})" if attributes.any?}"
      end

      # The lines of an RSpec example that put a stand-in in place of each call
      # +model+ makes outside the app.
      #
      # @rbs model: Model
      # @rbs return: String
      def rspec_stand_ins(model)
        return "" if model.outside.empty?

        <<~RUBY.gsub(/^(?=.)/, "  ")

          # #{model.name} calls these outside the app; the driver stands in for them.
          before do
          #{model.outside.map { |constant, method| "  allow(#{constant}).to receive(:#{method}) { |*args| driver.outside(#{"#{constant}.#{method}".dump}, *args) }" }.join("\n")}
          end
        RUBY
      end

      # An RSpec example that replays Quint's traces of the spec at
      # +dir+/+file+.qnt on a +driver+ and checks each expectation on every
      # path. +from+ is the command that drafted it, +about+ what it holds to
      # the spec, and +setup+ the lines that set each example up.
      #
      # @rbs from: String
      # @rbs about: String
      # @rbs driver: String
      # @rbs dir: String
      # @rbs file: String
      # @rbs helper: String
      # @rbs setup: String
      # @rbs return: String
      def rspec(from:, about:, driver:, dir:, file:, helper:, setup:)
        <<~RUBY
          # A draft example for #{dir}/#{file}.qnt, from `#{from}`.
          # Its first run fails; #{file}.qnt says how to read the failure.
          require "#{helper}"
          require "quint_driver"
          require_relative "#{file}_driver"

          RSpec.describe "#{about}, held to #{file}.qnt" do
            qnt = Rails.root.join("#{dir}/#{file}.qnt").to_s
            let(:driver) { #{driver}.new }
          #{setup}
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
      # @rbs return: String
      def minitest_stand_ins(model)
        return "" if model.outside.empty?

        <<~RUBY.gsub(/^(?=.)/, "  ")

          # #{model.name} calls these outside the app; the driver stands in for them.
          setup do
            driver = @driver
            @originals = [ #{model.outside.map { |constant, method| "[ #{constant}, :#{method} ]" }.join(', ')} ].map { |constant, name| [ constant, name, constant.method(name) ] }
            @originals.each { |constant, name, _| constant.define_singleton_method(name) { |*args| driver.outside("\#{constant}.\#{name}", *args) } }
          end

          teardown { @originals.each { |constant, name, original| constant.define_singleton_method(name, original) } }
        RUBY
      end

      # The Minitest test that does what Draft.rspec's example does, its class
      # named after +driver+.
      #
      # @rbs from: String
      # @rbs driver: String
      # @rbs dir: String
      # @rbs file: String
      # @rbs setup: String
      # @rbs return: String
      def minitest(from:, driver:, dir:, file:, setup:)
        <<~RUBY
          # A draft test for #{dir}/#{file}.qnt, from `#{from}`.
          # Its first run fails; #{file}.qnt says how to read the failure.
          require "test_helper"
          require "quint_driver"
          require_relative "#{file}_driver"

          class #{driver.delete_suffix('Driver')}QuintTest < ActiveSupport::TestCase
            QNT = Rails.root.join("#{dir}/#{file}.qnt").to_s

            setup { @driver = #{driver}.new }
          #{setup}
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
      def writers(model, root, calls)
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
      def calls(model, root)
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
      def records_of(reference) = "#{reference.name.upcase}_RECORDS"

      # @rbs variable: Variable
      # @rbs return: String
      def set(variable)
        reference = variable.reference
        reference ? records_of(reference) : "Set(#{variable.values.map { literal(_1) }.join(', ')})"
      end

      # @rbs variable: Variable
      # @rbs return: String
      def initial(variable)
        values = variable.initial
        return "RECORDS.mapBy(_ => #{literal(values.first)})" if values.uniq.size == 1

        "Map(#{RECORDS.zip(values).map { |record, value| "#{record.dump} -> #{literal(value)}" }.join(', ')})"
      end

      # @rbs value: plain
      # @rbs return: String
      def literal(value) = value.is_a?(String) ? value.dump : value.to_s

      # @rbs name: String
      # @rbs return: String
      def quint_name(name) = RESERVED.include?(name) ? "#{name}_" : name
    end
  end
end
