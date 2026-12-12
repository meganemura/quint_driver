# ドライバーの作成と実行

[quint_driver](../../README.ja.md)

## ドライバーを書く

ドライバーは、仕様のアクションをシステムで動かし、システムの状態を仕様の言葉で読み戻します。
`bundle exec quint_driver outline spec.qnt` は、書き始めるためのドライバーを出力します。
各アクションと受け取る選択、`state` が返す各変数とその値の Ruby での形、そして期待が並びます。
どのドライバーも step アクションを動かせないときは、理由を出して終了コード 1 で終わります。

```ruby
class LoansDriver
  # 仕様のアクションを 1 つ動かします。どの手順も最初は "init" です。
  # +picks+ は nondet の値で、たとえば { "m" => "m1", "b" => "b2" } です。
  def step(action, picks)
    @outcome = "Done"
    case action.delete_suffix("_refused")
    when "init" then @loans = Loans.new
    when "borrow" then @loans.borrow(picks.fetch("m"), picks.fetch("b"))
    when "give_back" then @loans.give_back(picks.fetch("b"))
    end
  rescue Loans::Refused => refusal
    @outcome = [ "Refused", refusal.reason.to_s ]
  end

  # 仕様の変数をすべて素の Ruby の値で返します。返さない変数があると、そのステップは失敗します。
  def state
    { "holder" => %w[b1 b2 b3].to_h { [ _1, @loans.holder(_1) || "" ] }, "outcome" => @outcome }
  end
end
```

素の値の対応は次のとおりです。
Quint の集合は `Set`、マップは `Hash`、タプルとリストは `Array`、レコードは文字列のキーを持つ `Hash` です。
直和型はタグになり、値を持つときは `[タグ, 値]` になります。
`None` と `Some` の場合を持つ直和型、つまり Option は、`None` なら `nil`、`Some` ならその値そのものです。
再生でもマシンでも同じです。

`state` が返さない変数があると、そのステップは失敗し、メッセージがその変数を名指しします。
例えば `count: trace 0, but the driver's state leaves count out` です。
そのため、返し忘れた変数が通ってしまうことはありません。
仕様は、リモートのサービスが返す答えのようなコードの外の世界を、変数で表すことがあります。
ドライバーがスタブを用意するために読むだけの変数は、`Trace.replay` か `QuintDriver.machine` の `ignore:` に名前を渡すと、比べなくなります。

仕様、システム、ドライバーをそろえた例は [examples/loans](../../examples/loans) にあります。

## 動かす

```ruby
require "quint_driver"

spec = QuintDriver::Spec.new("loans.qnt", main: "loans")

# トレース再生: Quint が手順を選びます。
QuintDriver::Quint.simulate("loans.qnt", traces: 50, max_steps: 20, seed: "1") do |path|
  QuintDriver::Trace.replay(path, LoansDriver.new)
end

# Hegel が手順を選び、失敗を縮めます。
require "quint_driver/hegel"
machine = QuintDriver.machine(spec, driver: -> { LoansDriver.new }, invariants: %i[one_book_each])
Hegel.test(test_cases: 100) { |tc| Hegel::Stateful.run(machine.new, tc) }
```

どちらも、食い違った変数と、`init` からドライバーが動かした手順を並べて `QuintDriver::Mismatch` を投げます。
この手順を順に動かせば、失敗をもう一度起こせます。
どの値も、集合の要素とハッシュのキーを並べ替えて表示します。
そのため、仕様の側とドライバーの側は、レコードを同じキーの順で表示します。
メッセージは `trace:` の行で終わります。
`Quint.simulate` から戻ったあとは、再生したファイルはもう消えています。
そのため、この行はトレースをファイル名と、同じトレースをもう一度書く呼び出しで示します。
例えば `trace: trace_0.itf.json of Quint.simulate("loans.qnt", traces: 50, max_steps: 20, seed: "1", step: "step", backend: "rust")` です。
ブロックの中で捕まえても、メッセージは同じです。
同じ事柄を `trace`、`seed`、`written_by` としても持っています。
ブロックの中で自分のコードが投げた `Mismatch` も、ブロックを出るときに同じ `trace:` の行を得ます。
例えば、再生のあとに自分で確かめた結果です。
投げるときはメッセージだけを渡します（`raise QuintDriver::Mismatch, "..."`）。
実際に走ったトレースは gem が示すので、`Mismatch.new` はトレース、シード、呼び出しを受け取りません。
自分で用意したトレースファイルを再生したときは、そのパスを示します。
`Mismatch` のバックトレースからは quint_driver 自身のフレームを除き、マシンでは Hegel のフレームも除きます。
そのため RSpec でも Minitest でも、再生か `Hegel.test` を呼んだ行か、`Mismatch` を投げた行が最初に出ます。
Gemfile が gem をパスから読み込むときも同じです。
その手が選ばなかった選択値は `picks` にありません。
その手が仕様の `None` を選んだ選択値は、`nil` として `picks` にあります。
なくてもよい選択値は `picks["name"]` で読み、そのときは `nil` です。
欠かせない選択値は `picks.fetch("name")` で読みます。
`Trace.replay` は、走らせたステップを `action`、`picks`、`expected` の状態とともに返すので、トレースがどこまで届いたかを数えられます。
再生の様子を見るときは `Trace.replay` に `log: $stdout` を渡します。
ドライバーが動かす前に、`step 1 borrow {"b" => "b1", "m" => "m2"}` のように各ステップを書き出します。
Minitest のテストでも RSpec の example でも同じコードで動きます。
RSpec で自分の example から値を引くときは `Hegel::Syntax::Methods` を include してください。
Rails アプリでは、トランザクションのフィクスチャーは example ごとに一度だけロールバックします。
そのため、1 つの example のすべてのトレースと Hegel のすべてのテストケースが、テスト用データベースを共有します。
ドライバーの `init` で行を消すか、トレースとテストケースごとに `ActiveRecord::Base.transaction(requires_new: true, joinable: false) { ...; raise ActiveRecord::Rollback }` で包んでください。
スキルには両方の書き方と、セーブポイントを joinable にしてはいけない理由があります。
machine 自体には不要です。

トレースが持つのは仕様の変数で、定義は持ちません。
そのため、承認済みのローンを合計する `def approvedSum` のように仕様が導く値は、観測したときだけ比べます。
`Trace.replay` には `spec:` と一緒に `observe: %w[approvedSum]` を、`QuintDriver.machine` には `observe:` を渡します。
ドライバーの `state` では、`"approvedSum" => borrower.approved_total` のように同じ名前でその値を返します。
ドライバーは、各状態でその定義が持つ値に照らされます。
値を返さないドライバーは失敗します。
定義を評価するのはモデルです。
再生でもモデルがトレースの状態を読んで評価するので、失敗は `approvedSum: model 0, driver 15000` のようにモデルを示します。
ドライバーが返した名前がどの状態にもないときも失敗します。
例えば `dueCents: driver 0, but dueCents is not in the trace's state, which has amount, approvedBy, outcome` です。
その名前が仕様の定義なら、その行は `observe:` に名前を渡すよう示します。
パラメーターのない `val` や `def` でない名前を渡すと、モジュールにある名前を添えて `ArgumentError` を投げます。

ステップが投げたエラーは、`Mismatch` ではなく `QuintDriver::StepRaised` になります。
エラーはドライバー自身のコードからも、その下のシステムからも来ます。
ドライバーの例は、選んだ値の名前が `m` なのに `picks.fetch("member")` と書いたときの `KeyError` です。
このとき、仕様とシステムはまだ比べられていません。
メッセージは ``quint: at step 1 `borrow` {"b" => "b2", "m" => "m2"}, the step raised KeyError: key not found: "member"`` のようにステップとエラーを示します。
続く `raised in:` の行は、`raised in: loans_driver.rb:6:in 'Hash#fetch'` のように、投げた場所にいちばん近いプロジェクトのフレームを示します。
パスは、実行を始めたディレクトリからの相対パスです。
gem、Ruby のライブラリ、quint_driver の中のフレームは飛ばすので、gem が投げたエラーでは、その gem を呼んだ自分の行を示します。
すべてのフレームを飛ばしたときは、その行が `raised in: no frame of the project; every frame is in a gem, in Ruby's library, or in quint_driver` と示します。
そのときはバックトレースを読んでください。
Hegel のもとでは、ステップの番号は Hegel のレポートがその手に付けた番号（`Step 2: take` など）で、再生と同じく `init` はステップ 0 です。
そのあとに `init` からの手順を並べます。
再生では、最後に同じ `trace:` の行が付きます。
バックトレースはそのエラーのものから quint_driver 自身のフレームを除いたもので、`cause` はそのエラーです。

`Quint.simulate` は、ファイル名と同じ名前のモジュールを動かします。
同じファイルの別のモジュールを動かすときは `main:` を渡します。
`Spec.new` に渡すのと同じ名前です。
quint が失敗したときや見つからないときは、`Spec.new` と `Quint.simulate` が quint の理由を添えて `QuintDriver::QuintFailed` を投げます。
そのバックトレースは gem を呼んだあなたの行から始まり、その前に quint_driver のフレームはありません。

ある状態に至る手順を試すときは、その状態で成り立つ定義の名前を `reach:` に渡します。
例えば `val two_on_loan = BOOKS.filter(b => onLoan(holder, b)).size() == 2` なら `reach: "two_on_loan"` です。
各トレースは、その定義が初めて成り立つ状態で終わり、`Quint.simulate` はそこに至ったトレースだけを渡します。
Quint は `not(two_on_loan)` を不変条件として確かめ、それが破れたところでトレースを止めます。
どのトレースも至らなかったときは、`quint: no trace of 20 reached two_on_loan within 1 steps; raise max_steps or traces` のように `QuintDriver::QuintFailed` を投げます。
`reach:` が受け取るのは述語、つまりパラメーターのない真偽値の `val` か `def` です。
`step:` が受け取るのは、パラメーターのないアクションです。
ほかの種類の名前を渡すと、quint を動かす前に `ArgumentError` を投げます。
例えば `quint: reach names borrow, an action with parameters of loans; reach takes a predicate, a boolean val or def without parameters, such as nothing_on_loan, one_book_each, two_on_loan` です。
モジュールが宣言もインポートもしていない名前を渡すと、quint が動いたあとに同じ形で `ArgumentError` を投げます。
例えば `quint: step names borow, which loans neither declares nor imports; step takes an action without parameters, such as step` です。
`reach:` には既定の `backend: "rust"` が必要です。
quint 0.33.0 の typescript バックエンドは、定義が初めて成り立つ状態を過ぎてもトレースを続け、そこに至らないトレースも至ったものとして示します。
そのため、`backend: "typescript"` と一緒に `reach:` を渡すと、quint を動かす前に `ArgumentError` を投げます。
トレースも、モデルも、マシンも、quint の既定と同じく `init` という名前のアクションから始まります。
`init` のないモジュールは `ArgumentError` を投げます。
例えば ``quint: begins neither declares nor imports an action named init; quint_driver starts every trace and every model at init, so declare `action init = ...` with what starts begins`` です。
quint_driver はほかの名前を受け取りません。
トレースは最初のステップをそのアクションの名前で呼び、ドライバーとモデルはそのステップを `init` として読むからです。
代わりに、モジュールに `action init = begin` を足してください。
quint_driver が投げる `ArgumentError` のバックトレースは、それを呼んだあなたの行から始まり、その前に quint_driver のフレームはありません。

期待（expectation）とは、すべての状態で成り立つべき述語です。
例えば `val one_book_each = MEMBERS.forall(m => BOOKS.filter(b => holder.get(b) == m).size() <= 1)` です。
その名前を、`spec:` と一緒に `Trace.replay` の `invariants:` に渡します。
各ステップでドライバーが仕様と一致したことを確かめたあと、モデルがそのステップの状態で期待を評価します。
偽になったときは `QuintDriver::Violated` を投げます。
これは `Mismatch` ではないので、`rescue QuintDriver::Mismatch` では捕まえません。
システムはどのステップでも仕様と一致したのに、それでも期待が成り立たない、という意味です。
メッセージは、``quint: the system agreed with the spec at every step, and the expectation `one_book_each` does not hold after step 4 `borrow` {"b" => "b3", "m" => "m2"}`` のように期待とステップを示します。
続けて `Mismatch` と同じく `init` からの手順を並べ、その状態での仕様の変数を `state:` の下に示し、同じ `trace:` の行で終わります。
述語でない名前を渡すと、最初のステップの前に `ArgumentError` を投げます。
`spec:` なしで `invariants:` を渡したときも同じです。

期待を破るトレースを quint に探させるには、その名前を `Quint.simulate` の `violate:` に渡します。
quint はそれを不変条件として検査します。
各トレースは期待が初めて偽になる状態で終わり、`Quint.simulate` は期待を破ったトレースだけを渡します。
渡されたトレースは、`invariants:` に同じ名前を渡して再生します。
システムがトレースと一致すれば、最後のステップで `QuintDriver::Violated` を投げます。
`reach:` と違い、どのトレースも期待を保ったときは、何も渡さず、何も投げません。
`Quint.simulate` は `QuintDriver::Quint::Simulation` を返します。
その `traces` は quint が動かしたトレースの数で、`violated` はそのうち期待を破ったトレースの数です。
`violate:` を渡さないときの `violated` は `nil` です。
`actions` はすべてのトレースで各アクションが取られた回数で、`never` は step アクションのうちどのトレースも取らなかったアクションの一覧です。
例えば `Quint.simulate("loans.qnt", traces: 50, max_steps: 20, seed: "1", violate: "one_book_each")` は `#<data QuintDriver::Quint::Simulation traces=50, violated=0, actions={"borrow" => 214, "borrow_refused" => 283, "give_back" => 161, "give_back_refused" => 342}, never=[]>` を返します。
`violate:` は `reach:` と同じく述語を受け取り、同じ理由で `backend: "rust"` を必要とします。
`reach:` と `violate:` を一緒に渡すと、quint を動かす前に `ArgumentError` を投げます。

`Quint.test(path, "lendTest", seed: "1") { |trace| ... }` は、`run lendTest = init.then(borrow("m1", "b1")).then(give_back("b1"))` のような名前付きの run のトレースを書き、そのファイルを渡します。
run がファイルの別のモジュールにあるときは `main:` を渡します。
quint test は `mbt::actionTaken` を書かないので、仕様は各ステップが取ったアクションを自分で記録する必要があります。
[Choreo](https://github.com/informalsystems/choreo) の仕様がそうしています。
記録には、タグがアクションを名指し、レコードが選択値を持つ直和型の変数を使います。
例えば `taken: Borrow({ m: m, b: b })` です。
その変数へのパスを `Trace.replay` の `action:` に渡します。
ドライバーが答える状態が変数の中にあるときは、そのパスを `state:` に渡します。
例えば Choreo の仕様の 1 つの変数の `system` フィールドです。
そのとき、ドライバーの `state` はそのレコードかマップを返します。
`test/recorded.qnt` はこの形の小さな仕様で、`test/trace_test.rb` の `RecordedDriver` がそのドライバーです。

```ruby
QuintDriver::Quint.test("test/recorded.qnt", "lendTest", seed: "1") do |trace|
  QuintDriver::Trace.replay(trace, RecordedDriver.new, state: %w[s books], action: %w[s taken])
end
```

ドライバーは `step("Init", {})`、続いて `step("Borrow", { "m" => "m1", "b" => "b1" })` のように呼ばれます。
失敗は、トレースを `trace: test_0.itf.json of Quint.test("test/recorded.qnt", "lendTest", seed: "1")` と示します。
quint の中で run そのものが失敗したときは、quint の報告を添えて `QuintDriver::QuintFailed` を投げます。
モジュールにない run の名前なら、`quint: no run is named lend in recorded; it has lendTest, unlentTest` のように、モジュールにある run を並べます。
アクションのないトレース、例えば `action:` なしで再生した quint test のトレースは、パスを求める `QuintDriver::Unsupported` を投げます。

`QuintDriver.machine` のオプションは次のとおりです。

- `step:` は手の一覧を持つアクションで、既定は `"step"` です。各手は名前のあるアクションを呼ぶ必要があります。引数は `nondet x = S.oneOf()` から取ります。選択肢と `any` を一つの `all` で囲んだ手（`all { nondet x = S.oneOf() any { add(x), sub(x) } }` など）は、`any` のアクションで手を進めます。モジュールにないアクションを `step:` に渡すと、モジュールのアクションを並べた `ArgumentError` を投げます（`quint: no action is named steps; the module has counting, init, step`）。
- `invariants:` は期待、つまりすべての状態で成り立つべき仕様の述語の名前で、`Trace.replay` と同じように受け取ります。
Hegel は `init` と毎手のあとに、その手で仕様と一致したことを確かめてから期待を評価します。
偽になった期待は、縮めた手順を添えて `QuintDriver::Violated` を投げます。
例えば ``quint: the system agreed with the spec at every step, and the expectation `one_book_each` does not hold after step 2 `borrow` {"b" => "b2", "m" => "m1"}`` です。
述語でない名前を渡すと、`QuintDriver.machine` が `ArgumentError` を投げます。
- `choose:` は Hegel が手を引く方法です。`:rule`(既定)はアクションを選び、仕様が許さなければ捨てます。最短の手順まで縮みます。`:rotate` は許されないアクションの番を次の許されるアクションに回します。少ないテストケースで深い状態に届きますが、縮めた手順に余分な手が残ることがあります。
Hegel の失敗の報告は、引いた値を nondet の選択値の名前で示します。
`:rotate` では `rule` と `move` です。
一つのテストケースで同じ名前を二度以上引くと、引いた順に番号が付きます（`m_1 = "m2"`、`m_2 = "m1"`）。
一度しか引かない名前には番号が付きません（`m = "m2"`）。

各テストケースは、machine が始まるとき、Hegel の最初のステップより前に、ドライバーの `init` で新しいシステムから始めます。
そのため `init` で失敗するドライバーは、Hegel のレポートにステップが 1 つもない形で失敗します。
縮める処理は同じ手順を何度も求めるので、システムが一度一致した手順は再び動かしません。
これは、同じ手順にはシステムが毎回同じ答えを返すことを前提にしています。
食い違った手順は、毎回システムで動かし直します。

Hegel の実行には Quint のシード値がありません。
Hegel のレポートは、`reproduce_failure: "AXicXYmhDQAADMJWu/3/70BgQJCmvdEWPwRiKlCBBwzbAGE="` のような値で終わります。
それを `Hegel.test` の `reproduce_failure:` に渡すと、その失敗したケースだけを同じメッセージでもう一度動かします。

### N ステップまでのすべての道筋を確かめる

`violate:` で何も見つからなくても、Quint のトレースが期待を守ったことしか言えません。
`Quint.verify` は、`init` から `max_steps` ステップまでのすべての道筋を確かめます。
期待を破る道筋があれば、そのうち最も短いものを 1 度だけ、トレースのファイルとして渡します。

```ruby
result = QuintDriver::Quint.verify("loans.qnt", invariant: "one_book_each", max_steps: 5) do |trace|
  QuintDriver::Trace.replay(trace, LoansDriver.new, spec:, invariants: %w[one_book_each])
end
```

再生すると、どちらが誤っているかがわかります。
`QuintDriver::Violated` なら、コードが期待を破っています。
`QuintDriver::Mismatch` なら、仕様がコードの動きを書けていません。
失敗は、道筋を `trace: counterexample.itf.json of Quint.verify("loans.qnt", invariant: "one_book_each", max_steps: 5, step: "step", backend: "apalache")` と示します。
`result` は `QuintDriver::Quint::Verification` で、その `violated` は期待を破る道筋があったかどうかです。
既定の `backend: "apalache"` は `quint verify` を動かします。
これは Apalache を動かすので、`PATH` に Java が要ります。
`backend: "ruby"` には Java が要りません。
Ruby のモデルがすべての状態を幅優先でたどり、その数を `states` に数えます。
この呼び出しなら `states=50` です。
Apalache の道筋には状態だけがあって action がないので、ある状態から次の状態へ進む手をモデルが探します。
モデルが評価しない演算子は、そこで `QuintDriver::Unsupported` を投げます。
`backend: "ruby"` では、どこで出会っても投げます。
述語でない `invariant:`、引数のない action でない `step:`、ほかの backend は、確かめる前に `ArgumentError` を投げます。

## Ruby のモデルを確かめる

Hegel のやり方は、仕様の Ruby での評価を信じています。
モデルもドライバーと同じ受け答えをするので、Quint 自身のトレースに照らして確かめられます。
別のモジュールやファイルから定義やアクションを import するモジュールは、quint が動かすときと同じく、それを自分のものとして読みます。
import した定義は、モジュールのどこからも届かないものもすべて残ります。
モジュールに `step` という名前のアクションがなくても読めます。
そのモジュールには、コンパイルが 1 回増えます。

```ruby
QuintDriver::Quint.simulate("loans.qnt", traces: 200, max_steps: 30, seed: "7") do |path|
  QuintDriver::Trace.replay(path, spec.model)
end
```

モデルが評価できるのは、コマンドごとにアクションを書く仕様が使う演算子です。
集合 (`fold` と `i.to(j)` を含む)、マップ、レコード、タプル、リスト、`match` 付きの直和型、整数、真偽値です。
`Bool` は `false` と `true` の集合として評価します。
`Int` と `Nat` は無限なので、モデルはそこから選ぶ動きの候補を並べられず、`QuintDriver::Unsupported` を投げます。
代わりに `0.to(9)` のような有限の集合から選んでください。
マップでは `Map`、`get`、`keys`、`put`、`mapBy`、`set`、`setBy`、`setToMap` を評価します。
リストは Ruby の Array になります。
リストでは `List`、`append`、`concat`、`head`、`tail`、`length`、`nth`、`indices`、`replaceAt`、`slice`、`range`、`select`、`foldl`、`foldr` を評価します。
Quint の組み込みのドキュメントに `foldr` はありません。
ただし Quint の二つの評価器はどちらも右から畳み込み、要素を先に渡します（`(x, acc) => ...`）。
モデルも同じようにします。
整数では `+`、`-`、`*`、単項の `-`、比較を評価します。
`/` と `%` は両辺が負でないときだけ評価します。
Quint は負の値を割ったときの丸めを決めていないからです。
Quint の二つの評価器はゼロに向けて切り捨て（`-7 % 2` は `-1`）、Ruby は小さい方へ丸めます（`-7 % 2` は `1`）。
そのため、モデルは違う答えを出さずに、負の値を断ります。
空のリストの `head`、末尾より先の `nth`、キーが重なる組の `setToMap` のように、Quint のドキュメントが未定義とする演算では、モデルは答えを選ばずに `QuintDriver::Unsupported` を投げます。
マップに無いキーでの `get`、`set`、`setBy` も、Quint の評価器がそこで止まるので、`QuintDriver::Unsupported` を投げます。
ただし `slice(l, l.length(), l.length())` は、Quint の二つの評価器と同じく `[]` です。
`powerset` など、それ以外の演算子は `QuintDriver::Unsupported` を投げるので、足りない仕様ははっきり失敗します。
アクションを名指ししない step の枝も同じです。
そのメッセージには、その枝を持つアクションの名前が入ります。
例えば `step` が `counting` をその場で開くときは、`quint: counting assigns n' in an arm that names no action; name every action in step` です。
メッセージには、その演算子を書いたアクションか定義の名前が入ります。
例えば `quint: no evaluation for operator powerset in subsets` です。
nondet の定義域にある演算子では、それを選ぶアクションを示します。
`step` がその場で開くアクションのこともあります。

モデルは `Spec#model` で作ります。
モデルは quint がコンパイルした IR の形を信用するので、`Model.new` は private です。
トレースは選択値を素の値で渡し、モデルはその定義域から同じ値に読める値を取るので、直和型の選択値も `match` で使えます。

`model.moves(rule)` は、`spec.rules("step")` のルールがモデルの今の状態で許す手を、`[アクション, 選択値, 次の状態]` の形で、決まった順に並べます。
`model.enter(次の状態)` でその手を取ります。
Hegel のマシンはこの方法で手を選びます。
`model.value(node, env)` は、IR のノードを一つ、または文字列が名指す定義を、今の状態で評価します。
評価できない演算子のメッセージは、ルールの定義域や引数なら、それを書いたアクションを示します。
仕様のどの定義にもないノードなら、メッセージはノードが `outside any definition` だと示します。
`rule.fixed` は、どの状態でも、先の選択値がどれでも同じ集合になる定義域の名前の集合です。
Quint の effect が変数を読まないと示し、先の選択値の名前も使わない定義域がそれにあたります。
`:rule` の Hegel のマシンは、そうした定義域をマシンごとに一度だけ評価します。
