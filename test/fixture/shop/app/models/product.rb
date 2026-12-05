# A product the shop sells. Its page shows its name, its price in cents, how
# many are in stock, and its reviews.
class Product < ApplicationRecord
  has_many :reviews, -> { order(:id) }, dependent: :destroy

  validates :name, presence: true
end
