Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    get "suggestions" => "suggestions#show" # for everybody the same, cacheable
    post "searches" => "searches#create"
    get "history" => "histories#show" # one person's own
    delete "history" => "histories#destroy"

    scope "admin" do
      get "status" => "admin#status"
      post "builds" => "admin#build"
      post "snapshots/:version/activate" => "admin#activate", constraints: { version: /\d{1,18}/ }
      delete "pin" => "admin#unpin"
      get "blocked_terms" => "admin#blocked_terms"
      post "blocked_terms" => "admin#block"
      delete "blocked_terms" => "admin#unblock"
    end
  end
end
