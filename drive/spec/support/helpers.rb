module ApiHelpers
  def json = JSON.parse(response.body)
  def error_code = json.dig("error", "code")

  def token_for(user, exp: 15.minutes.from_now, secret: Rails.configuration.x.jwt_secret, iss: Rails.configuration.x.jwt_issuer)
    JWT.encode({ sub: user.id, iss:, exp: exp.to_i }, secret, "HS256")
  end

  def auth(user) = { "Authorization" => "Bearer #{token_for(user)}" }

  def api_get(path, user, params: {}) = get(path, params:, headers: auth(user))
  def api_post(path, user, params: {}, headers: {}) = post(path, params:, headers: auth(user).merge(headers), as: :json)
  def api_patch(path, user, params: {}) = patch(path, params:, headers: auth(user), as: :json)
  def api_put(path, user, params: {}) = put(path, params:, headers: auth(user), as: :json)
  def api_delete(path, user) = delete(path, headers: auth(user))

  def ana = @ana ||= User.create!(handle: "ana", name: "Ana")
  def budi = @budi ||= User.create!(handle: "budi", name: "Budi")
  def eko = @eko ||= User.create!(handle: "eko", name: "Eko")

  def sha(bytes) = Digest::SHA256.hexdigest(bytes)
  def manifest(*parts) = parts.map { |part| { sha256: sha(part), size: part.bytesize } }

  # What a client does, through HTTP: start, send what's missing, complete.
  # Returns the final response body.
  def upload(user, *parts, **params)
    start_upload(user, *parts, **params)
    send_missing(parts)
    api_post "/v1/uploads/#{@upload_id}/complete", user
    json
  end

  def start_upload(user, *parts, headers: {}, **params)
    api_post "/v1/uploads", user, params: { chunks: manifest(*parts), **params }, headers: headers
    @upload_id = json["id"]
    @missing = json["missing"]
    json
  end

  def send_missing(parts)
    by_sha = parts.index_by { |part| sha(part) }
    @missing.each { |chunk| put_object(chunk["url"], by_sha.fetch(chunk["sha256"])) }
  end

  def put_object(url, bytes) = put(URI(url).path, params: bytes, headers: { "CONTENT_TYPE" => "application/octet-stream" })

  # The file as a client would rebuild it.
  def download(user, node_id, version: nil)
    api_get "/v1/nodes/#{node_id}/content", user, params: { version: }.compact
    json["chunks"].map { |chunk| get(URI(chunk["url"]).path) && response.body }.join
  end

  def new_file(user, *parts, name: "notes.txt", parent: user.root) = Node.find(upload(user, *parts, name:, parent_id: parent.id)["node"]["id"])
  def new_folder(user, name, parent: user.root) = Nodes::CreateFolder.call(user:, parent_id: parent.id, name:)
  def share(node, with:, role: "viewer") = Sharing.put(owner: node.owner, node_id: node.id, handle: with.handle, role:)

  # Node ids in a user's journal after `cursor`.
  def changes(user, after: 0)
    api_get "/v1/changes", user, params: { cursor: after }
    json["changes"].map { |change| [ change["kind"], change["node_id"] ] }
  end

  # Runs the block in N threads released at the same moment, each with its own
  # connection, and returns each thread's result (or the error it raised).
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          begin
            yield index
          rescue StandardError => e
            e
          end
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure { |c| c.include ApiHelpers }
