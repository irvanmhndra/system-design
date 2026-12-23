Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    post "clicks" => "clicks#create" # browsers and apps, no key

    get "ads" => "ads#index"
    post "ads" => "ads#create"
    get "ads/:id/clicks" => "ads#clicks"
    get "top" => "reports#top"
    get "pipeline" => "reports#pipeline"
  end
end
