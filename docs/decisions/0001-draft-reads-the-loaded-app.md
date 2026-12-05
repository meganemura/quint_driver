# 1. `quint_driver draft` reads the model from the loaded app

## Context

`quint_driver draft MODEL` writes a spec, a driver and an example for one ActiveRecord model. It needs the model's table and columns, its enums, its `inclusion`, `presence` and `uniqueness` validations, its `belongs_to` associations, its public methods that save, and the constants of the app that those methods call. Two readers were possible:

- A: read the source with Prism, `app/models/*.rb` and `db/schema.rb`, with no boot of the app.
- B: boot the app (`config/environment`) and ask ActiveRecord: `columns`, `column_defaults`, `defined_enums`, `validators`, `reflect_on_all_associations`. Prism reads only the body of each method that `source_location` names.

Both were built as prototypes with one shared writer, and run on the four models of `test/fixture/depot` (Parcel, IntakeRow, Compartment, Intake).

- Both readers gave the same files for all four models, byte for byte. All four specs compiled, and all four examples ran and failed first with a `Mismatch` on a change the code made.
- Reader A was 167 lines and reader B was 93.
- A has to repeat what Rails already decided: the table name and its inflection, each syntax of `enum`, an `inclusion` list held in a constant of another file or written as a range, `belongs_to` being required by default, the class an association names, and the file that defines a constant. The depot uses few of these forms, so the counts above are the best case for A.

## Decision

The draft reads the loaded app (B), and A is not kept. The command runs in the root of the app, sets `RAILS_ENV` to `test` when it is not set, and calls `ActiveRecord::Migration.maintain_test_schema!` before it reads the columns.

## Consequences

- The draft sees what the app sees, including a column, an enum or a validation that a concern or a gem adds.
- The command needs a test database that loads. The schema comes from that database, so the format of the schema file does not matter to the reader, but the draft was tried only on apps with `db/schema.rb`. `db/structure.sql` is out of scope.
- The enum bang methods come from `_enum_methods_module`, a private API of Rails. A change in Rails can make the draft list no enum method.
- A polymorphic `belongs_to` gets no record set, and a `has_one` adds no variable, because its foreign key is a column of the other table.
