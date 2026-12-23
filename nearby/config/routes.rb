Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    post "riders" => "people#create", defaults: { role: "rider" }
    post "drivers" => "people#create", defaults: { role: "driver" }

    put "driver/location" => "drivers#location"
    post "driver/offline" => "drivers#offline"
    get "nearby" => "riders#nearby"

    post "trips" => "trips#create"
    constraints(id: /\d{1,18}/) do
      get "trips/:id" => "trips#show"
      post "trips/:id/cancel" => "trips#cancel"
      post "trips/:id/accept" => "trips#accept"
      post "trips/:id/decline" => "trips#decline"
      post "trips/:id/start" => "trips#start"
      post "trips/:id/complete" => "trips#complete"
    end

    get "demo/world" => "demo#world"
    get "demo/search" => "demo#search"
  end
end
