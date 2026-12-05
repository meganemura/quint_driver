# Tests `quint_driver draft`. The column-to-domain mapping and the files a
# draft writes run on models built by hand, so they need no Rails. The
# drafts of the depot's models run the command in copies of the depot,
# test/fixture/depot, with its own gems, so those tests skip until `bundle
# install` has run there, and QUINT_DRIVER_DEPOT=required makes the skip a
# failure, as test/depot_test.rb does.
require_relative "test_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

class DraftTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "test/fixture/depot")
  Draft = QuintDriver::Draft

  def column(name, type, null: true, default: nil) = Draft::Column.new(name, type, null, default)

  def model(name, columns, choices: {}, required: [], unique: [], references: [], writers: [], outside: [])
    Draft::Model.new(name, columns, choices, required, unique, references, writers, outside)
  end

  def shelf
    model("Shelf", [ column("state", "string", null: false, default: "open"), column("kind", "integer"),
                     column("room_id", "integer", null: false), column("owner_id", "integer"),
                     column("archived", "boolean", null: false, default: false), column("opened_at", "datetime"),
                     column("closed_on", "date", null: false), column("position", "integer", null: false),
                     column("count", "integer", default: 3), column("name", "string"), column("code", "string"),
                     column("type", "string"), column("created_at", "datetime", null: false) ],
          choices: { "state" => %w[open closed], "kind" => [ 1, 2 ] }, required: %w[code], unique: %w[code],
          references: [ Draft::Reference.new("room", "room_id", "Room"), Draft::Reference.new("owner", "owner_id", "User") ])
  end

  # Each variable: its Quint type, the values a pick takes, its value on r1
  # and r2, and whether the driver sets it to create a record.
  def test_each_column_maps_to_a_small_domain
    mapped = Draft.variables(shelf).to_h { [ _1.name, [ _1.type, _1.values, _1.initial, _1.required ] ] }

    assert_equal({ "state" => [ "str", %w[open closed], %w[open open], false ],
                   "kind" => [ "int", [ 1, 2 ], [ 0, 0 ], false ],
                   "room_id" => [ "str", %w[room1 room2], %w[room1 room2], true ],
                   "owner_id" => [ "str", [ "", "owner1", "owner2" ], [ "", "" ], false ],
                   "archived" => [ "bool", [ false, true ], [ false, false ], false ],
                   "opened_at" => [ "bool", [ false, true ], [ false, false ], false ],
                   "closed_on" => [ "bool", [ false, true ], [ true, true ], true ],
                   "position" => [ "int", [ 0, 1 ], [ 1, 2 ], true ],
                   "count" => [ "int", [ 0, 1 ], [ 3, 3 ], false ],
                   "name" => [ "str", [ "", "TODO" ], [ "", "" ], false ],
                   "code" => [ "str", [ "", "TODO" ], %w[r1 r2], true ],
                   "type_" => [ "str", [ "", "TODO" ], [ "", "" ], false ] }, mapped)
  end

  # The driver reads a foreign key as the name it gave the record, a time as
  # set or not, and a nil string or number as "" or 0, the spec's values.
  def test_each_variable_is_read_and_written_as_the_spec_holds_it
    mapped = Draft.variables(shelf).to_h { [ _1.name, [ _1.read, _1.write ] ] }

    assert_equal [ "name_of(record.owner)", "owner: @records[%s]" ], mapped["owner_id"]
    assert_equal [ "!record.opened_at.nil?", "opened_at: (Time.current if %s)" ], mapped["opened_at"]
    assert_equal [ "record.archived == true", "archived: %s" ], mapped["archived"]
    assert_equal [ "record.count.to_i", "count: %s" ], mapped["count"]
    assert_equal [ "record.type.to_s", "type: %s" ], mapped["type_"]
  end

  def compile(files, folder)
    Draft.write(folder, files)
    QuintDriver::Spec.new(File.join(folder, files.keys.first))
  end

  # A method that writes is an action with a pick per parameter it needs;
  # each action leaves every variable as it was, so init is the only state.
  def test_the_spec_compiles_with_an_action_per_method_that_writes
    room = model("Room", [ column("number", "integer", null: false) ], required: %w[number])
    writers = [ Draft::Writer.new("move_to!", [ [ :req, "room" ], [ :keyreq, "by" ] ], [ [ "Mover", "call" ] ]),
                Draft::Writer.new("set!", [], []) ]
    files = Draft.files(model("Box", [ column("room_id", "integer", null: false), column("label", "string") ],
                              references: [ Draft::Reference.new("room", "room_id", "Room") ], writers:, outside: [ [ "Mover", "call" ] ]),
                        helper: "rails_helper", read: ->(_) { room })

    Dir.mktmpdir do |folder|
      spec = compile(files, folder)
      model = spec.model

      assert_equal %w[spec/quint/box.qnt spec/quint/box_driver.rb spec/quint/box_spec.rb], files.keys
      assert_equal [ [ "move_to", %w[by r room] ], [ "set_", %w[r] ] ], spec.rules("step").map { [ _1.action, _1.domains.keys.sort ] }
      init = model.step("init", {})
      assert_equal({ "room_id" => { "r1" => "room1", "r2" => "room2" }, "label" => { "r1" => "", "r2" => "" } }, model.state)
      assert_equal init, model.step("move_to", { "r" => "r1", "room" => "room2", "by" => 1 })
      driver = files["spec/quint/box_driver.rb"]
      assert_includes driver, %(@records["room1"] = Room.create!(number: 3))
      assert_includes driver, %(when "move_to" then @records[picks["r"]].move_to!(@records[picks["room"]], by: picks["by"]))
      assert_includes files["spec/quint/box_spec.rb"], %(allow(Mover).to receive(:call) { |*args| driver.outside("Mover.call", *args) })
    end
  end

  # With no method that writes, an action updates each column, standing for
  # the callers, and a test_helper makes the example a Minitest test.
  def test_a_model_with_no_method_that_writes_updates_each_column
    files = Draft.files(model("Tag", [ column("color", "string", null: false) ], choices: { "color" => %w[red blue] }),
                        helper: "test_helper", read: ->(name) { flunk "read #{name}" })

    Dir.mktmpdir do |folder|
      spec = compile(files, folder)

      assert_equal %w[test/quint/tag.qnt test/quint/tag_driver.rb test/quint/tag_test.rb], files.keys
      assert_equal [ [ "update_color", %w[r value] ] ], spec.rules("step").map { [ _1.action, _1.domains.keys.sort ] }
      assert_includes files["test/quint/tag_driver.rb"], %(when "update_color" then @records[picks["r"]].update(color: picks["value"]))
    end
  end

  def test_the_draft_writes_no_file_over_one_that_exists
    files = Draft.files(model("Tag", [ column("name", "string") ]), helper: "spec_helper", read: ->(name) { flunk "read #{name}" })

    Dir.mktmpdir do |folder|
      FileUtils.mkdir_p(File.join(folder, "spec/quint"))
      File.write(File.join(folder, "spec/quint/tag_driver.rb"), "mine\n")

      error = assert_raises(ArgumentError) { Draft.write(folder, files) }
      assert_equal "quint: spec/quint/tag_driver.rb exists; draft writes only new files, so move it away first", error.message
      assert_equal [ "spec/quint/tag_driver.rb" ], Dir.glob("**/*", base: folder).select { File.file?(File.join(folder, _1)) }
      assert_equal "mine\n", File.read(File.join(folder, "spec/quint/tag_driver.rb"))
    end
  end

  def page
    route = ->(verb, path, handler) { Draft::Route.new(verb, path, handler) }
    refill = QuintDriver::Targets::Hit.new("deferred", "app/controllers/reviews_controller.rb", 5, "RefillPageJob.perform_later(product_path(product))")
    Draft::Page.new(model("Product", [ column("name", "string", null: false) ], required: %w[name]),
                    route.("GET", "/products/:id", "ProductsController#show"), '"/products/#{record.to_param}"',
                    [ Draft::Request.new("restock_product", route.("POST", "/products/:id/restock", "ProductsController#restock"),
                                         '"/products/#{record.to_param}/restock"', []),
                      Draft::Request.new("create_review", route.("POST", "/products/:product_id/reviews", "ReviewsController#create"),
                                         '"/products/#{record.to_param}/reviews"', [ refill ]) ])
  end

  # view and drain say what a page cache and a queue do, each request
  # changes nothing, and the expectations say no page is stale while no
  # job waits for it, and no gone record keeps one.
  def test_the_page_draft_runs_view_drain_and_a_request_that_changes_nothing
    files = Draft.page_files(page, helper: "rails_helper", read: ->(name) { flunk "read #{name}" })

    Dir.mktmpdir do |folder|
      spec = compile(files, folder)
      model = spec.model

      assert_equal %w[spec/quint/product_page.qnt spec/quint/product_page_driver.rb spec/quint/product_page_spec.rb], files.keys
      assert_equal [ [ "view", %w[r] ], [ "restock_product", %w[r] ], [ "create_review", %w[r] ], [ "drain", [] ] ],
                   spec.rules("step").map { [ _1.action, _1.domains.keys.sort ] }
      assert_equal %w[idle_page_is_fresh gone_record_has_no_page], spec.expectations
      model.step("init", {})
      model.step("view", { "r" => "r1" })
      viewed = model.state
      assert_equal({ "r1" => "fresh", "r2" => "none" }, viewed["page"])
      model.step("create_review", { "r" => "r1" })
      assert_equal viewed, model.state
      model.enter({ "page" => { "r1" => "stale", "r2" => "stale" }, "queued" => { "r1" => true, "r2" => true }, "gone" => { "r1" => false, "r2" => true } })
      model.step("drain", {})
      assert_equal({ "page" => { "r1" => "fresh", "r2" => "stale" }, "queued" => { "r1" => false, "r2" => false }, "gone" => { "r1" => false, "r2" => true } }, model.state)
      model.enter({ "page" => { "r1" => "stale", "r2" => "fresh" }, "queued" => { "r1" => false, "r2" => false }, "gone" => { "r1" => false, "r2" => true } })
      assert_equal({ "idle_page_is_fresh" => false, "gone_record_has_no_page" => false }, model.observe(spec.expectations))

      assert_includes files["spec/quint/product_page.qnt"], "  // deferred app/controllers/reviews_controller.rb:5  RefillPageJob.perform_later(product_path(product))\n"
      driver = files["spec/quint/product_page_driver.rb"]
      assert_includes driver, %(when "create_review" then send_request(:post, "/products/\#{record.to_param}/reviews") # ReviewsController#create)
      assert_includes driver, %(def page_path(record) = "/products/\#{record.to_param}")
      assert_includes files["spec/quint/product_page_spec.rb"], "ActionController::Base.perform_caching = true"
    end
  end

  def test_an_app_with_no_spec_folder_gets_a_minitest_draft_of_the_page
    files = Draft.page_files(page, helper: "test_helper", read: ->(name) { flunk "read #{name}" })

    assert_equal %w[test/quint/product_page.qnt test/quint/product_page_driver.rb test/quint/product_page_test.rb], files.keys
    assert_includes files["test/quint/product_page_test.rb"], "class ProductPageQuintTest < ActiveSupport::TestCase"
    assert_includes files["test/quint/product_page.qnt"], "Run `bin/rails test test/quint/product_page_test.rb`."
  end

  def test_the_draft_runs_only_in_the_root_of_a_rails_app
    Dir.mktmpdir do |folder|
      error = assert_raises(ArgumentError) { Draft.run(folder, "Parcel") }
      assert_equal "quint: draft runs in a Rails app's root; #{File.expand_path(folder)} has no config/environment.rb", error.message
      assert_empty Dir.children(folder)
    end
  end

  # What the command printed and what the drafted examples did, in a copy of
  # the depot with RSpec and in a copy with Minitest, made once for every
  # test here, or the reason the depot cannot run. The depot has no enum, so
  # the Minitest copy declares IntakeRow's status as one.
  Drafted = Data.define(:printed, :examples, :minitest, :minitest_driver)

  ENUM_ROW = <<~RUBY
    class IntakeRow < ApplicationRecord
      belongs_to :intake
      belongs_to :parcel

      enum :status, %w[pending done failed].index_by(&:itself)
    end
  RUBY

  def self.sh(*command, chdir:)
    env = (defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).except("DATABASE_URL").merge("RAILS_ENV" => "test")
    Open3.capture2e(env, *command, chdir:, unsetenv_others: true)
  end

  def self.copy(folder, name)
    app = File.join(folder, name)
    FileUtils.mkdir(app)
    (Dir.children(FIXTURE) - %w[log storage tmp]).each { FileUtils.cp_r(File.join(FIXTURE, _1), app) }
    FileUtils.rm_r(File.join(app, "spec/quint"))
    gemfile = File.join(app, "Gemfile")
    File.write(gemfile, File.read(gemfile).sub('path: "../../.."') { "path: #{ROOT.inspect}" })
    app
  end

  def self.drafted
    @drafted ||=
      if RUBY_VERSION < "3.4"
        "the depot's Gemfile holds hegeltest, which needs Ruby 3.4"
      else
        Dir.mktmpdir do |folder|
          rspec = copy(folder, "rspec")
          printed, status = sh("bundle", "install", "--local", chdir: rspec)
          next "the depot's gems are not installed; run `bundle install` in test/fixture/depot\n#{printed}" unless status.success?

          minitest = copy(folder, "minitest")
          FileUtils.rm_r([ File.join(minitest, "spec"), File.join(minitest, ".rspec") ])
          FileUtils.mkdir(File.join(minitest, "test"))
          File.write(File.join(minitest, "test/test_helper.rb"), %(require_relative "../config/environment"\nrequire "rails/test_help"\n))
          File.write(File.join(minitest, "app/models/intake_row.rb"), ENUM_ROW)
          parcel = File.join(minitest, "app/models/parcel.rb")
          File.write(parcel, File.read(parcel).sub("  validates :label,", "  validates :pickup_code, format: /\\A\\w+\\z/\n  validates :label,"))
          sh("bundle", "install", "--local", chdir: minitest)

          printed = %w[Parcel IntakeRow].to_h { [ _1, sh("bundle", "exec", "quint_driver", "draft", _1, chdir: rspec) ] }
          printed["again"] = sh("bundle", "exec", "quint_driver", "draft", "Parcel", chdir: rspec)
          printed["page"] = sh("bundle", "exec", "quint_driver", "draft", "Parcel", "--page-cache", chdir: rspec)
          printed["Minitest"] = sh("bundle", "exec", "quint_driver", "draft", "Parcel", chdir: minitest)
          printed["enum"] = sh("bundle", "exec", "quint_driver", "draft", "IntakeRow", chdir: minitest)
          sh("bundle", "exec", "rspec", "spec/quint", "--format", "json", "--out", "examples.json", chdir: rspec)
          report = File.join(rspec, "examples.json")
          examples = File.exist?(report) ? JSON.parse(File.read(report)).fetch("examples") : []
          ran, = sh("bin/rails", "test", "test/quint/parcel_test.rb", "test/quint/intake_row_test.rb", chdir: minitest)
          Drafted.new(printed, examples, ran, File.read(File.join(minitest, "test/quint/parcel_driver.rb")))
        end
      end
  end

  def drafted
    drafted = self.class.drafted
    if drafted.is_a?(String)
      flunk "QUINT_DRIVER_DEPOT=required, and #{drafted}" if ENV["QUINT_DRIVER_DEPOT"] == "required"
      skip drafted
    end
    drafted
  end

  def example(model, description)
    drafted.examples.find { _1["full_description"] == "#{model}, held to #{model.gsub(/(?<=[a-z])(?=[A-Z])/, '_').downcase}.qnt #{description}" } or
      flunk "rspec ran no #{model} example \"#{description}\"\n#{drafted.examples.map { _1['full_description'] }.join("\n")}"
  end

  def test_the_draft_of_each_depot_model_writes_three_files_and_names_the_next_command
    { "Parcel" => "parcel", "IntakeRow" => "intake_row" }.each do |model, file|
      printed, status = drafted.printed.fetch(model)

      assert status.success?, printed
      assert_equal <<~TEXT, printed
        wrote spec/quint/#{file}.qnt
        wrote spec/quint/#{file}_driver.rb
        wrote spec/quint/#{file}_spec.rb
        next: bundle exec rspec spec/quint/#{file}_spec.rb; its first run fails, and spec/quint/#{file}.qnt says what to write
      TEXT
    end
  end

  # The draft says every action leaves every variable as it was, so the
  # first run fails where the code changed one, with a Mismatch that names
  # it, and not where the draft's own code raised.
  def test_the_first_run_of_each_draft_names_a_change_the_code_made
    { "Parcel" => /after step \d+ `assign_to` .*\n  compartment_id: trace \{"r1" => "", "r2" => ""\}, driver \{/,
      "IntakeRow" => /after step \d+ `update_\w+` .*, the driver differs from the trace\n  \w+: trace / }.each do |model, named|
      failure = example(model, "does what the spec says on every trace Quint writes")["exception"]

      assert failure, "the #{model} draft agreed with the app"
      assert_equal "QuintDriver::Mismatch", failure["class"], failure["message"]
      assert_match named, failure["message"]
      assert_equal "pending", example(model, "keeps each expectation on every path of up to 4 steps")["status"]
    end
  end

  def test_the_draft_writes_no_file_over_a_draft_that_exists
    printed, status = drafted.printed.fetch("again")

    refute status.success?
    assert_equal "quint: spec/quint/parcel.qnt and spec/quint/parcel_driver.rb and spec/quint/parcel_spec.rb exist; " \
                 "draft writes only new files, so move them away first\n", printed
  end

  # The depot caches no page, so the page-cache draft has nothing to hold.
  def test_the_page_draft_refuses_an_app_with_no_page_cache
    printed, status = drafted.printed.fetch("page")

    refute status.success?
    assert_equal "quint: draft --page-cache holds the pages caches_page writes under ActionController::Base.page_cache_directory, " \
                 "and this app has no page_cache_directory\n", printed
  end

  def test_an_app_without_a_spec_folder_gets_a_minitest_draft
    printed, status = drafted.printed.fetch("Minitest")

    assert status.success?, printed
    assert_includes printed, "wrote test/quint/parcel_test.rb\nnext: bin/rails test test/quint/parcel_test.rb;"
    assert_includes drafted.minitest, "QuintDriver::Mismatch: quint: after step 1 `assign_to`"
    assert_includes drafted.minitest, "4 runs, 0 assertions, 0 failures, 2 errors, 2 skips"
  end

  # A format refuses nil, so a Parcel of the Minitest copy, whose pickup
  # code must match one, is created with a code; the run then gets past
  # init to the Mismatch above.
  def test_a_column_a_format_checks_is_set_when_a_record_is_created
    driver = drafted.minitest_driver

    assert_match(/Parcel\.create!\(.*pickup_code: "\w+"/, driver)
  end

  # Each bang method of an enum is an action, which the driver calls and the
  # spec leaves unchanged, so the first run names the status it set.
  def test_each_bang_method_of_an_enum_is_an_action
    printed, status = drafted.printed.fetch("enum")

    assert status.success?, printed
    assert_match(/QuintDriver::Mismatch: quint: after step \d+ `(done|failed)` .*\n  status: trace /, drafted.minitest)
  end
end
