Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    post "notifications" => "notifications#create"
    get "notifications/:id" => "notifications#show"
    get "users/:user_id/preferences" => "preferences#index"
    put "users/:user_id/preferences" => "preferences#update"
    post "campaigns" => "campaigns#create"
    get "campaigns/:id" => "campaigns#show"
    get "dead-letters" => "dead_letters#index"
    post "dead-letters/:id/retry" => "dead_letters#retry"

    post "receipts/:provider" => "receipts#create" # called by the providers
  end
end
