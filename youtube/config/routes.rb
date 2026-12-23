Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    post "users" => "users#create"
    get "me" => "users#me"

    post "uploads" => "uploads#create"
    match "uploads/:id" => "uploads#offset", via: :head # where to go on
    get "uploads/:id" => "uploads#show"
    patch "uploads/:id" => "uploads#append"
    delete "uploads/:id" => "uploads#destroy"

    get "videos" => "videos#index" # the public feed
    get "videos/:id" => "videos#show"
    patch "videos/:id" => "videos#update"
    delete "videos/:id" => "videos#destroy"
    get "videos/:id/play" => "videos#play"
    post "videos/:id/views" => "videos#view"
    get "channels/:id/videos" => "videos#channel"
  end

  # What a CDN would serve: signed links, no session.
  scope "media/:video_id", constraints: { video_id: /\d+/, rendition: /\d{3,4}p|audio/ }, format: false do
    get "master.m3u8" => "media#master"
    get "thumbnail.jpg" => "media#thumbnail"
    get ":rendition/index.m3u8" => "media#playlist"
    get ":rendition/:segment" => "media#segment", constraints: { segment: /seg_\d{5}\.ts/ }
  end
end
