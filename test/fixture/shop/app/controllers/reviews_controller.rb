class ReviewsController < ApplicationController
  def create
    product = Product.find(params[:product_id])
    product.reviews.create!(body: params.require(:body))
    RefillPageJob.perform_later(product_path(product))
    redirect_to product
  end
end
