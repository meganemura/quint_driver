# What a buyer wrote about a product.
class Review < ApplicationRecord
  belongs_to :product

  validates :body, presence: true
end
