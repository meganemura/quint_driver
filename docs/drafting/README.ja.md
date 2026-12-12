# 仕様の下書きとバグの発見

[quint_driver](../../README.ja.md)

## モデルから仕様の下書きを作る

アプリのルートで `quint_driver draft MODEL` を実行すると、ActiveRecord のモデル 1 つについて、最初の仕様とドライバーと example を書き出します。
これらはすぐにコンパイルでき、すぐに動きます。
そのため、空のファイルからではなく、動いているループから始められます。

```sh
QUINT=quint bundle exec quint_driver draft Parcel
```

```text
wrote spec/quint/parcel.qnt
wrote spec/quint/parcel_driver.rb
wrote spec/quint/parcel_spec.rb
next: bundle exec rspec spec/quint/parcel_spec.rb; its first run fails, and spec/quint/parcel.qnt says what to write
```

このコマンドはアプリを読み込み、モデルの列、enum、`inclusion` と `presence` と `uniqueness` のバリデーション、`belongs_to` の関連を読みます。
タイムスタンプ以外の各列は、レコード `r1` と `r2` を小さな値の集合に対応させる変数になります。
値の集合は、enum や inclusion の値、`false` と `true`、外部キーならレコード名か `""`、時刻なら設定済みかどうか、その他の文字列と数値なら TODO の集合です。
モデルの public メソッドのうち保存するものは、それぞれアクションになります。
メソッドが呼ぶ、モデルではないアプリの定数(API クライアントなど)には、ドライバーに代役ができます。
そのようなメソッドがないモデルには、列ごとに `update` のアクションが 1 つできます。
`spec/` フォルダのないアプリには、`test/quint/` に Minitest のテストを書きます。
このコマンドは既存のファイルを上書きしません。
スキーマはテストデータベースから読みます。
試したのは `db/schema.rb` を持つアプリだけで、`db/structure.sql` は対象外です。

下書きはまだ何も正しいことを言いません。
各アクションは、TODO のガードの後で、すべての変数をそのままにします。
そのため最初の実行は、コードが変えたものを示す `Mismatch` で失敗します。

```text
     QuintDriver::Mismatch:
       quint: after step 1 `assign_to` {"compartment" => "compartment2", "r" => "r2"}, the driver differs from the trace
         compartment_id: trace {"r1" => "", "r2" => ""}, driver {"r1" => "", "r2" => "compartment2"}
         pickup_code: trace {"r1" => "", "r2" => ""}, driver {"r1" => "", "r2" => "056153"}
```

その変化をアクションに書き、example をもう一度動かします。
アプリのコードで例外を出した手は、ガードを求めています。
トレースが一致したら、期待することを仕様に真偽値の `val` として書きます。
すると example の 2 つ目のテストが、4 ステップまでのすべての道筋でそれぞれを [`Quint.verify`](../drivers/README.ja.md#n-ステップまでのすべての道筋を確かめる) で確かめます。

## キャッシュしたページの仕様の下書きを作る

`quint_driver draft MODEL --page-cache` は、`caches_page` が各レコードについて保持するページと、それを書き直すジョブについて、同じ 3 つのファイルを書き出します。
`quint_driver targets` は、印を付けた行がページを保持するとき、このコマンドで出力を終えます。

```sh
QUINT=quint bundle exec quint_driver draft Product --page-cache
```

```text
wrote spec/quint/product_page.qnt
wrote spec/quint/product_page_driver.rb
wrote spec/quint/product_page_spec.rb
next: bundle exec rspec spec/quint/product_page_spec.rb; its first run fails, and spec/quint/product_page.qnt says what to write
```

仕様は、レコード `r1` と `r2` について、キャッシュされたページ(`"none"`、`"fresh"`、`"stale"` のいずれか)、そのレコードを名指すジョブが待っているかどうか、ページが 200 以外を返すかどうかを持ちます。
`view` はサインインしていない読者としてページを求め、`drain` は待っているすべてのジョブを実行します。
パスがレコードを名指すルート、またはコントローラーのアクションがキャッシュの行や `targets` が印を付けたジョブに届くルートは、それぞれすべての変数をそのままにするアクションになります。
下書きには 2 つの期待が付きます。
書き直すジョブが待っていない間はどのページも古くないこと、削除されたレコードはページを持たないことです。
最初の実行は、リクエストが変えたものを示す `Mismatch` で失敗します。

```text
quint: after step 2 `destroy_product` {"r" => "r2"}, the driver differs from the trace
  gone: trace {"r1" => false, "r2" => false}, driver {"r1" => false, "r2" => true}
steps:
  init {}
  drain {}
  destroy_product {"r" => "r2"}
```

モデルのときと同じように、各変化をそのアクションに書きます。
トレースが一致すると、`Quint.verify` が、ページを変えるのに書き直すジョブを積まないリクエストを示します。
アプリの `ActionController::Base` は、actionpack-page_caching gem が加える `page_cache_directory` を持つ必要があります。

## もっと大きな仕様:拒否と選択

クイックスタートの仕様は、1 つのレコードと 1 つの変数を持ちます。
同じアプリのこの仕様は、1 人の借り手の 2 つのローンを持ち、各アクションの金額と担当者を選び、各呼び出しの結果も比べます。
ドライバーは仕様の各ローンが得た id を覚え、行を仕様の変数として読み戻します。
`Loan#approve(officer)` は、承認済みのローン、借り手の上限を超えるローン、そして担当者がシニアでないときの 10000 セントを超えるローンを断ります。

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

トランザクションのフィクスチャは例の後に 1 回だけロールバックしますが、1 つの例は多くのトレースを再生します。
各トレースを専用のセーブポイントで包み、どのトレースもほかのトレースの行を読まないようにします。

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

50 本の各トレースが、本物のモデルとテストのデータベースで動き、ロールバックしました。
`Loan#approve` がちょうど 10000 セントでシニアを求める(`> 10_000` の代わりに `amount_cents >= 10_000`)と、同じコマンドは、そのようなローンを承認する最初のトレースで失敗します。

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

セーブポイントの代わりにドライバーの `init` で行を消す方法と、セーブポイントを joinable にしてはいけない理由は、[スキル](../../skills/quint_driver/SKILL.md)にあります。

## バグを探す

1 つのモデルを固めるのでなくバグを探すときは、仕様に 2 種類のものを書きます。
action には、癖も含めていまのコードの動きを書きます。
そうすれば、アプリはどのトレースにも従います。
外のサービスを呼ぶ action には、どの呼び出しが失敗するかを選ぶ引数を持たせます。
そうすれば、トレースはアプリの rescue も通ります。
真偽値の `val` には、運用する人が期待することを書きます。
コードはこちらを破るかもしれません。
そして期待ごとに `violate:` で Quint のトレースをそこへ向け、同じ名前を `invariants:` に渡してトレースを再生します。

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

`test/fixture/depot` は宅配ロッカーの小さな Rails アプリで、バグを 4 つ仕込んであります。
その `spec/quint/` が、この形でバグを探します。
どのバグも `QuintDriver::Violated` で失敗します。
アプリはどのステップでも仕様と一致したのに、運用する人の期待が成り立っていない、という意味です。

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

ここでは荷物は受け取られ、ボックスは空いたのに、ロッカーの制御装置はまだそのボックスの暗証番号を持っています。
受け取りのページが、制御装置のタイムアウトをトランザクションの中で rescue したからです。
`Violated` はバグの候補です。
探しているときの `Mismatch` は、たいてい仕様かドライバーの誤りです。
失敗を 1 つの example に固めるには、その `steps:` の下の文字列を `QuintDriver.replay_steps(spec, driver, <<~STEPS, invariants: [...])` に貼ります。
quint も Hegel も使わずに、その手順をもう一度動かします。
Quint のトレースにはいらない手順が混ざるので、`QuintDriver.shrink_steps` で同じ期待が破れるまま手順を減らしてから貼ります。
探す場所、候補の確かめ方、やめどきは、[スキル](../../skills/quint_driver/SKILL.md#hunt-for-bugs)にあります。
読み込みと書き込みの間に別のリクエストが入って更新が消えるバグは、`QuintDriver::Hold` でリクエストを途中で止めて探します。
書き方はスキルの [A request another one comes between](../../skills/quint_driver/SKILL.md#a-request-another-one-comes-between) にあります。
Quint のトレースは見本です。
あるステップ数までのすべての道筋を確かめるなら、[N ステップまでのすべての道筋を確かめる](../drivers/README.ja.md#n-ステップまでのすべての道筋を確かめる)を見てください。
