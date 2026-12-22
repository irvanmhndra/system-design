Rails.application.routes.draw do
  if Rails.configuration.x.fake_sites
    constraints(host: /\.localhost\z/) do
      root "fake_sites#show"
      get "*path" => "fake_sites#show", format: false
    end
  end

  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    post "seeds" => "crawl#seed"
    get "stats" => "crawl#stats"
    get "search" => "pages#search"
    get "pages/:id" => "pages#show"
  end
end
