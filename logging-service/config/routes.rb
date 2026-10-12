Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  scope "v1" do
    post "logs" => "ingest#create"
    get "logs" => "logs#index"
    get "traces/:trace_id" => "logs#trace", constraints: { trace_id: /[^\/]+/ }
    get "stats" => "logs#stats"
  end
end
