Rails.application.routes.draw do
  resources :products, only: %i[show update destroy] do
    post :restock, on: :member
    resources :reviews, only: :create
  end
end
