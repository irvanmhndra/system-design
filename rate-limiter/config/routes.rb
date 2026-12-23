Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "api" do
    get "fixed-window" => "demo#fixed_window"
    get "sliding-log" => "demo#sliding_log"
    get "sliding-window" => "demo#sliding_window"
    get "token-bucket" => "demo#token_bucket"
    get "search" => "demo#search"
    post "login" => "demo#login"
    get "report" => "demo#report"
  end

  get "v1/limits" => "limits#show" # keep it inside your network in a real one
end
