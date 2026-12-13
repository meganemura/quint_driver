# 開発手順

[quint_driver](../../README.ja.md)

## 開発

```sh
bundle install
bundle exec bin/test    # Minitest
bundle exec rspec       # RSpec
```

Hegel のテストは `test/hegel/` と `spec/hegel/` にあります。
コアがそれらなしで動くことを確かめるときは、hegeltest と Steep を除き、残りを動かします。

```sh
BUNDLE_WITHOUT=hegel:types bundle install
BUNDLE_WITHOUT=hegel:types bundle exec bin/test test/*_test.rb
BUNDLE_WITHOUT=hegel:types bundle exec rspec --exclude-pattern "spec/hegel/**/*_spec.rb"
```

`lib/` の型は、コードに書いた rbs-inline のコメントです。
`sig/generated/` はそのコメントから書き出したもので、gem に含まれます。
`lib/` を変えたら、書き出し直してから、コードをその型で確かめます。

```sh
bundle exec rbs-inline --output=sig/generated lib
bundle exec steep check
```

テストは `quint` を実行します。
`QUINT` を指定すると `npx` を使いません。

`test/readme_test.rb` は「アプリなしで試す」を空のフォルダーで動かします。
Rails のクイックスタートと「実行結果」は、`QUINT_DRIVER_README_APP` がコピー元の Rails アプリを指すときだけ動かします。
そのアプリには、サンプルアプリと同じ rspec-rails、`Borrower`、`Loan` が要り、Gemfile に quint_driver があってはいけません。
テストはこのチェックアウトから作った gem を加え、ファイルを書き、コマンドを動かし、差分を当てて、各出力を README と比べます。

`test/skill_test.rb` は、スキルの例「A choice the code leaves to the database」を、`QUINT_DRIVER_SKILL_APP` がコピー元の Rails アプリを指すときだけ動かします。
そのアプリには、rspec-rails、`Batch` に属しブロック中は割り当てられない `Item`、`/session` と `/items/:id/release` のルートが要り、Gemfile に quint_driver があってはいけません。
テストはこのチェックアウトを加え、スキルのファイルを書き、トレースを再生し、ラップを外してから失敗をスキルと比べます。
アプリのデータベースを使うので、`DATABASE_URL` を指定すると PostgreSQL で動きます。
