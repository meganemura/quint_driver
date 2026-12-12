# quint_driver

quint_driver は、Ruby のコードを [Quint](https://github.com/quint-co/quint) の仕様に照らしてテストします。
各コマンドに期待する動作を仕様に記述します。
quint_driver は Ruby の実装で同じコマンドを実行し、1 ステップごとに結果を仕様と照合します。

- [仕様の下書きとバグの発見](docs/drafting/README.ja.md)
- [ドライバーの作成と実行](docs/drivers/README.ja.md)
- [開発手順](docs/development/README.ja.md)

## Rails アプリでのクイックスタート

### gem を追加する

```ruby
# Gemfile
group :test do
  gem "quint_driver", require: false
end
```

```sh
bundle install
npm install --global @informalsystems/quint@0.33.0
```

quint_driver には Ruby 3.3 以降が必要です。
この gem は `QUINT` が指す `quint` コマンドを呼ぶので、下の実行では `QUINT=quint` を指定します。
シェルのプロファイルに `export QUINT=quint` を書けば、指定を省けます。
`QUINT` の指定がなければ `npx --yes @informalsystems/quint@0.33.0` を実行します。
このときは初回に quint(43 MB)をダウンロードし、その後も毎回 node を 1 回多く起動します。
初回の quint の実行では、quint の Rust 評価器も GitHub から `~/.quint` にダウンロードします。
ネットワークがこのダウンロードを止めるときは、[スキル](skills/quint_driver/SKILL.md#install)に手で取得する方法があります。

### 最初のモデルを選ぶ

`state` や `status` のような状態の列と、それを変えるメソッドを持つモデルを選びます。
たとえば `Order#cancel` や `Loan#approve` です。
最近のコミットが状態を変えたモデルから始めるとよいでしょう。
仕様がその変更を確かめるからです。
そのようなコミットは `git log --oneline -- app/models` で一覧できます。
いくつもの入り口にまたがるバグを探すなら、[バグを探す](docs/drafting/README.ja.md#バグを探す)を見てください。
`bundle exec quint_driver targets` は、アプリの中で探す価値が高いファイルを順に並べます。
最初から動く仕様とドライバーと example で始めるなら、[モデルから仕様の下書きを作る](docs/drafting/README.ja.md#モデルから仕様の下書きを作る)を見てください。

下の手順では `Loan` を使います。
新しいローンは `"pending"` で、`Loan#approve(officer)` はそれを `"approved"` にします。
`Loan`、ドライバーの `init` が作るレコード、メソッド、状態の名前を、自分のものに置き換えてください。

### 仕様を書く

```quint
// spec/quint/loan_state.qnt
// A loan starts pending. Approving it once makes it approved, and
// approving it again leaves it approved.
module loan_state {
  var state: str

  action init = state' = "pending"
  action approve = all { state == "pending", state' = "approved" }
  action approve_refused = all { state == "approved", state' = state }

  action step = any { approve, approve_refused }
}
```

`var` は列です。
`init` は新しいレコードが持つ値です。
ほかのアクションはそれぞれメソッドの 1 回の呼び出しで、最初の条件は、その呼び出しがアクションのとおりに動くときを決めます。
`approve` は保留中のローンを承認済みにし、`approve_refused` は承認済みのローンをそのままにします。
`step` は、トレースが選ぶアクションを並べます。
`Quint.simulate` はファイルと同じ名前のモジュールを動かすので、2 つの名前をそろえます。

### ドライバーを書く

```ruby
# spec/quint/loan_state_driver.rb
# Runs each action of loan_state.qnt on a Loan and reads its state back.
class LoanStateDriver
  def step(action, _picks)
    case action
    when "init"
      borrower = Borrower.create!(name: "Ada", limit_cents: 20_000)
      @loan = Loan.create!(borrower: borrower, amount_cents: 500)
    when "approve", "approve_refused"
      @loan.approve({name: "Grace", senior: true})
    end
  end

  def state = {"state" => @loan.reload.state}
end
```

`step` は 1 つのアクションを本物のレコードで動かします。
`init` がレコードを作り、ほかのアクションはメソッドを呼びます。
`state` は、データベースから読み戻した仕様の変数を返します。

### example を書く

```ruby
# spec/quint/loan_state_spec.rb
require "rails_helper"
require "quint_driver"
require_relative "loan_state_driver"

RSpec.describe Loan, type: :model do
  # The transactional fixture rolls back once, after the example. Each trace
  # rolls back to a savepoint of its own, so no trace sees the rows of another.
  def rolled_back
    ActiveRecord::Base.transaction(requires_new: true, joinable: false) do
      yield
      raise ActiveRecord::Rollback
    end
  end

  it "moves its state the way loan_state.qnt says" do
    QuintDriver::Quint.simulate("spec/quint/loan_state.qnt", traces: 20, max_steps: 5, seed: "1") do |trace|
      rolled_back { QuintDriver::Trace.replay(trace, LoanStateDriver.new) }
    end
  end
end
```

Quint は最大 5 手のトレースを 20 本書き、各トレースは新しいローンで動きます。

### example を動かす

```sh
QUINT=quint bundle exec rspec spec/quint/loan_state_spec.rb
```

## 実行結果

次の出力は、`Borrower` と `Loan` のモデルを持つ小さなサンプルアプリ(貸し出し窓口)のものです。

```text
.

Finished in 0.60298 seconds (files took 0.88104 seconds to load)
1 example, 0 failures
```

どのトレースも、テストのデータベースにローンを作り、承認し、もう一度承認して、1 手ごとに状態を読み戻しました。
どの手の後でも、ローンの状態は仕様と同じでした。

次に、あるコミットが新しいローンを下書きにします。

```diff
--- a/app/models/loan.rb
+++ b/app/models/loan.rb
   def mark_pending
-    self.state ||= "pending"
+    self.state ||= "draft"
   end
```

```sh
QUINT=quint bundle exec rspec spec/quint/loan_state_spec.rb
```

```text
F

Failures:

  1) Loan moves its state the way loan_state.qnt says
     Failure/Error: rolled_back { QuintDriver::Trace.replay(trace, LoanStateDriver.new) }

     QuintDriver::Mismatch:
       quint: after step 0 `init` {}, the driver differs from the trace
         state: trace "pending", driver "draft"
       steps:
         init {}
       trace: trace_0.itf.json of Quint.simulate("spec/quint/loan_state.qnt", traces: 20, max_steps: 5, seed: "1", step: "step", backend: "rust")
     # ./spec/quint/loan_state_spec.rb:18:in 'block (4 levels) in <top (required)>'
     # ./spec/quint/loan_state_spec.rb:11:in 'block in RSpec::ExampleGroups::Loan#rolled_back'
     # ./spec/quint/loan_state_spec.rb:10:in 'RSpec::ExampleGroups::Loan#rolled_back'
     # ./spec/quint/loan_state_spec.rb:18:in 'block (3 levels) in <top (required)>'
     # ./spec/quint/loan_state_spec.rb:17:in 'block (2 levels) in <top (required)>'

Finished in 0.61377 seconds (files took 0.90689 seconds to load)
1 example, 1 failure

Failed examples:

rspec ./spec/quint/loan_state_spec.rb:16 # Loan moves its state the way loan_state.qnt says
```

最初の行は、モデルと仕様が食い違った手を示します。
`init` の直後に、仕様のローンは保留中で、モデルのローンは下書きです。
`steps:` は `init` からのすべての手を並べるので、同じコマンドを手で動かせます。
`trace:` は、同じトレースをもう一度書く呼び出しを示します。
変更がバグなら、モデルを直します。
変更が意図したものなら、同じコミットで仕様の `init` を変えて、仕様がアプリの動きを言い続けるようにします。

次は、担当者や金額のような選択をアクションに持たせ、各呼び出しの結果のような 2 つ目の変数を比べます。
[もっと大きな仕様](docs/drafting/README.ja.md#もっと大きな仕様拒否と選択)が両方を行います。

## アプリなしで試す

### インストール

```sh
gem install quint_driver rspec
npm install --global @informalsystems/quint@0.33.0
export QUINT=quint
```

ここでは Gemfile なしで gem をインストールします。
`QUINT` の働きは [gem を追加する](#gem-を追加する)にあります。

### 仕様とクラスとテストを書く

空のフォルダーで次を実行します。
3 つのファイルを書きます。
チケットを 3 枚まで売るチケット売り場の仕様、それを実装するクラス、そして両者をつなぐドライバーを含む RSpec のファイルです。

```sh
cat > tickets.qnt <<'QNT'
// A box office that sells at most 3 tickets.
module tickets {
  var sold: int
  var outcome: str

  action init = all { sold' = 0, outcome' = "ok" }
  action sell = all { sold < 3, sold' = sold + 1, outcome' = "ok" }
  action sell_refused = all { sold >= 3, sold' = sold, outcome' = "sold_out" }
  action refund = all { sold > 0, sold' = sold - 1, outcome' = "ok" }

  action step = any { sell, sell_refused, refund }
}
QNT

cat > box_office.rb <<'RUBY'
class BoxOffice
  LIMIT = 3

  attr_reader :sold

  def initialize = @sold = 0

  def sell
    return :sold_out if @sold >= LIMIT

    @sold += 1
    :ok
  end

  def refund
    @sold -= 1
    :ok
  end
end
RUBY

cat > box_office_spec.rb <<'RUBY'
require "quint_driver"
require_relative "box_office"

# Runs each action of tickets.qnt on a BoxOffice and reads it back as the spec's variables.
class BoxOfficeDriver
  def step(action, _picks)
    @office = BoxOffice.new if action == "init"
    @outcome =
      case action
      when "init" then "ok"
      when "sell", "sell_refused" then @office.sell.to_s
      when "refund" then @office.refund.to_s
      end
  end

  def state = { "sold" => @office.sold, "outcome" => @outcome }
end

RSpec.describe BoxOffice do
  it "sells tickets the way tickets.qnt says" do
    QuintDriver::Quint.simulate("tickets.qnt", traces: 20, max_steps: 10, seed: "1") do |trace|
      QuintDriver::Trace.replay(trace, BoxOfficeDriver.new)
    end
  end
end
RUBY
```

### 動かす

```sh
rspec box_office_spec.rb
```

```text
.

Finished in 0.47699 seconds (files took 0.08795 seconds to load)
1 example, 0 failures
```

Quint が最大 10 手のトレースを 20 本書き、ドライバーがその各手を新しい `BoxOffice` で動かしました。
どの手の後でも、クラスの `sold` と `outcome` は仕様と同じでした。

### 壊す

チケット売り場が 1 枚多く売るようにします。

```sh
ruby -pi -e 'sub("@sold >= LIMIT", "@sold > LIMIT")' box_office.rb
rspec box_office_spec.rb
```

```text
F

Failures:

  1) BoxOffice sells tickets the way tickets.qnt says
     Failure/Error: QuintDriver::Trace.replay(trace, BoxOfficeDriver.new)

     QuintDriver::Mismatch:
       quint: after step 8 `sell_refused` {}, the driver differs from the trace
         sold: trace 3, driver 4
         outcome: trace "sold_out", driver "ok"
       steps:
         init {}
         sell {}
         refund {}
         sell {}
         sell {}
         refund {}
         sell {}
         sell {}
         sell_refused {}
       trace: trace_2.itf.json of Quint.simulate("tickets.qnt", traces: 20, max_steps: 10, seed: "1", step: "step", backend: "rust")
     # ./box_office_spec.rb:22:in 'block (3 levels) in <top (required)>'
     # ./box_office_spec.rb:21:in 'block (2 levels) in <top (required)>'

Finished in 0.5298 seconds (files took 0.08509 seconds to load)
1 example, 1 failure

Failed examples:

rspec ./box_office_spec.rb:20 # BoxOffice sells tickets the way tickets.qnt says
```

最初の行は、クラスと仕様が食い違った手を示します。
8 手目で、3 枚売れた状態から、仕様は販売を断り、クラスは 4 枚目を売りました。
`steps:` は `init` からのすべての手を並べるので、同じコマンドを手で動かせます。
`trace:` は、同じトレースをもう一度書く呼び出しを示します。
クラスを直して、もう一度 `rspec` を実行します。

次は、自分のクラスの[ドライバーを書く](#ドライバーを書く)か、[Hegel](docs/drivers/README.ja.md#動かす) に手順を選ばせて、失敗を最短の手順まで縮めます。

## 仕組み

手順の選び方は 2 つあり、どちらも同じドライバーを使います。

- **トレース再生。** `quint run --mbt` がトレースを書き、各トレースを 1 手ずつシステムで動かします。手順は Quint が選ぶので、深い状態にすぐ届きます。クイックスタートはこの方法を使います。
- **Hegel。** [Hegel](https://github.com/meganemura/hegel-ruby) が、仕様がいま許すアクションから 1 手ずつ選びます。システムが仕様と食い違うと、Hegel は失敗を短いコマンド列まで縮めます。

仕様は Quint の JSON IR から読み、Ruby のプロセスの中で評価します。
そのため Hegel の 1 手で別のプロセスは起動しません。

## インストール

```ruby
# Gemfile
gem "quint_driver"
gem "hegeltest", "= 0.5.1" # Hegel アダプターを使うときだけ。0.5.2 でも動くので、アプリの指定はそのままでよい
```

トレース再生とモデルは `require "quint_driver"` で読み込みます。
必要なのは Ruby 3.3 以降だけで、ほかの gem は要りません。

Hegel アダプターは `require "quint_driver/hegel"` で読み込みます。
このアダプターのテストは、リポジトリが固定している hegeltest 0.5.1 と、0.5.2 の両方で通ります。
アプリがすでにどちらかを指定しているなら、その行はそのままにしてください。
hegeltest は Ruby 3.4 以降を必要とします。
この gem は hegeltest に依存しないので、自分の Gemfile に追加してください。

この gem は、[クイックスタート](#gem-を追加する)のとおり、`QUINT` が指す `quint` コマンドを呼びます。
`QUINT` の指定がなければ `npx --yes @informalsystems/quint@0.33.0` を実行します。
オフラインなどで npx が quint を取得できないときは、そのことを伝えて `QUINT` の指定を促す `QuintDriver::QuintFailed` を投げます。

`Spec.new` は、1 つのプロセスの中で、ファイルと quint コマンドの組ごとに 1 回だけコンパイルします。
ファイルの中身か、ファイルが import するファイルの中身が変わると、もう一度コンパイルします。
ファイルのどのモジュールもこのコンパイルを使うので、同じファイルの別の `main:` で `Spec.new` や `Quint.simulate` を呼んでも node は動きません。
同じファイルを複数のスレッドが同時に求めても、コンパイルは 1 回で、ほかのスレッドはそれを待ちます。
そのため、並列のテストに自前のメモは要りません。

`Quint.simulate` は、Quint の Rust 評価器が見つかれば、node を通さずに直接実行します。
探すのは、quint が `QUINT_HOME/rust-evaluator-v0.7.0/` にダウンロードしたものです(`QUINT_HOME` の指定がなければ `~/.quint`)。
別の評価器を使うときは `QUINT_EVALUATOR` にそのパスを指定します。
空の文字列を指定すると、代わりに `quint run` を実行します。
どちらの方法でも、同じシードからは同じトレースができます。
この gem が読めるのは、quint 0.33.0 が使う評価器 v0.7.0 の入出力の形だけです。
別の形で答える評価器では `QuintDriver::QuintFailed` を投げます。
評価器が見つからないとき、または `step:` がモジュールのアクションを指していないときは、`quint run` を実行します。

### エージェント向けのスキル

[quint_driver スキル](skills/quint_driver/SKILL.md)は、仕様の形、ドライバー、トレース再生、モデルの確認、Hegel の順にコーディングエージェントを案内します。
[`skills`](https://github.com/vercel-labs/skills) CLI(Node.js 22.20 以降)でインストールします。
このリポジトリは非公開なので、次のコマンドには GitHub へのアクセスが必要です。

```sh
npx skills add meganemura/quint_driver
```

```sh
npx skills add meganemura/quint_driver --skill quint_driver
```

```sh
npx skills add meganemura/quint_driver -g
```

```sh
npx skills add meganemura/quint_driver -a claude-code
```

`--skill` はこのスキルを選び、`-g` はすべてのプロジェクトに入れ、`-a` は 1 つのエージェントを対象にします。
`-y` を付けると確認を省きます。

gem にはスキルと `examples/loans` の仕様が入っています。
`bundle install` のあとは、インストールされたコピーをコピーやシンボリックリンクで入れることもできます。
この方法では GitHub へのアクセスは要りません。

```sh
mkdir -p .agents/skills
ln -s "$(bundle info --path quint_driver)/skills/quint_driver" .agents/skills/quint_driver
```

`.claude/skills/` と `.cursor/skills/` でも同じです。

**quint_driver 0.3.0 以降**の gem はスキルを同梱し、[Rails Hyperdrive](https://github.com/rails-hyperdrive/rails-hyperdrive) の companion としての導入に対応します。
quint_driver を bundle している Rails アプリでは、`bin/rails hyperdrive:init` がスキルを `.claude/skills/quint_driver/SKILL.md` に入れます。

## ライセンス

MIT
