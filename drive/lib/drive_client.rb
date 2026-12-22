require "net/http"

# What the app on a laptop or phone does, in as little code as possible. It only
# talks HTTP. Used by `bin/rails demo:sync`; real files would live on disk, here
# they're strings in @files.
class DriveClient
  CHUNK_SIZE = 64.kilobytes # small so the demo is quick; the API allows up to 4 MiB

  attr_reader :files

  def initialize(name, token, url: "http://localhost:8105")
    @name = name
    @token = token
    @url = url
    @chunks = {} # every chunk this device has: sha256 => bytes
    @files = {}  # node id => {name, version, content}
    @cursor = 0
  end

  def upload(content, name: nil, node_id: nil, on_conflict: "copy")
    parts = content.b.scan(/.{1,#{CHUNK_SIZE}}/mno)
    by_sha = parts.index_by { |part| Digest::SHA256.hexdigest(part) }
    manifest = parts.map { |part| { sha256: Digest::SHA256.hexdigest(part), size: part.bytesize } }
    target = node_id ? { node_id:, base_version: @files.fetch(node_id)[:version] } : { name: }

    # A client that retries this call must send the same key again.
    started = api(:post, "/v1/uploads", { chunks: manifest, on_conflict:, **target }, "Idempotency-Key" => SecureRandom.uuid)
    started["missing"].each { |chunk| http(:put, chunk["url"], by_sha.fetch(chunk["sha256"])) }
    node = api(:post, "/v1/uploads/#{started["id"]}/complete")["node"]
    log "uploaded #{node["name"].inspect} v#{node["version"]}: sent #{started["missing"].size} of #{parts.size} chunks"
    node
  end

  # Ask what changed, fetch it, remember how far we got.
  def sync
    loop do
      page = api(:get, "/v1/changes?cursor=#{@cursor}")
      page["changes"].each { |change| apply(change) }
      @cursor = page["cursor"]
      break unless page["has_more"]
    end
  end

  def trash(node_id) = api(:delete, "/v1/nodes/#{node_id}")

  private

  def apply(change)
    id = change["node_id"]
    if change["kind"] == "removed"
      log "removed #{@files.delete(id)[:name].inspect}" if @files.key?(id)
      return
    end

    node = change["node"]
    return if node["kind"] == "folder"

    @files[id] = @files.fetch(id, {}).merge(name: node["name"])
    download(id) if @files[id][:version] != node["version"]
  end

  def download(id)
    content = api(:get, "/v1/nodes/#{id}/content")
    wanted = content["chunks"].reject { |chunk| @chunks.key?(chunk["sha256"]) }.uniq { |chunk| chunk["sha256"] }
    wanted.each { |chunk| @chunks[chunk["sha256"]] = http(:get, chunk["url"]) }
    bytes = content["chunks"].map { |chunk| @chunks.fetch(chunk["sha256"]) }.join
    @files[id].merge!(version: content["version"], content: bytes)
    log "downloaded #{@files[id][:name].inspect} v#{content["version"]}: fetched #{wanted.size} of #{content["chunks"].size} chunks"
  end

  def api(verb, path, body = nil, headers = {})
    answer = http(verb, @url + path, body&.to_json, { "Authorization" => "Bearer #{@token}", "Content-Type" => "application/json", **headers })
    JSON.parse(answer) if answer.present?
  end

  def http(verb, url, body = nil, headers = { "Content-Type" => "application/octet-stream" })
    uri = URI(url)
    request = Net::HTTP.const_get(verb.to_s.capitalize).new(uri, headers)
    request.body = body
    response = Net::HTTP.start(uri.host, uri.port) { |connection| connection.request(request) }
    raise "#{verb.upcase} #{uri.path.truncate(60)}: #{response.code} #{response.body}" unless response.is_a?(Net::HTTPSuccess)

    response.body
  end

  def log(message) = puts("  [#{@name}] #{message}")
end
