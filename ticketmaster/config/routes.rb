Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    get "events" => "events#index"
    get "events/:id" => "events#show"
    get "events/:id/seats" => "events#seats"

    post "events/:event_id/queue" => "queue#join"
    get "events/:event_id/queue" => "queue#show"

    post "events/:event_id/orders" => "orders#create"
    get "orders" => "orders#index"
    get "orders/:id" => "orders#show"
    delete "orders/:id" => "orders#cancel"
    post "orders/:id/pay" => "orders#pay"
  end
end
