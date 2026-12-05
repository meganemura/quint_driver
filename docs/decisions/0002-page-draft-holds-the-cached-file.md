# 2. `quint_driver draft --page-cache` holds the cached file and the queue

## Context

A page that `caches_page` writes to a file, and a job that writes it again after a change, are a copy of a record that every request changing the record must refresh or remove. `quint_driver draft MODEL` drafts the columns of a model, which say nothing about that copy. `draft MODEL --page-cache` drafts the copy instead, with the same writer and the same example loop. Four choices shape it:

- What the spec holds of a page. A version number per record was possible, but no driver can read a version from HTML. The driver reads the cached file and compares it with a fresh render, with caching off, so the spec holds what a reader would see: `"none"`, `"fresh"` or `"stale"`. `queued` says a job that names the record waits, and `gone` says the page no longer answers 200.
- What the draft writes as true. `view` and `drain` are what a page cache and a queue do in any app, so the draft writes them. The web server serves a file without the app, so `view` writes a page only when there is none. A refill renders the path as a reader would, and a path that answers 404 caches nothing, so `drain` leaves the page of a deleted record as it was. A request is the app's own, so each one starts by changing nothing, as each action of a model draft does.
- Which routes are actions. Each route other than GET whose path names the record, or whose controller action reaches a `cache` line or a queued job that `targets` marks, in its body or one call down. In `test/fixture/shop`, the request that has the planted bug reaches no such line; it is an action because its path names the product. A filter on hits alone would leave out the request that needs a refill most.
- Where `targets` points to the draft. Only a line that keeps a page as a file (`caches_page`, `cache_page`, `expire_page`) ends the report with the command. `test/fixture/depot` has `deferred` hits and no page, and the draft refuses an app with no `page_cache_directory`, so a pointer on every `cache` or `deferred` hit would name a command that refuses.

## Decision

The draft holds `page`, `queued` and `gone` for the records `r1` and `r2`, writes `view` and `drain`, starts each request as no change behind a TODO guard, and comes with two expectations: `idle_page_is_fresh` and `gone_record_has_no_page`. `targets` names the draft only for a page cache.

On the shop, the first run failed with a `Mismatch` on `destroy_product`. The next runs named the other changes, a `StepRaised` of `PATCH /products/2 answered 400` asked for params, and one of `POST /products/3/reviews answered 404` asked for the guard of a deleted product. After 11 lines of the spec and 2 lines of the driver, written as the runs asked, the replay passed and `Quint.verify` raised a `Violated` of `idle_page_is_fresh` after `view` and `restock_product`. With `fixed.patch`, both examples pass. `test/page_draft_test.rb` checks that the shop's `spec/quint` differs from the draft in those lines only.

## Consequences

- The app must answer `ActionController::Base.page_cache_directory`, as the actionpack-page_caching gem adds. The shop has no gem of its own for it: an initializer stands in for the part of the gem it uses.
- `Rails.cache` entries, action caching and fragment caching are not drafted.
- The driver runs the jobs from Active Job's test adapter. A job that raises fails there and the rest still run, as in a queue; the page it left shows in `state`. A Sidekiq job is not read.
- A page that shows a time or a token on every render looks stale after no change. The driver's `NOISE` takes out the CSRF token and the nonce, and a `Mismatch` of that kind asks for one more pattern.
