Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  scope "v1", constraints: { handle: /[a-zA-Z0-9_]{1,15}/, id: /\d+/ } do
    post "users" => "users#create"
    get "users/:handle" => "users#show"
    get "users/:handle/tweets" => "tweets#index"
    post "users/:handle/follow" => "follows#create"
    delete "users/:handle/follow" => "follows#destroy"

    post "tweets" => "tweets#create"
    delete "tweets/:id" => "tweets#destroy"
    post "tweets/:id/like" => "likes#create"
    delete "tweets/:id/like" => "likes#destroy"

    get "timeline" => "timelines#show"
  end
end
