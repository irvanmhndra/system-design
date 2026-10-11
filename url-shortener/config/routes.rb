Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  post "v1/links" => "links#create"
  get "v1/links/:code/stats" => "links#stats"
  get ":code" => "redirects#show", constraints: { code: /[a-zA-Z0-9_-]{4,32}/ }
end
