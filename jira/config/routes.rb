Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  if Rails.env.development?
    get "docs" => "docs#show"
    get "docs/openapi.yaml" => "docs#spec"
  end

  scope "v1" do
    get "me" => "me#show"
    get "search" => "search#show"

    get "projects" => "projects#index"
    post "projects" => "projects#create"
    scope "projects/:project_key" do
      get "/" => "projects#show"
      get "members" => "project_members#index"
      post "members" => "project_members#create"
      post "issues" => "issues#create"
      get "board" => "boards#show"
      get "backlog" => "backlog#show"
      post "backlog" => "backlog#create"
      get "sprints" => "sprints#index"
      post "sprints" => "sprints#create"
      post "sprints/:id/start" => "sprints#start"
      post "sprints/:id/complete" => "sprints#complete"
      post "sprints/:id/issues" => "sprints#add_issues"
    end

    scope "issues/:issue_key" do
      get "/" => "issues#show"
      patch "/" => "issues#update"
      get "transitions" => "issues#transitions"
      post "transitions" => "issues#transition"
      post "rank" => "issues#rank"
      get "history" => "issues#history"
      put "watch" => "issues#watch"
      delete "watch" => "issues#unwatch"
      get "comments" => "comments#index"
      post "comments" => "comments#create"
    end

    get "notifications" => "notifications#index"
    post "notifications/:id/read" => "notifications#read"
  end
end
