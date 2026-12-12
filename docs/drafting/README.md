# Draft specs and find bugs

[quint_driver](../../README.md)

## Draft a spec from a model

`quint_driver draft MODEL`, run in the root of the app, writes a first spec, driver and example for one ActiveRecord model. They compile and run at once, so you start from a running loop and not from a blank file:

```sh
QUINT=quint bundle exec quint_driver draft Parcel
```

```text
wrote spec/quint/parcel.qnt
wrote spec/quint/parcel_driver.rb
wrote spec/quint/parcel_spec.rb
next: bundle exec rspec spec/quint/parcel_spec.rb; its first run fails, and spec/quint/parcel.qnt says what to write
```

The command loads the app and reads the model's columns, enums, `inclusion`, `presence` and `uniqueness` validations, and `belongs_to` associations. Each column but the timestamps is a variable that maps the records `r1` and `r2` to a small set of values: the enum or inclusion values, `false` and `true`, a record name or `""` for a foreign key, set or not for a time, and a TODO set for other strings and numbers. Each public method of the model that saves is an action. A constant of the app that is no model and that a method calls, such as an API client, gets a stand-in in the driver. A model with no such method gets one `update` action for each column. An app with no `spec/` folder gets a Minitest test in `test/quint/`. The command never writes over a file. It reads the schema of the test database, and was tried only on apps with `db/schema.rb`; `db/structure.sql` is out of scope.

The draft says nothing true yet. Each action leaves every variable as it was, behind a guard that is a TODO, so the first run fails with a `Mismatch` that names what the code changed:

```text
     QuintDriver::Mismatch:
       quint: after step 1 `assign_to` {"compartment" => "compartment2", "r" => "r2"}, the driver differs from the trace
         compartment_id: trace {"r1" => "", "r2" => ""}, driver {"r1" => "", "r2" => "compartment2"}
         pickup_code: trace {"r1" => "", "r2" => ""}, driver {"r1" => "", "r2" => "056153"}
```

Write that change into the action, and run the example again. A step that raises in the app's code asks for a guard. When the traces agree, write what you expect as boolean `val`s in the spec. The example's second test then checks each one on every path of up to 4 steps with [`Quint.verify`](../drivers/README.md#check-every-path-up-to-n-steps).

## Draft a spec of a cached page

`quint_driver draft MODEL --page-cache` writes the same three files for the page that `caches_page` keeps of each record, and for the jobs that refill it. `quint_driver targets` ends with this command when a line it marks keeps a page:

```sh
QUINT=quint bundle exec quint_driver draft Product --page-cache
```

```text
wrote spec/quint/product_page.qnt
wrote spec/quint/product_page_driver.rb
wrote spec/quint/product_page_spec.rb
next: bundle exec rspec spec/quint/product_page_spec.rb; its first run fails, and spec/quint/product_page.qnt says what to write
```

The spec holds, for the records `r1` and `r2`, the cached page (`"none"`, `"fresh"` or `"stale"`), whether a job that names the record waits, and whether the page no longer answers 200. `view` asks for the page as a reader who is not signed in, and `drain` runs every job that waits. Each other route whose path names the record, or whose controller action reaches a cache line or a job that `targets` marks, is an action that leaves every variable as it was. Two expectations come with the draft: no page is stale while no job waits to refill it, and a deleted record has no page. The first run fails with a `Mismatch` that names what a request changed:

```text
quint: after step 2 `destroy_product` {"r" => "r2"}, the driver differs from the trace
  gone: trace {"r1" => false, "r2" => false}, driver {"r1" => false, "r2" => true}
steps:
  init {}
  drain {}
  destroy_product {"r" => "r2"}
```

Write each change into its action, as for a model. When the traces agree, `Quint.verify` names a request that changes the page and queues no job to refill it. The app's `ActionController::Base` must have a `page_cache_directory`, as the actionpack-page_caching gem adds.

## A bigger spec: refusals and picks

The quick start's spec has one record and one variable. This spec of the same app has two loans of one borrower, picks the amount and the officer for each action, and compares the outcome of every call too. The driver keeps the id each loan of the spec got, and reads the rows back as the spec's variables. `Loan#approve(officer)` refuses a loan that is already approved, one over the borrower's limit, and one above 10000 cents when the officer is not senior:

```ruby
# spec/quint/approval_driver.rb
class ApprovalDriver
  LOANS = %w[l1 l2].freeze

  def step(action, picks)
    @outcome = "Done"
    case action.delete_suffix("_refused")
    when "init"
      @borrower = Borrower.create!(name: "Ada", limit_cents: 20_000)
      @ids = {}
    when "open"
      @ids[picks.fetch("l")] = LoanDesk.open(@borrower, picks.fetch("a")).id
    when "approve"
      officer = {name: "Grace", senior: picks.fetch("senior")}
      result = Loan.find(@ids.fetch(picks.fetch("l"))).approve(officer)
      @outcome = ["Refused", result.to_s] unless result == :approved
    end
  end

  def state
    loans = LOANS.to_h { [_1, @ids[_1] && Loan.find(@ids[_1])] }
    {
      "amount" => loans.transform_values { _1&.amount_cents || 0 },
      "approved" => loans.transform_values { _1&.state == "approved" },
      "outcome" => @outcome
    }
  end
end
```

A transactional fixture rolls back once, after the example, but one example replays many traces. Wrap each trace in a savepoint of its own, so no trace reads the rows of another:

```ruby
# spec/quint/approval_spec.rb
require "rails_helper"
require "quint_driver"
require_relative "approval_driver"

RSpec.describe Loan, type: :model do
  def rolled_back
    ActiveRecord::Base.transaction(requires_new: true, joinable: false) do
      yield
      raise ActiveRecord::Rollback
    end
  end

  it "follows every trace Quint writes for approval.qnt" do
    QuintDriver::Quint.simulate("spec/quint/approval.qnt", traces: 50, max_steps: 8, seed: "1") do |path|
      rolled_back { QuintDriver::Trace.replay(path, ApprovalDriver.new) }
    end
  end
end
```

<details>
<summary>spec/quint/approval.qnt</summary>

```quint
// Two loans of one borrower with a limit of 20000 cents. A clerk approves
// up to 10000 cents, and a senior officer approves any amount. approve has
// a refused twin, so a trace checks the refusals too.
module approval {
  type Outcome = Done | Refused(str)

  pure val LOANS = Set("l1", "l2")
  pure val AMOUNTS = Set(500, 10000, 15000)
  pure val LIMIT = 20000

  // 0 means the loan is not open yet.
  var amount: str -> int
  var approved: str -> bool
  var outcome: Outcome

  pure def approvedCents(a: str -> int, ap: str -> bool): int =
    LOANS.filter(l => ap.get(l)).fold(0, (sum, l) => sum + a.get(l))
  pure def refusal(a: str -> int, ap: str -> bool, l: str, senior: bool): str =
    if (ap.get(l)) "already"
    else if (approvedCents(a, ap) + a.get(l) > LIMIT) "over_limit"
    else if (a.get(l) > 10000 and not(senior)) "needs_senior"
    else ""

  action init = all {
    amount' = LOANS.mapBy(_ => 0),
    approved' = LOANS.mapBy(_ => false),
    outcome' = Done,
  }

  action open(l: str, a: int): bool = all {
    amount.get(l) == 0,
    amount' = amount.put(l, a),
    approved' = approved,
    outcome' = Done,
  }
  action approve(l: str, senior: bool): bool = all {
    amount.get(l) > 0,
    refusal(amount, approved, l, senior) == "",
    amount' = amount,
    approved' = approved.put(l, true),
    outcome' = Done,
  }
  action approve_refused(l: str, senior: bool): bool = all {
    amount.get(l) > 0,
    refusal(amount, approved, l, senior) != "",
    amount' = amount,
    approved' = approved,
    outcome' = Refused(refusal(amount, approved, l, senior)),
  }

  action step = any {
    nondet l = LOANS.oneOf()
    nondet a = AMOUNTS.oneOf()
    any { open(l, a) },
    nondet l = LOANS.oneOf()
    nondet senior = Set(true, false).oneOf()
    any { approve(l, senior), approve_refused(l, senior) },
  }

  val within_limit = approvedCents(amount, approved) <= LIMIT
}
```

</details>

```sh
QUINT=quint bundle exec rspec spec/quint/approval_spec.rb
```

```text
.

Finished in 1.22 seconds (files took 0.91182 seconds to load)
1 example, 0 failures
```

Each of the 50 traces ran on the real models and the test database, and rolled back. When `Loan#approve` asks for a senior officer at exactly 10000 cents (`amount_cents >= 10_000` in place of `> 10_000`), the same command fails at the first trace that approves such a loan:

```text
     QuintDriver::Mismatch:
       quint: after step 6 `approve` {"l" => "l1", "senior" => false}, the driver differs from the trace
         approved: trace {"l1" => true, "l2" => true}, driver {"l1" => false, "l2" => true}
         outcome: trace "Done", driver ["Refused", "needs_senior"]
       steps:
         init {}
         open {"a" => 500, "l" => "l2"}
         approve {"l" => "l2", "senior" => false}
         open {"a" => 10000, "l" => "l1"}
         approve_refused {"l" => "l2", "senior" => false}
         approve_refused {"l" => "l2", "senior" => true}
         approve {"l" => "l1", "senior" => false}
       trace: trace_1.itf.json of Quint.simulate("spec/quint/approval.qnt", traces: 50, max_steps: 8, seed: "1", step: "step", backend: "rust")
```

To delete the rows in the driver's `init` instead of a savepoint, and for the reason the savepoint must not be joinable, see the [skill](../../skills/quint_driver/SKILL.md).

## Hunt for bugs

To find bugs, not to pin one model, write two things in the spec. Actions describe what the code does now, quirks included, so the app follows every trace. Give an action that calls an outside service a pick that says which call fails, so a trace also runs the app's rescue. Boolean `val`s describe what the operator expects, and the code may break them. Then aim Quint at each expectation with `violate:`, and replay its traces with the same name in `invariants:`:

```ruby
  expectations.each do |expectation|
    it "keeps #{expectation} on the traces Quint aims at it" do
      simulation = QuintDriver::Quint.simulate(qnt, traces: 200, max_steps: 12, seed: "1", violate: expectation) do |path|
        rolled_back { QuintDriver::Trace.replay(path, driver, spec:, invariants: [ expectation ], ignore:) }
      end
      expect(simulation.never).to be_empty
    end
  end
```

`test/fixture/depot` is a small Rails app of parcel lockers with four bugs planted in it, and its `spec/quint/` hunts for them this way. Each bug fails as a `QuintDriver::Violated`: the app agreed with the spec at every step, and the operator's expectation still does not hold.

```text
quint: the system agreed with the spec at every step, and the expectation `free_compartment_has_no_code` does not hold after step 2 `release` {"offline" => 1, "p" => "p3"}
steps:
  init {}
  assignParcel {"offline" => 2, "p" => "p3"}
  release {"offline" => 1, "p" => "p3"}
state:
  everDone: {}
  intake: "none"
  live: {1}
  place: {"p1" => "Waiting", "p2" => "Waiting", "p3" => "Collected"}
  row: {"p1" => "", "p2" => "", "p3" => ""}
```

Here the parcel is collected and the compartment is free, but the locker controller still holds its code: the release page rescued the controller's time-out inside its transaction. A `Violated` is a bug suspect, and a `Mismatch` in a hunt is most often an error in the spec or the driver. To pin a failure as one example, paste the text under its `steps:` into `QuintDriver.replay_steps(spec, driver, <<~STEPS, invariants: [...])`, which runs those steps again with no quint run and no Hegel. Quint's trace holds steps the failure does not need, so `QuintDriver.shrink_steps` takes them out first while the same expectation still breaks. The [skill](../../skills/quint_driver/SKILL.md#hunt-for-bugs) has the full loop: where to look, how to confirm a suspect, and when to stop. To find an update lost between a read and a write, hold a request part way with `QuintDriver::Hold`, as the skill's [A request another one comes between](../../skills/quint_driver/SKILL.md#a-request-another-one-comes-between) shows. Quint's traces are samples; to check every path up to a number of steps, see [Check every path up to N steps](../drivers/README.md#check-every-path-up-to-n-steps).

---

[Japanese](README.ja.md)
