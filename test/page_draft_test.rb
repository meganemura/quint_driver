# Runs `quint_driver draft Product --page-cache` in copies of the shop, the
# Rails app in test/fixture/shop, and runs the example it writes. The shop
# caches each product's page and refills it with a job, and has one bug
# planted, which PLANTED names. Its spec/quint holds the draft with the few
# lines written into it that the first runs asked for, and fixed.patch takes
# the bug out of the app and out of the spec. The runs use the shop's own
# gems, so the test skips until `bundle install` has run in
# test/fixture/shop, and QUINT_DRIVER_DEPOT=required makes that skip a
# failure, as test/depot_test.rb does.
require_relative "test_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

class PageDraftTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  FIXTURE = File.join(ROOT, "test/fixture/shop")
  FILES = %w[spec/quint/product_page.qnt spec/quint/product_page_driver.rb spec/quint/product_page_spec.rb].freeze

  # The planted bug, by the expectation of product_page.qnt that it breaks.
  PLANTED = {
    "idle_page_is_fresh" =>
      "ProductsController#restock changes the stock the page shows and queues no job, " \
      "so the cached page stays stale while no job waits to refill it"
  }.freeze

  REPLAY = "does what the spec says on every trace Quint writes"
  VERIFY = "keeps each expectation on every path of up to 4 steps"

  # One rspec run of a copy: its examples as rspec's JSON report holds them,
  # and what rspec printed.
  Run = Data.define(:examples, :printed) do
    def example(description)
      examples.find { _1["description"] == description } or raise "rspec ran no example \"#{description}\"\n#{printed}"
    end
  end

  # What each command printed, with its status; the files the draft wrote,
  # by path; and the runs of the drafted copy, of the shop as committed, of
  # the shop with fixed.patch applied, and of a copy with Minitest.
  Runs = Data.define(:printed, :drafted, :first, :planted, :fixed, :minitest)

  # The shop runs with its own bundle and on its own SQLite file, whatever
  # bundle this test runs in and whatever database the shell names.
  def self.sh(*command, chdir:)
    env = (defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).except("DATABASE_URL").merge("RAILS_ENV" => "test")
    Open3.capture2e(env, *command, chdir:, unsetenv_others: true)
  end

  def self.rspec(app, *paths)
    printed, = sh("bundle", "exec", "rspec", *paths, "--format", "progress", "--format", "json", "--out", "examples.json", chdir: app)
    report = File.join(app, "examples.json")
    Run.new(File.exist?(report) ? JSON.parse(File.read(report)).fetch("examples") : [], printed)
  end

  # The draft in a copy with no spec/quint, and the run of the example it
  # wrote; a second draft, of a model the app shows on no page, is refused.
  def self.draft(app)
    FileUtils.rm_r(File.join(app, "spec/quint"))
    printed = { "Product" => sh("bundle", "exec", "quint_driver", "draft", "Product", "--page-cache", chdir: app),
                "Review" => sh("bundle", "exec", "quint_driver", "draft", "Review", "--page-cache", chdir: app) }
    drafted = FILES.to_h { [ _1, File.read(File.join(app, _1)) ] }
    [ printed, drafted, rspec(app, "spec/quint/product_page_spec.rb") ]
  end

  # The draft in a copy with Minitest, and what its run printed.
  def self.minitest(app)
    FileUtils.rm_r([ File.join(app, "spec"), File.join(app, ".rspec") ])
    FileUtils.mkdir(File.join(app, "test"))
    File.write(File.join(app, "test/test_helper.rb"), %(require_relative "../config/environment"\nrequire "rails/test_help"\n))
    printed = sh("bundle", "exec", "quint_driver", "draft", "Product", "--page-cache", chdir: app)
    ran, = sh("bin/rails", "test", "test/quint/product_page_test.rb", chdir: app)
    [ printed, ran ]
  end

  # Every run, made once for every test here, or the reason the shop cannot
  # run. Each is a copy, so a run leaves the fixture as it was.
  def self.runs
    @runs ||=
      Dir.mktmpdir do |folder|
        planted, fixed, drafted, minitest = %w[planted fixed drafted minitest].map { File.join(folder, _1) }
        FileUtils.mkdir(planted)
        (Dir.children(FIXTURE) - %w[log storage tmp]).each { FileUtils.cp_r(File.join(FIXTURE, _1), planted) }
        gemfile = File.join(planted, "Gemfile")
        from_this_checkout = File.read(gemfile).sub!('path: "../../.."') { "path: #{ROOT.inspect}" }
        raise "#{gemfile} does not load quint_driver from ../../.." unless from_this_checkout

        File.write(gemfile, from_this_checkout)
        # Without --local, a machine that lacks the gems would download Rails in the middle of the suite.
        printed, status = sh("bundle", "install", "--local", chdir: planted)
        next "the shop's gems are not installed; run `bundle install` in test/fixture/shop\n#{printed}" unless status.success?

        [ fixed, drafted, minitest ].each { FileUtils.cp_r(planted, _1) }
        printed, status = sh("patch", "-p1", "-i", "fixed.patch", chdir: fixed)
        raise "fixed.patch does not apply to the shop:\n#{printed}" unless status.success?

        threads = [ Thread.new { draft(drafted) }, Thread.new { rspec(planted, "spec/quint") },
                    Thread.new { rspec(fixed, "spec/quint") }, Thread.new { minitest(minitest) } ]
        (by_rspec, files, first), as_committed, with_patch, (by_minitest, ran) = threads.map(&:value)
        Runs.new(by_rspec.merge("Minitest" => by_minitest), files, first, as_committed, with_patch, ran)
      end
  end

  def runs
    runs = self.class.runs
    if runs.is_a?(String)
      flunk "QUINT_DRIVER_DEPOT=required, and #{runs}" if ENV["QUINT_DRIVER_DEPOT"] == "required"
      skip runs
    end
    runs
  end

  def test_the_draft_writes_three_files_and_names_the_next_command
    printed, status = runs.printed.fetch("Product")

    assert status.success?, printed
    assert_equal <<~TEXT, printed
      wrote spec/quint/product_page.qnt
      wrote spec/quint/product_page_driver.rb
      wrote spec/quint/product_page_spec.rb
      next: bundle exec rspec spec/quint/product_page_spec.rb; its first run fails, and spec/quint/product_page.qnt says what to write
    TEXT
  end

  # Each request leaves the spec's variables as they were, so the first run
  # fails where a request changed one, with a Mismatch that names it.
  def test_the_first_run_names_a_change_a_request_made
    failure = runs.first.example(REPLAY)["exception"]

    assert failure, "the draft agreed with the shop\n#{runs.first.printed}"
    assert_equal "QuintDriver::Mismatch", failure["class"], failure["message"]
    assert_match(/after step \d+ `(restock_product|create_review|update_product|destroy_product)` .*, the driver differs from the trace\n  (page|queued|gone): trace /,
                 failure["message"])
  end

  # The shop's spec/quint is the draft with what the first runs asked for
  # written into it: the guard and the changes of each request in the spec,
  # and the params of two requests in the driver. The example is the draft's.
  def test_the_committed_spec_is_the_draft_with_the_lines_the_runs_asked_for
    changed = FILES.to_h do |path|
      drafted, committed = runs.drafted.fetch(path).lines, File.readlines(File.join(FIXTURE, path))
      assert_equal drafted.size, committed.size, "#{path} has lines the draft did not write"
      [ path, drafted.zip(committed).reject { _1 == _2 } ]
    end

    assert_empty changed.fetch("spec/quint/product_page_spec.rb")
    assert_equal 2, changed.fetch("spec/quint/product_page_driver.rb").size
    changed.fetch("spec/quint/product_page_driver.rb").each { |_, line| assert_match(/\A    when "\w+" then send_request\(.*, params: /, line) }
    assert_equal 11, changed.fetch("spec/quint/product_page.qnt").size
    changed.fetch("spec/quint/product_page.qnt").each { |_, line| assert_match(/\A    (not\(gone\.get\(r\)\), \/\/ |\w+' = )/, line) }
  end

  def test_the_replay_passes_and_verify_finds_the_planted_stale_page
    assert_equal "passed", runs.planted.example(REPLAY)["status"], runs.planted.printed
    PLANTED.each do |expectation, bug|
      failure = runs.planted.example(VERIFY)["exception"]
      assert failure, "verify kept #{expectation}, although #{bug}\n#{runs.planted.printed}"
      assert_equal "QuintDriver::Violated", failure["class"], failure["message"]
      assert_match(/the expectation `#{expectation}` does not hold after step \d+ `restock_product`/, failure["message"])
    end
  end

  def test_every_example_passes_once_fixed_patch_is_applied
    assert_equal [ REPLAY, VERIFY ], runs.fixed.examples.map { _1["description"] }, runs.fixed.printed
    assert_empty runs.fixed.examples.reject { _1["status"] == "passed" }.map { _1["description"] }, runs.fixed.printed
  end

  # A review has no page of its own, so there is nothing to hold.
  def test_a_model_with_no_page_is_refused
    printed, status = runs.printed.fetch("Review")

    refute status.success?
    assert_equal "quint: no GET route reaches reviews#show, the page of a Review that draft --page-cache holds\n", printed
  end

  # The page sections of the skill and of both READMEs paste what the runs
  # printed: the files the draft wrote, the first run's Mismatch, and the
  # Violated of the shop as committed, each without its trace line.
  def test_the_docs_paste_what_the_draft_and_its_runs_printed
    pasted = [ runs.printed.fetch("Product").first, runs.first.example(REPLAY), runs.planted.example(VERIFY) ].map do |printed|
      printed.is_a?(String) ? printed : "#{printed.dig('exception', 'message').sub(/\ntrace: .*\z/, '')}\n"
    end
    { "skills/quint_driver/SKILL.md" => "## Draft from a cached page", "README.md" => "## Draft a spec of a cached page",
      "README.ja.md" => "## キャッシュしたページの仕様の下書きを作る" }.each do |doc, heading|
      section = File.read(File.join(ROOT, doc), encoding: "UTF-8")[/^#{heading}\n(.*?)(?=^## )/m, 1]
      assert section, "#{doc} has no #{heading} section"
      text = section.scan(/^```text\n(.*?)^```$/m).flatten
      refute_empty text, doc
      text.each { assert_includes pasted, _1, "#{doc} pastes text the draft and its runs did not print" }
    end
  end

  def test_an_app_without_a_spec_folder_gets_a_minitest_draft
    printed, status = runs.printed.fetch("Minitest")

    assert status.success?, printed
    assert_includes printed, "wrote test/quint/product_page_test.rb\nnext: bin/rails test test/quint/product_page_test.rb;"
    assert_match(/QuintDriver::Mismatch: quint: after step \d+ `\w+` .*, the driver differs from the trace\n/, runs.minitest)
  end
end
