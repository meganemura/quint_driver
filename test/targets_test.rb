require_relative "test_helper"
require "open3"
require "rbconfig"
require "tmpdir"

class TargetsTest < Minitest::Test
  COMMAND = File.expand_path("../exe/quint_driver", __dir__)
  ROOT = File.expand_path("..", __dir__)

  # The depot's four planted bugs sit in the three files ranked first.
  def test_the_depot_s_planted_bugs_lead_the_ranking_and_the_skill_shows_it
    output, status = Open3.capture2e(RbConfig.ruby, COMMAND, "targets", "test/fixture/depot", "--top", "3", chdir: ROOT)

    assert status.success?, output
    assert_equal %w[app/jobs/intake_job.rb app/controllers/assignments_controller.rb app/controllers/releases_controller.rb],
                 output.scan(/^(\S+\.rb):/).flatten
    skill = File.read(File.join(ROOT, "skills/quint_driver/SKILL.md"))
    assert_includes skill, "```sh\nbundle exec quint_driver targets test/fixture/depot --top 3\n```\n\n```text\n#{output}```\n"
  end

  def test_a_call_that_drops_what_a_method_that_can_fail_answers_is_a_hit
    Dir.mktmpdir do |app|
      write(app, "app/services/hold.rb", <<~RUBY)
        class Hold
          def self.place(rental)
            rental.update(held: true)
          end
        end
      RUBY
      write(app, "app/services/start.rb", <<~RUBY)
        class Start
          # rescue here is a comment, not a hit
          def call(rental)
            Hold.place(rental)
            kept = Hold.place(rental)
          end
        end
      RUBY
      write(app, "spec/start_spec.rb", "Rental.transaction do\nend\n")

      hits = QuintDriver::Targets.scan(app).map { [ _1.kind, _1.file, _1.line ] }

      assert_equal [ [ "unchecked-save", "app/services/hold.rb", 3 ], [ "dropped-result", "app/services/start.rb", 4 ] ], hits
    end
  end

  def test_an_app_with_no_hit_says_so_and_what_to_read_instead
    Dir.mktmpdir do |app|
      write(app, "app/models/note.rb", "class Note\nend\n")

      assert_equal <<~TEXT, QuintDriver::Targets.report(app)
        No hit under #{app}/app or #{app}/lib.
        That says no line matched, not that a hunt cannot pay here. List the entry points (controllers, jobs, rake tasks), ask which of them write the same rows, and read where one of them calls a service that can fail.
      TEXT
    end
  end

  def test_masking_multibyte_tokens_preserves_the_byte_offset_of_a_path_call
    Dir.mktmpdir do |app|
      write(app, "lib/order.rb", <<~RUBY.chomp)
        # 注文.delete_all
        note = <<~TEXT
          棚.update_all
        TEXT
        label = "棚"; store.post("/order")
        __END__
        store.delete_all
      RUBY

      hits = QuintDriver::Targets.scan(app).map { [ _1.kind, _1.line ] }
      assert_equal [ [ "outside", 5 ] ], hits
    end
  end

  # Comments, strings, heredocs, regexps and =begin blocks hold words such
  # as save and rescue that are no code, and a save the line itself reads is
  # checked.
  def test_text_that_is_no_code_and_a_save_the_line_reads_are_no_hits
    Dir.mktmpdir do |app|
      write(app, "app/models/report.rb", <<~'RUBY')
        =begin
        user.save
        rescue
        =end
        class Report
          SQL = <<~TEXT
            update reports set seen = 1
          TEXT
          PATTERN = /\bsave\b/
          def run
            log "rescue me"
            ok # return false when the rate is off
            user.save or raise "no"
            user.save || raise("no")
          end
        end
      RUBY

      assert_empty QuintDriver::Targets.scan(app)
    end
  end

  # The method a line sits in is the def that holds it: a save after a def
  # has ended belongs to no method, so a call of that def drops nothing.
  # And a method named as many others are, such as call, counts only where
  # its class is named.
  def test_a_dropped_result_needs_the_def_that_holds_the_save_and_a_common_name_its_class
    Dir.mktmpdir do |app|
      write(app, "app/models/a.rb", "class A\n  def one\n  end\n  CONST = 1\n  update\nend\n")
      write(app, "app/services/charge.rb", "class Charge\n  def call\n    @order.save\n  end\nend\n")
      write(app, "app/controllers/orders_controller.rb", <<~RUBY)
        class OrdersController
          def create
            one
            Notify.call(user)
            Charge.new(order).call
          end
        end
      RUBY

      hits = QuintDriver::Targets.scan(app).map { [ _1.kind, _1.file, _1.line ] }

      assert_equal [ [ "unchecked-save", "app/models/a.rb", 5 ], [ "unchecked-save", "app/services/charge.rb", 3 ],
                     [ "dropped-result", "app/controllers/orders_controller.rb", 5 ] ], hits
    end
  end

  # A check of what the app stored, then a write with no lock, is where two
  # requests can both pass the check. A check of the arguments alone, or a
  # method that takes a lock, is not.
  def test_a_write_after_a_check_of_stored_state_with_no_lock_is_a_hit
    Dir.mktmpdir do |app|
      write(app, "app/models/loan.rb", <<~RUBY)
        class Loan
          def approve(officer)
            return :already if state == "approved"
            return :over if borrower.approved_cents + amount_cents > borrower.limit_cents

            update!(state: "approved", approved_by: officer.fetch(:name))
          end

          def rename(name)
            return :blank if name.empty?

            update!(name: name)
          end

          def close
            with_lock do
              return if state == "closed"

              update!(state: "closed")
            end
          end
        end
      RUBY
      write(app, "app/controllers/shelves_controller.rb", <<~RUBY)
        class ShelvesController
          def create
            shelf = Shelf.free.first
            return head(:conflict) unless shelf

            loan.place_on(shelf)
          end
        end
      RUBY
      write(app, "app/models/book.rb", "class Book\n  def place_on(shelf)\n    update!(shelf:)\n  end\nend\n")

      hits = QuintDriver::Targets.scan(app).select { _1.kind == "check-then-write" }.map { [ _1.file, _1.line ] }

      assert_equal [ [ "app/controllers/shelves_controller.rb", 6 ], [ "app/models/loan.rb", 6 ] ], hits
    end
  end

  # A lock on disk is a row too: two runs can both read that no one holds
  # it before either creates its file.
  def test_a_file_created_after_a_check_of_what_is_on_disk_is_a_hit
    Dir.mktmpdir do |app|
      write(app, "lib/walk_lock.rb", <<~RUBY)
        module WalkLock
          def self.take(dir)
            top = Dir.children(dir).max
            return :held if top && alive?(File.read(File.join(dir, top)).to_i)

            next_file = File.join(dir, (top.to_i + 1).to_s)
            :raced unless link_whole(next_file, Process.pid.to_s)
          end

          def self.link_whole(target, text)
            File.write("\#{target}.tmp", text)
            File.link("\#{target}.tmp", target)
          end

          def self.alive?(pid) = pid.positive?
        end
      RUBY

      hits = QuintDriver::Targets.scan(app).select { _1.kind == "check-then-write" }.map { [ _1.file, _1.line, _1.code ] }

      assert_equal [ [ "lib/walk_lock.rb", 7, ":raced unless link_whole(next_file, Process.pid.to_s)" ] ], hits
    end
  end

  # A cached page and a job that runs later each hold a copy of a record
  # that every action changing the record must refresh or remove.
  def test_a_cache_and_work_that_runs_later_are_hits
    Dir.mktmpdir do |app|
      write(app, "app/controllers/posts_controller.rb", <<~RUBY)
        class PostsController < ApplicationController
          caches_page :show
          # Rails.cache.write here is a comment, not a hit

          def update
            Rails.cache.delete("post-\#{@post.id}")
            RefreshJob.set(wait: 2.minutes).perform_later(@post)
          end
        end
      RUBY
      write(app, "app/jobs/refresh_job.rb", <<~RUBY)
        class RefreshJob < ApplicationJob
          limits_concurrency to: 1, key: ->(post) { post.id }
        end
      RUBY

      hits = QuintDriver::Targets.scan(app).select { %w[cache deferred].include?(_1.kind) }.map { [ _1.kind, _1.file, _1.line ] }.sort

      assert_equal [ [ "cache", "app/controllers/posts_controller.rb", 2 ], [ "cache", "app/controllers/posts_controller.rb", 6 ],
                     [ "deferred", "app/controllers/posts_controller.rb", 7 ], [ "deferred", "app/jobs/refresh_job.rb", 2 ] ], hits
    end
  end

  # An HTTP verb is an outside call when a client sends it or it names a
  # path or a URL. The same verbs on a cache, a hash, ENV or ARGV change
  # nothing outside the process.
  def test_an_http_verb_is_outside_only_on_a_client_or_with_a_path
    Dir.mktmpdir do |app|
      calls = {
        'conn.post("/charges", body)' => true,
        'response = @http.get(url)' => true,
        'client.delete(id)' => true,
        'connection.put(path, json)' => true,
        'http_client.post("charges", body)' => true,
        'api_client.get("users/1")' => true,
        '@stripe_client.post(url, body)' => true,
        'HTTP.get(url)' => true,
        'Shipper.patch("https://ship.example/v1/parcels", body)' => true,
        'Rails.cache.delete("post-#{id}")' => false,
        'force = argv.delete("--force")' => false,
        'ENV.delete("HOLDFAST_TURN")' => false,
        'attrs.delete("factory")' => false,
        'session.delete(:return_to)' => false,
        'params.get("q")' => false,
        'reconnection.get(x)' => false,
        'Rails.cache.delete("/posts/1")' => false,
        'uri = URI::HTTP.build(host: host)' => false,
        'rescue HTTP::Error => e' => false,
        'params.get(:q) # see conn.post("/charges")' => false,
        'puts("x.post(\'/charges\')"); params.get(:q)' => false,
        '# conn.post("/charges") is a comment' => false
      }
      write(app, "lib/calls.rb", calls.keys.join("\n") + "\n")

      outside = QuintDriver::Targets.scan(app).select { _1.kind == "outside" }.map(&:code)

      assert_equal calls.select { _2 }.keys, outside
    end
  end

  # ENV.update merges into the process's environment, no row and no file,
  # so it is no save and no write after a check. A record's update in the
  # same place is both.
  def test_env_update_is_no_save_and_no_write
    Dir.mktmpdir do |app|
      write(app, "lib/turn.rb", <<~RUBY)
        class Turn
          def swap(saved)
            return if @held

            ENV.update(saved)
            ::ENV.update(saved)
            Object::ENV.update(saved)
          end

          def keep(saved)
            return if @held

            record.update(saved)
          end
        end
      RUBY

      hits = QuintDriver::Targets.scan(app).map { [ _1.kind, _1.line ] }

      assert_equal [ [ "unchecked-save", 13 ], [ "check-then-write", 13 ] ], hits
    end
  end

  # Each form the cache and deferred kinds name is a line of its own, so a
  # form the patterns lose fails here. The last line is no cache: the name
  # only ends in Rails.
  def test_each_cache_and_deferred_form_is_a_hit_of_its_own
    Dir.mktmpdir do |app|
      forms = {
        'Rails.cache.write("k", 1)' => "cache",
        'Rails.cache.fetch("k") { 1 }' => "cache",
        'Rails.cache.delete("k")' => "cache",
        'Rails.cache.delete_matched("k")' => "cache",
        'Rails.cache.increment("k")' => "cache",
        'Rails.cache.decrement("k")' => "cache",
        'Rails.cache.write_multi("k" => 1)' => "cache",
        'Rails.cache.fetch_multi("k") { 1 }' => "cache",
        'Rails.cache.delete_multi(["k"])' => "cache",
        "caches_page :show" => "cache",
        "caches_action :show" => "cache",
        "cache_page body, path" => "cache",
        "expire_page :show" => "cache",
        "expire_action :show" => "cache",
        "expire_fragment :row" => "cache",
        "RefreshJob.perform_later(post)" => "deferred",
        "ActiveJob.perform_all_later(jobs)" => "deferred",
        "PostMailer.changed(post).deliver_later" => "deferred",
        "limits_concurrency to: 1, key: :id" => "deferred",
        "after_commit :refresh" => "deferred",
        "after_create_commit :refresh" => "deferred",
        "after_update_commit :refresh" => "deferred",
        "after_destroy_commit :refresh" => "deferred",
        "after_save_commit :refresh" => "deferred",
        "later = RefreshJob.set(wait: 1.minute)" => "deferred",
        "later = RefreshJob.set(queue: :low, wait_until: noon)" => "deferred",
        "RefreshWorker.perform_async(post.id)" => "deferred",
        "RefreshWorker.perform_in(5.minutes, post.id)" => "deferred",
        "RefreshWorker.perform_at(noon, post.id)" => "deferred",
        'PageRails.cache.write("k", 1)' => nil
      }
      write(app, "app/models/post.rb", forms.keys.join("\n") + "\n")

      hits = QuintDriver::Targets.scan(app).map { [ _1.line, _1.kind ] }

      assert_equal forms.values.each_with_index.filter_map { |kind, index| [ index + 1, kind ] if kind }, hits
    end
  end

  # A line that keeps a page as a file ends the report with the command
  # that drafts a spec of the page, named after the model of the controller
  # that caches it. A job or a Rails.cache write alone names no page to hold.
  def test_a_cached_page_ends_the_report_with_the_draft_that_holds_it
    output, status = Open3.capture2e(RbConfig.ruby, COMMAND, "targets", "test/fixture/shop", chdir: ROOT)

    assert status.success?, output
    assert output.end_with?("\n\nnext: bundle exec quint_driver draft Product --page-cache " \
                            "writes a spec of the cached page and the jobs that refill it\n"), output
    { { "app/controllers/admin/line_items_controller.rb" => "caches_page :show\n" } => "draft LineItem --page-cache writes",
      { "app/controllers/categories_controller.rb" => "caches_page :show\n" } => "draft Category --page-cache writes",
      { "app/controllers/about_controller.rb" => "caches_page :about\n",
        "app/controllers/stories_controller.rb" => "caches_page :show\n",
        "app/models/story.rb" => "class Story\nend\n" } => "draft Story --page-cache writes",
      { "app/jobs/sweep_job.rb" => "expire_page(path)\n" } => "draft MODEL --page-cache, with MODEL the model whose page these lines cache,",
      { "app/jobs/refresh_job.rb" => "RefreshJob.perform_later(post)\nRails.cache.delete(key)\n" } => nil }.each do |files, named|
      Dir.mktmpdir do |app|
        files.each { write(app, _1, _2) }
        last = QuintDriver::Targets.report(app).lines.last

        if named then assert_includes last, "next: bundle exec quint_driver #{named}"
        else refute_match(/\Anext: /, last)
        end
      end
    end
  end

  def test_a_directory_named_like_a_ruby_file_is_skipped
    Dir.mktmpdir do |app|
      write(app, "app/a.rb/keep", "")

      assert_empty QuintDriver::Targets.scan(app)
    end
  end

  def test_the_command_refuses_a_top_below_one_and_a_directory_that_is_not_there
    output, status = Open3.capture2e(RbConfig.ruby, COMMAND, "targets", "test/fixture/depot", "--top", "0", chdir: ROOT)
    refute status.success?
    assert_equal "quint: top takes 1 or more, not 0\n", output

    output, status = Open3.capture2e(RbConfig.ruby, COMMAND, "targets", "no/such/app", chdir: ROOT)
    refute status.success?
    assert_equal "quint: no directory no/such/app\n", output
  end

  private
    def write(root, path, text)
      FileUtils.mkdir_p(File.dirname(File.join(root, path)))
      File.write(File.join(root, path), text)
    end
end
