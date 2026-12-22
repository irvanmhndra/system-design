require "rails_helper"

RSpec.describe DocumentChannel, type: :channel do
  def join(user, client_id: "tab-1") = subscribe(token: user&.token, document_id: document.id, client_id:)

  before { stub_connection }

  it "lets in who may read, and nobody else" do
    join(ana)
    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_from(document.stream)
    join(budi)
    expect(subscription).to be_rejected
    join(nil)
    expect(subscription).to be_rejected
  end

  it "passes on cursors, and says goodbye" do
    share(budi, "viewer")
    join(budi)
    expect { perform(:cursor, position: 3, revision: 0) }
      .to have_broadcasted_to(document.stream).with(client_id: "tab-1", name: "budi", type: "cursor", position: 3, revision: 0)
    expect { perform(:cursor, position: "x", revision: 0) }.not_to have_broadcasted_to(document.stream)
    expect { unsubscribe }.to have_broadcasted_to(document.stream).with(client_id: "tab-1", name: "budi", type: "left")
  end

  it "stops when access is taken away" do
    share(budi, "viewer")
    join(budi)
    Share.delete_all
    subscription.send(:leave) unless subscription.send(:allowed?)
    expect(transmissions.last).to eq("type" => "access_removed")
    expect(subscription).not_to have_streams
  end
end
