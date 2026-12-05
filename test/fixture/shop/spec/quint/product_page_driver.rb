# A draft driver for spec/quint/product_page.qnt, from `quint_driver draft Product --page-cache`.
# view asks for the page of the Product the pick r names as a reader
# who is not signed in, each request action sends its request for that
# record, and drain runs the jobs that wait. state reports, for r1 and r2,
# the cached page, whether a job that names the record waits, and whether
# its page still renders.
require "fileutils"
require "json"
require "tmpdir"

class ProductPageDriver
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
      @records["r1"] = Product.create!(name: "r1")
      @records["r2"] = Product.create!(name: "r2")
      # TODO: sign @writer in as a user who may send every request below.
      @writer = session
      @reader = session
    # The web server serves a cached page without the app.
    when "view" then @reader.get(page_path(record)) unless File.exist?(cached(record))
    # Each request goes with no params. TODO: give each the params it needs;
    # one that answers 400 or more raises and names itself.
    when "restock_product" then send_request(:post, "/products/#{record.to_param}/restock") # ProductsController#restock
    when "create_review" then send_request(:post, "/products/#{record.to_param}/reviews", params: { body: "Works well." }) # ReviewsController#create
    when "update_product" then send_request(:patch, "/products/#{record.to_param}", params: { product: { name: SecureRandom.hex(4) } }) # ProductsController#update
    when "destroy_product" then send_request(:delete, "/products/#{record.to_param}") # ProductsController#destroy
    when "drain" then drain
    end
  end

  def state
    records = ["r1", "r2"].to_h { [ _1, @records[_1] ] }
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

    # The path of the record's page, from GET /products/:id. TODO: build it as
    # the app links the page when the path holds more than the record's param.
    def page_path(record) = "/products/#{record.to_param}"

    # The file caches_page keeps the page in.
    def cached(record) = File.join(@pages, "#{page_path(record)}.html")

    # A request that answers 400 or more changed nothing: it needs params,
    # or the app refuses it, which is a guard of its action.
    def send_request(verb, path, **options)
      @writer.public_send(verb, path, **options)
      status = @writer.response.status
      raise "#{verb.upcase} #{path} answered #{status}" if status >= 400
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
