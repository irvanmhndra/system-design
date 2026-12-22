Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    get "me" => "me#show"
    get "changes" => "changes#index"
    get "shared" => "nodes#shared"
    get "trash" => "nodes#trash"

    post "folders" => "nodes#create_folder"
    scope "nodes/:id" do # :id can be "root", your own top folder
      get "/" => "nodes#show"
      patch "/" => "nodes#update"
      delete "/" => "nodes#destroy"
      post "restore" => "nodes#restore"
      get "children" => "nodes#children"
      get "content" => "versions#content"
      get "versions" => "versions#index"
      post "versions/:number/restore" => "versions#restore"
      get "shares" => "shares#index"
      put "shares/:handle" => "shares#update"
      delete "shares/:handle" => "shares#destroy"
    end

    post "uploads" => "uploads#create"
    get "uploads/:id" => "uploads#show"
    post "uploads/:id/complete" => "uploads#complete"
  end

  # The stand-in for S3. In production these URLs point at the real store and
  # file bytes never reach Rails.
  put "objects/:token" => "objects#update"
  get "objects/:token" => "objects#show"
end
