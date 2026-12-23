require "open3"

# The logic of the search box, with a clock and a network that the test controls.
RSpec.describe "public/typeahead.js" do
  it "waits for a pause, shows only the newest answer, remembers, and survives failures" do
    out, status = Open3.capture2e("node", "--test", File.expand_path("javascript/typeahead.test.js", __dir__))
    expect(status).to be_success, out
  end
end
