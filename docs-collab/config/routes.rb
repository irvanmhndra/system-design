Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check
  mount ActionCable.server => "/cable"

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
    get "dev/token/:handle" => "dev_tokens#show" # for public/index.html
  end

  scope "v1" do
    get "documents" => "documents#index"
    post "documents" => "documents#create"
    get "documents/:id" => "documents#show"
    put "documents/:id/shares" => "documents#share"
    get "documents/:id/operations" => "operations#index"
    post "documents/:id/operations" => "operations#create"
    get "documents/:id/revisions/:revision" => "revisions#show"
    post "documents/:id/revisions/:revision/restore" => "revisions#restore"
  end
end
