# A stand-in for S3: files under storage/, reached through presigned URLs.
#
# The API only ever hands out URLs. Clients send and fetch the bytes at those
# URLs, which with real S3 means the bytes never pass through Rails. Here the
# "store" is ObjectsController in the same app, so the demo needs nothing extra.
class ObjectStore
  PUT_TTL = 1.hour
  GET_TTL = 15.minutes

  class BadObject < StandardError; end

  class << self
    # The URL is the permission: for this key, this size, this hash, until it
    # expires. (S3: sign Content-Length and x-amz-checksum-sha256.)
    def presign_put(key, sha:, size:) = url({ "key" => key, "sha" => sha, "size" => size }, "put", PUT_TTL)
    def presign_get(key) = url({ "key" => key }, "get", GET_TTL)

    def verify(token, purpose) = verifier.verified(token, purpose:)

    # Checks while it writes, then renames: a half-sent chunk is never visible.
    def write(key, io, sha:, size:)
      digest = Digest::SHA256.new
      written = 0
      atomically(key) do |file|
        while (part = io.read(64.kilobytes))
          written += part.bytesize
          raise BadObject, "body is larger than the signed size" if written > size

          digest << part
          file.write(part)
        end
        raise BadObject, "expected #{size} bytes, got #{written}" if written != size
        raise BadObject, "content doesn't match its sha256" if digest.hexdigest != sha
      end
    end

    # false when there's nothing at `from`.
    def copy(from, to)
      File.open(path(from), "rb") { |source| atomically(to) { |file| IO.copy_stream(source, file) } }
      true
    rescue Errno::ENOENT
      false
    end

    def exist?(key) = path(key).file?
    def list(prefix) = path(prefix).glob("*").map { |file| file.basename.to_s }.to_set
    def delete(key) = FileUtils.rm_f(path(key))
    def delete_prefix(prefix) = FileUtils.rm_rf(path(prefix))
    def path(key) = root.join(key)
    def root = Rails.root.join("storage", Rails.env)

    private

    def url(payload, purpose, expires_in)
      "#{Rails.configuration.x.store_url}/objects/#{verifier.generate(payload, purpose:, expires_in:)}"
    end

    def verifier
      @verifier ||= ActiveSupport::MessageVerifier.new(Rails.configuration.x.store_secret,
                                                       digest: "SHA256", serializer: JSON, url_safe: true)
    end

    def atomically(key)
      target = path(key)
      temp = root.join("tmp", SecureRandom.uuid)
      [ target, temp ].each { |file| file.dirname.mkpath }
      File.open(temp, "wb") { |file| yield file }
      File.rename(temp, target)
    ensure
      FileUtils.rm_f(temp)
    end
  end
end
