Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  scope "v1" do
    # The app on a phone or a computer, with the listener's token.
    post "plays" => "plays#create"
    get "me" => "me#show"
    get "me/discover-weekly" => "me#discover_weekly"
    get "tracks/:id" => "tracks#show"

    # The back office, with the admin token.
    get "statements" => "statements#index"
    get "statements/:month" => "statements#show"
  end
end
