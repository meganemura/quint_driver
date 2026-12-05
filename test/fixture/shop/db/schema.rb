ActiveRecord::Schema[8.1].define(version: 2026_12_05_120000) do
  create_table "products", force: :cascade do |t|
    t.string "name", null: false
    t.integer "price", null: false, default: 0
    t.integer "stock", null: false, default: 0
    t.timestamps
  end

  create_table "reviews", force: :cascade do |t|
    t.integer "product_id", null: false
    t.string "body", null: false
    t.timestamps
    t.index [ "product_id" ]
  end
end
