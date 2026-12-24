Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  # The files, as a CDN serves them: signed links, no token.
  get "audio/:track_id/:file" => "audio#show", constraints: { file: /[^\/]+/ }, format: false

  scope "v1" do
    # The app on a phone or a computer, with the listener's token.
    post "plays" => "plays#create"
    get "me" => "me#show"
    get "me/discover-weekly" => "me#discover_weekly"
    get "search" => "search#show"
    get "tracks/:id" => "tracks#show"
    get "tracks/:id/stream" => "tracks#stream"

    post "devices/:device_id/downloads" => "downloads#create"
    post "devices/:device_id/check-in" => "downloads#check_in"
    delete "devices/:device_id/downloads/:track_id" => "downloads#destroy"
    delete "devices/:device_id" => "downloads#destroy_all"

    get "playlists" => "playlists#index"
    post "playlists" => "playlists#create"
    get "playlists/:id" => "playlists#show"
    patch "playlists/:id" => "playlists#update"
    delete "playlists/:id" => "playlists#destroy"
    post "playlists/:id/items" => "playlist_items#create"
    patch "playlists/:id/items/:item_id" => "playlist_items#update"
    delete "playlists/:id/items/:item_id" => "playlist_items#destroy"
    post "playlists/:id/collaborators" => "playlist_items#add_collaborator"
    delete "playlists/:id/collaborators/:user_id" => "playlist_items#remove_collaborator"

    # The back office, with the admin token.
    get "statements" => "statements#index"
    get "statements/:month" => "statements#show"
  end
end
