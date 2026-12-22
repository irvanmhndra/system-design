require "rails_helper"

RSpec.describe "Crawler API" do
  it "takes a seed and shows what came of it" do
    go_online
    web["https://a.com/"] = html("the quick brown fox", title: "Foxes")
    post "/v1/seeds", params: { url: "https://A.com" }, headers: auth, as: :json
    expect(response).to have_http_status(:accepted)
    expect(json).to include("url" => "https://a.com/", "status" => "new")
    crawl

    get "/v1/stats", headers: auth
    expect(json).to include("urls" => { "fetched" => 1 }, "pages" => 1, "waiting" => 0)
    get "/v1/search?q=fox", headers: auth
    expect(json["results"].first).to include("url" => "https://a.com/", "title" => "Foxes")
    get "/v1/pages/#{json["results"].first["id"]}", headers: auth
    expect(json).to include("text" => "the quick brown fox", "links_in" => 0)
    get "/v1/pages/0", headers: auth
    expect(response).to have_http_status(:not_found)
  end

  it "ranks a page higher when other sites link to it, not when it links to itself" do
    go_online
    web["https://a.com/"] = html("fox")
    web["https://b.com/"] = html("fox", "/2", "/3")
    web["https://b.com/2"] = html("two", "/")
    web["https://b.com/3"] = html("three", "/")
    web["https://c.com/"] = html("see", "https://a.com/")
    web["https://d.com/"] = html("look", "https://a.com/")
    %w[b a c d].each { |name| seed("https://#{name}.com/") }
    crawl
    # b.com/ has the same text as a.com/, so give it its own row.
    Page.update_all(duplicate_of_id: nil)
    get "/v1/search?q=fox", headers: auth
    expect(json["results"].pluck("url")).to eq([ "https://a.com/", "https://b.com/" ])
  end

  it "refuses bad URLs, full hosts and strangers" do
    post "/v1/seeds", params: { url: "file:///etc/passwd" }, headers: auth, as: :json
    expect([ response.status, error_code ]).to eq([ 422, "invalid_url" ])
    seed("https://a.com/")
    stub_const("Frontier::MAX_PER_HOST", 1)
    post "/v1/seeds", params: { url: "https://a.com/2" }, headers: auth, as: :json
    expect([ response.status, error_code ]).to eq([ 409, "host_full" ])
    get "/v1/stats"
    expect(response).to have_http_status(:unauthorized)
  end
end
