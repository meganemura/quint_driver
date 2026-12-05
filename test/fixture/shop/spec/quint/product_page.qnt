// A draft of a spec of the cached page of a Product and the jobs
// that refill it, from `quint_driver draft Product --page-cache`. The page is
// GET /products/:id, ProductsController#show. view and drain say what a page
// cache and a queue do; each request leaves every variable as it was,
// behind a guard that is a TODO. Run `bundle exec rspec spec/quint/product_page_spec.rb`.
// A Mismatch names a variable the code changed, with the spec's value
// and the code's: write that change into the action, then run it again.
// A request that changes what the page shows sets page' = changed(r),
// and one that queues a job for the record sets queued' = queued.set(r, true).
// A step that raised asks for a guard, or for the params the driver
// sends. When the traces agree, the example checks the expectations at
// the end on every path with Quint.verify.
module product_page {
  // The Product records the driver creates.
  pure val RECORDS = Set("r1", "r2")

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

  // POST /products/:id/restock, ProductsController#restock.
  action restock_product(r: str): bool = all {
    not(gone.get(r)), // the app answers 404 for a gone record
    page' = changed(r),
    queued' = queued,
    gone' = gone,
  }

  // POST /products/:product_id/reviews, ReviewsController#create.
  // deferred app/controllers/reviews_controller.rb:5  RefillPageJob.perform_later(product_path(product))
  action create_review(r: str): bool = all {
    not(gone.get(r)), // the app answers 404 for a gone record
    page' = changed(r),
    queued' = queued.set(r, true),
    gone' = gone,
  }

  // PATCH /products/:id, ProductsController#update.
  // deferred app/controllers/products_controller.rb:13  RefillPageJob.perform_later(product_path(product))
  action update_product(r: str): bool = all {
    not(gone.get(r)), // the app answers 404 for a gone record
    page' = changed(r),
    queued' = queued.set(r, true),
    gone' = gone,
  }

  // DELETE /products/:id, ProductsController#destroy.
  // cache app/controllers/products_controller.rb:27  expire_page(product_path(product))
  action destroy_product(r: str): bool = all {
    not(gone.get(r)), // the app answers 404 for a gone record
    page' = page.set(r, "none"),
    queued' = queued,
    gone' = gone.set(r, true),
  }

  // The queue runs every job that waits. A job that refills a page leaves
  // it fresh, and writes nothing for a record whose page no longer renders.
  action drain: bool = all {
    page' = RECORDS.mapBy(r => if (queued.get(r) and not(gone.get(r))) "fresh" else page.get(r)),
    queued' = RECORDS.mapBy(_ => false),
    gone' = gone,
  }

  action step = any {
    nondet r = RECORDS.oneOf()
    view(r),
    nondet r = RECORDS.oneOf()
    restock_product(r),
    nondet r = RECORDS.oneOf()
    create_review(r),
    nondet r = RECORDS.oneOf()
    update_product(r),
    nondet r = RECORDS.oneOf()
    destroy_product(r),
    drain,
  }

  // When no job waits for a record, its cached page is not stale.
  val idle_page_is_fresh = RECORDS.forall(r => not(queued.get(r)) implies page.get(r) != "stale")
  // A record whose page no longer renders has no cached page.
  val gone_record_has_no_page = RECORDS.forall(r => gone.get(r) implies page.get(r) == "none")
}
