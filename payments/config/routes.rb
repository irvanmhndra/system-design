Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    post "merchants" => "merchants#create"
    get "merchant" => "merchants#show"
    patch "merchant" => "merchants#update"
    get "balance" => "merchants#balance"

    get "payments" => "payments#index"
    post "payments" => "payments#create"
    get "payments/:id" => "payments#show"
    post "payments/:id/capture" => "payments#capture_authorized"
    post "payments/:id/void" => "payments#void"
    post "payments/:id/refunds" => "payments#refund"

    get "payouts" => "payouts#index"
    post "payouts" => "payouts#create"
    get "events" => "events#index"

    post "provider/webhooks" => "provider_webhooks#create"

    scope "admin" do
      get "audit" => "admin#audit"
      get "discrepancies" => "admin#discrepancies"
      post "discrepancies/:id/resolve" => "admin#resolve", constraints: { id: /\d{1,18}/ }
    end
  end
end
