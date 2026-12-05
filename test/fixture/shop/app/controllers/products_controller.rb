# A product's page, cached for every reader. RefillPageJob writes the cached
# page again after a change.
class ProductsController < ApplicationController
  caches_page :show

  def show
    @product = Product.find(params[:id])
  end

  def update
    product = Product.find(params[:id])
    product.update!(params.require(:product).permit(:name, :price))
    RefillPageJob.perform_later(product_path(product))
    redirect_to product
  end

  # One more item came in.
  def restock
    product = Product.find(params[:id])
    product.increment!(:stock)
    redirect_to product
  end

  def destroy
    product = Product.find(params[:id])
    product.destroy!
    expire_page(product_path(product))
    head :no_content
  end
end
