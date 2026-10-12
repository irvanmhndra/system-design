Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  scope "v1" do
    get "hotels" => "hotels#index"
    get "hotels/:id" => "hotels#show"
    get "hotels/:id/availability" => "hotels#availability"

    post "reservations" => "reservations#create"
    get "reservations/:id" => "reservations#show"
    post "reservations/:id/confirm" => "reservations#confirm"
    post "reservations/:id/cancel" => "reservations#cancel"
  end
end
